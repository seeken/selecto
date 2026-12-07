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
        assert domain.domain_fingerprint == @probe["expected_fingerprint"]
      end
    end
  end
end
