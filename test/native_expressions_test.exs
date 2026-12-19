defmodule Selecto.NativeExpressionsTest do
  @moduledoc """
  Shapes and refusals of the native expressions. Each database's rows are
  compared with hand-written SQL in its adapter repository.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr

  @columns %{
    id: :integer,
    total: :decimal,
    kind: :string,
    placed_at: :naive_datetime,
    paid_at: :utc_datetime,
    due_on: :date,
    doc: :json,
    secret: :string
  }

  defp query(adapter \\ SelectoDBPostgreSQL.Adapter, opts \\ []) do
    Selecto.configure!(
      %{
        name: "Sales",
        source: %{
          source_table: "sales",
          primary_key: :id,
          fields: Map.keys(@columns),
          redact_fields: [:secret],
          columns: Map.new(@columns, fn {name, type} -> {name, %{type: type}} end),
          associations: %{
            lines: %{queryable: :lines, field: :lines, owner_key: :id, related_key: :sale_id}
          }
        },
        schemas: %{
          lines: %{
            source_table: "lines",
            primary_key: :id,
            fields: [:id, :sale_id, :qty],
            redact_fields: [],
            columns: Map.new([:id, :sale_id, :qty], &{&1, %{type: :integer}}),
            associations: %{}
          }
        },
        joins: %{lines: %{type: :left}}
      },
      Selecto.Runtime.Context.new(adapter, :compile_only),
      opts
    )
  end

  defp sql(query) do
    {sql, params} = Selecto.to_sql(query)
    {sql |> String.replace(~r/\s+/, " ") |> String.trim(), params}
  end

  defp select_sql(selector), do: query() |> Selecto.select([selector]) |> sql()

  defp filter_sql(filter),
    do: query() |> Selecto.select(["id"]) |> Selecto.filter(filter) |> sql()

  describe "date_trunc" do
    test "compiles in select, group, order and filter with a bound value" do
      month = Expr.date_trunc(:month, "placed_at")

      {sql, params} =
        query()
        |> Selecto.select([month, Expr.sum("total")])
        |> Selecto.filter(Expr.gte(month, ~N[2026-01-01 00:00:00]))
        |> Selecto.group_by([month])
        |> Selecto.order_by([Expr.desc(month)])
        |> sql()

      assert length(String.split(String.downcase(sql), "date_trunc('month'")) >= 3
      assert sql =~ ~r/group by/i
      assert params == [~N[2026-01-01 00:00:00]]
    end

    test "keeps the input's type" do
      for {field, type} <- [placed_at: :naive_datetime, paid_at: :utc_datetime] do
        assert {:ok, ^type} =
                 Selecto.TypeSystem.infer_type(query(), Expr.date_trunc(:day, to_string(field)))
      end
    end

    test "refuses unknown units, other types, withheld fields and a zone on a naive value" do
      for {selector, message} <- [
            {Expr.date_trunc(:century, "placed_at"), ~r/invalid datetime part/},
            {Expr.date_trunc("day'); DROP TABLE sales; --", "placed_at"),
             ~r/invalid datetime part/},
            {Expr.date_trunc(:day, "total"), ~r/requires a date or timestamp/},
            {Expr.date_trunc(:day, "secret"), ~r/'secret' not found/},
            {Expr.date_trunc(:day, "placed_at", timezone: "Asia/Tokyo"), ~r/only for an instant/},
            {Expr.date_trunc(:day, "paid_at", timezone: "x' OR 1=1 --"), ~r/not a zone name/}
          ] do
        assert_refused(message, fn -> select_sql(selector) end)
        assert_refused(message, fn -> filter_sql(Expr.gte(selector, ~N[2026-01-01 00:00:00])) end)
      end
    end

    test "SQLite refuses it" do
      assert_refused(~r/not supported by the sqlite/, fn ->
        SelectoDBSQLite.Adapter
        |> query()
        |> Selecto.select([Expr.date_trunc(:day, "placed_at")])
        |> sql()
      end)
    end
  end

  test "stddev and variance name the sample estimators on MySQL and MariaDB" do
    for adapter <- [SelectoDBMySQL.Adapter, SelectoDBMariaDB.Adapter] do
      {sql, []} =
        adapter
        |> query()
        |> Selecto.select([Expr.stddev("total"), Expr.variance("total")])
        |> Selecto.window_function(:stddev, ["total"], over: [partition_by: ["kind"]], as: "s")
        |> sql()

      sql = String.downcase(sql)
      assert length(String.split(sql, "stddev_samp(")) == 3
      assert sql =~ "var_samp("
    end

    for {helper, name} <- [
          stddev_samp: "stddev_samp",
          stddev_pop: "stddev_pop",
          var_samp: "var_samp",
          var_pop: "var_pop"
        ] do
      {sql, []} = select_sql(apply(Expr, helper, ["total"]))
      assert String.downcase(sql) =~ name <> "("
    end
  end

  describe "ANY and ALL" do
    test "take a field or an expression on the left" do
      {sql, []} = filter_sql(Expr.compare_any(:gt, "total", Selecto.select(query(), ["total"])))
      assert sql =~ ~r/> any \(/i

      {sql, _} =
        filter_sql(
          Expr.compare_all(:ne, Expr.coalesce(["total", "id"]), Selecto.select(query(), ["id"]))
        )

      assert sql =~ ~r/coalesce\(.*\) (<>|!=) all \(/i
    end

    test "refuse a query of other than one column, and SQLite" do
      two = Selecto.select(query(), ["id", "total"])

      assert_refused(~r/exactly one column/, fn ->
        filter_sql(Expr.compare_any(:gt, "total", two))
      end)

      lite = query(SelectoDBSQLite.Adapter) |> Selecto.select(["id"])

      assert_refused(~r/not supported by the sqlite/, fn ->
        lite |> Selecto.filter(Expr.compare_all(:gt, "id", lite)) |> sql()
      end)
    end
  end

  test "a JSON path filter works in filter/2, and json_filter qualifies its column" do
    path = Expr.json_path_exists("doc", "$.a.b")

    for query <- [
          query() |> Selecto.select(["id"]) |> Selecto.filter(path),
          query() |> Selecto.select(["id"]) |> Selecto.json_filter(path)
        ] do
      {sql, _params} = sql(query)
      assert sql =~ ~r/"?selecto_root"?\."?doc"?/
    end
  end

  describe "computed values" do
    test "nest arithmetic, casts and nullif, and filter" do
      {sql, params} = filter_sql(Expr.gt(Expr.multiply("total", 2), 60))
      assert sql =~ "*"
      assert 60 in params

      {sql, _params} =
        select_sql(Expr.divide("total", Expr.nullif("id", {:literal, 0})))

      assert sql =~ ~r/nullif\(/i
      assert {cast, _params} = select_sql(Expr.cast("id", :string))
      assert cast =~ ~r/cast\(/i
    end

    test "keep the type of an Elixir literal, whatever its text looks like" do
      for {value, literal} <- [
            {"00701", ["literal", "00701", "string"]},
            {"701.50", ["literal", "701.50", "string"]},
            {701, ["literal", 701, "integer"]},
            {7.5, ["literal", 7.5, "decimal"]},
            {Decimal.new("1.50"), ["literal", "1.50", "decimal"]},
            {Decimal.new("1e20"), ["literal", "100000000000000000000", "decimal"]},
            {true, ["literal", true, "boolean"]}
          ] do
        value = Expr.lit(value)

        assert Expr.cast(value, :string) == {:computed_value, ["cast", literal, "string"]}

        for {name, nested} <- [
              {"coalesce", Expr.coalesce(["kind", value])},
              {"nullif", Expr.nullif("kind", value)}
            ] do
          assert Expr.cast(nested, :string) ==
                   {:computed_value, ["cast", [name, ["field", "kind"], literal], "string"]}
        end

        assert {_sql, [_param | _]} = select_sql(Expr.cast(value, :string))
      end

      # Alone, or in a plain function, a decimal is a literal of that type as well.
      for selector <- [Decimal.new("2"), Expr.lit(Decimal.new("2"))] do
        assert {sql, ["2"]} = select_sql(selector)
        assert sql =~ ~r/cast\(.* as .*from \S+ selecto_root/is
        assert {sql, ["2"]} = select_sql(Expr.coalesce(["total", selector]))
        assert sql =~ ~r/coalesce\(.*cast\(/is
      end

      # The portable form keeps its own rule for a literal without a type.
      assert {:ok, ["coalesce", ["literal", "00701", "integer"], _other]} =
               Selecto.Domain.Contract.ComputedValues.normalize([
                 "coalesce",
                 ["literal", "00701"],
                 ["literal", "701"]
               ])
    end

    test "refuse unknown operations and withheld fields without a MatchError" do
      for {selector, message} <- [
            {{:computed_value, ["power", ["field", "total"], 2]}, ~r/invalid computed value/},
            {{:computed_value, :nonsense}, ~r/invalid computed value/},
            {Expr.cast("secret", :string), ~r/'secret' not found/}
          ] do
        assert_refused(message, fn -> select_sql(selector) end)
      end
    end

    test "strict mode refuses SQL text inside an expression" do
      strict = query(SelectoDBPostgreSQL.Adapter, mode: :strict) |> Selecto.select(["id"])

      assert_refused(~r/strict mode prohibits/, fn ->
        strict
        |> Selecto.filter(Expr.eq(Expr.date_trunc(:day, {:raw_sql, "now()"}), 1))
        |> sql()
      end)
    end
  end

  describe "set operations" do
    test "pair columns by position and refuse the same names in another order" do
      left = Selecto.select(query(), ["id", "total"])
      right = Selecto.select(query(), ["total", "id"])

      error =
        assert_raise Selecto.SetOperations.Validation.SchemaError, fn ->
          Selecto.union(left, right)
        end

      assert error.type == :column_order_mismatch

      assert %Selecto{} =
               Selecto.union(left, right, column_mapping: [{"id", "total"}, {"total", "id"}])
    end

    test "answer an operand that is not a query, and a bad mapping, with their own errors" do
      assert_raise ArgumentError, fn -> Selecto.union(query(), fn -> query() end) end

      one = Selecto.select(query(), ["id"])

      assert_refused(~r/do not select them at the same position/, fn ->
        Selecto.union(one, one, column_mapping: [{"id", "nope"}])
      end)
    end
  end

  test "an unknown lateral type is an argument error" do
    assert_raise ArgumentError, ~r/:left/, fn ->
      Selecto.lateral_join(query(), :outer, fn outer -> outer end, "l")
    end
  end

  describe "array_agg subselects" do
    defp quantities(opts) do
      query()
      |> Selecto.select(["id"])
      |> Selecto.subselect([
        Map.merge(
          %{fields: ["qty"], target_schema: :lines, format: :array_agg, alias: "quantities"},
          opts
        )
      ])
      |> sql()
    end

    test "order and limit the collected rows" do
      {sql, _params} = quantities(%{order_by: [{:desc, :qty}]})
      assert sql =~ ~r/order by [^)]*qty"? desc/i

      {sql, params} = quantities(%{order_by: [{:desc, :qty}], limit: 2})
      assert sql =~ ~r/limit/i
      assert sql =~ ~r/limit 2/i or 2 in params
    end

    test "place NULLs where the order says" do
      for {direction, order} <- [
            asc_nulls_first: {"desc", "asc"},
            asc_nulls_last: {"asc", "asc"},
            desc_nulls_first: {"desc", "desc"},
            desc_nulls_last: {"asc", "desc"}
          ] do
        {nulls, values} = order
        pattern = ~r/order by \([^()]*qty"? is null\) #{nulls}, [^()]*qty"? #{values}/i

        {sql, _params} = quantities(%{order_by: [{direction, :qty}]})
        assert sql =~ pattern, "#{direction}: #{sql}"
      end
    end

    test "refuse more than one field" do
      assert_refused(~r/exactly one field/, fn -> quantities(%{fields: ["qty", "id"]}) end)
    end
  end

  # The refusals carry several exception types, so the message tells them apart.
  defp assert_refused(message, fun) do
    error =
      try do
        fun.()
        nil
      rescue
        error -> error
      end

    assert error, "expected a refusal"
    assert Exception.message(error) =~ message
  end
end
