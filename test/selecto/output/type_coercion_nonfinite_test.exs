defmodule Selecto.Output.TypeCoercionNonfiniteTest do
  # SEL-111: "NaN", "Infinity" and "-Infinity" never crash coercion. By default
  # they are coercion errors (never a NaN Decimal); under the opt-in scientific
  # profile they are values.
  use ExUnit.Case, async: true

  alias Selecto.Output.TypeCoercion

  @nan_forms ["NaN", "nan", "NAN", " NaN ", :NaN, Decimal.new("NaN")]
  @inf_forms [
    "Infinity",
    "infinity",
    "+Infinity",
    "inf",
    "+inf",
    "INF",
    :inf,
    Decimal.new("Infinity")
  ]
  @neg_inf_forms ["-Infinity", "-infinity", "-inf", "-INF", :"-inf", Decimal.new("-Infinity")]

  @scientific [numeric_profile: :scientific]

  describe "nonfinite/1" do
    test "classifies every text, Postgrex atom and Decimal form" do
      for v <- @nan_forms, do: assert(TypeCoercion.nonfinite(v) == :nan)
      for v <- @inf_forms, do: assert(TypeCoercion.nonfinite(v) == :infinity)
      for v <- @neg_inf_forms, do: assert(TypeCoercion.nonfinite(v) == :neg_infinity)
    end

    test "finite values and other text are not non-finite" do
      for v <- ["1.5", "infinite", "nana", "", 1, 1.5, Decimal.new("2"), nil, :other] do
        assert TypeCoercion.nonfinite(v) == nil
      end
    end
  end

  describe "scientific profile" do
    test "float columns yield Postgrex's :NaN / :inf / :\"-inf\"" do
      for type <- ["double precision", "real", :float] do
        for v <- @nan_forms, do: assert(coerce(v, type) == :NaN)
        for v <- @inf_forms, do: assert(coerce(v, type) == :inf)
        for v <- @neg_inf_forms, do: assert(coerce(v, type) == :"-inf")
      end
    end

    test "decimal columns yield Decimal NaN and infinities" do
      for type <- ["numeric", "decimal", :decimal] do
        for v <- @nan_forms, do: assert(Decimal.nan?(coerce(v, type)))

        for v <- @inf_forms do
          result = coerce(v, type)
          assert Decimal.inf?(result) and Decimal.positive?(result)
        end

        for v <- @neg_inf_forms do
          result = coerce(v, type)
          assert Decimal.inf?(result) and Decimal.negative?(result)
        end
      end
    end

    test "strict strategy does not raise for non-finite values" do
      assert TypeCoercion.coerce_value("NaN", "double precision", :strict, %{}, nil, @scientific) ==
               :NaN

      assert Decimal.inf?(
               TypeCoercion.coerce_value("-Infinity", "numeric", :strict, %{}, nil, @scientific)
             )
    end

    test "finite values and scientific notation still coerce normally" do
      assert coerce("1.5e3", "double precision") == 1500.0
      assert coerce("2", :float) == 2.0
      assert coerce(3, :float) == 3.0
      assert coerce(Decimal.new("1.25"), :float) == 1.25
      assert Decimal.equal?(coerce("1.5E-3", "numeric"), Decimal.new("0.0015"))
      assert coerce(nil, :float) == nil
    end

    test "non-numeric columns are unaffected by the profile" do
      assert coerce("NaN", "text") == "NaN"
      assert coerce("NaN", "integer") == "NaN"

      assert_raise ArgumentError, fn ->
        TypeCoercion.coerce_value("Infinity", "integer", :strict, %{}, nil, @scientific)
      end
    end

    test "batch_coerce passes the profile" do
      assert [:NaN, :inf, 1.0] =
               TypeCoercion.batch_coerce(
                 ["NaN", "Infinity", "1"],
                 [:float, :float, :float],
                 :safe,
                 %{},
                 nil,
                 @scientific
               )
    end

    defp coerce(value, type),
      do: TypeCoercion.coerce_value(value, type, :safe, %{}, nil, @scientific)
  end

  describe "default (exact) profile" do
    test "safe strategy keeps the raw non-finite value, never crashing" do
      for v <- @nan_forms ++ @inf_forms ++ @neg_inf_forms,
          type <- ["double precision", "numeric"] do
        assert TypeCoercion.coerce_value(v, type) == v
      end
    end

    test "a non-finite value never becomes a Decimal NaN or infinity" do
      for v <- ["NaN", "Infinity", "-Infinity", "inf"] do
        refute match?(%Decimal{}, TypeCoercion.coerce_value(v, "numeric"))
      end
    end

    test "strict strategy raises ArgumentError, not a parser crash" do
      for v <- ["NaN", "Infinity", "-Infinity", :NaN, :inf],
          type <- ["double precision", "numeric"] do
        assert_raise ArgumentError, ~r/Cannot coerce/, fn ->
          TypeCoercion.coerce_value(v, type, :strict)
        end
      end
    end

    test "the structs transformer's lenient and preserve strategies keep the raw value" do
      for strategy <- [:lenient, :preserve] do
        assert TypeCoercion.coerce_value("NaN", "double precision", strategy) == "NaN"
        assert TypeCoercion.coerce_value("not a number", "numeric", strategy) == "not a number"
      end
    end

    test "finite values are unchanged by the stricter non-finite handling" do
      assert TypeCoercion.coerce_value("3.5", "double precision") == 3.5
      assert Decimal.equal?(TypeCoercion.coerce_value("3.5", "numeric"), Decimal.new("3.5"))
      assert TypeCoercion.coerce_value(Decimal.new("2.5"), "double precision") == 2.5
    end

    test "an invalid numeric_profile is refused" do
      assert_raise ArgumentError, ~r/numeric_profile/, fn ->
        TypeCoercion.coerce_value("1", :float, :safe, %{}, nil, numeric_profile: :fuzzy)
      end
    end
  end

  describe "structs transformer" do
    defmodule Reading do
      defstruct [:value, :exact]
    end

    test "numeric_profile is an accepted option" do
      for profile <- [:exact, :scientific] do
        assert {:ok, [%Reading{value: 1}]} =
                 Selecto.Output.Transformers.Structs.transform(
                   [[1, nil]],
                   ["value", "exact"],
                   %{},
                   Reading,
                   numeric_profile: profile
                 )
      end
    end

    test "an invalid numeric_profile is an error" do
      assert {:error, _} =
               Selecto.Output.Transformers.Structs.transform(
                 [["1"]],
                 ["value"],
                 %{},
                 Reading,
                 numeric_profile: :bogus
               )
    end
  end
end
