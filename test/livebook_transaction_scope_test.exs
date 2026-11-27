defmodule Selecto.LivebookTransactionScopeTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  defmodule Adapter do
    def connect(store), do: {:ok, store}
    def placeholder(_index), do: "?"
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def supports?(_feature), do: false

    def transaction(store, callback, _opts) do
      before_rows = Agent.get(store, & &1)

      try do
        {:ok, callback.(store)}
      catch
        :throw, {__MODULE__, reason} ->
          Agent.update(store, fn _ -> before_rows end)
          {:error, reason}
      end
    end

    def rollback(_store, reason), do: throw({__MODULE__, reason})
  end

  setup do
    store = start_supervised!({Agent, fn -> [1] end})

    domain = %{
      name: "Notebook scope",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :tenant_id],
        tenant_field: :tenant_id,
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    engine = Selecto.configure!(domain, store, adapter: Adapter)
    query = engine |> Selecto.select(["id"]) |> Selecto.filter({:exists, "SELECT 1", ["x"]})
    %{store: store, engine: query}
  end

  for operation <- [:run, :run_shape] do
    test "#{operation} observes a compile refusal on its transaction engine", context do
      capture_io(fn ->
        assert {:error, %Selecto.Error{details: %{reason: :placeholder_count_mismatch}}} =
                 Selecto.transaction(context.engine, fn tx ->
                   Agent.update(context.store, fn rows -> rows ++ [2] end)

                   assert {:error,
                           %Selecto.Error{details: %{reason: :placeholder_count_mismatch}}} =
                            apply(Selecto.Livebook, unquote(operation), ["scope", tx])

                   :done
                 end)
      end)

      assert Agent.get(context.store, & &1) == [1]
    end

    test "#{operation} validates an escaped transaction before printing SQL", context do
      assert {:ok, escaped} = Selecto.transaction(context.engine, & &1)

      capture_io(fn ->
        assert {:error, %Selecto.Error{code: :stale_transaction}} =
                 apply(Selecto.Livebook, unquote(operation), ["escaped", escaped])
      end)
    end
  end

  test "with_hooks observes its compile refusal", context do
    assert {:error, %Selecto.Error{details: %{reason: :placeholder_count_mismatch}}} =
             Selecto.transaction(context.engine, fn tx ->
               Agent.update(context.store, &(&1 ++ [2]))

               assert {:error, %Selecto.Error{}} =
                        Selecto.Performance.Hooks.with_hooks(tx, fn _, _, _ ->
                          flunk("refused SQL must not execute")
                        end)

               :done
             end)

    assert Agent.get(context.store, & &1) == [1]
  end

  test "with_hooks refuses an escaped engine before its callback", context do
    assert {:ok, escaped} = Selecto.transaction(Selecto.clear_filter(context.engine), & &1)

    assert {:error, %Selecto.Error{code: :stale_transaction}} =
             Selecto.Performance.Hooks.with_hooks(escaped, fn _, _, _ -> {:ok, :ran} end)
  end

  test "with_hooks never publishes rolled-back rows", context do
    engine = Selecto.clear_filter(context.engine)
    options = [cache: true, cache_namespace: "hook_tx_#{System.unique_integer([:positive])}"]
    reason = Selecto.Error.new(:transaction_rollback, "abort")
    execute = fn _, _, _ -> {:ok, Agent.get(context.store, & &1)} end

    assert {:error, ^reason} =
             Selecto.transaction(engine, fn tx ->
               Agent.update(context.store, &(&1 ++ [2]))
               assert {:ok, [1, 2]} = Selecto.Performance.Hooks.with_hooks(tx, execute, options)
               Selecto.rollback(tx, reason)
             end)

    assert {:ok, [1]} = Selecto.Performance.Hooks.with_hooks(engine, execute, options)
  end

  test "with_hooks bypasses cached rows when entering a transaction", context do
    engine = Selecto.clear_filter(context.engine)
    options = [cache: true, cache_namespace: "hook_tx_#{System.unique_integer([:positive])}"]
    reason = Selecto.Error.new(:transaction_rollback, "abort")
    execute = fn _, _, _ -> {:ok, Agent.get(context.store, & &1)} end
    assert {:ok, [1]} = Selecto.Performance.Hooks.with_hooks(engine, execute, options)

    assert {:error, ^reason} =
             Selecto.transaction(engine, fn tx ->
               Agent.update(context.store, &(&1 ++ [2]))
               assert {:ok, [1, 2]} = Selecto.Performance.Hooks.with_hooks(tx, execute, options)
               Selecto.rollback(tx, reason)
             end)
  end

  test "with_hooks records only its own engine's returned failure", context do
    engine = Selecto.clear_filter(context.engine)
    error = Selecto.Error.new(:validation_error, "fixture refusal", code: :missing_tenant_scope)
    execute = fn _, _, _ -> {:error, error} end

    assert {:error, ^error} =
             Selecto.transaction(engine, fn tx ->
               Agent.update(context.store, &(&1 ++ [2]))
               assert {:error, ^error} = Selecto.Performance.Hooks.with_hooks(tx, execute)
               :done
             end)

    assert Agent.get(context.store, & &1) == [1]

    assert {:ok, :done} =
             Selecto.transaction(engine, fn _tx ->
               assert {:error, ^error} = Selecto.Performance.Hooks.with_hooks(engine, execute)
               :done
             end)
  end
end
