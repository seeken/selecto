defmodule Selecto.StatisticsAggregatesTest do
  # SEL-112: ordered-set aggregates (WITHIN GROUP), explicit sample/population
  # estimators, bivariate statistics, WIDTH_BUCKET and moments compile to
  # standard PostgreSQL SQL, read only governed fields, and are refused where
  # the adapter has no such SQL.
  use ExUnit.Case, async: true

  alias Selecto.Builder.Statistics

  defp domain do
    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: [:id, :region, :amount, :qty, :score, :status, :secret],
        redact_fields: [:secret],
        columns: %{
          id: %{type: :integer},
          region: %{type: :string},
          amount: %{type: :decimal},
          qty: %{type: :integer},
          score: %{type: :float},
          status: %{type: :string},
          secret: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  # SQL compilation only: the adapter is swapped in after configuring.
  defp selecto(opts \\ []) do
    {:ok, selecto} = Selecto.configure(domain(), nil)

    case Keyword.get(opts, :adapter) do
      nil -> selecto
      adapter -> %{selecto | adapter: adapter}
    end
  end

  defp sql(selector, opts \\ []) do
    {sql, params} =
      opts
      |> selecto()
      |> Selecto.select([selector])
      |> Selecto.group_by(["region"])
      |> Selecto.to_sql()

    {sql |> String.split() |> Enum.join(" "), params}
  end

  describe "ordered-set aggregates" do
    test "percentile_cont with a scalar fraction" do
      {sql, params} = sql({:percentile_cont, 0.9, "amount"})
      assert sql =~ "PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY selecto_root.amount ASC)"
      assert params == []
    end

    test "percentile_cont with an array of fractions casts to float8[]" do
      {sql, _} = sql({:percentile_cont, [0.25, 0.5, 0.75], "amount"})

      assert sql =~
               "PERCENTILE_CONT(CAST(ARRAY[0.25, 0.5, 0.75] AS DOUBLE PRECISION[])) WITHIN GROUP (ORDER BY selecto_root.amount ASC)"
    end

    test "percentile_disc with an explicit descending order" do
      {sql, _} = sql({:percentile_disc, 0.5, {"amount", :desc}})
      assert sql =~ "PERCENTILE_DISC(0.5) WITHIN GROUP (ORDER BY selecto_root.amount DESC)"
    end

    test "integer, Decimal and boundary fractions are accepted" do
      assert elem(sql({:percentile_cont, 0, "amount"}), 0) =~ "PERCENTILE_CONT(0) WITHIN"
      assert elem(sql({:percentile_cont, 1, "amount"}), 0) =~ "PERCENTILE_CONT(1) WITHIN"

      assert elem(sql({:percentile_disc, Decimal.new("0.95"), "amount"}), 0) =~
               "PERCENTILE_DISC(0.95) WITHIN"
    end

    test "median rewrites to PERCENTILE_CONT(0.5)" do
      {sql, _} = sql({:median, "amount"})
      assert sql =~ "PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY selecto_root.amount ASC)"
      refute sql =~ "MEDIAN"
    end

    test "mode() orders its operand" do
      {sql, _} = sql({:mode, "region"})
      assert sql =~ "MODE() WITHIN GROUP (ORDER BY selecto_root.region ASC)"
    end

    test "FILTER follows WITHIN GROUP, as keyword option or filter list" do
      {sql, params} = sql({:percentile_disc, 0.5, "amount", filter: [{"status", "paid"}]})

      assert sql =~
               "PERCENTILE_DISC(0.5) WITHIN GROUP (ORDER BY selecto_root.amount ASC) FILTER (WHERE (( selecto_root.status = $1 )))"

      assert params == ["paid"]

      {sql, params} = sql({:median, "amount", [{"status", "open"}]})
      assert sql =~ "WITHIN GROUP (ORDER BY selecto_root.amount ASC) FILTER (WHERE"
      assert params == ["open"]
    end

    test "DuckDB takes a list literal of fractions" do
      {sql, _} = sql({:percentile_cont, [0.1, 0.9], "amount"}, adapter: SelectoDBDuckDB.Adapter)
      assert sql =~ ~s|PERCENTILE_CONT([0.1, 0.9]) WITHIN GROUP|
    end

    test "fractions outside 0..1 and malformed shapes are refused" do
      for selector <- [
            {:percentile_cont, 1.5, "amount"},
            {:percentile_cont, -0.1, "amount"},
            {:percentile_cont, "0.5", "amount"},
            {:percentile_cont, [], "amount"},
            {:percentile_disc, [0.5, 2], "amount"},
            {:median, nil},
            {:mode, ["a", "b"]}
          ] do
        assert_raise ArgumentError, fn -> selecto() |> Selecto.select([selector]) end
      end
    end
  end

  describe "explicit sample and population estimators" do
    for {function, name} <- [
          stddev_samp: "STDDEV_SAMP",
          stddev_pop: "STDDEV_POP",
          var_samp: "VAR_SAMP",
          var_pop: "VAR_POP"
        ] do
      test "#{function} compiles to #{name}" do
        {sql, _} = sql({unquote(function), "amount"})
        assert sql =~ "#{unquote(name)}(selecto_root.amount)"
      end

      test "#{function} with a filter" do
        {sql, params} = sql({unquote(function), "amount", [{"status", "paid"}]})
        assert sql =~ "#{unquote(name)}(selecto_root.amount) FILTER (WHERE"
        assert params == ["paid"]
      end
    end

    test "explicit estimators need no read clock (they are clock-free)" do
      # sql_function_name/2 requires a read clock for unknown names; the
      # statistical builders do not go through it.
      assert {_sql, []} = sql({:stddev_pop, "score"})
    end

    test "MySQL writes a filtered estimator through its dialect" do
      {sql, params} =
        sql({:var_samp, "amount", filter: [{"status", "paid"}]},
          adapter: SelectoDBMySQL.Adapter
        )

      assert sql =~ "VAR_SAMP("
      assert params == ["paid"]
    end
  end

  describe "bivariate statistics" do
    for {function, name} <- [
          corr: "CORR",
          covar_samp: "COVAR_SAMP",
          covar_pop: "COVAR_POP",
          regr_slope: "REGR_SLOPE",
          regr_intercept: "REGR_INTERCEPT",
          regr_r2: "REGR_R2",
          regr_count: "REGR_COUNT",
          regr_avgx: "REGR_AVGX",
          regr_avgy: "REGR_AVGY",
          regr_sxx: "REGR_SXX",
          regr_syy: "REGR_SYY",
          regr_sxy: "REGR_SXY"
        ] do
      test "#{function}(y, x) compiles to #{name}(y, x)" do
        {sql, _} = sql({unquote(function), "amount", "qty"})
        assert sql =~ "#{unquote(name)}(selecto_root.amount, selecto_root.qty)"
      end
    end

    test "the second operand is an operand, never read as a filter" do
      {sql, params} = sql({:corr, "amount", "qty"})
      refute sql =~ "FILTER"
      refute sql =~ "WHERE"
      assert params == []
    end

    test "a bivariate statistic takes filter: as a keyword option" do
      {sql, params} = sql({:regr_slope, "amount", "qty", filter: [{"region", "west"}]})

      assert sql =~
               "REGR_SLOPE(selecto_root.amount, selecto_root.qty) FILTER (WHERE (( selecto_root.region = $1 )))"

      assert params == ["west"]
    end

    test "operands may be governed expressions" do
      {sql, _} =
        sql(
          {:corr, {:computed_value, ["multiply", ["field", "amount"], ["field", "qty"]]}, "score"}
        )

      assert sql =~ "CORR(((selecto_root.amount * selecto_root.qty)), selecto_root.score)"
    end

    test "a non-keyword fourth element is refused" do
      assert_raise ArgumentError, fn ->
        selecto() |> Selecto.select([{:corr, "amount", "qty", [{"region", "west"}]}])
      end
    end
  end

  describe "width_bucket" do
    test "equal-width buckets" do
      {sql, _} = sql({:width_bucket, "amount", 0, 100, 10})
      assert sql =~ "WIDTH_BUCKET(selecto_root.amount, 0, 100, 10)"
    end

    test "negative and decimal bounds are parenthesized numeric literals" do
      {sql, _} = sql({:width_bucket, "score", -1.5, Decimal.new("2.25"), 4})
      assert sql =~ "WIDTH_BUCKET(selecto_root.score, (-1.5), 2.25, 4)"
    end

    test "field bounds are governed selectors" do
      {sql, _} = sql({:width_bucket, "amount", 0, "qty", 5})
      assert sql =~ "WIDTH_BUCKET(selecto_root.amount, 0, selecto_root.qty, 5)"
    end

    test "explicit thresholds" do
      {sql, _} = sql({:width_bucket, "amount", [0, 10, 50, 100]})
      assert sql =~ "WIDTH_BUCKET(selecto_root.amount, ARRAY[0, 10, 50, 100])"
    end

    test "invalid bucket shapes are refused" do
      for selector <- [
            {:width_bucket, "amount", 0, 100, 0},
            {:width_bucket, "amount", 0, 100, 2.5},
            {:width_bucket, "amount", 5, 5, 3},
            {:width_bucket, "amount", []},
            {:width_bucket, "amount", [10, 5]},
            {:width_bucket, "amount", ["a"]}
          ] do
        assert_raise ArgumentError, fn -> selecto() |> Selecto.select([selector]) end
      end
    end
  end

  describe "skewness and kurtosis" do
    test "PostgreSQL skewness is an exact-power-sum expression guarded for n > 2" do
      {sql, params} = sql({:skewness, "amount"})
      assert sql =~ "CASE WHEN COUNT(selecto_root.amount) > 2 THEN SQRT("

      assert sql =~
               "SUM(CAST(selecto_root.amount AS NUMERIC) * CAST(selecto_root.amount AS NUMERIC) * CAST(selecto_root.amount AS NUMERIC))"

      assert sql =~ "CAST(NULLIF("
      assert sql =~ "AS DOUBLE PRECISION"
      refute sql =~ "SKEWNESS("
      assert params == []
    end

    test "PostgreSQL kurtosis is guarded for n > 3 and uses the fourth power sum" do
      {sql, _} = sql({:kurtosis, "amount"})
      assert sql =~ "CASE WHEN COUNT(selecto_root.amount) > 3 THEN"

      assert sql =~
               "SUM(CAST(selecto_root.amount AS NUMERIC) * CAST(selecto_root.amount AS NUMERIC) * CAST(selecto_root.amount AS NUMERIC) * CAST(selecto_root.amount AS NUMERIC))"

      refute sql =~ "KURTOSIS("
    end

    test "a filter applies to every aggregate of the expression" do
      {sql, params} = sql({:skewness, "amount", filter: [{"status", "paid"}]})
      aggregates = Regex.scan(~r/(COUNT|SUM)\(/, sql) |> length()
      filters = Regex.scan(~r/FILTER \(WHERE/, sql) |> length()
      assert aggregates == filters
      assert Enum.uniq(params) == ["paid"]
      assert length(params) == filters
    end

    test "DuckDB uses its native SKEWNESS and KURTOSIS" do
      {sql, _} = sql({:skewness, "amount"}, adapter: SelectoDBDuckDB.Adapter)

      assert sql =~ ~r/SKEWNESS\("?selecto_root"?\."?amount"?\)/
      refute sql =~ "CASE WHEN"

      {sql, _} =
        sql({:kurtosis, "amount", [{"status", "paid"}]}, adapter: SelectoDBDuckDB.Adapter)

      assert sql =~ ~r/KURTOSIS\("?selecto_root"?\."?amount"?\) FILTER \(WHERE/
    end
  end

  describe "governance" do
    test "operands must be fields of the query" do
      for selector <- [
            {:median, "nope"},
            {:corr, "amount", "nope"},
            {:percentile_cont, 0.5, {"nope", :desc}},
            {:width_bucket, "amount", 0, "nope", 3},
            {:stddev_samp, "secret"}
          ] do
        assert_raise ArgumentError, fn -> selecto() |> Selecto.select([selector]) end
      end
    end

    test "a filter must name fields of the query" do
      assert_raise ArgumentError, fn ->
        selecto() |> Selecto.select([{:corr, "amount", "qty", filter: [{"nope", 1}]}])
      end
    end

    test "SQLite refuses ordered-set, bivariate, moment and width_bucket aggregates" do
      for selector <- [
            {:median, "amount"},
            {:corr, "amount", "qty"},
            {:kurtosis, "amount"},
            {:width_bucket, "amount", 0, 10, 2},
            {:var_pop, "amount"}
          ] do
        query =
          [adapter: SelectoDBSQLite.Adapter]
          |> selecto()
          |> Selecto.select([selector])

        assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(query) end
      end
    end

    test "MySQL refuses ordered-set aggregates but writes explicit estimators" do
      query =
        [adapter: SelectoDBMySQL.Adapter] |> selecto() |> Selecto.select([{:median, "amount"}])

      assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(query) end

      query =
        [adapter: SelectoDBMySQL.Adapter]
        |> selecto()
        |> Selecto.select([{:stddev_pop, "amount"}])

      {sql, _} = Selecto.to_sql(query)
      assert sql =~ "STDDEV_POP("
    end

    test "functions/0 lists every statistical selector head" do
      assert Enum.sort(Statistics.functions()) ==
               Enum.sort(
                 [:percentile_cont, :percentile_disc, :median, :mode] ++
                   [:stddev_samp, :stddev_pop, :var_samp, :var_pop] ++
                   Statistics.bivariate_functions() ++ [:skewness, :kurtosis, :width_bucket]
               )
    end

    test "number_sql/1 refuses non-finite decimals" do
      assert_raise ArgumentError, fn -> Statistics.number_sql(Decimal.new("NaN")) end
      assert_raise ArgumentError, fn -> Statistics.number_sql(Decimal.new("-Infinity")) end
    end
  end
end
