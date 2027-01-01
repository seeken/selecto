defmodule Selecto.Policy do
  @moduledoc """
  Governance policy for configured Selecto queries.

  Strict mode rejects
  query-authored SQL escape hatches, and limits runtime joins and row sources to
  capabilities declared by the domain.
  """

  alias Selecto.Builder.Provenance
  alias Selecto.PolicyViolation
  alias Selecto.Runtime.Connections
  alias Selecto.Tenant.Nested
  alias Selecto.Tenant.Prefix

  @modes [:permissive, :strict]
  @domain_sql_modes [:declared, :forbid]
  @raw_sql_heads [
    :raw_sql,
    :raw_sql_filter,
    :custom_sql,
    "raw_sql",
    "raw_sql_filter",
    "custom_sql"
  ]
  @domain_sql_keys [
    :select,
    :sql,
    :on,
    :join_condition,
    :raw_sql,
    :raw_sql_filter,
    :custom_sql,
    "select",
    "sql",
    "on",
    "join_condition",
    "raw_sql",
    "raw_sql_filter",
    "custom_sql"
  ]
  @member_groups [:ctes, :laterals, :subqueries, :values, :unnests]
  @internal_origin_key :__selecto_policy_origin__
  @internal_author_key :__selecto_domain_keys__

  defstruct mode: :permissive,
            domain_sql: :declared

  @type mode :: :permissive | :strict
  @type domain_sql_mode :: :declared | :forbid

  @type t :: %__MODULE__{
          mode: mode(),
          domain_sql: domain_sql_mode()
        }

  @spec ensure_configuration_options!(keyword()) :: :ok
  def ensure_configuration_options!(opts) do
    if Keyword.get(opts, :mode, :permissive) == :strict and
         Keyword.get(opts, :validate, true) == false do
      violation!(
        :validation_required,
        "strict mode requires domain validation; remove validate: false"
      )
    end

    :ok
  end

  @spec new!(map(), map(), keyword()) :: t()
  def new!(domain, _config, opts) do
    mode = Keyword.get(opts, :mode, :permissive)
    domain_sql = Keyword.get(opts, :domain_sql, :declared)

    unless mode in @modes do
      raise ArgumentError,
            "invalid Selecto mode #{inspect(mode)}; expected one of #{@modes |> inspect()}"
    end

    unless domain_sql in @domain_sql_modes do
      raise ArgumentError,
            "invalid domain_sql policy #{inspect(domain_sql)}; expected one of #{inspect(@domain_sql_modes)}"
    end

    if mode == :strict and Keyword.get(opts, :validate, true) == false do
      violation!(
        :validation_required,
        "strict mode requires domain validation; remove validate: false"
      )
    end

    if mode == :strict and domain_sql == :forbid do
      ensure_domain_sql_forbidden!(domain)
    end

    %__MODULE__{
      mode: mode,
      domain_sql: domain_sql
    }
  end

  @spec strict?(Selecto.t() | t() | term()) :: boolean()
  def strict?(%Selecto{policy: %__MODULE__{mode: :strict}}), do: true
  def strict?(%__MODULE__{mode: :strict}), do: true
  def strict?(_), do: false

  @doc false
  # Only the SQL builder knows which joins actually reach the flat FROM.
  # Correlated collections and related_exists predicates do not enter this list.
  def validate_flat_aggregates!(selecto, required_joins) do
    if strict?(selecto) do
      Selecto.Policy.FanoutAggregate.validate!(selecto, required_joins)
    end

    :ok
  end

  @spec validate_query!(Selecto.t()) :: :ok
  def validate_query!(%Selecto{} = selecto) do
    if strict?(selecto) do
      ensure_query_term_allowed!(selecto, selecto.set, [:set])
      ensure_dynamic_joins_declared!(selecto)
      ensure_recorded_sources!(selecto)
    end

    :ok
  end

  @spec ensure_query_term_allowed!(Selecto.t(), term(), [term()]) :: :ok
  def ensure_query_term_allowed!(%Selecto{} = selecto, term, path \\ []) do
    if strict?(selecto) do
      case find_unsafe_query_term(term, path, selecto) do
        nil -> :ok
        {type, unsafe_path, description} -> violation!(type, description, unsafe_path)
      end
    else
      :ok
    end
  end

  @spec ensure_join_allowed!(Selecto.t(), atom() | String.t(), keyword()) :: :ok
  def ensure_join_allowed!(%Selecto{} = selecto, join_id, options) do
    if strict?(selecto) do
      origin = origin_from_options(options)
      public_options = strip_internal_options(options)

      cond do
        valid_member_origin?(selecto, origin) ->
          :ok

        Map.has_key?(Map.get(selecto.config, :joins, %{}), join_id) and public_options == [] ->
          :ok

        Map.has_key?(Map.get(selecto.config, :joins, %{}), join_id) ->
          violation!(
            :join_override_forbidden,
            "strict mode may enable domain join #{inspect(join_id)}, but may not override its structure"
          )

        true ->
          violation!(
            :ad_hoc_join_forbidden,
            "strict mode prohibits join #{inspect(join_id)} because it is not declared by the domain"
          )
      end
    else
      :ok
    end
  end

  @spec ensure_parameterized_join_allowed!(Selecto.t(), atom(), keyword()) :: :ok
  def ensure_parameterized_join_allowed!(%Selecto{} = selecto, join_id, structural_options) do
    if strict?(selecto) and structural_options != [] do
      violation!(
        :join_override_forbidden,
        "strict mode allows parameters declared by domain join #{inspect(join_id)}, but not structural overrides"
      )
    end

    :ok
  end

  @spec ensure_subquery_join_allowed!(Selecto.t(), atom(), keyword()) :: :ok
  def ensure_subquery_join_allowed!(%Selecto{} = selecto, join_id, options) do
    if strict?(selecto) and not valid_member_origin?(selecto, origin_from_options(options)) do
      violation!(
        :ad_hoc_join_forbidden,
        "strict mode prohibits direct subquery join #{inspect(join_id)}; declare and apply a named domain query member"
      )
    end

    :ok
  end

  @spec ensure_ad_hoc_source_allowed!(Selecto.t(), atom()) :: :ok
  def ensure_ad_hoc_source_allowed!(%Selecto{} = selecto, kind) do
    if strict?(selecto) do
      violation!(
        :ad_hoc_source_forbidden,
        "strict mode prohibits direct #{kind} sources; declare and apply a named domain query member"
      )
    end

    :ok
  end

  @spec ensure_source_origin_allowed!(Selecto.t(), atom(), keyword()) :: :ok
  def ensure_source_origin_allowed!(%Selecto{} = selecto, kind, options) do
    if strict?(selecto) and not valid_member_origin?(selecto, origin_from_options(options)) do
      violation!(
        :ad_hoc_source_forbidden,
        "strict mode prohibits direct #{kind} sources; declare and apply a named domain query member"
      )
    end

    :ok
  end

  @spec ensure_named_member_allowed!(Selecto.t(), atom(), String.t(), keyword(), [atom()]) :: :ok
  def ensure_named_member_allowed!(
        selecto,
        kind,
        member_name,
        overrides,
        allowed_override_keys \\ []
      ) do
    if strict?(selecto) do
      unless declared_member?(selecto, kind, member_name) do
        violation!(
          :undeclared_query_member,
          "strict mode requires #{kind} member #{inspect(member_name)} to be declared by the domain"
        )
      end

      rejected_keys = Keyword.keys(overrides) -- allowed_override_keys

      if rejected_keys != [] do
        violation!(
          :query_member_override_forbidden,
          "strict mode prohibits structural overrides #{inspect(Enum.uniq(rejected_keys))} for named #{kind} member #{inspect(member_name)}"
        )
      end
    end

    :ok
  end

  @spec record_named_member(Selecto.t(), atom(), String.t()) :: Selecto.t()
  def record_named_member(%Selecto{} = selecto, kind, member_name) do
    if strict?(selecto) do
      entries = Map.get(selecto.set, :policy_members, [])
      put_in(selecto.set[:policy_members], Enum.uniq(entries ++ [{kind, to_string(member_name)}]))
    else
      selecto
    end
  end

  @spec member_origin(atom(), String.t()) :: tuple()
  def member_origin(kind, member_name), do: {:domain_member, kind, to_string(member_name)}

  @spec put_member_origin(keyword(), atom(), String.t()) :: keyword()
  def put_member_origin(options, kind, member_name) do
    Keyword.put(options, @internal_origin_key, member_origin(kind, member_name))
  end

  @spec origin_from_options(keyword()) :: term()
  def origin_from_options(options), do: Keyword.get(options, @internal_origin_key)

  @spec strip_internal_options(keyword()) :: keyword()
  def strip_internal_options(options),
    do: Keyword.drop(options, [@internal_origin_key, @internal_author_key])

  # The keys of this join are the ones that the domain declares for a named member, so
  # they may name a column that it withholds.
  @spec put_domain_keys(keyword(), boolean()) :: keyword()
  def put_domain_keys(options, domain_keys?),
    do: Keyword.put(options, @internal_author_key, domain_keys?)

  @spec domain_keys?(keyword()) :: boolean()
  def domain_keys?(options), do: Keyword.get(options, @internal_author_key) == true

  @spec annotate_origin(map(), keyword()) :: map()
  def annotate_origin(config, options) do
    case origin_from_options(options) do
      nil -> config
      origin -> Map.put(config, :policy_origin, origin)
    end
  end

  # Returns the tenant scopes of the operands, for the next operation to compare.
  @spec ensure_set_operation_compatible!(Selecto.t(), Selecto.t()) :: [Selecto.Tenant.Scope.t()]
  def ensure_set_operation_compatible!(left, right) do
    if strict?(left) != strict?(right) do
      violation!(
        :mixed_query_policies,
        "set operations cannot mix strict and permissive Selecto queries"
      )
    end

    :ok = Connections.ensure!(left, [right])

    with :ok <- compare_prefixes(Prefix.attached(left), Prefix.attached(right)),
         {:ok, scopes} <- Nested.combine(left, right) do
      scopes
    else
      {:error, difference} ->
        violation!(
          :mixed_tenant_scopes,
          "set operations cannot mix tenant scopes: #{difference}"
        )
    end
  end

  defp compare_prefixes(prefix, prefix), do: :ok

  defp compare_prefixes(left, right),
    do:
      {:error, "the tenant prefix is #{inspect(left)} on one and #{inspect(right)} on the other"}

  @spec ensure_nested_query_allowed!(Selecto.t(), Selecto.t(), atom(), String.t()) :: :ok
  def ensure_nested_query_allowed!(outer, nested, kind, member_name) do
    if strict?(outer) and not strict?(nested) do
      violation!(
        :mixed_query_policies,
        "strict named #{kind} member #{inspect(member_name)} returned a permissive nested query"
      )
    end

    validate_query!(nested)
  end

  defp ensure_dynamic_joins_declared!(selecto) do
    selecto.set
    |> Map.get(:dynamic_joins, %{})
    |> Enum.each(fn {join_id, join_config} ->
      origin = Map.get(join_config, :policy_origin)
      base_join = Map.get(join_config, :base_join)

      unless valid_member_origin?(selecto, origin) or
               Map.has_key?(Map.get(selecto.config, :joins, %{}), join_id) or
               (not is_nil(base_join) and
                  Map.has_key?(Map.get(selecto.config, :joins, %{}), base_join)) do
        violation!(
          :ad_hoc_join_forbidden,
          "strict query state contains undeclared dynamic join #{inspect(join_id)}",
          [:set, :dynamic_joins, join_id]
        )
      end
    end)
  end

  defp ensure_recorded_sources!(selecto) do
    recorded = Map.get(selecto.set, :policy_members, [])

    for {set_key, kind} <- [
          {:ctes, :ctes},
          {:lateral_joins, :laterals},
          {:values_clauses, :values},
          {:unnest, :unnests}
        ],
        Map.get(selecto.set, set_key, []) != [],
        not Enum.any?(recorded, fn {recorded_kind, _name} -> recorded_kind == kind end) do
      violation!(
        :ad_hoc_source_forbidden,
        "strict query state contains an unrecorded #{kind} source",
        [:set, set_key]
      )
    end
  end

  defp declared_member?(selecto, kind, member_name) when kind in @member_groups do
    selecto.domain
    |> Map.get(:query_members, %{})
    |> Map.get(kind, %{})
    |> Map.keys()
    |> Enum.any?(&(to_string(&1) == to_string(member_name)))
  end

  defp declared_member?(_selecto, _kind, _member_name), do: false

  defp valid_member_origin?(selecto, {:domain_member, kind, member_name}),
    do: declared_member?(selecto, kind, member_name)

  defp valid_member_origin?(_selecto, _origin), do: false

  defp find_unsafe_query_term({:selecto_internal, tag, _selector}, path, _selecto) do
    if Provenance.generated_tag?(tag),
      do: nil,
      else: {:internal_selector_forbidden, path, "invalid internal selector provenance"}
  end

  defp find_unsafe_query_term(term, path, _selecto)
       when is_tuple(term) and tuple_size(term) > 0 and
              elem(term, 0) in [
                :revision_storage,
                :retarget_key,
                :association_aggregate,
                :association_count,
                :group_spelling
              ],
       do:
         {:internal_selector_forbidden, path,
          "strict mode prohibits query-authored internal selectors"}

  defp find_unsafe_query_term(%Selecto.Tenant.Scope{}, _path, _root), do: nil

  defp find_unsafe_query_term(%Selecto{} = nested, path, _root) do
    validate_query!(nested)
    find_nested_policy_mismatch(nested, path)
  end

  defp find_unsafe_query_term(term, path, _selecto)
       when is_tuple(term) and tuple_size(term) > 0 and elem(term, 0) in @raw_sql_heads do
    head = elem(term, 0)

    {:raw_sql_forbidden, path,
     "strict mode prohibits query-authored #{inspect(head)} expressions"}
  end

  # EXISTS, IN, ANY and ALL write their subquery between parentheses, so its
  # body must be a query Selecto compiles (and so governs), never SQL text.
  defp find_unsafe_query_term(term, path, selecto)
       when is_tuple(term) and tuple_size(term) in [2, 3] and elem(term, 0) == :exists,
       do: find_unsafe_subquery(elem(term, 1), Tuple.delete_at(term, 0), path, selecto)

  defp find_unsafe_query_term(term, path, selecto)
       when is_tuple(term) and tuple_size(term) in [3, 4] and elem(term, 0) == :subquery and
              elem(term, 1) in [:in, :any, :all],
       do: find_unsafe_subquery(elem(term, 2), Tuple.delete_at(term, 0), path, selecto)

  defp find_unsafe_query_term(term, path, selecto)
       when is_tuple(term) and tuple_size(term) > 1 and elem(term, 0) == :subquery,
       do: find_unsafe_subquery(elem(term, 1), Tuple.delete_at(term, 0), path, selecto)

  defp find_unsafe_query_term(%_{} = struct, path, selecto) do
    struct
    |> Map.from_struct()
    |> find_unsafe_query_term(path, selecto)
  end

  defp find_unsafe_query_term(map, path, selecto) when is_map(map) do
    Enum.find_value(map, fn
      # The latest operation holds the ones before it.
      {:set_operations, [_ | _] = operations} ->
        find_unsafe_query_term(
          List.last(operations),
          path ++ [:set_operations, length(operations) - 1],
          selecto
        )

      {key, value} ->
        find_unsafe_query_term(value, path ++ [key], selecto)
    end)
  end

  defp find_unsafe_query_term(list, path, selecto) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} ->
      find_unsafe_query_term(value, path ++ [index], selecto)
    end)
  end

  defp find_unsafe_query_term(tuple, path, selecto) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> find_unsafe_query_term(path, selecto)
  end

  defp find_unsafe_query_term(_term, _path, _selecto), do: nil

  defp find_unsafe_subquery(%Selecto{}, operands, path, selecto),
    do: find_unsafe_query_term(operands, path, selecto)

  defp find_unsafe_subquery(_body, _operands, path, _selecto),
    do: {:raw_sql_forbidden, path, "strict mode prohibits raw SQL subquery expressions"}

  defp find_nested_policy_mismatch(nested, path) do
    if strict?(nested) do
      nil
    else
      {:mixed_query_policies, path,
       "strict queries may only contain strict nested Selecto queries"}
    end
  end

  defp ensure_domain_sql_forbidden!(domain) do
    case find_domain_sql(domain, []) do
      nil -> :ok
      path -> violation!(:domain_sql_forbidden, "domain_sql: :forbid rejected declared SQL", path)
    end
  end

  defp find_domain_sql(term, path)
       when is_tuple(term) and tuple_size(term) > 0 and elem(term, 0) in @raw_sql_heads,
       do: path

  defp find_domain_sql(map, path) when is_map(map) do
    Enum.find_value(map, fn
      {key, value}
      when key in @domain_sql_keys and (is_binary(value) or is_list(value)) ->
        path ++ [key]

      {key, value} ->
        find_domain_sql(value, path ++ [key])
    end)
  end

  defp find_domain_sql(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} -> find_domain_sql(value, path ++ [index]) end)
  end

  defp find_domain_sql(tuple, path) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> find_domain_sql(path)

  defp find_domain_sql(_term, _path), do: nil

  @spec violation!(atom(), String.t()) :: no_return()
  @spec violation!(atom(), String.t(), list()) :: no_return()
  defp violation!(type, message, path \\ []) do
    raise PolicyViolation, type: type, message: message, path: path
  end
end
