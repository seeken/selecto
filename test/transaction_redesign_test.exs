defmodule Selecto.TransactionRedesignTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defmodule HostFailureError do
    defexception [:message, :marker]
  end

  # The store applies staged writes only after the transaction callback returns.
  # This makes rollback and uncertain-commit behavior observable through state.
  defmodule Adapter do
    def connect(store), do: {:ok, store}
    def supports?(_feature), do: false

    def transaction(store, callback, _opts) do
      connection = {__MODULE__, store, make_ref()}
      Process.put(connection, [])
      record(store, :begin)

      try do
        value = callback.(connection)
        rows = Process.get(connection)
        Agent.update(store, &%{&1 | rows: &1.rows ++ rows, events: &1.events ++ [:commit]})
        {:ok, value}
      catch
        :throw, {__MODULE__, ^connection, reason} ->
          record(store, :rollback)
          {:error, reason}
      after
        Process.delete(connection)
      end
    end

    def rollback(connection, reason), do: throw({__MODULE__, connection, reason})

    def insert({__MODULE__, _store, _ref} = connection, row),
      do: Process.put(connection, Process.get(connection) ++ [row])

    defp record(store, event),
      do: Agent.update(store, &%{&1 | events: &1.events ++ [event]})
  end

  defmodule HostProvider do
    def execute(_engine, failure, _opts), do: raise(failure)
  end

  defmodule UncertainCommitAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(feature), do: Adapter.supports?(feature)
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)

    def transaction(store, callback, opts) do
      {:ok, _value} = Adapter.transaction(store, callback, opts)

      {:error,
       Error.connection_error("Commit outcome is unknown", %{code: "external_commit_unknown"})}
    end
  end

  defmodule RollbackFailureAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(feature), do: Adapter.supports?(feature)
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)

    def transaction(store, callback, opts) do
      case Adapter.transaction(store, callback, opts) do
        {:error, _reason} -> raise "rollback cleanup failure"
        result -> result
      end
    end
  end

  defmodule CommitResponseLostAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(feature), do: Adapter.supports?(feature)
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)

    def transaction(store, callback, opts) do
      {:ok, _value} = Adapter.transaction(store, callback, opts)

      {:error,
       Error.connection_error("Commit response was lost", %{
         adapter: :fixture,
         category: :connection_error
       })}
    end
  end

  defmodule MalformedAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(feature), do: Adapter.supports?(feature)
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)
    def transaction(_store, _callback, _opts), do: {:ok, :invalid_transaction_result}
  end

  defmodule RaisedConnectionAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(feature), do: Adapter.supports?(feature)
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)

    def transaction(store, callback, opts) do
      if Keyword.fetch!(opts, :failure_phase) == :after_callback do
        {:ok, _value} = Adapter.transaction(store, callback, opts)
      end

      raise Keyword.fetch!(opts, :failure)
    end
  end

  setup do
    store = start_supervised!({Agent, fn -> %{rows: [], events: []} end})
    %{store: store, engine: engine(store)}
  end

  test "explicit rollback undoes staged writes and returns its typed reason", context do
    reason =
      Error.validation_error("Tenant scope is required", %{code: :missing_tenant_scope})
      |> Error.normalize()

    assert {:error, ^reason} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               Selecto.rollback(tx, reason)
             end)

    assert Agent.get(context.store, & &1) == %{rows: [], events: [:begin, :rollback]}
    assert {:ok, :reused} = Selecto.transaction(context.engine, fn _tx -> :reused end)
  end

  test "an ordinary error tuple is a callback value and commits", context do
    assert {:ok, {:error, :host_value}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               {:error, :host_value}
             end)

    assert Agent.get(context.store, & &1) ==
             %{rows: [%{id: 1}], events: [:begin, :commit]}
  end

  test "an ignored public read failure rolls back earlier writes", context do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               _ignored = Selecto.execute(tx)
               :done
             end)

    assert Agent.get(context.store, & &1) == %{rows: [], events: [:begin, :rollback]}
  end

  test "the first refusal wins when the callback ignores several failures", context do
    assert {:error, first} = Selecto.execute(context.engine)

    assert {:error, ^first} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               _ignored_read = Selecto.execute(tx)

               _ignored_transaction =
                 Selecto.transaction(%{tx | adapter: __MODULE__}, fn _unavailable -> :never end)

               :done
             end)

    assert Agent.get(context.store, & &1.rows) == []
  end

  test "host exceptions retain their value after rollback", context do
    failure = %HostFailureError{message: "host failure", marker: make_ref()}

    caught =
      assert_raise HostFailureError, fn ->
        Selecto.transaction(context.engine, fn tx ->
          Adapter.insert(tx.connection, %{id: 1})
          raise failure
        end)
      end

    assert caught == failure
    assert Agent.get(context.store, & &1.rows) == []
    assert {:ok, :reused} = Selecto.transaction(context.engine, fn _tx -> :reused end)
  end

  test "host provider exceptions preserve their identity after rollback", context do
    failure = %HostFailureError{message: "provider failed", marker: make_ref()}
    engine = %{context.engine | provider: HostProvider, provider_context: failure}

    caught =
      assert_raise HostFailureError, fn ->
        Selecto.transaction(engine, fn tx ->
          Adapter.insert(tx.connection, %{id: 1})
          Selecto.execute(tx)
        end)
      end

    assert caught == failure
    assert Agent.get(context.store, & &1.rows) == []
  end

  test "host throws and exits retain their identity after rollback", context do
    marker = make_ref()

    assert catch_throw(
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               throw({:host_throw, marker})
             end)
           ) == {:host_throw, marker}

    assert catch_exit(
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 2})
               exit({:host_exit, marker})
             end)
           ) == {:host_exit, marker}

    assert Agent.get(context.store, & &1.rows) == []
  end

  test "a cleanup exception cannot replace the original host exception", context do
    failure = %HostFailureError{message: "original host failure", marker: make_ref()}
    engine = engine(context.store, RollbackFailureAdapter)

    assert assert_raise(HostFailureError, fn ->
             Selecto.transaction(engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               raise failure
             end)
           end) == failure

    assert Agent.get(context.store, & &1.rows) == []
    assert {:ok, :reused} = Selecto.transaction(context.engine, fn _tx -> :reused end)
  end

  test "a caught rollback request still prevents a commit", context do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})

               try do
                 Selecto.rollback(
                   tx,
                   Error.validation_error("scope", %{code: :missing_tenant_scope})
                 )
               catch
                 :throw, _request -> :ignored
               end
             end)

    assert Agent.get(context.store, & &1.rows) == []
  end

  test "rollback rejects an engine after its callback or in another process", context do
    assert {:ok, escaped} =
             Selecto.transaction(context.engine, fn tx ->
               task =
                 Task.async(fn ->
                   assert {:error, %Error{code: :stale_transaction}} = Selecto.execute(tx)
                   assert_raise ArgumentError, fn -> Selecto.rollback(tx, :no) end
                 end)

               Task.await(task)
               tx
             end)

    assert_raise ArgumentError, fn -> Selecto.rollback(escaped, :too_late) end
    assert_raise ArgumentError, fn -> Selecto.rollback(context.engine, :outside) end
    assert {:error, %Error{code: :stale_transaction}} = Selecto.execute(escaped)
  end

  test "an uncertain commit is reported once and the callback is not replayed", context do
    engine = engine(context.store, UncertainCommitAdapter)

    assert {:error, %Error{code: "external_commit_unknown"}} =
             Selecto.transaction(engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               :done
             end)

    assert Agent.get(context.store, & &1) ==
             %{rows: [%{id: 1}], events: [:begin, :commit]}
  end

  test "a lost connection after callback completion reports unknown outcome without replay",
       context do
    assert {:error, %Error{code: :transaction_outcome_unknown} = failure} =
             context.store
             |> engine(CommitResponseLostAdapter)
             |> Selecto.transaction(fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               :done
             end)

    assert failure.type == :transaction_outcome_unknown
    assert failure.details == %{transaction_state: :unknown}

    assert Exception.message(failure) =~
             "The connection was lost while the write was being saved. It may have been saved."

    assert Agent.get(context.store, & &1) ==
             %{rows: [%{id: 1}], events: [:begin, :commit]}
  end

  test "a raised pool checkout failure is a safe refusal before the callback", context do
    failure = %DBConnection.ConnectionError{message: "private SQL and connection credentials"}

    assert {:error, %Error{code: :connection_error, type: :connection_error} = error} =
             context.store
             |> engine(RaisedConnectionAdapter)
             |> Selecto.transaction(fn _tx -> flunk("checkout must precede the callback") end,
               failure_phase: :before_callback,
               failure: failure
             )

    refute inspect(error) =~ failure.message
    assert Agent.get(context.store, & &1) == %{rows: [], events: []}
    assert {:ok, :reused} = Selecto.transaction(context.engine, fn _tx -> :reused end)
  end

  test "a raised lost commit response is unknown and is never replayed", context do
    failure = %DBConnection.ConnectionError{message: "private lost commit response"}

    assert {:error, %Error{code: :transaction_outcome_unknown} = error} =
             context.store
             |> engine(RaisedConnectionAdapter)
             |> Selecto.transaction(
               fn tx ->
                 Adapter.insert(tx.connection, %{id: 1})
                 :done
               end,
               failure_phase: :after_callback,
               failure: failure
             )

    refute inspect(error) =~ failure.message
    assert Agent.get(context.store, & &1) == %{rows: [%{id: 1}], events: [:begin, :commit]}
  end

  test "a host-raised driver exception retains its identity after rollback", context do
    failure = %DBConnection.ConnectionError{message: "host-owned failure"}

    assert assert_raise(DBConnection.ConnectionError, fn ->
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, %{id: 1})
               raise failure
             end)
           end) == failure

    assert Agent.get(context.store, & &1) == %{rows: [], events: [:begin, :rollback]}
  end

  test "unexpected adapter exceptions retain their identity", context do
    failure = %HostFailureError{message: "adapter programmer failure", marker: make_ref()}

    assert assert_raise(HostFailureError, fn ->
             context.store
             |> engine(RaisedConnectionAdapter)
             |> Selecto.transaction(fn _tx -> :never end,
               failure_phase: :before_callback,
               failure: failure
             )
           end) == failure

    assert Agent.get(context.store, & &1) == %{rows: [], events: []}
  end

  test "an invalid adapter transaction result still has the public code-bearing identity",
       context do
    assert {:error, %Error{code: :configuration_error, type: :configuration_error}} =
             context.store
             |> engine(MalformedAdapter)
             |> Selecto.transaction(fn _tx -> flunk("malformed adapter invoked the callback") end)
  end

  defp engine(store, adapter \\ Adapter) do
    domain = %{
      name: "Transaction proof",
      tenant_required: true,
      source: %{
        source_table: "transaction_proof",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id],
        redact_fields: [],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    Selecto.configure!(domain, store,
      adapter: adapter,
      validate: false,
      rollup_sort_fix: false
    )
  end
end
