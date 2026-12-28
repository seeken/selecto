defmodule Selecto.FieldRulesShapeTest do
  use ExUnit.Case, async: true
  alias Selecto.Rule.{Contract, Evaluator, FieldRules}
  @fixtures Path.expand("fixtures/rules_shape", __DIR__)
  @goldens Jason.decode!(File.read!(Path.join(@fixtures, "lowering.cases.json")))["cases"]

  test "unchanged source goldens match canonical and compiled bytes, fingerprints and explain" do
    for c <- @goldens do
      assert {:ok, domain, origins} = FieldRules.lower(c["domain"])
      rules = domain[:rules] || domain["rules"]
      assert Contract.canonical_json(rules) == c["canonical_json"]
      assert {:ok, contract} = Contract.compile_rules(rules)
      contract = %{contract | origins: origins}
      assert Contract.canonical_json(Contract.project(contract)) == c["compiled_json"]
      assert contract.fingerprint == c["fingerprint"]
      assert Contract.explain(contract) == c["explain"]
    end
  end

  test "snapshot refusals retain their codes at public Domain load" do
    cases = Jason.decode!(File.read!(Path.join(@fixtures, "refusals.cases.json")))["cases"]

    for c <- cases do
      # A complete public Domain adds only a synthetic declared source.
      domain =
        Map.put_new(c["domain"], "source", %{
          source_table: "rules",
          primary_key: :id,
          fields: [:id, :quantity],
          columns: %{id: %{type: :integer}, quantity: %{type: :integer}}
        })

      assert {:error, diagnostics} = Selecto.Domain.validate_runtime(domain)
      codes = Enum.map(diagnostics.errors, & &1.code)
      assert String.to_existing_atom(c["expected_code"]) in codes
    end
  end

  test "full result and explain fixture matches public standalone evaluation" do
    fixture = Jason.decode!(File.read!(Path.join(@fixtures, "result.cases.json")))
    assert {:ok, contract} = Contract.compile_rules(fixture["contract"])
    assert Contract.explain(contract) == fixture["explain"]

    for c <- fixture["cases"] do
      result =
        Evaluator.evaluate(contract, c["stage"], c["subject"],
          authoritative_stage: c["authoritative_stage"]
        )

      assert result |> Map.from_struct() |> Jason.encode!() |> Jason.decode!() == c["expected"]
    end
  end

  test "delete action inputs normalize and reject blanks on delete, even with no on" do
    domain = %{
      actions: %{
        remove: %{
          execution: %{kind: :updato, operation: :delete},
          inputs: %{reason: %{normalize: [:trim], rules: [[nonblank: true]]}}
        }
      }
    }

    assert {:ok, lowered, _} = FieldRules.lower(domain)
    assert {:ok, contract} = Contract.compile_rules(lowered.rules)

    result =
      Evaluator.evaluate(contract, :action_input, %{reason: "  "},
        operation: :delete,
        action: :remove
      )

    assert result.disposition == :failed
    assert result.values == %{reason: ""}
    assert contract.bindings["remove.reason.nonblank"].operations == ["delete"]

    bad =
      put_in(domain, [:actions, :remove, :inputs, :reason, :rules], [
        [nonblank: true, on: [:update]]
      ])

    assert {:error, [%{code: :rule_never_applies}]} = FieldRules.lower(bad)
  end

  test "location pipeline runs on update regardless of an insert-only sibling rule" do
    domain = %{
      writes: %{
        fields: %{
          email: %{normalize: [:trim, :lowercase], rules: [[nonblank: true, on: [:insert]]]}
        }
      }
    }

    assert {:ok, lowered, _} = FieldRules.lower(domain)
    assert {:ok, contract} = Contract.compile_rules(lowered.rules)
    assert contract.bindings["email.nonblank"].normalizer == nil

    assert %{disposition: :passed, values: %{email: "x"}} =
             Evaluator.evaluate(contract, :candidate, %{email: " X "}, operation: :update)

    assert {:ok, same, _} = FieldRules.lower(lowered)
    assert same == lowered
  end

  test "string and text aliases have identical semantic exports" do
    lower = fn type ->
      {:ok, d, _} = FieldRules.lower(%{writes: %{fields: %{code: %{rules: [[type: type]]}}}})
      {:ok, c} = Contract.compile_rules(d.rules)
      {Contract.canonical_json(d.rules), Contract.project(c)}
    end

    assert lower.(:string) == lower.(:text)
  end

  test "unavailable stages do not run their pipelines" do
    {:ok, d, _} = FieldRules.lower(%{writes: %{fields: %{value: %{normalize: [:trim]}}}})
    rules = put_in(d.rules, ["bindings", "value.normalize", "subject", "scope"], "evidence")
    assert {:ok, c} = Contract.compile_rules(rules)

    assert %{disposition: :pending, values: %{value: 4}, outcomes: [], obligations: [_]} =
             Evaluator.evaluate(c, :evidence, %{value: 4}, operation: :insert)
  end

  test "root comparisons under path.test and long text use the same bounded root" do
    test = %{
      op: "path.test",
      path: ["obj", "end"],
      test: %{op: "value.compare_path", path: ["start"], comparison: "gt"}
    }

    assert {:ok, t} = Contract.compile_test(test)

    assert :passed =
             Evaluator.evaluate_test(t, 0,
               values: %{
                 "obj" => %{"end" => String.duplicate("b", 2000)},
                 "start" => String.duplicate("a", 2000)
               }
             )
  end

  test "conflicting pipelines reject even on disjoint operations" do
    {:ok, d, _} = FieldRules.lower(%{writes: %{fields: %{value: %{normalize: [:trim]}}}})

    rules =
      d.rules
      |> put_in(["normalizers", "other"], %{
        "version" => 1,
        "steps" => [%{"op" => "text.lowercase", "profile" => "ascii_v1"}]
      })

    b =
      rules["bindings"]["value.normalize"]
      |> Map.put("normalizer", %{"id" => "other", "version" => 1})
      |> Map.put("operations", ["delete"])

    assert {:error, [%{code: :conflicting_normalizers}]} =
             rules |> put_in(["bindings", "other"], b) |> Contract.compile_rules()
  end

  test "portable contracts reject native temporal and object extensions" do
    for op <- ~w(temporal.date temporal.time temporal.instant) do
      rules = %{
        schema: "selecto.data_rules.v1",
        normalizers: %{},
        bindings: %{},
        definitions: %{x: %{version: 1, test: %{op: op}}}
      }

      assert {:error, [%{code: :unsupported_rule_operator}]} = Contract.compile_rules(rules)
    end
  end

  test "plain function builders append and preserve field grants" do
    domain = %{writes: %{fields: %{quantity: %{insertable: true, updatable: false}}}}

    d =
      domain
      |> FieldRules.field_rule(:quantity, gt: 0)
      |> FieldRules.normalize_field(:reference, [:trim])
      |> FieldRules.normalize_field(:reference, [:uppercase])

    assert d.writes.fields.quantity.insertable
    assert d.writes.fields.quantity.rules == [%{"gt" => 0}]
    assert d.writes.fields.reference.normalize == [:trim, :uppercase]
  end

  test "public raw, normalized, JSON and source-colocated entry routes lower identically" do
    domain = %{
      name: "Rules",
      source: %{
        source_table: "rules",
        primary_key: :id,
        fields: [:id, :quantity],
        columns: %{id: %{type: :integer}, quantity: %{type: :integer}}
      },
      schemas: %{},
      writes: %{
        operations: %{insert: %{enabled: true}},
        fields: %{quantity: %{insertable: true, updatable: true, rules: [[gt: 0]]}}
      }
    }

    assert {:ok, normalized, _} = Selecto.Domain.validate_runtime(domain)
    assert {:ok, raw_contract} = Selecto.Domain.WriteContract.compile(domain)
    assert {:ok, normalized_contract} = Selecto.Domain.WriteContract.compile(normalized)
    assert raw_contract.rules.fingerprint == normalized_contract.rules.fingerprint

    v3 = %{
      "schema_version" => 3,
      "name" => "rules",
      "source" => %{
        "source_table" => "rules",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "quantity" => %{
            "type" => "integer",
            "write" => ["insert", "update"],
            "rules" => [%{"gt" => 0}]
          }
        }
      },
      "writes" => %{"insert" => %{}}
    }

    assert {:ok, compiled_v3} = v3 |> Jason.encode!() |> Selecto.Domain.load_json()
    assert {:ok, json_rules} = Contract.compile(compiled_v3)
    assert json_rules.fingerprint == raw_contract.rules.fingerprint

    colocated =
      domain
      |> update_in([:writes], &Map.delete(&1, :fields))
      |> put_in([:source, :columns, :quantity, :write], %{
        insertable: true,
        updatable: true,
        rules: [[gt: 0]]
      })

    assert {:ok, colocated_rules} = Contract.compile(colocated)
    assert colocated_rules.fingerprint == raw_contract.rules.fingerprint
  end

  test "a protected native scope shares bounded work and cleans up on exceptions" do
    {:ok, t} = Contract.compile_test(%{op: "presence.required"})

    results =
      Selecto.Rule.Budget.with_scope(fn ->
        Enum.map(1..600, fn _ ->
          Selecto.Rule.Budget.with_scope(fn ->
            Evaluator.evaluate_test(t, String.duplicate("x", 4096))
          end)
        end)
      end)

    assert Enum.any?(results, &match?({:error, %{code: :evaluation_limit}}, &1))
    assert :passed = Evaluator.evaluate_test(t, "x")
    assert_raise RuntimeError, fn -> Selecto.Rule.Budget.with_scope(fn -> raise "scoped" end) end
    assert :passed = Evaluator.evaluate_test(t, "x")
  end

  test "an action input short rule without an execution operation refuses instead of being skipped" do
    assert {:error, [%{code: :rule_never_applies, message: message}]} =
             FieldRules.lower(%{
               actions: %{remove: %{inputs: %{reason: %{rules: [[nonblank: true]]}}}}
             })

    assert message =~ "remove"
    assert message =~ "execution.operation"
  end

  test "binding-count refusal retains the full result envelope" do
    {:ok, d, _} = FieldRules.lower(%{writes: %{fields: %{quantity: %{rules: [[gt: 0]]}}}})
    {:ok, c} = Contract.compile_rules(d.rules)
    binding = c.bindings["quantity.gt"]

    c = %{
      c
      | bindings:
          Map.new(1..1001, fn n ->
            id = "quantity.#{n}"
            {id, %{binding | id: id}}
          end)
    }

    result = Evaluator.evaluate(c, :candidate, %{quantity: 1}, operation: :insert)

    assert %{
             disposition: :error,
             values: %{},
             outcomes: [
               %{code: :evaluation_limit, rule_id: "quantity.gt", message_key: nil, details: %{}}
             ]
           } = result

    assert Jason.decode!(Jason.encode!(result))["schema"] == "selecto.rule_evaluation_result.v1"
  end
end
