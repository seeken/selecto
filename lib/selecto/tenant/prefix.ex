defmodule Selecto.Tenant.Prefix do
  @moduledoc false

  # A prefix is read routing metadata, never portable write authority.
  def attached(selecto), do: (Selecto.Tenant.tenant(selecto) || %{})[:prefix]

  def identifier(nil), do: :ok

  def identifier(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, value),
      do: :ok,
      else: error(:invalid_identifier, "invalid SQL identifier")
  end

  def identifier(_), do: error(:invalid_identifier, "invalid SQL identifier")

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

  def read(selecto, queries \\ nil) do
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
        else: error(:unsupported_feature, "read tenant context does not authorize writes")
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
    contexts = for key <- [:tenant, :context], value <- Keyword.get_values(opts, key), do: value

    if Enum.any?(contexts, &context_prefix?/1),
      do: error(:unsupported_feature, "read tenant context does not authorize writes"),
      else: :ok
  end

  defp context_prefix?(context) when is_list(context) do
    if Enum.all?(context, &match?({_, _}, &1)), do: context_prefix?(Map.new(context)), else: false
  end

  defp context_prefix?(context) when is_map(context) do
    Enum.any?([:prefix, "prefix"], &(not is_nil(Map.get(context, &1)))) or
      context_prefix?(Map.get(context, :tenant) || Map.get(context, "tenant"))
  end

  defp context_prefix?(_), do: false

  # Public SQL generation has the same routing contract as execution. The
  # adapter owns SQL syntax and physical/local relation distinction.
  @compile_scope {__MODULE__, :compile_scope}
  def compiling?, do: Process.get(@compile_scope, false)

  def compile(selecto, builder) do
    # Metadata discovery is not emitted SQL. Its callbacks are compiled again
    # below, where provenance records the actual statement's fragments.
    queries =
      Selecto.Builder.Provenance.generated(fn -> Selecto.Executor.read_queries(selecto) end)

    if Enum.any?(queries, &(not is_nil(attached(&1)))) do
      with :ok <- read(selecto, queries) do
        {compiled, marked?, _nodes} =
          with_compile_scope(fn -> Selecto.Builder.Provenance.capture(builder) end)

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
    if attached(selecto), do: with_compile_scope(builder), else: builder.()
  end

  defp with_compile_scope(fun) do
    previous = Process.get(@compile_scope)
    Process.put(@compile_scope, true)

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
