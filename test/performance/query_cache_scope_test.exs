defmodule Selecto.Performance.QueryCacheScopeTest do
  use ExUnit.Case, async: false

  alias Selecto.Error
  alias Selecto.Performance.QueryCache

  defmodule Adapter do
    def connect(connection), do: {:ok, connection}
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(identifier), do: "\"#{identifier}\""

    def transaction(connection, callback, _opts) do
      {:ok, callback.(connection)}
    catch
      :throw, {__MODULE__, reason} -> {:error, reason}
    end

    def rollback(_connection, reason), do: throw({__MODULE__, reason})
  end

  setup do
    table = "query_cache_scope_#{System.unique_integer([:positive])}"

    domain = %{
      name: "Cache scope",
      source: %{
        source_table: table,
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    engine =
      domain
      |> Selecto.configure!(self(), adapter: Adapter, rollup_sort_fix: false)
      |> Selecto.select(["id"])

    %{engine: engine}
  end

  # These reads have no tenant, so they name whose cache they share.
  defp cached_execute(engine, callback),
    do: QueryCache.cached_execute(engine, callback, cache_namespace: "scope test")

  test "transaction convenience reads bypass an existing shared cache entry", ctx do
    assert {:ok, :committed} =
             cached_execute(ctx.engine, fn _ -> {:ok, :committed} end)

    assert {:error, %Error{code: :rolled_back}} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:ok, :local} = cached_execute(tx, fn _ -> {:ok, :local} end)
               Selecto.rollback(tx)
             end)

    assert {:ok, :committed} =
             cached_execute(ctx.engine, fn _ -> flunk("cache miss") end)
  end

  test "transaction convenience reads never publish uncommitted rows", ctx do
    assert {:error, %Error{code: :rolled_back}} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:ok, :local} = cached_execute(tx, fn _ -> {:ok, :local} end)
               Selecto.rollback(tx)
             end)

    assert {:ok, :committed} =
             cached_execute(ctx.engine, fn _ -> {:ok, :committed} end)
  end

  defmodule HostAdapter do
    defdelegate connect(connection), to: Adapter
    def supports?(feature), do: feature == :execute_timeout
    defdelegate placeholder(index), to: Adapter
    defdelegate quote_identifier(identifier), to: Adapter

    def in_transaction?(_connection), do: Process.get(:host_transaction, false)
    def execute(_connection, _sql, _params, _opts), do: {:ok, Process.get(:host_rows)}
  end

  test "reads in a host transaction neither use nor publish shared cache entries", ctx do
    engine =
      ctx.engine.domain
      |> Selecto.configure!(self(), adapter: HostAdapter, rollup_sort_fix: false)
      |> Selecto.select(["id"])
      |> Selecto.timezone("UTC")

    read = fn rows ->
      Process.put(:host_rows, %{rows: rows, columns: ["id"]})

      assert {:ok, {read, _, _}} =
               Selecto.execute(engine, cache: true, cache_namespace: "scope test")

      read
    end

    Process.put(:host_transaction, true)
    assert [[1], [99]] = read.([[1], [99]])
    assert {:ok, :local} = cached_execute(engine, fn _ -> {:ok, :local} end)

    Process.put(:host_transaction, false)
    assert [[1]] = read.([[1]])
    assert [[1]] = read.([[2]])
    assert {:ok, :committed} = cached_execute(engine, fn _ -> {:ok, :committed} end)

    Process.put(:host_transaction, true)
    assert [[1], [99]] = read.([[1], [99]])
    assert {:ok, :local} = cached_execute(engine, fn _ -> {:ok, :local} end)
  end

  test "an escaped engine is refused even when its query is already cached", ctx do
    assert {:ok, :committed} =
             cached_execute(ctx.engine, fn _ -> {:ok, :committed} end)

    assert {:ok, stale} = Selecto.transaction(ctx.engine, fn tx -> tx end)

    assert {:error, %Error{code: :stale_transaction}} =
             cached_execute(stale, fn _ -> flunk("callback must not run") end)
  end

  test "a callback refusal poisons only its own engine while retaining the callback result",
       ctx do
    reason = {:validation_error, "fixture refusal", %{code: :missing_tenant_scope}}

    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:error, ^reason} =
                        cached_execute(tx, fn _ -> {:error, reason} end)

               :ignored
             end)

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn _tx ->
               assert {:error, ^reason} =
                        cached_execute(ctx.engine, fn _ -> {:error, reason} end)

               :done
             end)
  end
end
