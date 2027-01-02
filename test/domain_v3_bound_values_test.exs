defmodule Selecto.DomainV3BoundValuesTest do
  @moduledoc """
  SQLite takes the values of a statement in the order of its text. What a caller filters by
  must never take the place of a tenant. The tenants and the notes here have the same texts,
  so a value in the wrong place finds rows.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Lookup, Query}

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, org TEXT, customer_id INTEGER, note TEXT)",
          "CREATE TABLE customers(id INTEGER, org TEXT, name TEXT, region_id INTEGER)",
          "CREATE TABLE regions(id INTEGER, org TEXT, name TEXT)",
          "INSERT INTO orders VALUES (1,'a',1,'x'),(2,'b',1,'a'),(3,'b',2,'b'),(4,'a',2,'b')",
          "INSERT INTO customers VALUES (1,'a','ann',1),(2,'a','abe',1),(1,'b','ben',1),(2,'b','bob',1)",
          "INSERT INTO regions VALUES (1,'a','south'),(1,'b','north')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  for join <- ~w(left inner right full) do
    @join join

    test "a filter does not choose the tenant, #{join} join", %{db: db} do
      engine = engine(db, @join)

      # A right or full join also has the customers that no such order names.
      orders = fn fields, note ->
        request = %{"select" => ["id" | fields], "filters" => [["eq", "note", note]]}
        engine |> rows(request) |> Enum.reject(&(hd(&1) == nil))
      end

      for {fields, row} <- [
            {[], []},
            {["customer.name"], ["abe"]},
            {["customer.region.name"], ["south"]},
            {["customer.region.name", "note", "customer.name"], ["south", "b", "abe"]}
          ] do
        assert {fields, orders.(fields, "b")} == {fields, [[4 | row]]}
        assert {fields, orders.(fields, "a")} == {fields, []}
      end
    end

    test "several filters, an order and a retarget keep their values, #{join} join", %{db: db} do
      engine = engine(db, @join)
      named = [["eq", "customer.region.name", "south"], ["in", "note", ["b", "x"]]]
      order = [%{"field" => "customer.name", "direction" => "asc"}]
      request = %{"select" => ["id", "customer.name"], "filters" => named, "order_by" => order}
      assert rows(engine, request) == [[4, "abe"], [1, "ann"]]

      linked = ["exists", "customer.region", ["eq", "name", "south"]]
      assert rows(engine, %{"select" => ["id"], "filters" => [linked, ["eq", "id", 1]]}) == [[1]]

      for {filters, found} <- [
            {[["eq", "note", "b"]], [["abe", "south"]]},
            {[["eq", "note", "x"]], [["ann", "south"]]},
            {[["eq", "note", "a"]], []},
            {[linked, ["eq", "id", 1]], [["ann", "south"]]}
          ] do
        request = %{
          "retarget" => "customer",
          "select" => ["customer.name", "customer.region.name"],
          "filters" => filters
        }

        assert {filters, rows(engine, request)} == {filters, found}
      end
    end
  end

  test "groups by a joined field keep their values", %{db: db} do
    request = fn note ->
      %{
        "group_by" => ["customer.region.name"],
        "select" => ["customer.region.name", %{"aggregate" => "count", "alias" => "n"}],
        "filters" => [["in", "note", note]],
        "order_by" => [%{"field" => "customer.region.name", "direction" => "asc"}]
      }
    end

    engine = engine(db, "left")
    assert rows(engine, request.(["b", "x"])) == [["south", 2]]
    assert rows(engine, request.(["b"])) == [["south", 1]]
    assert rows(engine, request.(["a"])) == []
  end

  test "a lookup by a search text keeps to the tenant", %{db: db} do
    engine = engine(db, "left")

    ask = fn more ->
      request = %{
        "format" => "selecto.lookup",
        "format_version" => 1,
        "for" => %{"column" => "customer_id"}
      }

      assert {:ok, %{"rows" => rows}} =
               Lookup.execute(engine, Map.merge(request, more), tenant: "a")

      Enum.map(rows, &{&1["key"], &1["label"]})
    end

    assert ask.(%{}) == [{2, "abe"}, {1, "ann"}]
    assert ask.(%{"search" => "b"}) == [{2, "abe"}]
    assert ask.(%{"search" => "ben"}) == []
  end

  defp rows(engine, request) do
    assert {:ok, %{rows: rows}} = Query.execute(engine, request, tenant: "a")
    rows
  end

  defp engine(db, join) do
    table = fn name, key, columns ->
      %{
        "source_table" => name,
        "primary_key" => key,
        "rows" => %{"tenant" => "org"},
        "columns" => Map.merge(%{"id" => @integer, "org" => @string}, columns)
      }
    end

    to = fn target, on, join ->
      %{"to" => target, "on" => on, "cardinality" => "one", "join" => join}
    end

    written = Map.put(@integer, "write", ["update"])

    customers =
      table.("customers", ["org", "id"], %{"name" => @string, "region_id" => @integer})
      |> Map.merge(%{
        "label_field" => "name",
        "lookup" => %{},
        "associations" => %{"region" => to.("regions", %{"region_id" => "id"}, "left")}
      })

    orders =
      table.("orders", "id", %{"customer_id" => written, "note" => @string})
      |> Map.put("associations", %{"customer" => to.("customers", %{"customer_id" => "id"}, join)})

    Selecto.configure!(
      %{
        "schema_version" => 3,
        "name" => "notes",
        "source" => orders,
        "schemas" => %{
          "customers" => customers,
          "regions" => table.("regions", ["org", "id"], %{"name" => @string})
        },
        "retarget" => %{"targets" => %{"customer" => %{}}},
        "writes" => %{"update" => %{}}
      },
      db,
      adapter: SelectoDBSQLite.Adapter
    )
  end
end
