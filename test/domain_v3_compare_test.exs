defmodule Selecto.DomainV3CompareTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Check, Compare, Decode}

  @read fn name ->
    Path.expand("fixtures/domain-v3/#{name}", __DIR__) |> File.read!() |> Decode.decode!()
  end
  @changes @read.("changes.cases.json")
  @domains @read.("domain.cases.json")

  for entry <- @changes["cases"] do
    @entry entry
    test "changes/#{entry["id"]}" do
      older = Decode.merge_patch(@changes["base"], @entry["from"] || %{})
      newer = Decode.merge_patch(older, @entry["to"])
      assert Check.check(older) == []
      assert Check.check(newer) == []

      assert Enum.map(Compare.compare(older, newer), fn difference ->
               %{
                 "kind" => to_string(difference.kind),
                 "change" => to_string(difference.change),
                 "pointer" => difference.pointer
               }
             end) == @entry["changes"]
    end
  end

  test "no difference between two accepted domains is passed over" do
    base = @domains["base"]

    for entry <- @domains["accepted"] do
      other = Decode.merge_patch(base, entry["change"])
      alike? = Decode.json_equal?(base, other)
      assert Compare.compare(base, other) == [] == alike?, entry["id"]
      assert Compare.compare(other, base) == [] == alike?, entry["id"]
      assert Compare.compare(other, other) == []
    end
  end
end
