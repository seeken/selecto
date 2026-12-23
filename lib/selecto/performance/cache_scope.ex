defmodule Selecto.Performance.CacheScope do
  @moduledoc false

  # Whose rows a cached result holds. SQL text and parameters do not say: two
  # databases, or two tenants kept apart by their connection, can run the same
  # statement. Every result-cache key therefore names the adapter, the
  # connection or repo, and the tenant or the host's `:cache_namespace`; a read
  # with neither of the last two is not cached.

  alias Selecto.Runtime.Context

  @type t :: {:selecto_cache_scope, String.t()}

  @doc "The scope of a read with these options, or `:refused` when none is named."
  @spec fetch(term(), keyword()) :: {:ok, t()} | :refused
  def fetch(selecto, options \\ []) do
    namespace = namespace(options)
    tenant = tenant(selecto)

    if is_nil(namespace) and is_nil(tenant),
      do: :refused,
      else: {:ok, digest({namespace, tenant, database(selecto)})}
  end

  @doc "The key of one statement in a scope, which a reader can tag as its own."
  @spec key(t() | {atom(), t()} | nil, iodata(), list()) :: String.t()
  def key(scope, sql, params) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({scope, sql, params}))
    |> Base.encode16(case: :lower)
  end

  # Hashed: a connection handle can hold credentials.
  defp digest(term) do
    {:selecto_cache_scope,
     :sha256 |> :crypto.hash(:erlang.term_to_binary(term)) |> Base.encode16(case: :lower)}
  end

  defp namespace(options) do
    case Keyword.get(options, :cache_namespace) do
      namespace when is_binary(namespace) and namespace != "" -> namespace
      _none -> nil
    end
  end

  defp database(selecto) when is_map(selecto) do
    connection = Context.connection(selecto)
    {Context.adapter(selecto), connection, dynamic_repo(connection)}
  end

  defp database(_selecto), do: nil

  # An Ecto repo module reads the database its dynamic repo names in this process.
  defp dynamic_repo(repo) when is_atom(repo) and not is_nil(repo) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :get_dynamic_repo, 0),
      do: repo.get_dynamic_repo()
  end

  defp dynamic_repo(_connection), do: nil

  # Every part that tells one tenant's reads from another's, or nil when the
  # context names none.
  defp tenant(%{tenant: tenant}) when is_map(tenant) do
    identity =
      for key <- [:cache_namespace, :tenant_id, :prefix],
          value = Map.get(tenant, key) || Map.get(tenant, Atom.to_string(key)),
          value != "",
          do: {key, value}

    if identity != [],
      do: [{:namespace, Map.get(tenant, :namespace) || Map.get(tenant, "namespace")} | identity]
  end

  defp tenant(_selecto), do: nil
end
