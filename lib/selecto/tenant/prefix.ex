defmodule Selecto.Tenant.Prefix do
  @moduledoc false

  # A prefix is read routing metadata, never portable write authority.
  def attached(%{tenant: nil}), do: nil
  def attached(%{tenant: %{prefix: prefix}}), do: prefix
  def attached(selecto), do: (Selecto.Tenant.tenant(selecto) || %{})[:prefix]

  def identifier(nil), do: :ok

  def identifier(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, value),
      do: :ok,
      else: error(:invalid_identifier, "invalid SQL identifier")
  end

  def identifier(_), do: error(:invalid_identifier, "invalid SQL identifier")

  def execution(%{tenant: nil}, []), do: :ok

  def execution(selecto, opts) do
    prefix = attached(selecto)
    explicit? = Keyword.has_key?(opts, :prefix)
    explicit = Keyword.get(opts, :prefix)

    with :ok <- identifier(prefix),
         :ok <- if(explicit?, do: explicit_identifier(explicit), else: :ok) do
      cond do
        explicit? and is_nil(prefix) ->
          error(:invalid_tenant_context, "execution prefix requires an attached read context")

        explicit? and explicit != prefix ->
          error(
            :tenant_prefix_mismatch,
            "execution prefix conflicts with attached tenant context"
          )

        true ->
          :ok
      end
    end
  end

  def read(selecto, queries \\ nil)

  def read(selecto, queries) when is_list(queries) do
    if not is_nil(attached(selecto)) or Enum.any?(queries, &(not is_nil(attached(&1)))) do
      read_prefixed(selecto, queries)
    else
      :ok
    end
  end

  def read(selecto, nil) do
    if prefix_present?(selecto) do
      read_prefixed(selecto, nil)
    else
      :ok
    end
  end

  # Inspect stored query data only. Never invoke a host builder on the fast path.
  defp prefix_present?(%Selecto{} = query),
    do: not is_nil(attached(query)) or prefix_present?(query.set)

  defp prefix_present?(value)
       when is_binary(value) or is_atom(value) or is_number(value),
       do: false

  defp prefix_present?([]), do: false

  defp prefix_present?([head | tail]),
    do: prefix_present?(head) or prefix_present?(tail)

  defp prefix_present?({a, b})
       when (is_binary(a) or is_atom(a) or is_number(a)) and
              (is_binary(b) or is_atom(b) or is_number(b)),
       do: false

  defp prefix_present?({a, b}), do: prefix_present?(a) or prefix_present?(b)

  defp prefix_present?({a, b, c}),
    do: prefix_present?(a) or prefix_present?(b) or prefix_present?(c)

  defp prefix_present?(tuple) when is_tuple(tuple),
    do: tuple_prefix_present?(tuple, tuple_size(tuple) - 1)

  defp prefix_present?(%_{} = struct), do: struct |> Map.from_struct() |> prefix_present?()
  defp prefix_present?(map) when is_map(map) and map_size(map) == 0, do: false

  defp prefix_present?(map) when is_map(map),
    do: prefix_present_iter?(:maps.next(:maps.iterator(map)))

  defp prefix_present?(_), do: false

  defp prefix_present_iter?(:none), do: false

  # The left operand of the latest operation holds the ones before it.
  defp prefix_present_iter?({:set_operations, [_ | _] = operations, next}) do
    %{left_query: left, right_query: right} = List.last(operations)
    prefix_present?(left) or prefix_present?(right) or prefix_present_iter?(:maps.next(next))
  end

  defp prefix_present_iter?({_key, value, next}),
    do: prefix_present?(value) or prefix_present_iter?(:maps.next(next))

  defp tuple_prefix_present?(_tuple, index) when index < 0, do: false

  defp tuple_prefix_present?(tuple, index) do
    prefix_present?(elem(tuple, index)) or tuple_prefix_present?(tuple, index - 1)
  end

  defp read_prefixed(selecto, queries) do
    prefix = attached(selecto)
    queries = queries || Selecto.Executor.read_queries(selecto)
    prefixes = Enum.map(queries, &attached/1) |> Enum.reject(&is_nil/1)

    with :ok <- identifiers(prefixes) do
      cond do
        prefixes != [] and Enum.any?(queries, &retargeted?/1) ->
          error(:unsupported_feature, "prefix read contexts do not support retargeted queries")

        Enum.any?(prefixes, &(&1 != prefix)) ->
          error(
            :tenant_prefix_mismatch,
            "nested query prefix conflicts with the outer tenant context"
          )

        is_nil(prefix) ->
          :ok

        not supported?(selecto.adapter) ->
          error(:unsupported_feature, "adapter does not support tenant prefix routing")

        true ->
          :ok
      end
    end
  end

  defp identifiers(prefixes) do
    Enum.reduce_while(prefixes, :ok, fn prefix, :ok ->
      case identifier(prefix) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def write(selecto, opts) do
    with :ok <- execution(selecto, opts),
         :ok <- write_inputs(opts) do
      if is_nil(attached(selecto)),
        do: :ok,
        else: write_refusal()
    end
  end

  def write_operation(operation, target, opts) do
    with :ok <- write_inputs(operation.opts || []),
         :ok <- write(target, opts) do
      case operation.engine do
        %Selecto{} = engine ->
          with :ok <- write(engine, []),
               true <- Selecto.Tenant.tenant(engine) == Selecto.Tenant.tenant(target) do
            :ok
          else
            false -> error(:tenant_context_mismatch, "operation and target read contexts differ")
            error -> error
          end

        _ ->
          :ok
      end
    end
  end

  def provider(selecto, opts) do
    with :ok <- execution(selecto, opts) do
      if attached(selecto),
        do: error(:unsupported_feature, "provider cannot apply tenant prefix qualification"),
        else: :ok
    end
  end

  # Inspect routing metadata before write-context normalization can drop it.
  # Values/assignments are not routing contexts and are never inspected here.
  def write_inputs(opts) do
    tenants = Keyword.get_values(opts, :tenant)
    contexts = Keyword.get_values(opts, :context)

    with :ok <- validate_contexts(contexts),
         tenants = tenants ++ Enum.flat_map(contexts, &tenant_inputs/1) do
      Enum.reduce_while(tenants, :ok, fn tenant, :ok ->
        case validate_write_tenant(tenant) do
          :ok ->
            if tenant_prefix?(tenant), do: {:halt, write_refusal()}, else: {:cont, :ok}

          error ->
            {:halt, error}
        end
      end)
    end
  end

  # Scalar tenant IDs are an existing write API; structured contexts must be
  # maps or keyword lists. Validate before converting or normalizing them.
  def validate_write_tenant(tenant)
      when is_map(tenant) or is_binary(tenant) or is_atom(tenant) or is_integer(tenant),
      do: :ok

  def validate_write_tenant(tenant) when is_list(tenant) do
    if Keyword.keyword?(tenant), do: :ok, else: invalid_write_tenant()
  end

  def validate_write_tenant(_), do: invalid_write_tenant()

  defp invalid_write_tenant,
    do: error(:invalid_tenant_context, "write tenant must be a tenant ID, map or keyword list")

  defp validate_contexts(contexts) do
    if Enum.all?(contexts, fn context ->
         is_nil(context) or is_map(context) or
           (is_list(context) and Keyword.keyword?(context))
       end),
       do: :ok,
       else: error(:invalid_tenant_context, "write context must be a map or keyword list")
  end

  defp tenant_inputs(context) when is_map(context),
    do: [Map.get(context, :tenant), Map.get(context, "tenant")]

  defp tenant_inputs(context) when is_list(context), do: tenant_inputs(Map.new(context))
  defp tenant_inputs(_), do: []

  defp tenant_prefix?(context) when is_list(context), do: tenant_prefix?(Map.new(context))

  defp tenant_prefix?(context) when is_map(context),
    do: Enum.any?([:prefix, "prefix"], &(not is_nil(Map.get(context, &1))))

  defp tenant_prefix?(_), do: false

  defp write_refusal,
    do:
      {:error,
       Selecto.Error.new(
         :unsupported_feature,
         "read tenant prefix does not authorize writes",
         code: :unsupported_feature,
         details: %{code: :unsupported_feature}
       )}

  # Public SQL generation has the same routing contract as execution. The
  # adapter owns SQL syntax and physical/local relation distinction.
  @compile_scope {__MODULE__, :compile_scope}
  def compiling?, do: is_binary(Process.get(@compile_scope))

  def compile(selecto, builder) do
    ensure_compile_scope!(selecto)

    if prefix_present?(selecto),
      do: compile_prefixed(selecto, builder),
      else: with_compile_scope(Process.get(@compile_scope) || :unprefixed, builder)
  end

  # Called by the shared iodata compiler as well as public SQL generation:
  # CTEs and set operands compile directly without going through gen_sql.
  def ensure_compile_scope!(selecto) do
    scope = Process.get(@compile_scope)
    prefix = attached(selecto)

    if not is_nil(scope) and not is_nil(prefix) and scope != prefix do
      {:error, error} =
        error(
          :tenant_prefix_mismatch,
          "nested query prefix conflicts with the outer tenant context"
        )

      Selecto.Builder.ScopeRefusal.unsupported!(error)
    end

    :ok
  end

  defp compile_prefixed(selecto, builder) do
    # Metadata discovery is not emitted SQL. Its callbacks are compiled again
    # below, where provenance records the actual statement's fragments.
    queries =
      Selecto.Builder.Provenance.generated(fn -> Selecto.Executor.read_queries(selecto) end)

    if Enum.any?(queries, &(not is_nil(attached(&1)))) do
      with :ok <- read(selecto, queries) do
        {compiled, marked?, _nodes} =
          with_compile_scope(attached(selecto), fn ->
            Selecto.Builder.Provenance.capture(builder)
          end)

        marked? = marked? or Selecto.Builder.Provenance.config_text?(selecto)

        with :ok <- generated(selecto, marked?),
             {:ok, sql} <- qualify(selecto, elem(compiled, 0)) do
          put_elem(compiled, 0, sql)
        else
          {:error, error} -> Selecto.Builder.ScopeRefusal.unsupported!(error)
        end
      else
        {:error, error} -> Selecto.Builder.ScopeRefusal.unsupported!(error)
      end
    else
      builder.()
    end
  end

  # The executor also compiles an unqualified statement to discover its
  # physical/local names before adapter preparation. Native subquery provenance
  # must use the same prefix scope during that discovery compile.
  def build(selecto, builder) do
    ensure_compile_scope!(selecto)
    with_compile_scope(attached(selecto) || Process.get(@compile_scope) || :unprefixed, builder)
  end

  def table_function(selecto, spec) do
    prefix = attached(selecto) || Process.get(@compile_scope)
    name = Map.get(spec, :sql_name)

    if is_binary(prefix) and Map.get(spec, :kind) == :table do
      case String.split(name, ".") do
        [^prefix, function] ->
          schema = Selecto.Builder.Sql.Helpers.force_quote_identifier(selecto, prefix)
          {:ok, schema <> "." <> function}

        _ ->
          error(:unsupported_feature, "table function must declare the attached tenant schema")
      end
    else
      {:ok, name}
    end
  end

  defp with_compile_scope(prefix, fun) do
    previous = Process.get(@compile_scope)
    Process.put(@compile_scope, prefix)

    try do
      fun.()
    after
      if is_nil(previous),
        do: Process.delete(@compile_scope),
        else: Process.put(@compile_scope, previous)
    end
  end

  defp qualify(selecto, sql) do
    adapter = selecto.adapter

    if function_exported?(adapter, :qualify_tenant_prefix, 2),
      do:
        Selecto.Builder.Provenance.generated(fn ->
          adapter.qualify_tenant_prefix(selecto, sql)
        end),
      else: error(:unsupported_feature, "adapter cannot compile tenant prefix relations")
  end

  def generated(selecto, marked?) do
    if attached(selecto) && marked?,
      do: error(:unsupported_feature, "tenant prefix cannot route host SQL fragments"),
      else: :ok
  end

  defp explicit_identifier(nil), do: error(:invalid_identifier, "invalid SQL identifier")
  defp explicit_identifier(value), do: identifier(value)
  defp retargeted?(query), do: not is_nil(get_in(query.set || %{}, [:retarget_state]))

  defp supported?(adapter),
    do:
      Code.ensure_loaded?(adapter) and function_exported?(adapter, :supports?, 1) and
        adapter.supports?(:prefix) and function_exported?(adapter, :qualify_tenant_prefix, 2)

  def error(code, message),
    do:
      {:error, Selecto.Error.new(:validation_error, message, code: code, details: %{code: code})}
end
