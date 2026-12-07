defmodule Selecto.DomainCheckReviewCasesTest do
  use ExUnit.Case, async: true

  @cases File.read!(Path.join(__DIR__, "fixtures/domain_check_review.json"))
         |> Jason.decode!()
         |> Map.fetch!("cases")
  for probe <- @cases do
    @probe probe
    test "review admission: #{probe["id"]}" do
      document = @probe["document"]

      for input <- [document, Jason.encode!(document)] do
        result = Selecto.Domain.check(input)

        assert result["errors"] |> Enum.map(&Map.take(&1, ~w(code path))) ==
                 @probe["expected_errors"]

        assert result["warnings"] |> Enum.map(&Map.take(&1, ~w(code path))) ==
                 @probe["expected_warnings"]

        assert result["domain"] == @probe["expected_domain"]
        assert result["schema_version"] == @probe["expected_schema_version"]
        assert result["valid"] == (@probe["expected_errors"] == [])
        assert result == Selecto.Domain.check(input)
      end

      loaded = Selecto.Domain.load_json(Jason.encode!(document))
      assert match?({:ok, _}, loaded) == (@probe["expected_errors"] == [])

      if @probe["expected_errors"] == [] do
        {:ok, domain} = loaded
        assert Map.get(domain, :domain_fingerprint) == @probe["expected_fingerprint"]
      end
    end
  end

  test "scalar children retain the independent paired write relationship finding" do
    baseline =
      File.read!(Path.join(__DIR__, "fixtures/domain_check/scalar_relationship.json"))
      |> Jason.decode!()

    for version <- [1, 2], scalar <- [false, 0, [], true] do
      doc =
        baseline
        |> Map.put("schema_version", version)
        |> put_in(["writes", "relationships", "children", "domain"], scalar)

      doc = if version == 2, do: update_in(doc["source"], &Map.delete(&1, "fields")), else: doc

      for input <- [doc, Jason.encode!(doc)] do
        assert Enum.map(Selecto.Domain.check(input)["errors"], &{&1["code"], &1["pointer"]}) == [
                 {"invalid_domain", "/writes/relationships/children"},
                 {"invalid_domain", "/writes/relationships/children/domain"}
               ]
      end

      assert {:error, _} = Selecto.Domain.load_json(Jason.encode!(doc))
    end
  end
end
