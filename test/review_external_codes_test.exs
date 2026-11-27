defmodule Selecto.ReviewExternalCodesTest do
  use ExUnit.Case, async: false

  alias Selecto.Error

  test "string-key external error maps retain their code and sanitized details" do
    assert %Error{code: "rate_limited", details: %{"public" => "yes"}} =
             Error.normalize(%{
               "code" => "rate_limited",
               "details" => %{"password" => "secret", "public" => "yes"}
             })
  end

  test "a generic adapter normalization cannot erase the driver's specific code" do
    generic = Error.new(:query_error, "generic")

    for reason <- [%{code: "ext_specific"}, %{"code" => "ext_specific"}] do
      assert %Error{code: "ext_specific", type: :query_error} = Error.from_driver(reason, generic)
    end
  end

  test "a specific adapter code wins over the driver code" do
    specific = Error.new(:query_error, "specific", code: "adapter_specific")
    assert Error.from_driver(%{code: "driver_specific"}, specific).code == "adapter_specific"
  end

  test "external string-key codes do not create atoms" do
    Error.normalize(%{"code" => "warmup"})
    Error.from_driver(%{"code" => "warmup"}, Error.new(:query_error, "generic"))
    codes = for i <- 1..1000, do: "review_external_#{i}_#{System.unique_integer([:positive])}"
    count = :erlang.system_info(:atom_count)

    for code <- codes do
      assert Error.normalize(%{"code" => code}).code == code
      assert Error.from_driver(%{"code" => code}, Error.new(:query_error, "generic")).code == code
    end

    assert :erlang.system_info(:atom_count) == count
  end
end
