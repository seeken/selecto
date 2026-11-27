defmodule Selecto.TransactionReviewRegressionTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defmodule Adapter do
    def connect(store), do: {:ok, store}
    def supports?(_feature), do: false

    def transaction(parent, callback, _opts) do
      connection = {__MODULE__, make_ref()}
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
    def rows({__MODULE__, _ref} = connection), do: Process.get(connection)
    def rows(store), do: Agent.get(store, & &1)
    defp replace({__MODULE__, _ref} = connection, rows), do: Process.put(connection, rows)
    defp replace(store, rows), do: Agent.update(store, fn _ -> rows end)
  end

  defmodule Provider do
    def execute(_engine, _context, _opts), do: {:error, refusal()}

    def execute_stream(_engine, context, _opts) do
      {:ok,
       Stream.map([1, 2], fn value ->
         if context == :failure, do: raise(refusal()), else: value
       end)}
    end

    defp refusal, do: Error.new(:validation_error, "fixture refusal", code: :missing_tenant_scope)
  end

  setup do
    store = start_supervised!({Agent, fn -> [] end})
    %{store: store, engine: engine(store)}
  end

  test "a rescued lazy failure poisons its transaction", %{engine: engine, store: store} do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               {:ok, stream} = Selecto.execute_stream(%{tx | provider_context: :failure})
               assert_raise Error, fn -> Enum.to_list(stream) end
               :done
             end)

    assert Adapter.rows(store) == []
  end

  test "a stream checks scope on enumeration in another process and after callback", context do
    assert {:ok, escaped} =
             Selecto.transaction(context.engine, fn tx ->
               {:ok, stream} = Selecto.execute_stream(tx)

               task =
                 Task.async(fn ->
                   error = assert_raise Error, fn -> Enum.to_list(stream) end
                   assert error.code == :stale_transaction
                 end)

               Task.await(task)
               stream
             end)

    error = assert_raise Error, fn -> Enum.to_list(escaped) end
    assert error.code == :stale_transaction
  end

  test "a suspended continuation checks scope again", %{engine: engine} do
    assert {:ok, continuation} =
             Selecto.transaction(engine, fn tx ->
               {:ok, stream} = Selecto.execute_stream(tx)

               {:suspended, [1], continuation} =
                 Enumerable.reduce(stream, {:cont, []}, fn value, acc ->
                   {:suspend, [value | acc]}
                 end)

               task =
                 Task.async(fn ->
                   error = assert_raise Error, fn -> continuation.({:cont, []}) end
                   assert error.code == :stale_transaction
                 end)

               Task.await(task)
               continuation
             end)

    error = assert_raise Error, fn -> continuation.({:cont, []}) end
    assert error.code == :stale_transaction
  end

  test "a resumed stream failure is observed before it raises", context do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               {:ok, stream} = Selecto.execute_stream(tx)

               {:suspended, _acc, continuation} =
                 Enumerable.reduce(stream, {:cont, []}, fn
                   1, acc ->
                     {:suspend, acc}

                   2, _acc ->
                     raise Error.new(:validation_error, "resumed", code: :missing_tenant_scope)
                 end)

               assert_raise Error, fn -> continuation.({:cont, []}) end
               :done
             end)

    assert Adapter.rows(context.store) == []
  end

  test "unrelated execute, stream, configure and nested failures do not poison a transaction",
       context do
    assert {:ok, :done} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)
               assert {:error, _} = Selecto.execute(context.engine)

               {:ok, stream} =
                 Selecto.execute_stream(%{context.engine | provider_context: :failure})

               assert_raise Error, fn -> Enum.to_list(stream) end
               assert {:error, _} = Selecto.configure(%{}, nil, validate: true)

               assert {:error, _} =
                        Selecto.transaction(context.engine, fn nested ->
                          Selecto.execute(nested)
                          :done
                        end)

               :done
             end)

    assert Adapter.rows(context.store) == [1]
  end

  test "a rescued nested exception marks its parent on a savepoint adapter", context do
    assert {:error, %Error{code: :transaction_rollback}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)

               assert_raise RuntimeError, "nested host failure", fn ->
                 Selecto.transaction(tx, fn nested ->
                   Adapter.insert(nested.connection, 2)
                   raise "nested host failure"
                 end)
               end

               :done
             end)

    assert Adapter.rows(context.store) == []
  end

  test "a failure on an outer engine during an inner callback stays on that scope", context do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)

               assert {:ok, :inner_done} =
                        Selecto.transaction(tx, fn _nested ->
                          Selecto.execute(tx)
                          :inner_done
                        end)

               :done
             end)

    assert Adapter.rows(context.store) == []
  end

  test "a returned nested refusal poisons its parent", context do
    assert {:error, %Error{code: :missing_tenant_scope}} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)

               assert {:error, _} =
                        Selecto.transaction(tx, fn nested ->
                          Selecto.execute(nested)
                          :inner_done
                        end)

               :done
             end)

    assert Adapter.rows(context.store) == []
  end



  test "DBConnection rollback has a transaction identity", context do
    adapter = %{
      context.engine
      | adapter: __MODULE__.RollbackAdapter,
        runtime: %{context.engine.runtime | adapter: __MODULE__.RollbackAdapter}
    }

    assert {:error, %Error{code: :transaction_rollback}} =
             Selecto.transaction(adapter, fn _ -> :ok end)
  end

  defmodule RollbackAdapter do
    def transaction(_store, _callback, _opts), do: {:error, :rollback}
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)
  end



  test "Executor is explicitly an internal implementation module" do
    assert {:docs_v1, _, :elixir, _, :hidden, _, _} = Code.fetch_docs(Selecto.Executor)
  end

  defp engine(store) do
    domain = %{
      name: "Review regression",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        redact_fields: [],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    configured =
      Selecto.configure!(domain, store, adapter: Adapter, validate: false, rollup_sort_fix: false)

    %{configured | provider: Provider}
  end
end
