defmodule Selecto.RulesReviewTest do
  use ExUnit.Case, async: true
  alias Selecto.Rule.{Contract, Evaluator, FieldRules}

  defp rules(test, binding \\ %{}) do
    %{
      schema: "selecto.data_rules.v1",
      definitions: %{check: %{version: 1, test: test}},
      normalizers: %{},
      bindings: %{
        check:
          Map.merge(
            %{subject: %{scope: :candidate, path: [:quantity]}, rule: %{id: :check, version: 1}},
            binding
          )
      }
    }
  end

  defp domain(rules) do
    %{
      source: %{
        source_table: "review_rules",
        primary_key: :id,
        fields: [:id, :quantity, :notes],
        columns: %{id: %{type: :integer}, quantity: %{type: :integer}, notes: %{type: :string}}
      },
      schemas: %{},
      writes: %{
        operations: %{insert: %{enabled: true}, update: %{enabled: true, require_filter: true}},
        fields: %{
          quantity: %{insertable: true, updatable: true},
          notes: %{insertable: true, updatable: true}
        }
      },
      rules: rules
    }
  end

  for {protection, values} <- [
        {:snapshot, %{"quantity" => 5}},
        {:invalid, %{"quantity" => 5}},
        {:locked, nil}
      ] do
    @protection protection
    @values values
    test "finding 1 refuses #{@protection} state #{inspect(@values)} through storage validation" do
      {:ok, contract} =
        Selecto.Domain.WriteContract.compile(domain(rules(%{op: "number.gt", bound: 0})))

      assert {:error, %{details: %{code: :record_state_unavailable}}} =
               SelectoUpdato.RuleValidation.validate_storage_candidate(
                 :update,
                 contract,
                 [%{field: "quantity", value: {:literal, 2}}],
                 record_state_request: :request,
                 record_state_provider: fn _ ->
                   {:ok,
                    %Selecto.Write.RecordState{
                      values: @values,
                      protection: @protection,
                      complete?: true
                    }}
                 end
               )
    end
  end

  test "finding 2 JSON import preserves type tests and literal object type keys" do
    for test <- [%{op: "type.is", type: "integer"}, %{op: "value.eq", value: %{"type" => "text"}}] do
      json = domain(rules(test)) |> Jason.encode!() |> Jason.decode!()
      assert {:ok, imported} = SelectoUpdato.DirectWrite.import_domain(json)
      assert {:ok, _} = Contract.compile(imported)
    end
  end

  test "finding 3 nonfinal invalid nested delta returns a structured refusal" do
    request =
      struct!(Selecto.Write.CandidateRequest,
        operation: :update,
        representation: :delta,
        relationship: "items",
        path: [:items],
        parent_command: nil,
        parent_key: :id,
        child_relation: "items",
        child_key: :parent_id,
        identity_fields: ["id"],
        fields: ["id", "quantity"],
        max_rows: 10
      )

    provider = fn _ ->
      {:ok, SelectoUpdato.CandidateState.complete([%{id: 11, quantity: 1}], protection: :locked)}
    end

    assert {:error, %{details: %{code: :ambiguous_candidate_identity}}} =
             SelectoUpdato.CandidateState.materialize(provider, request, [
               %{operation: :update, attrs: %{id: 999, quantity: 1}},
               %{operation: :update, attrs: %{id: 11, quantity: 2}}
             ])
  end

  test "finding 4 unrelated text uses general text budget" do
    {:ok, contract} = Contract.compile_rules(rules(%{op: "number.gt", bound: 0}))

    assert %{disposition: :passed} =
             Evaluator.evaluate(contract, :candidate, %{
               quantity: 1,
               notes: String.duplicate("a", 4097)
             })
  end

  test "finding 7 advisory obligation prevents all-skipped disposition" do
    r = rules(%{op: "presence.required"}, %{condition: %{op: "presence.absent"}})

    r =
      put_in(r, [:bindings, :advisory], %{
        subject: %{scope: :transaction, path: [:quantity]},
        rule: %{id: :check, version: 1},
        enforcement: :advisory
      })

    {:ok, contract} = Contract.compile_rules(r)

    assert %{disposition: :passed, obligations: [_]} =
             Evaluator.evaluate(contract, :transaction, %{quantity: 1})
  end

  test "finding 8 refuses wide host integers in operands and recursive literals" do
    for n <- [9_007_199_254_740_992, -9_007_199_254_740_992],
        test <- [
          %{op: "number.gt", bound: n},
          %{op: "value.eq", value: %{nested: [n]}},
          %{op: "text.length", max: abs(n)}
        ] do
      assert {:error, _} = Contract.compile_rules(rules(test))
    end

    assert {:ok, c} = Contract.compile_rules(rules(%{op: "number.gt", bound: "9007199254740992"}))
    assert {:ok, _} = Contract.compile_projection(Contract.project(c))
  end

  test "finding 8 authored numeric maps refuse and object literals survive explain" do
    for bound <- [%{type: "integer", value: "1.5"}, %{type: "integer", value: "1", extra: true}] do
      assert {:error, _} = Contract.compile_rules(rules(%{op: "number.gt", bound: bound}))
    end
  end

  test "finding 9 numeric registry keys refuse when short rules are present" do
    d =
      domain(rules(%{op: "presence.required"}))
      |> put_in([:rules, :definitions, 123], %{version: 1, test: %{op: "presence.required"}})
      |> put_in([:writes, :fields, :quantity, :rules], [[gt: 0]])

    assert {:error, _} = Selecto.Domain.validate(d)
  end

  test "finding 10 signed zero length and count bounds refuse" do
    for value <- ["-0", "-0.0"], check <- [:length, :count] do
      assert {:error, _} =
               FieldRules.lower(%{
                 writes: %{fields: %{quantity: %{rules: [[{check, [min: value]}]]}}}
               })
    end
  end

  test "finding 11 uniqueness compares nested map keys by string form" do
    {:ok, test} = Contract.compile_test(%{op: "collection.unique_by", paths: [[:product_id]]})

    assert {:failed, %{code: :duplicate_collection_value}} =
             Evaluator.evaluate_test(test, [%{product_id: %{a: 1}}, %{product_id: %{"a" => 1}}])

    assert :passed = Evaluator.evaluate_test(test, [%{product_id: 1}, %{product_id: "1"}])
  end

  test "uniqueness compares every digit of a decimal" do
    one = Decimal.new(1, 12_345_678_901_234_567_890_123_456_789_012_345_671, -1)
    same = Decimal.new(1, one.coef * 10, -2)
    other = Decimal.new(1, one.coef + 1, -1)
    unique = &%{op: "collection.unique_by", paths: &1}

    for paths <- [[[:price]], [[:price], [:sku]], [[:price], [:sku], [:size]]],
        {second, duplicate?} <- [{same, true}, {other, false}] do
      items = for price <- [one, second], do: %{price: price, sku: "a", size: 1}

      {:ok, test} = Contract.compile_test(unique.(paths))
      {:ok, contract} = Contract.compile_rules(rules(unique.(paths)))

      assert Evaluator.evaluate_test(test, items) != :passed == duplicate?

      assert Evaluator.evaluate(contract, :candidate, %{quantity: items}).disposition ==
               if(duplicate?, do: :failed, else: :passed)
    end
  end

  test "finding 12 authored message never masks resource error" do
    r =
      rules(%{op: "text.pattern", pattern: "a*", profile: "ascii_v1", match: "full"})
      |> put_in([:definitions, :check, :message], %{default: "use a valid value"})

    {:ok, contract} = Contract.compile_rules(r)

    assert %{disposition: :error, outcomes: [outcome]} =
             Evaluator.evaluate(contract, :candidate, %{quantity: String.duplicate("a", 4097)})

    assert outcome.code == :evaluation_limit
    refute outcome.message == "use a valid value"
  end

  test "finding 6 variant operation governs action input rules" do
    d =
      domain(
        rules(%{op: "text.nonblank"}, %{
          subject: %{scope: :action_input, action: :remove, path: [:reason]},
          operations: [:delete]
        })
      )
      |> put_in([:writes, :operations, :delete], %{enabled: true, require_filter: true})
      |> Map.put(:actions, %{
        remove: %{
          type: :detail_action,
          inputs: %{
            reason: %{type: :string, required: true},
            selected: %{type: :boolean, required: true, discriminator: true}
          },
          variants: [
            %{
              id: :remove,
              when: %{selected: true},
              execution: %{kind: :updato, operation: :delete}
            }
          ]
        }
      })

    assert {:error, %{code: :data_rule_failed}} =
             SelectoUpdato.plan_domain_action(d, %{
               action: :remove,
               target: %{id: 1},
               inputs: %{reason: "   ", selected: true}
             })

    assert {:ok, _} =
             SelectoUpdato.plan_domain_action(d, %{
               action: :remove,
               target: %{id: 1},
               inputs: %{reason: "obsolete", selected: true}
             })
  end

  test "finding 12 message key is nonempty but schema permits empty default" do
    r = rules(%{op: "presence.required"}) |> put_in([:definitions, :check, :message], %{key: ""})
    assert {:error, _} = Contract.compile_rules(r)

    assert {:ok, _} =
             Contract.compile_rules(put_in(r, [:definitions, :check, :message], %{default: ""}))
  end

  test "finding 8 numeric-shaped user objects stay opaque in authored and explain" do
    literal = %{"type" => "integer", "value" => "1.5", "decimal" => "opaque"}
    {:ok, c} = Contract.compile_rules(rules(%{op: "value.eq", value: literal}))
    assert [%{"test" => %{"value" => ^literal}}] = Contract.explain(c)
    assert Contract.authored(c)["definitions"]["check"]["test"]["value"] == literal
  end
end
