defmodule SelectoTest.BoundGroupCases do
  @moduledoc false
  # Groups by expressions that hold values of the query: a computed column over
  # the open orders of a person, and a CASE.
  import ExUnit.Assertions
  import Selecto.Expr, only: [as: 2, case_when: 2, cube: 1, grouping_sets: 1, rollup: 1]

  @statements [
    "CREATE TABLE bound_people (id INTEGER, tenant_id INTEGER, city VARCHAR(10))",
    "CREATE TABLE bound_orders (id INTEGER, tenant_id INTEGER, person_id INTEGER, state VARCHAR(10), total INTEGER)",
    "INSERT INTO bound_people VALUES (1, 7, 'A'), (2, 7, 'A'), (3, 7, 'B'), (4, 8, 'A')",
    # Order 6 of tenant 8 names a person of tenant 7.
    "INSERT INTO bound_orders VALUES (1, 7, 1, 'open', 10), (2, 7, 1, 'closed', 99), " <>
      "(3, 7, 2, 'open', 10), (4, 7, 3, 'open', 20), (5, 8, 4, 'open', 50), (6, 8, 1, 'open', 70)"
  ]

  def statements, do: @statements

  def query(adapter, connection) do
    domain() |> Selecto.configure!(connection, adapter: adapter) |> Selecto.with_tenant(7)
  end

  defp count, do: as({:count, "*"}, "n")
  defp band, do: case_when([{{"city", "A"}, "near"}], "far")
  defp marker(keys), do: as({:grouping, keys}, "marker")

  def plain do
    [
      {"group", ["open_total", count()], ["open_total"], [[10, 2], [20, 1]]},
      {"alias", [as("open_total", "best"), count()], ["open_total"], [[10, 2], [20, 1]]},
      {"case", [as(band(), "band"), count()], [band()], [["far", 1], ["near", 2]]},
      {"two keys", [as("open_total", "best"), "city", count()], ["city", "open_total"],
       [[10, "A", 2], [20, "B", 1]]}
    ]
  end

  def subtotals do
    keys = ["city", "open_total"]
    each = keys ++ [count(), marker(keys)]
    rows = [["A", 10, 2, 0], ["B", 20, 1, 0], [nil, nil, 3, 3]]
    cities = [["A", nil, 2, 1], ["B", nil, 1, 1]]
    totals = [[nil, 10, 2, 2], [nil, 20, 1, 2]]

    [
      {"rollup", each, rollup(keys), rows ++ cities},
      {"cube", each, cube(keys), rows ++ cities ++ totals},
      {"grouping sets", each, grouping_sets([["city"], ["open_total"], []]),
       cities ++ totals ++ [[nil, nil, 3, 3]]},
      {"rollup of an alias", [as("open_total", "best"), count(), marker(["open_total"])],
       rollup(["open_total"]), [[10, 2, 0], [20, 1, 0], [nil, 3, 1]]},
      {"rollup of a case", [as(band(), "band"), count(), marker([band()])], rollup([band()]),
       [["far", 1, 0], ["near", 2, 0], [nil, 3, 1]]}
    ]
  end

  def check(adapter, connection, cases) do
    for {name, selected, groups, expected} <- cases do
      query =
        adapter |> query(connection) |> Selecto.select(selected) |> Selecto.group_by(groups)

      assert {^name, {:ok, {rows, _columns, _aliases}}} = {name, Selecto.execute(query)}
      assert {name, Enum.sort(rows)} == {name, Enum.sort(expected)}
    end

    # A group that orders the rows and is not selected.
    query =
      adapter
      |> query(connection)
      |> Selecto.select([count()])
      |> Selecto.group_by(["open_total"])
      |> Selecto.order_by([{"open_total", :desc}])

    assert {:ok, {[[1], [2]], _columns, _aliases}} = Selecto.execute(query)
  end

  defp domain do
    open_total = %{
      type: :integer,
      computed: %{
        kind: :association_aggregate,
        association: :orders,
        function: :max,
        field: :total,
        where: ["eq", "state", "open"]
      }
    }

    orders = %{
      queryable: :orders,
      field: :orders,
      owner_key: :id,
      related_key: :person_id,
      cardinality: :many,
      source_scope_key: :tenant_id,
      target_scope_key: :tenant_id
    }

    people = %{id: :integer, tenant_id: :integer, city: :string}
    order = %{id: :integer, tenant_id: :integer, person_id: :integer, state: :string}
    source = relation("bound_people", people)

    source = %{
      source
      | fields: [:open_total | source.fields],
        columns: Map.put(source.columns, :open_total, open_total),
        associations: %{orders: orders}
    }

    %{
      name: "People",
      source: source,
      schemas: %{orders: relation("bound_orders", Map.put(order, :total, :integer))},
      joins: %{}
    }
  end

  defp relation(table, types) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Map.keys(types),
      redact_fields: [],
      columns: Map.new(types, fn {name, type} -> {name, %{type: type}} end),
      associations: %{}
    }
  end
end
