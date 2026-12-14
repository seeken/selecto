defmodule Selecto.TypeSystemFloat8Test do
  # SEL-111: PostgreSQL's float8 math and statistics functions infer :float;
  # functions with an exact NUMERIC result keep :decimal.
  use ExUnit.Case, async: true

  alias Selecto.TypeSystem

  defp selecto do
    %{
      name: "Measurements",
      source: %{
        source_table: "measurements",
        primary_key: :id,
        fields: [:id, :count, :price, :reading, :label],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          count: %{type: :integer},
          price: %{type: :decimal},
          reading: %{type: :float},
          label: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
    |> Selecto.configure!(nil)
  end

  defp infer(expression), do: TypeSystem.infer_type!(selecto(), expression)

  describe "float8-only math functions" do
    for function <- [
          :sin,
          :cos,
          :tan,
          :cot,
          :asin,
          :acos,
          :atan,
          :sind,
          :cosd,
          :sinh,
          :tanh,
          :degrees,
          :radians,
          :cbrt
        ] do
      test "#{function} infers :float for any argument" do
        assert infer({unquote(function), "reading"}) == :float
        assert infer({unquote(function), "price"}) == :float
        assert infer({unquote(function), "count"}) == :float
      end
    end

    test "atan2, pi and random infer :float" do
      assert infer({:atan2, ["reading", "count"]}) == :float
      assert infer({:pi, []}) == :float
      assert infer({:random, []}) == :float
    end
  end

  describe "functions overloaded on numeric and float8" do
    for function <- [:sqrt, :exp, :ln, :log, :log10, :power] do
      test "#{function} infers :float for float8, integer and unknown arguments" do
        assert infer({unquote(function), "reading"}) == :float
        assert infer({unquote(function), "count"}) == :float
        assert infer({unquote(function), {:field, "reading"}}) == :float
        assert infer({unquote(function), 2}) == :float
      end

      test "#{function} keeps :decimal for an exact numeric argument" do
        assert infer({unquote(function), "price"}) == :decimal
        assert infer({unquote(function), {:field, "price"}}) == :decimal
        # A decimal literal is NUMERIC in PostgreSQL.
        assert infer({unquote(function), 2.5}) == :decimal
      end
    end

    test "power with any exact argument resolves the numeric overload" do
      assert infer({:power, ["reading", "count"]}) == :float
      assert infer({:power, ["price", 2]}) == :decimal
    end
  end

  describe "statistical aggregates" do
    for function <- [
          :corr,
          :covar_samp,
          :covar_pop,
          :regr_slope,
          :regr_intercept,
          :regr_r2,
          :regr_avgx,
          :regr_avgy,
          :regr_sxx,
          :regr_syy,
          :regr_sxy
        ] do
      test "#{function}(y, x) infers :float, with or without options" do
        assert infer({unquote(function), "price", "count"}) == :float
        assert infer({unquote(function), "price", "count", filter: [{"label", "a"}]}) == :float
      end
    end

    test "regr_count infers :bigint" do
      assert infer({:regr_count, "price", "count"}) == :bigint
    end

    test "percentile_cont and median infer :float; arrays of fractions infer arrays" do
      assert infer({:percentile_cont, 0.5, "price"}) == :float
      assert infer({:percentile_cont, 0.5, {"price", :desc}, filter: [{"label", "a"}]}) == :float
      assert infer({:percentile_cont, [0.25, 0.75], "price"}) == {:array, :float}
      assert infer({:median, "price"}) == :float
      assert infer({:median, "price", [{"label", "a"}]}) == :float
    end

    test "percentile_disc and mode keep the ordered value's type" do
      assert infer({:percentile_disc, 0.5, "price"}) == :decimal
      assert infer({:percentile_disc, 0.5, {"reading", :desc}}) == :float
      assert infer({:percentile_disc, [0.1, 0.9], "count"}) == {:array, :integer}
      assert infer({:mode, "label"}) == :string
      assert infer({:mode, {"count", :asc}}) == :integer
    end

    test "dispersion estimators follow their input: exact stays :decimal, float8 is :float" do
      for function <- [:stddev, :stddev_samp, :stddev_pop, :variance, :var_samp, :var_pop] do
        assert infer({function, "price"}) == :decimal
        assert infer({function, "count"}) == :decimal
        assert infer({function, "reading"}) == :float
        assert infer({function, "reading", [{"label", "a"}]}) == :float
      end
    end

    test "skewness and kurtosis infer :float; width_bucket infers :integer" do
      assert infer({:skewness, "price"}) == :float
      assert infer({:kurtosis, "price", filter: [{"label", "a"}]}) == :float
      assert infer({:width_bucket, "price", 0, 100, 10}) == :integer
      assert infer({:width_bucket, "price", [0, 10, 100]}) == :integer
    end
  end

  describe "exact functions keep :decimal" do
    test "SUM and AVG of exact input are :decimal; of float8 input, :float" do
      assert infer({:sum, "price"}) == :decimal
      assert infer({:sum, "count"}) == :decimal
      assert infer({:avg, "price"}) == :decimal
      assert infer({:avg, "count"}) == :decimal
      assert infer({:sum, "reading"}) == :float
      assert infer({:avg, "reading", [{"label", "a"}]}) == :float
    end

    test "round, abs and min/max preserve their argument" do
      assert infer({:round, {:field, "price"}}) == :decimal
      assert infer({:abs, {:field, "reading"}}) == :float
      assert infer({:max, {:field, "price"}}) == :decimal
    end

    test "nil selecto still infers without resolving fields" do
      assert {:ok, :float} = TypeSystem.infer_type(nil, {:sin, 1})
      assert {:ok, :float} = TypeSystem.infer_type(nil, {:sqrt, 4})
      assert {:ok, :decimal} = TypeSystem.infer_type(nil, {:sqrt, 4.0})
      assert {:ok, :float} = TypeSystem.infer_type(nil, {:corr, "y", "x"})
    end
  end
end
