defmodule Selecto.TransactionExecutionOwnerTest do
  use ExUnit.Case, async: false

  alias Selecto.Performance.Hooks

  defmodule Adapter do
    def name, do: :transaction_execution_owner
    def connect(connection), do: {:ok, connection}
    def placeholder(_index), do: "?"
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def supports?(:execute_timeout), do: true
    def supports?(_feature), do: false
    def transaction(connection, callback, _opts), do: {:ok, callback.(connection)}
    def rollback(_connection, reason), do: throw({:rollback, reason})

    def execute(owner, _query, _params, opts) do
      send(owner, {:adapter_execution, self(), opts})
      {:ok, %{rows: [[1]], columns: ["id"]}}
    end
  end

  defmodule TaskAdapter do
    defdelegate name(), to: Adapter
    defdelegate connect(connection), to: Adapter
    defdelegate placeholder(index), to: Adapter
    defdelegate quote_identifier(identifier), to: Adapter
    defdelegate transaction(connection, callback, opts), to: Adapter
    defdelegate rollback(connection, reason), to: Adapter
    defdelegate execute(connection, query, params, opts), to: Adapter
    def supports?(_feature), do: false
  end

  for adapter <- [Adapter, TaskAdapter], hooked? <- [false, true] do
    test "transaction execution stays in its owner with #{inspect(adapter)}, hooks=#{hooked?}" do
      owner = self()
      snapshot = Hooks.snapshot_hooks()
      Hooks.restore_hooks(%{})

      try do
        if unquote(hooked?) do
          Hooks.register(:before_execution, fn context ->
            send(owner, {:execution_hook, self()})
            context
          end)
        end

        assert {:ok, :done} =
                 Selecto.transaction(engine(unquote(adapter)), fn tx ->
                   query = Selecto.select(tx, ["id"])
                   assert {:ok, {[[1]], _, _}} = Selecto.execute(query, timeout: 500)
                   assert_deadline(owner)

                   if unquote(hooked?), do: assert_received({:execution_hook, ^owner})

                   assert {:ok, {[[1]], _, _}, _} =
                            Selecto.execute_with_metadata(query, timeout: 500)

                   assert_deadline(owner)
                   assert {:ok, 1, _} = Selecto.execute_count_with_metadata(query, timeout: 500)
                   assert_deadline(owner)

                   task = Task.async(fn -> Selecto.execute(query) end)
                   assert {:error, %Selecto.Error{code: :stale_transaction}} = Task.await(task)
                   refute_received {:adapter_execution, _, _}
                   :done
                 end)

        refute Process.get(:selecto_executor_task_deadline)
      after
        Hooks.restore_hooks(snapshot)
      end
    end
  end

  defp assert_deadline(owner) do
    assert_received {:adapter_execution, ^owner, opts}
    assert opts[:timeout] > 0 and opts[:timeout] <= 500
  end

  defp engine(adapter) do
    domain = %{
      name: "Transaction execution owner",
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

    Selecto.configure!(domain, self(), adapter: adapter, rollup_sort_fix: false)
  end
end
