defmodule Selecto.JoinedQueryColumnsTest do
  @moduledoc """
  A computed column of a joined query keeps the name that the query gave it.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @domain %{
    name: "Orders",
    source: %{
      source_table: "orders",
      primary_key: :id,
      fields: [:id, :customer, :total],
      redact_fields: [],
      columns: %{id: %{type: :integer}, customer: %{type: :integer}, total: %{type: :integer}},
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer INTEGER, total INTEGER)",
          "INSERT INTO orders VALUES (1, 1, 10), (2, 1, 20), (3, 2, 5)"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{orders: Selecto.configure!(@domain, connection, adapter: Adapter)}
  end

  test "in every way to name it", %{orders: orders} do
    for column <- [
          {:as, {:sum, "total"}, "spent"},
          {:field, {:sum, "total"}, "spent"},
          {:field, {:sum, "total"}, :spent},
          Expr.as(Expr.sum("total"), "spent")
        ] do
      per_customer =
        orders |> Selecto.select(["customer", column]) |> Selecto.group_by("customer")

      assert {column, joined(orders, per_customer, "spent")} ==
               {column, [[1, 30], [2, 30], [3, 5]]}
    end
  end

  test "in a filter and an order of the outer query", %{orders: orders} do
    per_customer =
      orders
      |> Selecto.select(["customer", Expr.as(Expr.sum("total"), "spent")])
      |> Selecto.group_by("customer")

    assert {:ok, {rows, _columns, _aliases}} =
             orders
             |> Selecto.join_subquery(:s, per_customer, on: on())
             |> Selecto.select(["id"])
             |> Selecto.filter({"s.spent", {:gt, 5}})
             |> Selecto.order_by([{"s.spent", :desc}, {"id", :desc}])
             |> Selecto.execute()

    assert rows == [[2], [1]]
  end

  test "in a combined query, and as a window function", %{orders: orders} do
    sums = fn id ->
      orders
      |> Selecto.select(["customer", Expr.as(Expr.sum("total"), "spent")])
      |> Selecto.filter({"customer", id})
      |> Selecto.group_by("customer")
    end

    assert joined(orders, Selecto.union(sums.(1), sums.(2)), "spent") ==
             [[1, 30], [2, 30], [3, 5]]

    over = [order_by: [{"id", :asc}]]

    for ranked <- [
          orders
          |> Selecto.select(["id"])
          |> Selecto.window_function(:sum, ["total"], over: over, as: "running"),
          Selecto.select(orders, ["id", Expr.as(Expr.window(:sum, ["total"], over), "running")]),
          Selecto.select(orders, ["id", Expr.window(:sum, ["total"], over: over, as: "running")])
        ] do
      assert joined(orders, ranked, "running", [%{left: "id", right: "id"}]) ==
               [[1, 10], [2, 30], [3, 35]]
    end
  end

  test "while a plain field keeps its own name", %{orders: orders} do
    totals = Selecto.select(orders, ["id", {:field, "total", "spent"}])
    on = [%{left: "id", right: "id"}]

    assert joined(orders, totals, "total", on) == [[1, 10], [2, 20], [3, 5]]

    assert_raise ArgumentError, ~r/'spent' not found/, fn ->
      joined(orders, totals, "spent", on)
    end
  end

  defp on, do: [%{left: "customer", right: "customer"}]

  defp joined(orders, query, column, on \\ on()) do
    {:ok, {rows, _columns, _aliases}} =
      orders
      |> Selecto.join_subquery(:s, query, on: on)
      |> Selecto.select(["id", "s.#{column}"])
      |> Selecto.order_by("id")
      |> Selecto.execute()

    rows
  end
end
