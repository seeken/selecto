defmodule Selecto.WindowExpressionTest do
  @moduledoc """
  A window function that is written as an expression is the one that
  `Selecto.window_function/4` writes.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @domain %{
    name: "Sales",
    source: %{
      source_table: "sales",
      primary_key: :id,
      fields: [:id, :region, :amount, :margin],
      redact_fields: [:margin],
      columns: %{
        id: %{type: :integer},
        region: %{type: :string},
        amount: %{type: :integer},
        margin: %{type: :integer}
      },
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }
  @over [partition_by: ["region"], order_by: [{"id", :asc}]]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE sales (id INTEGER PRIMARY KEY, region TEXT, amount INTEGER, margin INTEGER)",
          "INSERT INTO sales VALUES (1, 'n', 1, 9), (2, 'n', 2, 9), (3, 's', 5, 9)"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{
      sales: Selecto.configure!(@domain, connection, adapter: Adapter),
      connection: connection
    }
  end

  test "it gives the values of window_function/4", %{sales: sales} do
    frame = [frame: Expr.frame(:rows, :unbounded_preceding, :current_row)]

    for {function, arguments, over} <- [
          {:row_number, [], @over},
          {:row_number, [], [order_by: [Expr.desc("amount")]]},
          {:sum, ["amount"], @over},
          {:sum, ["amount"], @over ++ frame},
          {:count, ["*"], [partition_by: ["region"]]},
          {:lag, ["amount", 1, 7], @over},
          {:max, ["amount"], []}
        ] do
      expected =
        sales
        |> Selecto.select(["id"])
        |> Selecto.window_function(function, arguments, over: over, as: "w")
        |> rows()

      for options <- [over, [over: over]] do
        window = Expr.window(function, arguments, options)
        assert {window, rows(selected(sales, window))} == {window, expected}
      end
    end
  end

  test "it is an operand of any other expression", %{sales: sales} do
    previous = Expr.window(:lag, ["amount"], @over)
    running = Expr.window(:sum, ["amount"], @over)

    for {expression, expected} <- [
          {Expr.coalesce([previous, Expr.lit(0)]), [0, 1, 0]},
          {Expr.greatest([running, Expr.lit(2)]), [2, 3, 5]},
          {Expr.case_when([{Expr.eq("region", "n"), running}], Expr.lit(0)), [1, 3, 0]},
          {Expr.window(:sum, ["amount"], over: @over, filter: [{"amount", {:gt, 1}}]),
           [nil, 2, 5]}
        ] do
      assert {expression, rows(selected(sales, expression))} ==
               {expression, Enum.with_index(expected, &[&2 + 1, &1])}
    end
  end

  test "the window places nulls as its order says", %{sales: sales, connection: connection} do
    {:ok, _} =
      Adapter.execute(connection, "UPDATE sales SET amount = NULL WHERE id = 2", [], [])

    for {order, ranks} <- [
          {Expr.asc_nulls_first("amount"), [2, 1, 3]},
          {Expr.asc_nulls_last("amount"), [1, 3, 2]},
          {Expr.desc_nulls_first("amount"), [3, 1, 2]},
          {Expr.desc_nulls_last("amount"), [2, 3, 1]}
        ],
        over <- [[order_by: order], [order_by: [order]]] do
      window = Expr.window(:row_number, [], over: over)

      assert {order, rows(selected(sales, window))} ==
               {order, Enum.with_index(ranks, &[&2 + 1, &1])}
    end
  end

  test "the order is written as each database can", %{sales: sales} do
    for {adapter, sql} <- [
          {SelectoDBPostgreSQL.Adapter, "amount DESC NULLS LAST"},
          {SelectoDBMySQL.Adapter, "amount DESC"}
        ] do
      window = Expr.window(:rank, [], over: [order_by: Expr.desc_nulls_last("amount")])
      {text, []} = %{sales | adapter: adapter} |> selected(window) |> Selecto.to_sql()
      assert text =~ sql <> ")"
    end
  end

  test "its name is given with it, or by `as`", %{sales: sales} do
    for window <- [
          Expr.window(:sum, ["amount"], over: @over, as: "running"),
          Expr.as(Expr.window(:sum, ["amount"], @over), "running")
        ] do
      assert {:ok, {_rows, _columns, ["id", "running"]}} =
               sales |> Selecto.select(["id", window]) |> Selecto.execute()
    end
  end

  test "it is refused where window_function/4 is", %{sales: sales} do
    for {function, arguments, options} <- [
          {:sum, ["margin"], @over},
          {:sum, ["amount"], [partition_by: ["margin"]]},
          {:row_number, [], [order_by: ["margin"]]},
          {:sum, ["amount"], [filter: [{"margin", 1}]]},
          {:median, ["amount"], @over},
          {:sum, [{:raw_sql, "margin"}], @over},
          {:sum, ["amount"], [over: @over, order_by: ["id"]]}
        ] do
      window = Expr.window(function, arguments, options)

      for expression <- [window, Expr.coalesce([window, Expr.lit(0)])] do
        assert_raise ArgumentError, fn -> selected(sales, expression) end
      end
    end
  end

  defp selected(sales, expression),
    do: Selecto.select(sales, ["id", Expr.as(expression, "w")])

  defp rows(query) do
    {:ok, {rows, _columns, _aliases}} = query |> Selecto.order_by("id") |> Selecto.execute()
    rows
  end
end
