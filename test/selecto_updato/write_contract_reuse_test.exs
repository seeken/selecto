defmodule SelectoUpdato.WriteContractReuseTest do
  # One write hands its compiled contract from step to step
  # (Selecto.Domain.WriteContract.known/2). These tests pin that it is fetched
  # once and only ever governs the exact domain it was compiled from.
  # Not async: the call trace is global.
  use ExUnit.Case, async: false

  alias Selecto.Domain.WriteContract
  alias Selecto.Write.{Authorization, Batch, Command, Graph, Preview, Result}
  alias SelectoUpdato.{NestedGraph, PortableCommand}

  defmodule Adapter do
    @behaviour Selecto.DB.Adapter
    @behaviour Selecto.DB.WriteAdapter

    def name, do: :contract_reuse_test
    def connect(connection), do: {:ok, connection}
    def execute(_connection, _query, _params, _opts), do: {:ok, %{rows: [], columns: []}}
    def placeholder(index), do: ["$", Integer.to_string(index)]
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def supports?(_feature), do: false

    def write_capabilities(_connection),
      do: %{
        protocol_version: 1,
        insert: true,
        update: true,
        upsert: true,
        delete: true,
        returning: true,
        generated_keys: :returning,
        transactions: true,
        atomic_batch: true,
        write_graph: true
      }

    def preview_write(_connection, write, _opts),
      do: {:ok, %Preview{statements: [%{text: "preview", params: [write]}]}}

    def execute_write(_connection, write, opts) do
      with :ok <- Authorization.require_for(write, opts) do
        send(self(), {:written, write})

        case write do
          %Batch{commands: commands} ->
            {:ok, Enum.map(commands, &%Result{operation: &1.operation, affected_rows: 1})}

          _write ->
            {:ok, %Result{operation: :write, affected_rows: 1}}
        end
      end
    end
  end

  @engine %Selecto{adapter: Adapter, connection: :none}

  test "one preview or execution fetches its contract once, allowed or refused" do
    for {operation, outcome} <- [
          {insert(domain(), %{name: "new"}), :ok},
          {update(domain(), %{name: "renamed"}), :ok},
          {delete(domain()), :ok},
          {update(domain(), %{tenant_id: 9}), :error},
          {update(domain(), %{missing: 1}), :error}
        ],
        run <- [&SelectoUpdato.preview/2, &SelectoUpdato.execute/2] do
      assert {{^outcome, _result}, 1} = fetches(fn -> run.(operation, @engine) end)
    end
  end

  test "a write refused before its contract is needed does not fetch one" do
    operation = domain() |> delete() |> SelectoUpdato.row_revision("3")

    assert {{:error, %{details: %{code: :upsert_rule_strategy_unsupported}}}, 0} =
             fetches(fn -> SelectoUpdato.execute(operation, @engine) end)
  end

  test "a nested write fetches the parent's and the child's contract once each" do
    children = for n <- 1..20, do: %{name: "child #{n}"}
    operation = insert(family(), %{name: "parent", children: children})

    assert {{:ok, %Graph{nodes: [_root, %{rows: rows}]}, _context}, 2} =
             fetches(fn -> PortableCommand.compile(operation) end)

    assert length(rows) == 20
  end

  test "a held contract never governs another domain with its name and fingerprint" do
    wide = domain(%{tenant_id: %{insertable: true, updatable: true}})
    narrow = domain()
    assert {wide.name, wide.domain_fingerprint} == {narrow.name, narrow.domain_fingerprint}

    for {held, governing, expected} <- [
          {wide, narrow, :error},
          {narrow, wide, :ok},
          {wide, wide, :ok},
          {narrow, narrow, :error}
        ],
        compile <- [
          &PortableCommand.compile_internal/3,
          &PortableCommand.compile_flat_internal/3
        ] do
      result = compile.(update(governing, %{tenant_id: 9}), [], WriteContract.known(held))
      assert elem(result, 0) == expected
      assert result == PortableCommand.compile(update(governing, %{tenant_id: 9}))
    end

    # 1 == 1.0, but a domain holding one is not the domain holding the other.
    known = WriteContract.known(Map.put(narrow, :note, 1))
    assert {:ok, contract} = WriteContract.compile(Map.put(narrow, :note, 1), known)
    assert contract === elem(known, 1)

    assert {_result, 1} =
             fetches(fn -> WriteContract.compile(Map.put(narrow, :note, 1.0), known) end)

    # A relationship only the other domain declares does not make a write nested.
    nested = insert(domain(), %{name: "parent", children: []})
    refute NestedGraph.nested?(nested, WriteContract.known(family()))
  end

  test "callers cannot supply a contract through the public options" do
    {_domain, contract} =
      known = WriteContract.known(domain(%{tenant_id: %{insertable: true, updatable: true}}))

    operation = update(domain(), %{tenant_id: 9})

    for opts <- [[known: known], [contract: contract]] do
      assert {:error, %{type: :write_field_not_writable}} =
               PortableCommand.compile(operation, opts)
    end
  end

  test "a domain that fails to compile is not remembered" do
    broken = put_in(domain(), [:writes, :operations], %{})
    assert WriteContract.known(broken) == nil

    for _attempt <- 1..2 do
      assert {:error, %{type: :write_policy_missing}} =
               SelectoUpdato.preview(insert(broken, %{name: "new"}), @engine)

      assert {:ok, %Preview{statements: [%{params: [%Command{}]}]}} =
               SelectoUpdato.preview(insert(domain(), %{name: "new"}), @engine)
    end
  end

  # Runs `fun` in a fresh process and counts its reads of the contract cache.
  defp fetches(fun) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        receive do
          :go -> send(parent, {:result, fun.()})
        end
      end)

    fetch = {Code.ensure_loaded!(WriteContract.Cache), :fetch, 2}
    :erlang.trace(pid, true, [:call, {:tracer, self()}])
    :erlang.trace_pattern(fetch, true, [:local])
    on_exit(fn -> :erlang.trace_pattern(fetch, false, [:local]) end)

    send(pid, :go)
    assert_receive {:result, result}, 10_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
    delivered = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}, 5_000

    {result, count_calls(0)}
  end

  defp count_calls(count) do
    receive do
      {:trace, _pid, :call, {WriteContract.Cache, :fetch, _args}} -> count_calls(count + 1)
    after
      0 -> count
    end
  end

  defp insert(domain, attrs), do: domain |> SelectoUpdato.new() |> SelectoUpdato.insert(attrs)

  defp update(domain, changes) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter({:id, 7})
    |> SelectoUpdato.update(changes)
  end

  defp delete(domain),
    do: domain |> SelectoUpdato.new() |> SelectoUpdato.filter({:id, 7}) |> SelectoUpdato.delete()

  defp family do
    child =
      domain()
      |> put_in([:source, :source_table], "children")
      |> update_in([:source, :fields], &[:parent_id | &1])
      |> put_in([:source, :columns, :parent_id], %{type: :integer})

    put_in(domain(), [:writes, :relationships], %{
      children: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert],
        domain: child,
        parent_key: :id,
        child_key: :parent_id
      }
    })
  end

  defp domain(fields \\ %{}) do
    %{
      name: "ContractReuse",
      domain_fingerprint: "unchanged",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :name, :tenant_id],
        columns: %{id: %{type: :integer}, name: %{type: :string}, tenant_id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          delete: %{enabled: true}
        },
        fields:
          Map.merge(
            %{name: %{insertable: true, updatable: true}, tenant_id: %{insertable: true}},
            fields
          )
      }
    }
  end
end
