defmodule Selecto.DomainCheckTenantAdviceTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  @fixture Path.expand("fixtures/domain_check/tenant-advice.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  test "a join scope need not be a tenant" do
    example = Enum.find(@fixture["cases"], &(&1["id"] == "declared on join table"))

    doc =
      example["document"]
      |> update_in(["schemas", "links"], &Map.delete(&1, "tenant_field"))
      |> update_in(["schemas", "tags"], &Map.delete(&1, "tenant_field"))

    assert pointers(doc) == [
             "/schemas/links/columns/place",
             "/schemas/other/columns/place",
             "/schemas/tags/columns/site"
           ]

    other = put_in(doc, ["source", "associations", "tags", "through", "source_scope_key"], "id")
    assert pointers(other) == ["/schemas/tags/columns/site"]
  end

  defp pointers(doc) do
    for warning <- Domain.check(doc)["warnings"],
        warning["code"] == @fixture["code"],
        do: warning["pointer"]
  end

  for example <- @fixture["cases"] do
    @example example
    test example["id"] do
      json = Jason.encode!(@example["document"])
      result = Domain.check(json)
      assert result == Domain.check(@example["document"])
      assert result["valid"] == match?({:ok, _}, Domain.load_json(json))
      assert result["valid"] == @example["valid"]

      warnings = Enum.filter(result["warnings"], &(&1["code"] == @fixture["code"]))
      assert Enum.map(warnings, & &1["pointer"]) == @example["pointers"]

      for warning <- warnings do
        assert warning["severity"] == "warning"
        assert warning["path"] == String.split(warning["pointer"], "/", trim: true)
        assert warning["message"] == ~s(At "#{warning["pointer"]}", #{@fixture["reason"]})
        assert warning["suggestion"] == @fixture["suggestion"]
      end
    end
  end
end
