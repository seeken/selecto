defmodule Selecto.RuleInputAliasTest do
  use ExUnit.Case, async: true

  alias Selecto.Rule.{Contract, Evaluator, FieldRules}

  test "ordered action inputs preserve name aliases and id precedence without rules" do
    inputs = [
      %{"name" => "zeta", "type" => "integer", "minimum" => 0, "maximum" => 4},
      %{"id" => "alpha", "name" => "ignored", "type" => "string", "values" => ["legacy"]},
      %{"id" => "empty_choices", "type" => "string", "values" => [], "options" => []}
    ]

    domain = domain(inputs)
    assert {:ok, ^domain, %{}} = FieldRules.lower(domain)
    assert {:ok, _, _} = Selecto.Domain.normalize(domain)
    assert {:ok, contract, _} = SelectoUpdato.DomainContract.build(domain)
    assert Enum.map(hd(contract.actions).inputs, & &1.id) == ~w(zeta alpha empty_choices)
  end

  test "name aliases bind rules to the input identity and retain authored order" do
    inputs = [
      %{"name" => "zeta", "type" => "integer", "rules" => [%{"gte" => 0}]},
      %{"id" => "alpha", "type" => "string"}
    ]

    assert {:ok, lowered, _} = FieldRules.lower(domain(inputs))
    assert lowered.actions.review.inputs == [Map.delete(hd(inputs), "rules"), List.last(inputs)]
    assert {:ok, contract} = Contract.compile_rules(lowered.rules)
    assert contract.bindings["review.zeta.gte"].subject.path == ["zeta"]

    for {value, disposition} <- [{0, :passed}, {-1, :failed}] do
      assert %{disposition: ^disposition} =
               Evaluator.evaluate(contract, :action_input, %{"zeta" => value},
                 operation: :update,
                 action: :review
               )
    end
  end

  test "duplicate input identities across id and name refuse instead of overwriting" do
    assert {:error, [%{code: :invalid_field_rules}]} =
             FieldRules.lower(domain([%{"name" => "same"}, %{"id" => "same"}]))
  end

  test "numeric action rules survive projected contracts during governed planning" do
    input_domain =
      domain(%{
        miles: %{type: :integer, required: true, rules: [%{gte: 0}, %{lte: 2_147_483_647}]}
      })

    input_domain =
      put_in(input_domain, [:actions, :review, :execution, :set], %{priority: {:input, :miles}})

    for miles <- [0, 100, 90, 2_147_483_647] do
      assert {:ok, plan} =
               SelectoUpdato.plan_domain_action(input_domain, %{
                 action: :review,
                 target: %{id: 42},
                 inputs: %{miles: miles}
               })

      assert plan.changes.priority == miles
    end

    for miles <- [-1, 2_147_483_648] do
      assert {:error, %{code: :data_rule_failed}} =
               SelectoUpdato.plan_domain_action(input_domain, %{
                 action: :review,
                 target: %{id: 42},
                 inputs: %{miles: miles}
               })
    end
  end

  test "name aliases compile and plan through the public domain boundary" do
    d = domain([%{name: :zeta, type: :integer, rules: [%{gte: 0}]}])
    assert {:ok, _, _} = SelectoUpdato.DomainContract.build(d)

    assert {:ok, _} =
             SelectoUpdato.plan_domain_action(d, %{
               action: :review,
               target: %{id: 42},
               inputs: %{zeta: 1}
             })

    assert {:error, %{code: :data_rule_failed}} =
             SelectoUpdato.plan_domain_action(d, %{
               action: :review,
               target: %{id: 42},
               inputs: %{zeta: -1}
             })
  end

  test "normalized input identities refuse duplicates and invalid identifiers" do
    cases = [
      [%{name: :miles, rules: [%{gte: 0}]}, %{"id" => "miles", "rules" => [%{"lte" => 10}]}],
      [{:miles, %{type: :integer}}, {"miles", %{type: :integer}}],
      %{"miles" => %{type: :integer}, miles: %{type: :integer}}
    ]

    cases =
      cases ++
        Enum.map(["", 123, %{}, [], true, false], fn id ->
          [%{id: id, name: "valid", rules: [%{gte: 0}]}]
        end)

    for inputs <- cases do
      assert {:error, _} = SelectoUpdato.DomainContract.build(domain(inputs))
    end
  end

  test "malformed contract rules refuse with structured errors" do
    assert {:ok, contract, _} = SelectoUpdato.DomainContract.build(domain(%{}))

    rules = [
      %{
        "schema" => "selecto.data_rules.v99",
        "definitions" => %{},
        "normalizers" => %{},
        "bindings" => %{}
      },
      %{
        "schema" => "selecto.data_rules.v1",
        "extra" => true,
        "definitions" => %{},
        "normalizers" => %{},
        "bindings" => %{}
      },
      %{},
      %{"definitions" => %{}},
      %{"schema" => "selecto.data_rules.v1", "definitions" => []},
      %{"schema" => "selecto.data_rules.v1", "definitions" => %{"bad" => %{}}},
      %{"schema" => "selecto.data_rules.v1", "definitions" => %{"bad" => 1}},
      %{"schema" => "selecto.data_rules.v1", "normalizers" => 2},
      %{"schema" => "selecto.data_rules.v1", "bindings" => 2},
      [1],
      "bad"
    ]

    for rules <- rules, rules != %{} do
      assert {:error, %{code: :invalid_data_rules}} =
               SelectoUpdato.plan_domain_action(Map.put(contract, :rules, rules), %{
                 action: :review,
                 target: %{id: 42}
               })
    end

    # An authored artifact requires all four members (Data Rules v1, lines 13-14).
    assert {:error, %{code: :invalid_data_rules}} =
             SelectoUpdato.plan_domain_action(
               Map.put(contract, :rules, %{"schema" => "selecto.data_rules.v1"}),
               %{action: :review, target: %{id: 42}}
             )
  end

  defp domain(inputs) do
    Selecto.Domain.Examples.work_items()
    |> Map.put(:actions, %{
      review: %{
        type: :command,
        execution: %{kind: :updato, operation: :update, set: %{priority: 1}},
        inputs: inputs
      }
    })
  end
end
