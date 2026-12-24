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

  defmodule ExitAdapter do
    def connect(store), do: Adapter.connect(store)
    def supports?(_feature), do: false
    def rollback(connection, reason), do: Adapter.rollback(connection, reason)

    def transaction(store, callback, _opts) do
      callback.(store)

      exit(
        {:timeout, {GenServer, :call, [self(), {:query, "private SQL", ["private value"]}, 5]}}
      )
    end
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
    refute {Selecto.Transaction, :scopes} in Process.get_keys()
  end

  test "stale execute does not recreate completed transaction tracking", context do
    assert {:ok, escaped} = Selecto.transaction(context.engine, fn tx -> tx end)
    refute {Selecto.Transaction, :scopes} in Process.get_keys()

    assert {:error, %Error{code: :stale_transaction}} = Selecto.execute(escaped)
    refute {Selecto.Transaction, :scopes} in Process.get_keys()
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

    for command <- [:cont, :halt] do
      error = assert_raise Error, fn -> continuation.({command, []}) end
      assert error.code == :stale_transaction
      refute {Selecto.Transaction, :scopes} in Process.get_keys()
    end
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

  test "rollback keeps atom and tuple host reasons verbatim", context do
    for reason <- [
          :out_of_stock,
          {:insufficient_stock, make_ref()},
          %{code: :missing_tenant_scope}
        ] do
      assert {:error,
              %Error{code: :rolled_back, type: :transaction_rollback, details: %{reason: ^reason}}} =
               Selecto.transaction(context.engine, fn tx ->
                 Adapter.insert(tx.connection, 1)
                 Selecto.rollback(tx, reason)
               end)

      assert Adapter.rows(context.store) == []
    end
  end

  test "explicit rollback preserves a raw Selecto.Error verbatim even if the request is caught",
       context do
    reason = %Error{
      code: :host_owned_atom,
      type: :transaction_rollback,
      message: nil,
      details: %{reason: make_ref()}
    }

    for rescued? <- [false, true] do
      assert {:error, ^reason} =
               Selecto.transaction(context.engine, fn tx ->
                 Adapter.insert(tx.connection, 1)

                 if rescued? do
                   try do
                     Selecto.rollback(tx, reason)
                   catch
                     :throw, _request -> :ignored
                   end
                 else
                   Selecto.rollback(tx, reason)
                 end
               end)

      assert Adapter.rows(context.store) == []
    end
  end

  test "a nested explicit typed rollback remains identical at its parent boundary", context do
    reason = %Error{
      code: :host_owned_atom,
      type: :transaction_rollback,
      message: nil,
      details: %{reason: make_ref()}
    }

    assert {:error, ^reason} =
             Selecto.transaction(context.engine, fn tx ->
               Adapter.insert(tx.connection, 1)

               assert {:error, ^reason} =
                        Selecto.transaction(tx, fn nested -> Selecto.rollback(nested, reason) end)

               :done
             end)

    assert Adapter.rows(context.store) == []
  end

  test "rollback without an explicit reason uses the native rollback identity", context do
    assert {:error,
            %Error{code: :rolled_back, type: :transaction_rollback, details: %{reason: :rollback}}} =
             Selecto.transaction(context.engine, fn tx -> apply(Selecto, :rollback, [tx]) end)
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

  test "an adapter exit after callback completion is unknown and sanitized", context do
    engine = %{
      context.engine
      | adapter: ExitAdapter,
        runtime: %{context.engine.runtime | adapter: ExitAdapter}
    }

    assert {:error, %Error{code: :transaction_outcome_unknown} = error} =
             Selecto.transaction(engine, fn _tx ->
               send(self(), :callback_ran)
               :done
             end)

    assert_receive :callback_ran
    refute_receive :callback_ran
    assert error.details == %{transaction_state: :unknown}
    refute inspect(Error.to_map(error)) =~ "private"
  end

  test "Executor is explicitly an internal implementation module" do
    assert {:docs_v1, _, :elixir, _, :hidden, _, _} = Code.fetch_docs(Selecto.Executor)
  end

  for route <- [
        :native_action_execute,
        :native_action_preview,
        :selection_shape,
        :direct_write,
        :direct_batch,
        :direct_graph,
        :canned_page,
        :canned_page_runner
      ] do
    @route route

    test "public #{route} refusals poison only their own transaction", context do
      route = @route
      assert {:error, %Error{} = expected} = route(route, context.engine)
      assert expected.code == route_code(route)

      assert {:error, ^expected} =
               Selecto.transaction(context.engine, fn tx ->
                 Adapter.insert(tx.connection, 1)
                 assert {:error, ^expected} = route(route, tx)
                 :done
               end)

      assert Adapter.rows(context.store) == []

      assert {:ok, :done} =
               Selecto.transaction(context.engine, fn tx ->
                 Adapter.insert(tx.connection, 2)
                 assert {:error, ^expected} = route(route, context.engine)
                 :done
               end)

      assert Adapter.rows(context.store) == [2]
    end

    test "public #{route} refuses stale and foreign transaction engines", context do
      route = @route

      assert {:ok, escaped} =
               Selecto.transaction(context.engine, fn tx ->
                 task =
                   Task.async(fn ->
                     assert {:error, %Error{code: :stale_transaction}} = route(route, tx)
                   end)

                 Task.await(task)
                 tx
               end)

      assert {:error, %Error{code: :stale_transaction}} = route(route, escaped)
    end
  end

  defp route_code(route) when route in [:native_action_execute, :native_action_preview],
    do: :invalid_action_intent

  defp route_code(route) when route in [:canned_page, :canned_page_runner],
    do: :missing_tenant_scope

  defp route_code(:selection_shape), do: :validation_error
  defp route_code(:direct_write), do: :write_relation_mismatch
  defp route_code(route) when route in [:direct_batch, :direct_graph], do: :invalid_write

  defp route(route, engine) when route in [:canned_page, :canned_page_runner] do
    engine = put_in(engine.domain.source[:tenant_field], :id)
    page = %Selecto.CannedPage.Definition{domain: engine.domain, dataset_filters: []}
    module = if route == :canned_page, do: Selecto.CannedPage, else: Selecto.CannedPage.Runner
    module.run(page, engine, %{})
  end

  defp route(:native_action_execute, engine),
    do: SelectoUpdato.NativeAction.execute(Selecto.action(engine, :unknown), [])

  defp route(:native_action_preview, engine),
    do: SelectoUpdato.NativeAction.preview(Selecto.action(engine, :unknown), [])

  defp route(:selection_shape, engine), do: Selecto.SelectionShape.execute_shape(engine)
  defp route(:direct_write, engine), do: SelectoUpdato.DirectWrite.execute(%{}, engine, %{})

  defp route(:direct_batch, engine),
    do: SelectoUpdato.DirectWrite.execute_batch(%{}, engine, :invalid)

  defp route(:direct_graph, engine),
    do: SelectoUpdato.DirectWrite.execute_graph(:invalid, engine, %{})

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
