defmodule Selecto.Performance.QueryAnalysisTransactionScopeTest do
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Performance.QueryAnalyzer

  defmodule Adapter do
    def connect(store), do: {:ok, store}
    def name, do: :analysis_scope_fixture
    def supports?(_feature), do: false
    def placeholder(index), do: "$#{index}"
    def quote_identifier(identifier), do: "\"#{identifier}\""

    def transaction(parent, callback, _opts) do
      connection = {__MODULE__, store(parent), make_ref()}
      Process.put(connection, rows(parent))

      try do
        value = callback.(connection)
        replace(parent, rows(connection))
        {:ok, value}
      catch
        :throw, {__MODULE__, ^connection, reason} -> {:error, reason}
      after
        Process.delete(connection)
      end
    end

    def rollback(connection, reason), do: throw({__MODULE__, connection, reason})
    def insert(connection, row), do: Process.put(connection, rows(connection) ++ [row])
    def rows({__MODULE__, _store, _ref} = connection), do: Process.get(connection)
    def rows(store), do: Agent.get(store, & &1.rows)
    def calls(store), do: Agent.get(store, & &1.calls)
    defp store({__MODULE__, store, _ref}), do: store
    defp store(store), do: store
    defp replace({__MODULE__, _store, _ref} = connection, rows), do: Process.put(connection, rows)
    defp replace(store, rows), do: Agent.update(store, &%{&1 | rows: rows})

    def analyze_query(engine, _opts), do: refuse(engine.connection)
    def analyze_index_usage(engine, _opts), do: refuse(engine.connection)
    def table_statistics(engine, _opts), do: refuse(engine.connection)
    def execute(connection, _sql, _params, _opts), do: refuse(connection)

    defp refuse(connection) do
      Agent.update(store(connection), &%{&1 | calls: &1.calls + 1})
      {:error, Error.new(:query_error, "Analysis fixture refusal")}
    end
  end

  setup do
    store = start_supervised!({Agent, fn -> %{rows: [], calls: 0} end})

    domain = %{
      name: "Analysis transaction scope",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    engine = Selecto.configure!(domain, store, adapter: Adapter)
    %{store: store, engine: engine}
  end

  for route <- [
        :analyze_query,
        :query_plan,
        :index_usage,
        :table_statistics,
        :comparison,
        :explain,
        :explain_analyze,
        :direct_explain,
        :direct_explain_analyze
      ] do
    @route route

    test "#{route} observes only its transaction's refusal", %{engine: engine, store: store} do
      route = @route

      assert {:error, %Error{code: :query_error}} =
               Selecto.transaction(engine, fn tx ->
                 Adapter.insert(tx.connection, 1)
                 assert {:error, %Error{code: :query_error}} = call(route, tx)
                 :done
               end)

      assert Adapter.rows(store) == []
      assert Adapter.calls(store) == 1

      assert {:ok, :done} =
               Selecto.transaction(engine, fn tx ->
                 Adapter.insert(tx.connection, 2)
                 assert {:error, %Error{code: :query_error}} = call(route, engine)
                 :done
               end)

      assert Adapter.rows(store) == [2]
      assert Adapter.calls(store) == 2
    end

    test "#{route} refuses stale and foreign engines before the callback", context do
      route = @route

      assert {:ok, escaped} =
               Selecto.transaction(context.engine, fn tx ->
                 task = Task.async(fn -> call(route, tx) end)
                 assert {:error, %Error{code: :stale_transaction}} = Task.await(task)
                 tx
               end)

      assert {:error, %Error{code: :stale_transaction}} = call(route, escaped)
      assert Adapter.calls(context.store) == 0
    end
  end

  defp call(:analyze_query, engine), do: QueryAnalyzer.analyze_query(engine)
  defp call(:query_plan, engine), do: QueryAnalyzer.get_query_plan(engine)
  defp call(:index_usage, engine), do: QueryAnalyzer.analyze_index_usage(engine)
  defp call(:table_statistics, engine), do: QueryAnalyzer.get_table_statistics(engine)
  defp call(:comparison, engine), do: QueryAnalyzer.compare_queries(engine, engine)
  defp call(:explain, engine), do: Selecto.explain(engine)
  defp call(:explain_analyze, engine), do: Selecto.explain_analyze(engine)
  defp call(:direct_explain, engine), do: Selecto.Diagnostics.explain(engine)
  defp call(:direct_explain_analyze, engine), do: Selecto.Diagnostics.explain_analyze(engine)
end
