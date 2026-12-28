defmodule SelectoUpdato.WriteContractReuseTest do
  # One write hands its compiled contract from step to step
  # (Selecto.Domain.WriteContract.known/2). These tests pin that it is fetched
  # once and only ever governs the exact domain it was compiled from.
  # Not async: the call trace is global.
  use ExUnit.Case, async: false

  alias Selecto.Domain.Contract.Shared.Core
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

  test "a write its adapter cannot govern is refused, whatever its payload keys" do
    rules = %{
      schema: "selecto.data_rules.v1",
      normalizers: %{},
      definitions: %{named: %{version: 1, test: %{op: "presence.non_null"}}},
      bindings: %{
        named: %{subject: %{scope: :candidate, path: [:name]}, rule: %{id: :named, version: 1}}
      }
    }

    ruled =
      domain()
      |> put_in([:source, :tenant_field], :tenant_id)
      |> put_in([:writes, :operations, :upsert], %{
        enabled: true,
        conflict_targets: [[:tenant_id, :id]]
      })
      |> put_in([:writes, :fields, :id], %{insertable: true})
      |> Map.put(:rules, rules)

    for key <- [:extra, {:tuple, 1}, %{map: 1}, make_ref()] do
      operation =
        ruled
        |> SelectoUpdato.new()
        |> SelectoUpdato.upsert(%{key => 1, :id => 1, :name => "x"})
        |> SelectoUpdato.conflict_target([:tenant_id, :id])

      assert {:error, %{details: %{code: code}}} =
               SelectoUpdato.execute(operation, @engine, context: %{tenant_id: 7})

      assert code in [:upsert_rule_strategy_unsupported, :native_rule_candidates_unsupported]
      refute_received {:written, _write}
    end
  end

  test "a normalized domain whose columns are not a map is not written" do
    {:ok, normalized, _warnings} = Selecto.Domain.validate_runtime(domain())
    broken = put_in(normalized, [:source, :columns], nil)

    for operation <- [insert(normalized, %{name: "new"}), update(normalized, %{name: "renamed"})] do
      operation = %{operation | domain: broken}
      assert_raise BadMapError, fn -> SelectoUpdato.execute(operation, @engine) end
      refute_received {:written, _write}
    end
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

  describe "a batch" do
    test "fetches the contract of neighbouring operations on one domain once" do
      domain = domain()

      operations =
        for n <- 1..20,
            operation <- [
              insert(domain, %{name: "row #{n}"}),
              update(domain, %{name: "renamed #{n}"}),
              delete(domain)
            ],
            do: operation

      assert {{:ok, results}, 1} = fetches(fn -> run(operations) end)
      assert map_size(results) == 60
    end

    test "governs each member as it is governed alone, across operations, tables and tenants" do
      scoped =
        domain()
        |> put_in([:source, :tenant_field], :tenant_id)
        |> put_in([:writes, :scope], %{tenant: %{required: true, field: :tenant_id}})

      other = put_in(domain(), [:source, :source_table], "others")
      opts = [context: %{tenant_id: 3}]

      operations = [
        insert(domain(), %{name: "a", tenant_id: 3}),
        insert(scoped, %{name: "b"}),
        insert(other, %{name: "c"}),
        delete(scoped),
        update(scoped, %{name: "d"}),
        insert(scoped, %{name: "e", tenant_id: 3})
      ]

      # The tenant of the context limits no row of a root that declares none, and an
      # insert there may not give another tenant.
      for {unscoped, type} <- [
            {update(other, %{name: "c"}), :missing_tenant_scope},
            {delete(domain()), :missing_tenant_scope},
            {insert(domain(), %{name: "f", tenant_id: 1}), :tenant_mismatch}
          ] do
        assert {:error, %{type: ^type}} = run(operations ++ [unscoped], opts)
        refute_received {:written, _batch}
      end

      assert {:ok, _results} = run(operations, opts)
      assert_received {:written, %Batch{commands: commands}}

      alone =
        for operation <- operations do
          assert {:ok, command, _context} =
                   operation
                   |> SelectoUpdato.apply_execution_scope(opts)
                   |> PortableCommand.compile(opts)

          command
        end

      assert commands === alone

      assert Enum.map(commands, &Map.has_key?(&1.metadata, :tenant_fields)) ==
               [false, true, false, true, true, true]
    end

    test "refuses the member its own domain refuses, wherever it stands" do
      wide = domain(%{tenant_id: %{insertable: true, updatable: true}})
      allowed = update(wide, %{tenant_id: 9})
      refused = update(domain(), %{tenant_id: 9})

      for position <- 0..4 do
        operations = List.insert_at(List.duplicate(allowed, 4), position, refused)

        assert {:error, %{type: :write_field_not_writable, details: %{field: :tenant_id}}} =
                 run(operations)

        refute_received {:written, _batch}
      end

      assert {:ok, _results} = run(List.duplicate(allowed, 4))

      # The first refusal in order is the one reported.
      unknown = update(wide, %{missing: 1})
      assert {:error, %{type: :unknown_field}} = run([allowed, unknown, refused])
      assert {:error, %{type: :write_field_not_writable}} = run([allowed, refused, unknown])
    end

    test "keeps a member's broken domain from its neighbours, and its neighbours' from it" do
      broken = put_in(domain(), [:writes, :operations], %{})
      good = insert(domain(), %{name: "good"})

      for operations <- [
            [good, insert(broken, %{name: "bad"})],
            [insert(broken, %{name: "bad"}), good],
            [good, delete(broken), good]
          ] do
        assert {:error, %{type: :write_policy_missing}} = run(operations)
        assert {:ok, _results} = run([good, good])
      end
    end

    test "keeps exact values, and a later change to an operation does not reach it" do
      domain =
        domain(%{price: %{insertable: true}, quantity: %{insertable: true}})
        |> update_in([:source, :fields], &(&1 ++ [:price, :quantity]))
        |> update_in(
          [:source, :columns],
          &Map.merge(&1, %{price: %{type: :decimal}, quantity: %{type: :integer}})
        )

      values = [
        {Decimal.new("1.0"), 9_007_199_254_740_993},
        {Decimal.new("1.00"), 9_007_199_254_740_992},
        {Decimal.new("12345678901234567890.123456789"), -1}
      ]

      operations =
        for {price, quantity} <- values, do: insert(domain, %{price: price, quantity: quantity})

      multi = %SelectoUpdato.Multi{operations: Enum.with_index(operations, &{&2, &1})}

      changed = SelectoUpdato.insert(hd(operations), %{price: Decimal.new(0), quantity: 0})
      assert {:ok, _results} = SelectoUpdato.run(multi, @engine)
      assert_received {:written, %Batch{commands: commands}}
      assert Enum.map(commands, &{literal(&1, "price"), literal(&1, "quantity")}) === values

      # An operation pointed at another domain after it was composed is
      # governed by that domain.
      closed = %{changed | domain: put_in(domain, [:writes, :fields, :price], %{updatable: true})}

      assert {:error, %{type: :write_field_not_writable}} = run(operations ++ [closed])
    end
  end

  test "a declared field is recognized exactly as the list of declared fields has it" do
    columns = %{:name => %{}, "code" => %{}, 1 => %{}, nil => %{}, {:a, 1} => %{}}

    for fields <- [nil, [], [:id, "other", 2, {:b, 2}], :junk],
        columns <- [nil, %{}, columns, :junk],
        relation <- [
          %{fields: fields, columns: columns},
          %{"fields" => fields, "columns" => columns},
          %{}
        ],
        field <-
          ~w(id other name code 1 2 nil missing) ++
            ["", "{:a, 1}", "{:b, 2}", "never an atom #{inspect(make_ref())}"] ++
            [String.duplicate("x", 300), <<255>>] do
      assert Core.relation_field?(relation, field) == field in Core.relation_fields(relation)
    end
  end

  test "a domain changed between two writes governs the second" do
    narrow = domain()
    wide = domain(%{tenant_id: %{insertable: true, updatable: true}})
    assert {wide.name, wide.domain_fingerprint} == {narrow.name, narrow.domain_fingerprint}

    for write <- [
          &SelectoUpdato.preview(&1, @engine),
          &SelectoUpdato.execute(&1, @engine),
          &run([&1])
        ] do
      outcomes =
        for domain <- [wide, narrow, wide, narrow],
            do: domain |> update(%{tenant_id: 9}) |> write.() |> elem(0)

      assert outcomes == [:ok, :error, :ok, :error]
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

  defp run(operations, opts \\ []) do
    multi = %SelectoUpdato.Multi{operations: Enum.with_index(operations, &{&2, &1})}
    SelectoUpdato.run(multi, @engine, opts)
  end

  defp literal(command, field) do
    %{value: {:literal, value}} = Enum.find(command.assignments, &(&1.field == field))
    value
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
