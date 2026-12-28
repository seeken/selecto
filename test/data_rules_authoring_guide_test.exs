defmodule Selecto.DataRulesAuthoringGuideTest do
  use ExUnit.Case, async: true
  alias Selecto.Rule.{Contract, Evaluator}
  @fixture Path.expand("fixtures/rules_shape/authoring-guide.cases.json", __DIR__)
  @scenarios Jason.decode!(File.read!(@fixture))["cases"]

  test "the guide contains all fifteen scenarios" do
    assert length(@scenarios) == 15
  end

  for scenario <- @scenarios do
    @scenario scenario
    test "guide #{scenario["id"]}: #{scenario["title"]}" do
      domain = Map.delete(@scenario["domain"], "schema_version")
      assert {:ok, normalized, _} = Selecto.Domain.validate_runtime(domain)
      assert {:ok, contract} = Contract.compile_normalized(normalized)

      for c <- @scenario["cases"] do
        opts =
          for key <- ~w(operation action authoritative_stage),
              Map.has_key?(c, key),
              do: {String.to_existing_atom(key), c[key]}

        result = Evaluator.evaluate(contract, c["stage"], c["subject"], opts)
        result = result |> Map.from_struct() |> Jason.encode!() |> Jason.decode!()
        expected = c["expected"]
        assert result["schema"] == "selecto.rule_evaluation_result.v1"
        assert result["disposition"] == expected["disposition"], c["id"]

        if outcome = expected["outcome"] do
          matches =
            Enum.filter(
              result["outcomes"],
              &(&1["code"] == outcome["code"] and &1["path"] == outcome["path"])
            )

          assert [actual] = matches
          assert Map.take(actual, Map.keys(outcome)) == outcome
        end

        if obligation = expected["obligation"] do
          assert [actual] = result["obligations"]
          assert Map.take(actual, Map.keys(obligation)) == obligation
        end

        if Map.has_key?(c, "values"), do: assert(result["values"] == c["values"])
      end
    end
  end

  test "Domain v3 column rules load, lower, and evaluate identically" do
    v3 = %{
      "schema_version" => 3,
      "name" => "positive_quantity",
      "source" => %{
        "source_table" => "guide_01",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "quantity" => %{
            "type" => "integer",
            "write" => ["insert"],
            "rules" => [%{"gt" => 0, "message" => "Quantity must be greater than zero."}]
          }
        }
      },
      "writes" => %{"insert" => %{}}
    }

    assert {:ok, compiled} = Selecto.Domain.load_json(Jason.encode!(v3))
    assert {:ok, contract} = Contract.compile(compiled)

    assert %{disposition: :passed} =
             Evaluator.evaluate(contract, :candidate, %{quantity: 1}, operation: :insert)

    assert %{disposition: :failed, outcomes: [%{code: :numeric_bound}]} =
             Evaluator.evaluate(contract, :candidate, %{quantity: 0}, operation: :insert)
  end
end
