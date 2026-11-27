defmodule Selecto.TransactionRaisedRefusalRoutesTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Error
  alias Selecto.Write
  alias SelectoUpdato.ActionExecutionAdapter

  defmodule Adapter do
    def transaction(store, callback, _opts) do
      connection = {__MODULE__, make_ref()}
      Process.put(connection, [])

      try do
        value = callback.(connection)
        staged = Process.get(connection)
        Agent.update(store, fn rows -> rows ++ staged end)
        {:ok, value}
      catch
        :throw, {__MODULE__, ^connection, reason} -> {:error, reason}
      after
        Process.delete(connection)
      end
    end

    def rollback(connection, reason), do: throw({__MODULE__, connection, reason})
    def insert(connection), do: Process.put(connection, [:earlier_write])

    def write_capabilities(_connection),
      do: %{protocol_version: 1, insert: true, prepared_candidate_state: true}

    def preview_write(_connection, _command, _opts), do: refuse()
    def execute_write(_connection, _command, _opts), do: refuse()
    def execute_write_unsafe(_connection, _command, _opts), do: refuse()
    def execute_prepared_write(_connection, _prepare, _opts), do: refuse()
    def execute_prepared_write_unsafe(_connection, _prepare, _opts), do: refuse()
    def execute_action(_plan, _context, _opts), do: refuse()
    def dry_run_action(_plan, _context, _opts), do: refuse()
    def refuse, do: raise(Process.get({__MODULE__, :exception}))
  end

  defmodule Provider do
    def execute_stream(_engine, _context, _opts) do
      {:ok,
       Stream.map([1, 2], fn
         1 -> 1
         2 -> Adapter.refuse()
       end)}
    end
  end

  setup do
    store = start_supervised!({Agent, fn -> [] end})

    engine = %Selecto{
      adapter: Adapter,
      connection: store,
      runtime: Selecto.Runtime.Context.new(Adapter, store),
      provider: Provider
    }

    %{engine: engine, store: store}
  end

  for route <- [
        :execute,
        :preview,
        :execute_unsafe,
        :execute_prepared,
        :execute_prepared_unsafe,
        :action_execute,
        :action_preview,
        :cached_execute,
        :stream,
        :resumed_stream
      ],
      exception_type <- [:scope_refusal, :public_error] do
    @route route
    @exception_type exception_type

    test "#{route} observes a rescued #{exception_type} only on its owning transaction", ctx do
      exception = exception(@exception_type)
      expected = Error.from_reason(exception)
      Process.put({Adapter, :exception}, exception)

      assert {:error, ^expected} =
               Selecto.transaction(ctx.engine, fn tx ->
                 Adapter.insert(tx.connection)
                 raised = assert_raise exception.__struct__, fn -> dispatch(@route, tx) end
                 assert raised == exception
                 :ignored
               end)

      assert Agent.get(ctx.store, & &1) == []

      assert {:ok, :done} =
               Selecto.transaction(ctx.engine, fn tx ->
                 Adapter.insert(tx.connection)

                 raised =
                   assert_raise exception.__struct__, fn -> dispatch(@route, ctx.engine) end

                 assert raised == exception
                 :done
               end)

      assert Agent.get(ctx.store, & &1) == [:earlier_write]
    end
  end

  defp exception(:public_error),
    do: Error.new(:query_enforcement, "fixture typed refusal", code: :query_rule_not_evaluable)

  defp exception(:scope_refusal),
    do: %ScopeRefusal{
      message: "fixture typed refusal",
      reason: :fixture_not_evaluable,
      error: exception(:public_error)
    }

  defp command do
    %Write.Command{
      operation: :insert,
      relation: "items",
      assignments: [%{field: "id", value: 1}]
    }
  end

  defp dispatch(:execute, engine),
    do: SelectoUpdato.GovernedWrite.execute(engine, command(), [])

  defp dispatch(:preview, engine), do: Write.preview(engine, command())
  defp dispatch(:execute_unsafe, engine), do: Write.execute_unsafe(engine, command())

  defp dispatch(:execute_prepared, engine),
    do: Write.execute_prepared(engine, fn _ -> flunk("preparation must not run") end)

  defp dispatch(:execute_prepared_unsafe, engine),
    do: Write.execute_prepared_unsafe(engine, fn _ -> flunk("preparation must not run") end)

  defp dispatch(:cached_execute, engine),
    do: Selecto.Performance.QueryCache.cached_execute(engine, fn _ -> Adapter.refuse() end)

  defp dispatch(:action_execute, engine), do: action(:execute, engine)
  defp dispatch(:action_preview, engine), do: action(:dry_run, engine)

  defp dispatch(:stream, engine) do
    {:ok, stream} = Selecto.execute_stream(engine)
    Enum.to_list(stream)
  end

  defp dispatch(:resumed_stream, engine) do
    {:ok, stream} = Selecto.execute_stream(engine)

    {:suspended, [1], continuation} =
      Enumerable.reduce(stream, {:cont, []}, fn value, rows -> {:suspend, [value | rows]} end)

    continuation.({:cont, []})
  end

  defp action(callback, engine) do
    {:ok, plan} =
      SelectoUpdato.plan_domain_action(Selecto.Domain.Examples.work_items(), %{
        action: :archive,
        target: 7
      })

    apply(ActionExecutionAdapter, callback, [
      Adapter,
      plan,
      %{query_target: engine},
      [capability_resolver: fn _request, _context, _opts -> :enabled end]
    ])
  end
end
