defmodule Selecto.DecimalTextTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.Sql.Where
  alias Selecto.DecimalText

  # Its value is 0.12…, but decimal 3.2.0 computes ten to the power of its length.
  defp long_zeros(count),
    do: "0." <> String.duplicate("0", count) <> "123456789012345678e#{count}"

  test "a number is read as a whole" do
    assert DecimalText.parse("12.50") == {:ok, Decimal.new("12.50")}
    assert DecimalText.parse("1e3") == {:ok, Decimal.new("1e3")}
    assert {:ok, _decimal} = DecimalText.parse(long_zeros(1_000))

    for text <- ["", "x", "1.5x", " 1"], do: assert(DecimalText.parse(text) == :error)
  end

  test "equal numbers have one key, whatever their length" do
    nines = String.duplicate("9", 8_191)

    for {first, same, other} <- [
          {"1.0", "1.00", "1.01"},
          {"0.0", "-0", "0.1"},
          {"1e7000", "10e6999", "1e6999"},
          {"1e-7000", "10e-7001", "-1e-7000"},
          {nines, nines <> "0e-1", nines <> "8"}
        ] do
      [first, same, other] =
        for text <- [first, same, other] do
          {decimal, ""} = Decimal.parse(text, max_digits: :infinity, max_exponent: :infinity)
          DecimalText.key(decimal)
        end

      assert {:ok, _key} = first
      assert same == first
      refute other == first
    end

    assert DecimalText.key(Decimal.new("NaN")) == {:ok, "NaN"}
  end

  test "a number with more digits than a text may have is not compared" do
    for decimal <- [
          Decimal.new(Integer.pow(10, 8_192)),
          Decimal.new(1, 1, 8_193),
          Decimal.new(1, 1, -1_000_000_000)
        ] do
      assert DecimalText.key(decimal) == :error
      assert DecimalText.normalize(decimal) == :error
    end
  end

  test "a text that is long or has a huge exponent is none" do
    refused = [
      long_zeros(10_000),
      String.duplicate("0", 10_000),
      "1e1000000000",
      "1e-1000000000",
      String.duplicate("9", 5_000)
    ]

    for text <- refused do
      assert DecimalText.parse(text) == :error
      assert DecimalText.parse(text, max_digits: 4_096, max_exponent: 4_096) == :error

      for type <- [:decimal, :float] do
        error = catch_error(Where.typed_value(type, text))
        assert Exception.message(error) =~ "Filter value is not a number"
      end
    end
  end
end
