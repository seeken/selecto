defmodule Selecto.WindowExtensionsTest do
  # SEL-112: GROUPS frames, frame EXCLUDE, IGNORE/RESPECT NULLS, expression
  # arguments, FILTER on window aggregates, bivariate window aggregates, named
  # WINDOW clauses and QUALIFY.
  use ExUnit.Case, async: true

  alias Selecto.Window
  alias Selecto.Window.{Frame, Named}

  defp domain do
    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: [:id, :region, :amount, :qty, :status, :day, :created_at, :secret],
        redact_fields: [:secret],
        columns: %{
          id: %{type: :integer},
          region: %{type: :string},
          amount: %{type: :decimal},
          qty: %{type: :integer},
          status: %{type: :string},
          day: %{type: :integer},
          created_at: %{type: :utc_datetime},
          secret: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp selecto(adapter \\ nil) do
    {:ok, selecto} = Selecto.configure(domain(), nil)
    selecto = Selecto.select(selecto, ["id"])
    if adapter, do: %{selecto | adapter: adapter}, else: selecto
  end

  defp to_sql(query) do
    {sql, params} = Selecto.to_sql(query)
    {sql |> String.split() |> Enum.join(" "), params}
  end

  describe "GROUPS frames and EXCLUDE" do
    test "GROUPS BETWEEN offsets" do
      {sql, _} =
        selecto()
        |> Selecto.window_function(:sum, ["amount"],
          over: [order_by: ["day"], frame: {:groups, {:preceding, 1}, {:following, 1}}],
          as: "g"
        )
        |> to_sql()

      assert sql =~
               ~s|SUM(selecto_root.amount) OVER (ORDER BY selecto_root.day ASC GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS "g"|
    end

    for {exclusion, text} <- [
          current_row: "EXCLUDE CURRENT ROW",
          group: "EXCLUDE GROUP",
          ties: "EXCLUDE TIES",
          no_others: "EXCLUDE NO OTHERS"
        ] do
      test "frame option exclude: #{inspect(exclusion)} writes #{text}" do
        {sql, _} =
          selecto()
          |> Selecto.window_function(:avg, ["amount"],
            over: [
              order_by: ["day"],
              frame:
                {:rows, :unbounded_preceding, :unbounded_following, exclude: unquote(exclusion)}
            ],
            as: "x"
          )
          |> to_sql()

        assert sql =~
                 "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING #{unquote(text)})"
      end
    end

    test "exclude may be given in over: or as a bare fourth frame element" do
      frame = Window.parse_frame_public({:range, :unbounded_preceding, :current_row, :ties})
      assert %Frame{type: :range, exclude: :ties} = frame

      [spec] =
        selecto()
        |> Selecto.window_function(:sum, ["amount"],
          over: [order_by: ["day"], frame: {:groups, :current_row, :current_row}, exclude: :group]
        )
        |> then(& &1.set.window_functions)

      assert %Frame{type: :groups, exclude: :group} = spec.frame
    end

    test "RANGE interval frames keep working with EXCLUDE" do
      {sql, _} =
        selecto()
        |> Selecto.window_function(:sum, ["amount"],
          over: [
            order_by: ["created_at"],
            frame:
              {:range, {:interval, "1 hour", :preceding}, {:interval, "1 hour", :following},
               exclude: :current_row}
          ]
        )
        |> to_sql()

      assert sql =~
               "RANGE BETWEEN INTERVAL '1 hour' PRECEDING AND INTERVAL '1 hour' FOLLOWING EXCLUDE CURRENT ROW"
    end

    test "malformed frames are refused" do
      for over <- [
            [frame: {:groups, :unbounded_preceding, :current_row}],
            [order_by: ["day"], frame: {:groups, {:interval, "1 day", :preceding}, :current_row}],
            [order_by: ["day"], frame: {:rows, {:interval, "1 day"}, :current_row}],
            [order_by: ["day"], frame: {:rows, :unbounded_following, :current_row}],
            [order_by: ["day"], frame: {:rows, :current_row, :unbounded_preceding}],
            [order_by: ["day"], frame: {:rows, :current_row, :current_row, exclude: :everything}],
            [order_by: ["day"], frame: {:rows, :current_row, :current_row, bogus: 1}],
            [order_by: ["day"], exclude: :ties],
            [
              order_by: ["day"],
              frame: {:rows, :current_row, :current_row, exclude: :ties},
              exclude: :group
            ],
            [order_by: ["day"], frame: {:cells, :current_row, :current_row}]
          ] do
        assert_raise ArgumentError, fn ->
          Selecto.window_function(selecto(), :sum, ["amount"], over: over)
        end
      end
    end

    test "MySQL refuses GROUPS and EXCLUDE" do
      for frame <- [
            {:groups, :current_row, :current_row},
            {:rows, :current_row, :current_row, exclude: :ties}
          ] do
        query =
          SelectoDBMySQL.Adapter
          |> selecto()
          |> Selecto.window_function(:sum, ["amount"], over: [order_by: ["day"], frame: frame])

        assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(query) end
      end
    end
  end

  describe "IGNORE NULLS / RESPECT NULLS" do
    for function <- [:lag, :lead, :first_value, :last_value] do
      test "#{function} with nulls: :ignore" do
        {sql, _} =
          selecto()
          |> Selecto.window_function(unquote(function), ["amount"],
            over: [order_by: ["day"]],
            nulls: :ignore,
            as: "v"
          )
          |> to_sql()

        name = unquote(function) |> Atom.to_string() |> String.upcase()
        assert sql =~ "#{name}(selecto_root.amount) IGNORE NULLS OVER (ORDER BY"
      end
    end

    test "nth_value and lag with offset and default keep their arguments" do
      {sql, params} =
        selecto()
        |> Selecto.window_function(:nth_value, ["amount", 2],
          over: [order_by: ["day"]],
          nulls: :respect
        )
        |> Selecto.window_function(:lag, ["amount", 2, 0],
          over: [order_by: ["day"]],
          ignore_nulls: true
        )
        |> to_sql()

      assert sql =~ "NTH_VALUE(selecto_root.amount, $1) RESPECT NULLS OVER"
      assert sql =~ "LAG(selecto_root.amount, $2, $3) IGNORE NULLS OVER"
      assert params == [2, 2, 0]
    end

    test "DuckDB writes the null treatment inside the call" do
      {sql, _} =
        SelectoDBDuckDB.Adapter
        |> selecto()
        |> Selecto.window_function(:first_value, ["amount"],
          over: [order_by: ["day"]],
          nulls: :ignore
        )
        |> to_sql()

      assert sql =~ ~r/FIRST_VALUE\([^)]*amount[^)]* IGNORE NULLS\) OVER/
    end

    test "null treatment on a non-value function, or a bad value, is refused" do
      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :sum, ["amount"], over: [], nulls: :ignore)
      end

      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :lag, ["amount"], over: [], nulls: :skip)
      end
    end

    test "SQLite refuses IGNORE NULLS" do
      query =
        SelectoDBSQLite.Adapter
        |> selecto()
        |> Selecto.window_function(:lag, ["amount"], over: [order_by: ["day"]], nulls: :ignore)

      assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(query) end
    end
  end

  describe "expression arguments and FILTER" do
    test "SUM(x * y) OVER through a governed computed value" do
      {sql, _} =
        selecto()
        |> Selecto.window_function(
          :sum,
          [{:computed_value, ["multiply", ["field", "amount"], ["field", "qty"]]}],
          over: [partition_by: ["region"]],
          as: "revenue"
        )
        |> to_sql()

      assert sql =~
               ~s|SUM(((selecto_root.amount * selecto_root.qty))) OVER (PARTITION BY selecto_root.region) AS "revenue"|
    end

    test "other governed selectors (coalesce) are window arguments" do
      {sql, _} =
        selecto()
        |> Selecto.window_function(:max, [{:coalesce, ["amount", "qty"]}],
          over: [order_by: ["day"]]
        )
        |> to_sql()

      assert sql =~ "MAX(coalesce( selecto_root.amount, selecto_root.qty )) OVER"
    end

    test "SQL text anywhere in a window argument is refused" do
      for arg <- [
            {:raw_sql, "1"},
            {:coalesce, [{:raw_sql, "secret"}, "amount"]},
            {:custom_sql, "x", %{}}
          ] do
        assert_raise ArgumentError, fn ->
          Selecto.window_function(selecto(), :sum, [arg], over: [])
        end
      end
    end

    test "an expression argument must read governed fields" do
      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :sum, [{:coalesce, ["nope", "amount"]}], over: [])
      end

      assert_raise ArgumentError, fn ->
        Selecto.window_function(
          selecto(),
          :sum,
          [{:computed_value, ["multiply", ["field", "secret"], ["field", "qty"]]}],
          over: []
        )
      end
    end

    test "FILTER (WHERE ...) on window aggregates" do
      {sql, params} =
        selecto()
        |> Selecto.window_function(:sum, ["amount"],
          over: [partition_by: ["region"]],
          filter: [{"status", "paid"}],
          as: "paid_total"
        )
        |> Selecto.window_function(:count, ["*"],
          over: [partition_by: ["region"]],
          filter: [{"qty", {:>, 1}}],
          as: "multi"
        )
        |> to_sql()

      assert sql =~
               ~s|SUM(selecto_root.amount) FILTER (WHERE (( selecto_root.status = $1 ))) OVER (PARTITION BY selecto_root.region) AS "paid_total"|

      assert sql =~ ~s|COUNT(*) FILTER (WHERE (( selecto_root.qty > $2 ))) OVER|
      assert params == ["paid", 1]
    end

    test "explicit estimators are window aggregates" do
      {sql, _} =
        selecto()
        |> Selecto.window_function(:stddev_pop, ["amount"], over: [partition_by: ["region"]])
        |> Selecto.window_function(:var_samp, ["amount"], over: [partition_by: ["region"]])
        |> to_sql()

      assert sql =~ "STDDEV_POP(selecto_root.amount) OVER"
      assert sql =~ "VAR_SAMP(selecto_root.amount) OVER"
    end

    test "bivariate window aggregates take (y, x) and a filter" do
      {sql, params} =
        selecto()
        |> Selecto.window_function(:regr_slope, ["amount", "qty"],
          over: [partition_by: ["region"]],
          filter: [{"status", "paid"}],
          as: "slope"
        )
        |> to_sql()

      assert sql =~
               ~s|REGR_SLOPE(selecto_root.amount, selecto_root.qty) FILTER (WHERE (( selecto_root.status = $1 ))) OVER (PARTITION BY selecto_root.region) AS "slope"|

      assert params == ["paid"]

      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :corr, ["amount"], over: [])
      end
    end

    test "MySQL moves a window FILTER into CASE arguments" do
      {sql, params} =
        SelectoDBMySQL.Adapter
        |> selecto()
        |> Selecto.window_function(:count, ["*"],
          over: [partition_by: ["region"]],
          filter: [{"status", "paid"}]
        )
        |> to_sql()

      assert sql =~ "COUNT(CASE WHEN"
      assert sql =~ "THEN 1 END) OVER"
      refute sql =~ "FILTER"
      assert params == ["paid"]
    end

    test "FILTER on a non-aggregate window function is refused" do
      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :row_number, [], over: [], filter: [{"status", "x"}])
      end
    end

    test "an unknown window function is refused as it is added" do
      assert_raise ArgumentError, fn ->
        Selecto.window_function(selecto(), :median, ["amount"], over: [])
      end
    end
  end

  describe "named windows" do
    test "WINDOW clause, OVER name and OVER (name ...)" do
      {sql, _} =
        selecto()
        |> Selecto.window(:by_region, partition_by: ["region"])
        |> Selecto.window(:ranked, window: :by_region, order_by: [{"amount", :desc}])
        |> Selecto.window_function(:rank, over: :ranked, as: "r")
        |> Selecto.window_function(:sum, ["amount"],
          over: [
            window: "by_region",
            order_by: ["day"],
            frame: {:rows, :unbounded_preceding, :current_row}
          ],
          as: "running"
        )
        |> to_sql()

      assert sql =~ ~s|RANK() OVER "ranked" AS "r"|

      assert sql =~
               ~s|SUM(selecto_root.amount) OVER ("by_region" ORDER BY selecto_root.day ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS "running"|

      assert sql =~
               ~s|WINDOW "by_region" AS (PARTITION BY selecto_root.region), "ranked" AS ("by_region" ORDER BY selecto_root.amount DESC)|

      # The WINDOW clause sits after FROM/WHERE/GROUP BY and before ORDER BY.
      {sql, _} =
        selecto()
        |> Selecto.window(:w, partition_by: ["region"])
        |> Selecto.window_function(:row_number, over: :w)
        |> Selecto.filter([{"status", "paid"}])
        |> Selecto.order_by(["id"])
        |> to_sql()

      assert sql =~ ~r/where .* WINDOW "w" AS \(PARTITION BY selecto_root.region\) order by/
    end

    test "a named window stores its normalized spec" do
      query =
        Selecto.window(selecto(), "w",
          order_by: ["day"],
          frame: {:groups, {:preceding, 2}, :current_row, exclude: :current_row}
        )

      assert [
               %Named{
                 name: "w",
                 order_by: [{"day", :asc}],
                 frame: %Frame{type: :groups, exclude: :current_row}
               }
             ] =
               query.set.named_windows
    end

    test "SQL's copy rules are enforced" do
      base = Selecto.window(selecto(), :ordered, order_by: ["day"])

      framed =
        Selecto.window(selecto(), :framed,
          order_by: ["day"],
          frame: {:rows, :current_row, :current_row}
        )

      # A copy cannot set PARTITION BY.
      assert_raise ArgumentError, fn ->
        Selecto.window_function(base, :row_number,
          over: [window: :ordered, partition_by: ["region"]]
        )
      end

      assert_raise ArgumentError, fn ->
        Selecto.window(base, :again, window: :ordered, partition_by: ["region"])
      end

      # A copy cannot re-order an ordered window.
      query =
        Selecto.window_function(base, :row_number, over: [window: :ordered, order_by: ["id"]])

      assert_raise ArgumentError, fn -> Selecto.to_sql(query) end

      # A framed window can only be referred to by name.
      query =
        Selecto.window_function(framed, :sum, ["amount"],
          over: [window: :framed, frame: {:rows, :unbounded_preceding, :current_row}]
        )

      assert_raise ArgumentError, fn -> Selecto.to_sql(query) end

      {sql, _} = framed |> Selecto.window_function(:sum, ["amount"], over: :framed) |> to_sql()
      assert sql =~ ~s|SUM(selecto_root.amount) OVER "framed"|

      # GROUPS through a named window needs that window's order.
      {sql, _} =
        base
        |> Selecto.window_function(:sum, ["amount"],
          over: [window: :ordered, frame: {:groups, {:preceding, 1}, :current_row}]
        )
        |> to_sql()

      assert sql =~ ~s|OVER ("ordered" GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW)|
    end

    test "names, duplicates and references are validated" do
      assert_raise ArgumentError, fn -> Selecto.window(selecto(), "bad name", []) end
      assert_raise ArgumentError, fn -> Selecto.window(selecto(), ~s|w"; drop|, []) end

      assert_raise ArgumentError, fn ->
        selecto() |> Selecto.window(:w, []) |> Selecto.window(:w, [])
      end

      assert_raise ArgumentError, fn -> Selecto.window(selecto(), :w2, window: :missing) end
      assert_raise ArgumentError, fn -> Selecto.window(selecto(), :w, partition_by: ["nope"]) end
      assert_raise ArgumentError, fn -> Selecto.window(selecto(), :w, order_by: ["secret"]) end

      query = Selecto.window_function(selecto(), :row_number, over: :undefined)
      assert_raise Selecto.Error, fn -> Selecto.to_sql(query) end
    end
  end

  describe "QUALIFY" do
    defp ranked(adapter \\ nil) do
      adapter
      |> selecto()
      |> Selecto.select(["region"])
      |> Selecto.window_function(:row_number,
        over: [partition_by: ["region"], order_by: [{"amount", :desc}]],
        as: "rn"
      )
    end

    test "PostgreSQL filters a derived table on the window alias" do
      {sql, params} = ranked() |> Selecto.qualify([{"rn", {:<=, 3}}]) |> to_sql()

      assert sql =~
               ~r/^select \* from \( select selecto_root.id, selecto_root.region, ROW_NUMBER\(\)/

      assert sql =~ ~s|) as selecto_qualify where "rn" <= $1|
      assert params == [3]
    end

    test "every predicate form" do
      {sql, params} =
        ranked()
        |> Selecto.qualify([
          {"rn", 1},
          {"rn", {"!=", 4}},
          {"rn", {:between, 1, 9}},
          {"rn", {:in, [1, 2]}},
          {"rn", [5, 6]},
          {"rn", :not_null},
          {:or, [{"rn", {:>, 7}}, {"rn", :null}]},
          {:not, {"rn", {:>=, 99}}}
        ])
        |> to_sql()

      assert sql =~
               ~s|where "rn" = $1 AND "rn" <> $2 AND ("rn" BETWEEN $3 AND $4) AND "rn" IN ($5, $6) AND "rn" IN ($7, $8) AND "rn" IS NOT NULL AND ("rn" > $9 OR "rn" IS NULL) AND NOT ("rn" >= $10)|

      assert params == [1, 4, 1, 9, 1, 2, 5, 6, 7, 99]
    end

    test "successive qualify calls are ANDed" do
      {sql, _} =
        ranked()
        |> Selecto.qualify({"rn", {:>, 1}})
        |> Selecto.qualify({"rn", {:<, 5}})
        |> to_sql()

      assert sql =~ ~s|where "rn" > $1 AND "rn" < $2|
    end

    test "ordering and pagination apply outside the derived table" do
      {sql, params} =
        ranked()
        |> Selecto.qualify([{"rn", {:<=, 2}}])
        |> Selecto.order_by([{"region", :desc}, "rn"])
        |> Selecto.limit(10)
        |> Selecto.offset(5)
        |> to_sql()

      [inner, outer] = String.split(sql, ") as selecto_qualify")
      refute inner =~ "order by"
      refute inner =~ "limit"
      assert outer =~ ~s|order by 2 desc, "rn" asc nulls first|
      assert outer =~ "limit 10"
      assert outer =~ "offset 5"
      assert params == [2]
    end

    test "an order_by outside the selected columns and window aliases is refused" do
      query = ranked() |> Selecto.qualify([{"rn", 1}]) |> Selecto.order_by(["day"])
      assert_raise Selecto.Error, fn -> Selecto.to_sql(query) end
    end

    test "named windows go inside the derived table" do
      {sql, _} =
        selecto()
        |> Selecto.window(:w, partition_by: ["region"], order_by: ["day"])
        |> Selecto.window_function(:row_number, over: :w, as: "rn")
        |> Selecto.qualify([{"rn", 1}])
        |> to_sql()

      assert sql =~
               ~s|WINDOW "w" AS (PARTITION BY selecto_root.region ORDER BY selecto_root.day ASC) ) as selecto_qualify where "rn" = $1|
    end

    test "DuckDB writes a native QUALIFY after WINDOW and before ORDER BY" do
      {sql, params} =
        SelectoDBDuckDB.Adapter
        |> ranked()
        |> Selecto.qualify([{"rn", {:<=, 3}}])
        |> Selecto.order_by(["id"])
        |> to_sql()

      refute sql =~ "selecto_qualify"
      assert sql =~ ~r/qualify "rn" <= \$1 order by/
      assert params == [3]
    end

    test "a qualify filter must name a window alias" do
      query = ranked() |> Selecto.qualify([{"region", "west"}])
      assert_raise Selecto.Error, fn -> Selecto.to_sql(query) end
    end

    test "malformed qualify filters are refused as they are added" do
      for filter <- [
            {"rn", {:like, "x"}},
            {"rn", {:in, []}},
            {"rn", {"~", 1}},
            42,
            {"rn", {1, 2, 3}}
          ] do
        assert_raise ArgumentError, fn -> Selecto.qualify(ranked(), [filter]) end
      end
    end
  end
end
