defmodule Selecto.Runtime.Connections do
  @moduledoc false

  # Ecto is an optional dependency.
  @compile {:no_warn_undefined, Ecto.Adapter}

  # A statement runs on one connection: the outer query's. A query combined with
  # it or nested in it that was configured on another database would be read from
  # the wrong one, so it is refused when it is added (`ensure!/2`), when a read is
  # prepared (`check/2`) and when the statement is compiled (`ensure_part!/2`).
  #
  # Two queries share a connection when they hold the same handle, whether as a
  # pid, a registered name, a repo or a pool reference; when they were opened with
  # the same options, which name one server or file; or when one holds a
  # transaction of the other's connection. A query without a connection takes the
  # one it is run on.

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Runtime.Context

  # Stands in for the connection while a query is compiled and not run.
  @compile_only :compile_only
  @address ~w(hostname host url uri socket socket_dir endpoints database path)a
  @secrets ~w(password pass)a

  @doc "Refuses the first of `queries` that is on another connection than `outer`."
  @spec ensure!(Selecto.t(), [Selecto.t()]) :: :ok
  def ensure!(outer, queries), do: ensure!(outer, queries, &current/1)

  @doc """
  The same for a part of a statement being compiled. The whole statement may have
  been moved to another connection since it was put together, its parts with it.
  """
  @spec ensure_part!(Selecto.t(), Selecto.t()) :: :ok
  def ensure_part!(outer, query), do: ensure!(outer, [query], &all/1)

  @spec check(Selecto.t(), [map()]) :: :ok | {:error, Selecto.Error.t()}
  def check(outer, queries) do
    case Enum.find(queries, &(not shared?(all(outer), all(&1)))) do
      nil -> :ok
      query -> {:error, error(query)}
    end
  end

  @doc "Whether the query was moved to a connection that is no transaction of its own."
  @spec moved?(Selecto.t()) :: boolean()
  def moved?(query), do: all(query) != current(query)

  @doc "The runtime on another connection, keeping the ones it had."
  @spec rebind(Context.t(), term()) :: Context.t()
  def rebind(%Context{connection: same} = runtime, same), do: runtime

  def rebind(%Context{connection: from} = runtime, to)
      when from == @compile_only or to == @compile_only,
      do: %{runtime | connection: to}

  # Back on the connection it was lent from: as it was.
  def rebind(%Context{metadata: %{earlier_connections: [to | earlier]} = metadata} = runtime, to) do
    metadata =
      if earlier == [],
        do: Map.delete(metadata, :earlier_connections),
        else: %{metadata | earlier_connections: earlier}

    %{runtime | connection: to, metadata: metadata}
  end

  def rebind(%Context{connection: from, metadata: metadata} = runtime, to) do
    earlier = [from | Map.get(metadata, :earlier_connections, [])]
    metadata = Map.put(metadata, :earlier_connections, Enum.uniq(earlier))
    %{runtime | connection: to, metadata: metadata}
  end

  @doc "Records what a connection was opened with, if that names one database."
  @spec opened_with(Context.t(), term()) :: Context.t()
  def opened_with(runtime, input) when is_map(input) and not is_struct(input),
    do: opened_with(runtime, Map.to_list(input))

  def opened_with(%Context{} = runtime, [_ | _] = input) do
    if Keyword.keyword?(input) and one_database?(input) do
      options = input |> Keyword.drop(@secrets) |> Enum.sort() |> :erlang.term_to_binary()
      digest = :crypto.hash(:sha256, options)
      %{runtime | metadata: Map.put(runtime.metadata, :opened_with, digest)}
    else
      runtime
    end
  end

  def opened_with(runtime, _input), do: runtime

  # Each connection to a database in memory has its own.
  defp one_database?(input) do
    Enum.any?(@address, &(input[&1] not in [nil, "", []])) and
      not Enum.any?([:database, :path], &in_memory?(input[&1]))
  end

  defp in_memory?(name) when is_atom(name), do: name == :memory
  defp in_memory?(name) when is_binary(name), do: name == "" or name =~ ~r/:memory|mode=memory/
  defp in_memory?(_name), do: false

  defp ensure!(outer, queries, handles) do
    case Enum.find(queries, &(not shared?(handles.(outer), handles.(&1)))) do
      nil -> :ok
      query -> ScopeRefusal.unsupported!(error(query), :connection_mismatch)
    end
  end

  defp shared?([], _inner), do: true
  defp shared?(_outer, []), do: true
  defp shared?(outer, inner), do: Enum.any?(inner, &(&1 in outer))

  # The connection a query runs on now. That of a transaction stands for the
  # connection it was taken from too.
  defp current(%{runtime: %Context{connection: connection, metadata: metadata}} = query) do
    case {connection, metadata} do
      {_connection, %{transaction_scope: _}} -> all(query)
      {%DBConnection{}, _metadata} -> all(query)
      {_connection, %{earlier_connections: _}} -> handles([connection])
      _own -> all(query)
    end
  end

  defp current(query), do: all(query)

  defp all(%{runtime: %Context{connection: connection, metadata: metadata}}) do
    opened_with = for digest <- List.wrap(metadata[:opened_with]), do: {:opened_with, digest}
    handles([connection | Map.get(metadata, :earlier_connections, [])]) ++ opened_with
  end

  defp all(query), do: handles([Context.connection(query)])

  defp handles(connections) do
    for connection <- connections,
        connection not in [nil, @compile_only],
        handle = handle(connection),
        do: handle
  end

  defp handle({:pool, pool}), do: handle(pool)
  defp handle(%{pool: pool}), do: handle(pool)
  defp handle(%{connection: connection}), do: handle(connection)
  defp handle({:selecto_conn, _ref, pool}), do: handle(pool)

  defp handle(name) when is_atom(name) and not is_nil(name),
    do: repo_pool(name) || GenServer.whereis(name) || name

  defp handle({kind, _name} = name) when kind == :global, do: GenServer.whereis(name) || name
  defp handle({:via, _module, _name} = name), do: GenServer.whereis(name) || name
  defp handle(connection), do: connection

  # A repo is also registered under its name, as the supervisor of its pool.
  defp repo_pool(repo) do
    if Code.ensure_loaded?(Ecto.Adapter) and Code.ensure_loaded?(repo) and
         function_exported?(repo, :get_dynamic_repo, 0) do
      case Ecto.Adapter.lookup_meta(repo.get_dynamic_repo()) do
        %{pid: pool} -> handle(pool)
        _meta -> nil
      end
    end
  rescue
    # The repo is not running.
    _error -> nil
  end

  defp error(query) do
    name = get_in(query, [Access.key(:domain), Access.key(:name)])

    Selecto.Error.validation_error(
      "the query on #{inspect(name)} is on another connection than the query it is nested in " <>
        "or combined with, and a statement runs on one; configure both on the same connection",
      %{code: :connection_mismatch, domain: name}
    )
  end
end
