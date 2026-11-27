defmodule Selecto.TransactionStreamCleanupTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defmodule Adapter do
    def connect(store), do: {:ok, store}
    def supports?(_feature), do: false

    def transaction(store, callback, opts) do
      connection = {__MODULE__, make_ref()}
      Process.put(connection, rows(store))

      try do
        value = callback.(connection)
        if before_commit = Keyword.get(opts, :before_commit), do: before_commit.()
        rows = Process.get(connection)
        replace(store, rows)
        {:ok, value}
      catch
        :throw, {__MODULE__, ^connection, reason} -> {:error, reason}
      after
        Process.delete(connection)
      end
    end

    def rollback(connection, reason), do: throw({__MODULE__, connection, reason})
    def insert(connection, row), do: Process.put(connection, Process.get(connection) ++ [row])
    def rows({__MODULE__, _ref} = connection), do: Process.get(connection)
    def rows(store), do: Agent.get(store, & &1)
    defp replace({__MODULE__, _ref} = connection, rows), do: Process.put(connection, rows)
    defp replace(store, rows), do: Agent.update(store, fn _ -> rows end)
  end

  defmodule Provider do
    def execute(_engine, _context, _opts), do: {:ok, {[[1]], ["id"], ["id"]}}

    def execute_stream(_engine, {:wrapped, enumerable}, _opts),
      do: {:ok, Stream.map(enumerable, & &1)}

    def execute_stream(_engine, {marker, finalizer}, _opts) do
      {:ok,
       Stream.resource(
         fn -> 0 end,
         fn
           2 -> {:halt, 2}
           index -> {[index], index + 1}
         end,
         fn _index ->
           key = {__MODULE__, marker}
           Process.put(key, Process.get(key, 0) + 1)
           finalizer.()
         end
       )}
    end
  end

  setup do
    store = start_supervised!({Agent, fn -> [] end})

    domain = %{
      name: "Scope cleanup",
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

    engine =
      Selecto.configure!(domain, store, adapter: Adapter, validate: false, rollup_sort_fix: false)

    %{engine: engine, store: store}
  end

  test "a suspended resource closes before commit and its escaped halt cannot run again", ctx do
    marker = make_ref()

    assert {:ok, continuation} =
             Selecto.transaction(
               ctx.engine,
               fn tx ->
                 Adapter.insert(tx.connection, 1)
                 suspend(tx, marker)
               end,
               before_commit: fn -> assert closed(marker) == 1 end
             )

    assert closed(marker) == 1
    assert Adapter.rows(ctx.store) == [1]
    error = assert_raise Error, fn -> continuation.({:halt, []}) end
    assert error.code == :stale_transaction
    assert closed(marker) == 1
  end

  test "explicit rollback closes outstanding resources before returning its reason", ctx do
    marker = make_ref()
    reason = Error.new(:transaction_rollback, "abort")

    assert {:error, ^reason} =
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               suspend(tx, marker)
               Selecto.rollback(tx, reason)
             end)

    assert closed(marker) == 1
    assert Adapter.rows(ctx.store) == []
  end

  test "host failure stays primary and every resource closes despite a cleanup failure", ctx do
    first = make_ref()
    second = make_ref()
    primary = ArgumentError.exception("primary host failure")

    assert assert_raise(ArgumentError, fn ->
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               suspend(tx, first)
               suspend(tx, second, fn -> raise "secondary cleanup failure" end)
               raise primary
             end)
           end) == primary

    assert closed(first) == 1
    assert closed(second) == 1
    assert Adapter.rows(ctx.store) == []
  end

  test "a cleanup failure on callback success rolls back and retains its exception", ctx do
    marker = make_ref()
    failure = RuntimeError.exception("cleanup failed")

    assert assert_raise(RuntimeError, fn ->
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               suspend(tx, marker, fn -> raise failure end)
               :done
             end)
           end) == failure

    assert closed(marker) == 1
    assert Adapter.rows(ctx.store) == []
  end

  test "an observed refusal stays primary when resource cleanup also fails", ctx do
    marker = make_ref()
    assert {:error, expected} = Selecto.execute_shape(ctx.engine)

    assert {:error, ^expected} =
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               suspend(tx, marker, fn -> raise "secondary cleanup failure" end)
               assert {:error, ^expected} = Selecto.execute_shape(tx)
               :done
             end)

    assert closed(marker) == 1
    assert Adapter.rows(ctx.store) == []
  end

  test "resuming an older resource keeps reverse acquisition cleanup order", ctx do
    marker = make_ref()
    first = make_ref()
    second = make_ref()

    record = fn resource ->
      fn -> Process.put(marker, [resource | Process.get(marker, [])]) end
    end

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               first_continuation = suspend(tx, first, record.(:first))
               suspend(tx, second, record.(:second))
               assert {:suspended, _, _} = first_continuation.({:cont, []})
               :done
             end)

    assert Enum.reverse(Process.get(marker, [])) == [:second, :first]
    assert closed(first) == 1
    assert closed(second) == 1
  end

  test "normal completion and early halt finalize once without a second teardown call", ctx do
    completed = make_ref()
    halted = make_ref()

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert Enum.to_list(stream(tx, completed)) == [0, 1]
               assert Enum.take(stream(tx, halted), 1) == [0]
               assert closed(completed) == 1
               assert closed(halted) == 1
               :done
             end)

    assert closed(completed) == 1
    assert closed(halted) == 1
  end

  test "a stream acquired in the first reducer closes before its parent resource", ctx do
    marker = make_ref()
    first = make_ref()
    second = make_ref()

    record = fn resource ->
      fn -> Process.put(marker, [resource | Process.get(marker, [])]) end
    end

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:suspended, _, _} =
                        Enumerable.reduce(stream(tx, first, record.(:first)), {:cont, []}, fn row,
                                                                                              acc ->
                          suspend(tx, second, record.(:second))
                          {:suspend, [row | acc]}
                        end)

               :done
             end)

    assert Enum.reverse(Process.get(marker, [])) == [:second, :first]
    assert closed(first) == 1
    assert closed(second) == 1
  end

  test "an initially suspended native resource is still owned and finalized", ctx do
    marker = make_ref()

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               assert {:suspended, [], _} =
                        Enumerable.reduce(stream(tx, marker), {:suspend, []}, fn row, acc ->
                          {:cont, [row | acc]}
                        end)

               :done
             end)

    assert closed(marker) == 1
  end

  test "each enumeration of the same stream has its own outstanding resource", ctx do
    marker = make_ref()

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               enumerable = stream(tx, marker)

               for _ <- 1..2 do
                 assert {:suspended, _, _} =
                          Enumerable.reduce(enumerable, {:cont, []}, fn row, acc ->
                            {:suspend, [row | acc]}
                          end)
               end

               :done
             end)

    assert closed(marker) == 2
  end

  test "inner teardown closes only its own streams", ctx do
    outer_marker = make_ref()
    inner_marker = make_ref()

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn outer ->
               suspend(outer, outer_marker)

               assert {:ok, :inner_done} =
                        Selecto.transaction(outer, fn inner ->
                          suspend(inner, inner_marker)
                          :inner_done
                        end)

               assert closed(inner_marker) == 1
               assert closed(outer_marker) == 0
               :done
             end)

    assert closed(outer_marker) == 1
    assert closed(inner_marker) == 1
  end

  test "a provider can compose an already scoped stream without duplicate cleanup", ctx do
    marker = make_ref()

    assert {:ok, :done} =
             Selecto.transaction(ctx.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               inner = stream(tx, marker)
               wrapped = %{tx | provider: Provider, provider_context: {:wrapped, inner}}
               {:ok, enumerable} = Selecto.execute_stream(wrapped)

               assert {:suspended, _, _} =
                        Enumerable.reduce(enumerable, {:cont, []}, fn row, acc ->
                          {:suspend, [row | acc]}
                        end)

               :done
             end)

    assert closed(marker) == 1
    assert Adapter.rows(ctx.store) == [1]
  end

  test "teardown rejects newly admitted engine work", ctx do
    marker = make_ref()
    owner = self()

    assert {:error, %Error{code: :stale_transaction}} =
             Selecto.transaction(ctx.engine, fn tx ->
               suspend(tx, marker, fn ->
                 send(owner, {:cleanup_read, Selecto.execute(%{tx | provider: Provider})})
               end)

               :done
             end)

    assert closed(marker) == 1
    assert_receive {:cleanup_read, {:error, %Error{code: :stale_transaction}}}
  end

  test "an unrelated engine stream retains its caller ownership", ctx do
    marker = make_ref()

    assert {:ok, continuation} =
             Selecto.transaction(ctx.engine, fn _tx -> suspend(ctx.engine, marker) end)

    assert closed(marker) == 0
    assert {:halted, []} = continuation.({:halt, []})
    assert closed(marker) == 1
  end

  defp stream(engine, marker, finalizer \\ fn -> :ok end) do
    engine = %{engine | provider: Provider, provider_context: {marker, finalizer}}
    {:ok, stream} = Selecto.execute_stream(engine)
    stream
  end

  defp suspend(engine, marker, finalizer \\ fn -> :ok end) do
    {:suspended, _acc, continuation} =
      Enumerable.reduce(stream(engine, marker, finalizer), {:cont, []}, fn row, acc ->
        {:suspend, [row | acc]}
      end)

    continuation
  end

  defp closed(marker), do: Process.get({Provider, marker}, 0)
end
