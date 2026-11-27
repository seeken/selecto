defmodule Selecto.TransactionProtocolScopeTest do
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Write
  alias SelectoUpdato.{ActionExecutionAdapter, ActionPlan}

  defmodule Adapter do
    def connect(connection), do: {:ok, connection}
    def supports?(_), do: false

    def transaction(store, callback, _opts) do
      connection = {__MODULE__, make_ref()}
      Process.put(connection, [])

      try do
        value = callback.(connection)
        staged = Process.get(connection, [])
        Agent.update(store, fn rows -> rows ++ staged end)
        {:ok, value}
      catch
        :throw, {__MODULE__, ^connection, reason} -> {:error, reason}
      after
        Process.delete(connection)
      end
    end

    def rollback(connection, reason), do: throw({__MODULE__, connection, reason})
    def insert(connection), do: Process.put(connection, [:written])

    def write_capabilities(_connection) do
      send(self(), :capabilities_called)
      %{protocol_version: 1, insert: true, prepared_candidate_state: true}
    end

    def preview_write(_connection, _command, _opts), do: refusal()
    def execute_write_unsafe(_connection, _command, _opts), do: refusal()
    def execute_prepared_write(_connection, _prepare, _opts), do: refusal()
    def execute_prepared_write_unsafe(_connection, _prepare, _opts), do: refusal()
    def execute_write(_connection, _command, _opts), do: refusal()
    def execute_action(_plan, _context, _opts), do: refusal()
    def dry_run_action(_plan, _context, _opts), do: refusal()
    defp refusal, do: {:error, Write.Error.new(:write_policy_missing, "fixture refusal")}
  end

  setup do
    store = start_supervised!({Agent, fn -> [] end})

    engine = %Selecto{
      adapter: Adapter,
      connection: store,
      runtime: Selecto.Runtime.Context.new(Adapter, store)
    }

    %{store: store, engine: engine}
  end

  for route <- [
        :execute,
        :execute_unsafe,
        :execute_prepared,
        :execute_prepared_unsafe,
        :preview,
        :capabilities
      ] do
    @route route
    test "write protocol #{@route} refuses an escaped engine before adapter work", ctx do
      assert {:ok, stale} = Selecto.transaction(ctx.engine, fn tx -> tx end)
      assert {:error, %Error{code: :stale_transaction}} = dispatch(@route, stale)
      refute_received :capabilities_called
    end
  end

  test "a write protocol diagnostic remains a diagnostic and poisons its own transaction", ctx do
    assert {:error, %Error{code: :invalid_command}} =
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection)
               assert {:error, %Write.Error{type: :invalid_command}} = Write.preview(tx, :invalid)
               :ignored
             end)

    assert Agent.get(ctx.store, & &1) == []
  end

  test "a diagnostic on an unrelated write engine does not poison the transaction", ctx do
    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection)
               assert {:error, %Write.Error{}} = Write.preview(ctx.engine, :invalid)
               :done
             end)

    assert Agent.get(ctx.store, & &1) == [:written]
  end

  for route <- [:execute, :dry_run] do
    @route route
    test "action protocol #{@route} refuses stale context engine before authorization", ctx do
      assert {:ok, stale} = Selecto.transaction(ctx.engine, fn tx -> tx end)

      for context <- [%{query_target: stale}, %{"query_target" => stale}] do
        assert {:error, %Error{code: :stale_transaction}} =
                 apply(ActionExecutionAdapter, @route, [Adapter, %ActionPlan{}, context])
      end
    end

    test "action protocol #{@route} keeps diagnostics but observes a scoped refusal", ctx do
      assert {:error, expected} =
               apply(ActionExecutionAdapter, @route, [Adapter, %ActionPlan{}, %{}])

      expected_error = Error.normalize(expected)

      assert {:error, ^expected_error} =
               Selecto.transaction(ctx.engine, fn tx ->
                 Adapter.insert(tx.connection)

                 assert {:error, ^expected} =
                          apply(ActionExecutionAdapter, @route, [
                            Adapter,
                            %ActionPlan{},
                            %{query_target: tx}
                          ])

                 :ignored
               end)

      assert Agent.get(ctx.store, & &1) == []
    end
  end

  defp dispatch(:execute, engine), do: Write.execute(engine, :invalid)
  defp dispatch(:execute_unsafe, engine), do: Write.execute_unsafe(engine, :invalid)

  defp dispatch(:execute_prepared, engine),
    do: Write.execute_prepared(engine, fn _ -> flunk("prepare") end)

  defp dispatch(:execute_prepared_unsafe, engine),
    do: Write.execute_prepared_unsafe(engine, fn _ -> flunk("prepare") end)

  defp dispatch(:preview, engine), do: Write.preview(engine, :invalid)
  defp dispatch(:capabilities, engine), do: Write.capabilities(engine)
end
