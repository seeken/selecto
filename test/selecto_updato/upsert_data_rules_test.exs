defmodule SelectoUpdato.UpsertDataRulesTest do
  @moduledoc """
  Which data rules an upsert follows: those of an insert, of an update and its own.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.WriteContract
  alias Selecto.Rule.{Contract, Evaluator, Selection}
  alias Selecto.Write.UpsertCandidateState
  alias SelectoUpdato.{PortableCommand, RuleValidation, StorageDependencies}

  @applying [["insert"], ["update"], ["upsert"], ["insert", "delete"], ["insert", "update"], []]
  @writes ["input", "candidate", "transaction", "evidence"]

  defmodule PlainAdapter do
    def name, do: :plain
    def write_capabilities(_connection), do: %{protocol_version: 1, insert: true, upsert: true}
    def execute_write(_, _, _), do: raise("a rule that cannot be checked must not dispatch")
    def preview_write(_, _, _), do: raise("a rule that cannot be checked must not dispatch")
  end

  test "each operation follows the rules that name it, an upsert those of three" do
    for stage <- @writes,
        operation <- ["insert", "update", "delete", "upsert"],
        named <- ["insert", "update", "delete", "upsert"] do
      binding = %{stage: stage, operations: [named]}
      expected = named == operation or (operation == "upsert" and named != "delete")
      assert Selection.applies?(binding, operation) == expected
      assert Selection.applies?(binding, String.to_atom(operation)) == expected
      assert Selection.applies?(%{binding | operations: []}, operation)
      refute Selection.applies?(binding, nil)
    end
  end

  test "an action input rule keeps to the operation that it names" do
    refute Selection.applies?(%{stage: "action_input", operations: ["insert"]}, :upsert)
    assert Selection.applies?(%{stage: "action_input", operations: ["upsert"]}, :upsert)
  end

  for stage <- @writes do
    @tag stage: stage
    test "the evaluator selects #{stage} rules in the same way", %{stage: stage} do
      for operations <- @applying, contract <- contracts(rule(stage, operations)) do
        result = evaluate(contract, stage, :upsert)
        assert {result.disposition, length(result.outcomes)} == {:failed, 1}
      end

      for contract <- contracts(rule(stage, ["delete"])) do
        assert %{disposition: :passed, outcomes: []} = evaluate(contract, stage, :upsert)
      end

      for operation <- [:insert, :update, :delete],
          contract <- contracts(rule(stage, ["upsert"])) do
        assert %{disposition: :passed, outcomes: []} = evaluate(contract, stage, operation)
      end
    end
  end

  test "the rules run once each, in their order" do
    rules =
      for {id, operations} <- [a: ["update"], b: ["insert", "update", "upsert"], c: ["insert"]],
          reduce: rule("candidate", ["delete"]) do
        rules ->
          put_in(rules, [:bindings, id], %{rules.bindings.positive | operations: operations})
      end

    for contract <- contracts(rules) do
      outcomes = evaluate(contract, "candidate", :upsert).outcomes
      assert Enum.map(outcomes, & &1.binding_id) == ["a", "b", "c"]
    end
  end

  test "stored rows, fields and constraint errors are asked for by the same choice" do
    native = %{adapter: "postgresql", constraint: "amount_check", category: "check_violation"}

    for operations <- @applying ++ [["delete"]] do
      applies? = operations != ["delete"]

      rules =
        put_in(rule("candidate", operations), [:bindings, :positive, :native_constraint], native)

      {:ok, contract} = WriteContract.compile(domain(rules))
      assert RuleValidation.requires_record_state?(:upsert, contract) == applies?
      assert RuleValidation.requires_storage_candidate?(:upsert, contract) == applies?

      assert length(RuleValidation.native_constraints(:upsert, contract)) ==
               if(applies?, do: 1, else: 0)

      fields = StorageDependencies.fields(contract.rules, :upsert, [:id, :amount, :note])
      assert fields == if(applies?, do: ["amount"], else: [])
    end
  end

  for branch <- [:insert, :conflict] do
    @tag branch: branch
    test "an upsert that proves its #{branch} row is checked and normalized", %{branch: branch} do
      for operation <- ["insert", "update"] do
        rules =
          "candidate"
          |> rule([operation])
          |> Map.put(:normalizers, %{
            trim: %{version: 1, steps: [%{op: "text.trim", profile: "ascii_whitespace_v1"}]}
          })
          |> put_in([:definitions, :kept], %{version: 1, test: %{op: "value.eq", value: "kept"}})
          |> put_in([:bindings, :note], %{
            subject: %{scope: "candidate", path: ["note"]},
            operations: [operation],
            rule: %{id: :kept, version: 1},
            normalizer: %{id: :trim, version: 1}
          })

        assert {:ok, command, _context} =
                 compile(domain(rules), %{id: 1, amount: 2, note: " kept "}, branch)

        assert %{value: {:literal, "kept"}} =
                 Enum.find(command.assignments, &(&1.field == "note"))

        assert {:error, %{details: %{code: :data_rule_failed}}} =
                 compile(domain(rules), %{id: 1, amount: -1, note: "kept"}, branch)
      end
    end
  end

  test "a computed column is asked for only by a rule that reads it" do
    double = %{type: :integer, computed: %{kind: "expression", expression: ["field", "amount"]}}
    plain = rule("candidate", ["upsert"])

    reads =
      put_in(plain, [:bindings, :positive, :condition], %{
        op: "path.test",
        path: ["double"],
        test: %{op: "value.eq", value: 1}
      })

    for name <- [:double, "double"], {rules, read} <- [{plain, []}, {reads, ["double"]}] do
      domain = put_in(domain(rules), [:source, :columns, name], double)
      result = compile(domain, %{id: 1, amount: 2}, :conflict)

      assert [_ | _] = requests = candidate_requests()

      for request <- requests do
        assert Enum.sort(Map.keys(request.field_types)) == [:amount, :id, :note]
        assert request.dependencies == ["amount" | read]
      end

      if read == [],
        do: assert({:ok, _command, _context} = result),
        else: assert({:error, %{details: %{code: :required_data_rule_pending}}} = result)
    end
  end

  test "without the stored row the upsert is refused before it is written" do
    for stage <- ["candidate", "transaction", "evidence"], operations <- @applying do
      domain = domain(rule(stage, operations))
      operation = domain |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{id: 1, amount: 2})
      selecto = %Selecto{adapter: PlainAdapter, connection: :unused, domain: domain}

      for run <- [&SelectoUpdato.execute/2, &SelectoUpdato.preview/2] do
        assert {:error, %{details: %{code: :upsert_rule_strategy_unsupported}}} =
                 run.(operation, selecto)
      end

      assert {:error, %{details: %{code: :upsert_rule_strategy_unsupported}}} =
               PortableCommand.compile(operation)
    end
  end

  defp candidate_requests do
    receive do
      {:upsert_candidate, request} -> [request | candidate_requests()]
    after
      0 -> []
    end
  end

  # With the plan that is made when a contract is compiled, and without it.
  defp contracts(rules) do
    {:ok, contract} = Contract.compile(domain(rules))
    assert contract.compiled
    [contract, %{contract | compiled: nil}]
  end

  defp evaluate(contract, stage, operation) do
    Evaluator.evaluate(contract, stage, %{"amount" => -1},
      operation: operation,
      authoritative_stage: stage
    )
  end

  defp compile(domain, attrs, branch) do
    prior = if branch == :insert, do: %{}, else: %{"id" => 1, "amount" => 1, "note" => "old"}

    provider = fn request ->
      send(self(), {:upsert_candidate, request})

      values =
        Map.new(request.command.assignments, fn %{field: field, value: {:literal, value}} ->
          {field, value}
        end)

      {:ok,
       %UpsertCandidateState{
         values: Map.merge(prior, values),
         prior_values: prior,
         branch: branch,
         effect: if(branch == :insert, do: :insert, else: :update),
         complete?: true,
         protection: :locked,
         receipt: make_ref()
       }}
    end

    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(attrs)
    |> PortableCommand.compile_internal(
      protected_upsert_candidates?: true,
      upsert_candidate_provider: provider
    )
  end

  defp rule(stage, operations) do
    %{
      schema: "selecto.data_rules.v1",
      normalizers: %{},
      definitions: %{positive: %{version: 1, test: %{op: "number.gt", bound: "0"}}},
      bindings: %{
        positive: %{
          subject: %{scope: stage, path: ["amount"]},
          operations: operations,
          rule: %{id: :positive, version: 1}
        }
      }
    }
  end

  defp domain(rules) do
    columns = %{id: %{type: :integer}, amount: %{type: :integer}, note: %{type: :string}}

    %{
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: Map.keys(columns),
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{upsert: %{enabled: true, conflict_targets: [[:id]]}},
        fields: %{
          id: %{insertable: true},
          amount: %{insertable: true, updatable: true},
          note: %{insertable: true, updatable: true}
        }
      },
      rules: rules
    }
  end
end
