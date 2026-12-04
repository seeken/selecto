defmodule Selecto.Verification.QuerySafety do
  @moduledoc """
  Bounded-exhaustive verification of Selecto read-path scope invariants.

  The model enumerates tenant-required and tenant-optional domains, absent,
  row-scoped, and schema-scoped tenant contexts, explicit scope application,
  and ordinary user filters. It checks fail-closed validation, preservation of
  required filters, and SQL parameterization for every state. An attached row
  tenant is bound onto the root whether or not its scope was applied.

  A passing result is a proof over this finite model, not a claim about all
  possible Selecto programs. See `Selecto.Verification.BoundedModel`.
  """

  alias Selecto.Verification.BoundedModel

  defmodule Adapter do
    @moduledoc false
    @behaviour Selecto.DB.Adapter

    defmodule Dialect do
      @moduledoc false
      @behaviour Selecto.DB.Dialect

      alias Selecto.Dialect.TableFunction.Join
      alias Selecto.Verification.QuerySafety.Adapter, as: ProbeAdapter

      @impl true
      def render_table_function_join(%Join{ordinality_alias: nil} = join, _selecto) do
        source = [
          join.source_sql,
          " AS ",
          ProbeAdapter.quote_identifier(join.alias)
        ]

        join_type = join.join_type |> Atom.to_string() |> String.upcase()

        if join.join_type == :cross,
          do: {:ok, [join_type, " JOIN ", source]},
          else: {:ok, [join_type, " JOIN ", source, " ON TRUE"]}
      end

      def render_table_function_join(%Join{}, _selecto),
        do: {:error, :verification_probe_does_not_support_ordinality}
    end

    @impl true
    def name, do: :verification

    @impl true
    def connect(connection), do: {:ok, connection}

    @impl true
    def execute(_connection, _query, _params, _opts), do: {:error, :verification_only}

    @impl true
    def placeholder(index), do: ["@selecto", Integer.to_string(index)]

    @impl true
    def quote_identifier(identifier), do: ~s("#{String.replace(identifier, "\"", "\"\"")}")

    @impl true
    def dialect, do: Dialect

    @impl true
    # Symbolic compilation only: this finite model checks scope intent and
    # parameterization, not physical schema routing. Executed PostgreSQL tests
    # and the tenant-prefix certificate cover relation qualification.
    def supports?(:prefix), do: true
    def supports?(_feature), do: false

    @impl true
    def qualify_tenant_prefix(_query, sql), do: {:ok, IO.iodata_to_binary(sql)}
  end

  @contexts [
    :none,
    :tenant_id,
    :mismatched_tenant_id,
    :ambiguous_tenant_id,
    :prefix,
    :compound_tenant
  ]

  @doc """
  Runs the built-in read-path safety model.
  """
  @spec verify() :: BoundedModel.report()
  def verify do
    BoundedModel.check("selecto.query_scope.v1", states(), invariants())
  end

  @doc false
  def states do
    for tenant_required? <- [false, true],
        context <- @contexts,
        apply_scope? <- [false, true],
        user_filter? <- [false, true] do
      build_state(tenant_required?, context, apply_scope?, user_filter?)
    end
  end

  defp invariants do
    [
      {"required_scope_fails_closed", &required_scope_fails_closed/1},
      {"required_filters_are_preserved", &required_filters_are_preserved/1},
      {"row_scope_is_parameterized", &row_scope_is_parameterized/1},
      {"attached_prefix_cannot_be_substituted", &attached_prefix_cannot_be_substituted/1},
      {"user_filters_cannot_replace_required_scope",
       &user_filters_cannot_replace_required_scope/1}
    ]
  end

  defp build_state(tenant_required?, context, apply_scope?, user_filter?) do
    query =
      tenant_required?
      |> domain()
      |> Selecto.configure!(:verification,
        adapter: Adapter,
        rollup_sort_fix: false,
        validate: false
      )
      |> Selecto.select(["name"])
      |> attach_context(context, tenant_required?)
      |> maybe_apply_scope(apply_scope?)
      |> maybe_add_user_filter(user_filter?)

    %{
      tenant_required?: tenant_required?,
      context: context,
      apply_scope?: apply_scope?,
      user_filter?: user_filter?,
      query: query
    }
  end

  defp required_scope_fails_closed(state) do
    expected_valid? = expected_valid?(state)
    actual_valid? = Selecto.validate_tenant_scope(state.query) == :ok

    if actual_valid? == expected_valid?,
      do: :ok,
      else: {:error, %{expected_valid?: expected_valid?, actual_valid?: actual_valid?}}
  end

  defp required_filters_are_preserved(state) do
    if expected_valid?(state) do
      required = Selecto.required_filters(state.query)
      actual = Selecto.query_filters(state.query)
      missing = required -- actual

      if missing == [], do: :ok, else: {:error, %{missing_filters: missing}}
    else
      :ok
    end
  end

  defp row_scope_is_parameterized(%{context: :tenant_id} = state) do
    {sql, params} = Selecto.to_sql(state.query)

    cond do
      not String.contains?(String.downcase(sql), "tenant_id") ->
        {:error, :tenant_field_missing_from_sql}

      "tenant-a" not in params ->
        {:error, %{tenant_value_missing_from_params: params}}

      String.contains?(sql, "tenant-a") ->
        {:error, :tenant_value_interpolated_into_sql}

      true ->
        :ok
    end
  end

  defp row_scope_is_parameterized(_state), do: :ok

  defp attached_prefix_cannot_be_substituted(%{context: :prefix} = state) do
    exact = Selecto.Tenant.merge_execution_opts(state.query, prefix: "tenant_a")

    try do
      Selecto.Tenant.merge_execution_opts(state.query, prefix: "tenant_b")
      {:error, :conflicting_execution_prefix_was_accepted}
    rescue
      error in Selecto.Error ->
        if exact[:prefix] == "tenant_a" and
             String.contains?(Exception.message(error), "execution prefix conflicts") do
          :ok
        else
          {:error, %{exact_opts: exact, unexpected_error: Exception.message(error)}}
        end
    end
  end

  defp attached_prefix_cannot_be_substituted(_state), do: :ok

  defp user_filters_cannot_replace_required_scope(
         %{
           tenant_required?: true,
           context: :none,
           user_filter?: true
         } = state
       ) do
    case Selecto.validate_tenant_scope(state.query) do
      {:error, %Selecto.Error{}} -> :ok
      other -> {:error, %{ordinary_filter_satisfied_tenant_scope: other}}
    end
  end

  defp user_filters_cannot_replace_required_scope(_state), do: :ok

  defp expected_valid?(%{context: context})
       when context in [:mismatched_tenant_id, :ambiguous_tenant_id],
       do: false

  defp expected_valid?(%{tenant_required?: false}), do: true

  defp expected_valid?(%{context: :prefix}), do: true
  # An attached trusted tenant is bound onto the root of every read, applied
  # explicitly or not (lesson 43).
  defp expected_valid?(%{context: :compound_tenant}), do: true
  defp expected_valid?(%{context: :tenant_id}), do: true
  defp expected_valid?(_state), do: false

  defp attach_context(query, :none, _tenant_required?), do: query

  defp attach_context(query, :tenant_id, tenant_required?) do
    Selecto.with_tenant(query, %{tenant_id: "tenant-a", required: tenant_required?})
  end

  defp attach_context(query, :mismatched_tenant_id, tenant_required?) do
    query
    |> Selecto.with_tenant(%{tenant_id: "tenant-a", required: tenant_required?})
    |> Selecto.require_tenant_filter("tenant_id", "tenant-b")
  end

  defp attach_context(query, :ambiguous_tenant_id, tenant_required?) do
    query
    |> Selecto.with_tenant(%{tenant_id: "tenant-a", required: tenant_required?})
    |> Selecto.require_tenant_filter("tenant_id", "tenant-a")
    |> Selecto.require_tenant_filter("tenant_id", "tenant-b")
  end

  defp attach_context(query, :prefix, tenant_required?) do
    Selecto.with_tenant(query, %{prefix: "tenant_a", required: tenant_required?})
  end

  defp attach_context(query, :compound_tenant, tenant_required?) do
    Selecto.with_tenant(query, %{
      prefix: "tenant_a",
      tenant_id: "tenant-a",
      required: tenant_required?
    })
  end

  defp maybe_apply_scope(query, true) do
    case Selecto.validate_tenant_scope(query) do
      {:error, %Selecto.Error{details: %{code: code}}}
      when code in [:tenant_scope_mismatch, :tenant_scope_ambiguous] ->
        query

      _ ->
        Selecto.apply_tenant_scope(query)
    end
  end

  defp maybe_apply_scope(query, false), do: query

  defp maybe_add_user_filter(query, true), do: Selecto.filter(query, {"name", "Ada"})
  defp maybe_add_user_filter(query, false), do: query

  defp domain(tenant_required?) do
    %{
      name: "Verification Accounts",
      tenant_required: tenant_required?,
      source: %{
        source_table: "accounts",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :name, :active, :tenant_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          active: %{type: :boolean},
          tenant_id: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      required_filters: [{"active", true}]
    }
  end
end
