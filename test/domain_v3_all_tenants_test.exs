defmodule Selecto.DomainV3AllTenantsTest do
  @moduledoc """
  A report over all tenants: a joined row is of the same tenant as the row that it
  belongs to, a further scope still limits every table, and who is bound to one tenant
  is refused. Customer 1, and order 1's line 1, exist once for each tenant.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Lookup, Query, Write}
  alias SelectoDBSQLite.Adapter

  @integer %{"type" => "integer"}
  @joins ~w(left inner right full)

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, org_id INTEGER, site_no INTEGER, customer_id INTEGER)",
          "CREATE TABLE customers(id INTEGER, org_id INTEGER, site_no INTEGER, name TEXT, region_id INTEGER)",
          "CREATE TABLE regions(id INTEGER, org_id INTEGER, site_no INTEGER, name TEXT)",
          "CREATE TABLE lines(id INTEGER, org_id INTEGER, site_no INTEGER, order_id INTEGER, qty INTEGER)",
          "INSERT INTO orders VALUES (1,7,10,1),(2,8,10,1),(3,8,20,2),(4,7,10,2)",
          "INSERT INTO customers VALUES (1,7,10,'seven',1),(1,8,10,'eight',1),(2,8,20,'far',2)",
          "INSERT INTO regions VALUES (1,7,10,'north'),(1,8,10,'south'),(2,8,20,'west')",
          "INSERT INTO lines VALUES (1,7,10,1,5),(1,8,10,1,6),(2,8,10,2,7)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  for join <- @joins, written <- ["", " and the tenant"] do
    @join join
    @on if written == "",
          do: %{"customer_id" => "id"},
          else: %{"customer_id" => "id", "org_id" => "org_id"}

    test "a #{join} join by the id#{written} keeps to the tenant of the order", %{db: db} do
      engine = engine(db, @join, @on, ["tenant"])
      none = if @join in ["left", "full"], do: [[4, nil]], else: []

      assert sorted(engine, ["id", "customer.name"]) ==
               [[1, "seven"], [2, "eight"], [3, "far"]] ++ none
    end

    test "filters behind a #{join} join by the id#{written} keep to it too", %{db: db} do
      engine = engine(db, @join, @on, ["tenant"])

      for {filter, ids} <- [
            {["eq", "customer.name", "eight"], [2]},
            {["eq", "customer.region.name", "south"], [2]},
            {["exists", "customer", ["eq", "name", "seven"]], [1]},
            {["exists", "customer.region", ["eq", "name", "west"]], [3]},
            {["exists", "lines", ["eq", "qty", 5]], [1]},
            {["exists", "lines", ["eq", "qty", 6]], []}
          ] do
        assert {filter, ids(engine, filter)} == {filter, ids}
      end

      assert sorted(engine, ["id", "customer.region.name"]) |> Enum.take(3) ==
               [[1, "north"], [2, "south"], [3, "west"]]
    end
  end

  test "a retarget shows the rows of each tenant that its own orders name", %{db: db} do
    engine = engine(db, "left", %{"customer_id" => "id"}, ["tenant"])

    request = fn filters ->
      %{
        "retarget" => "customer",
        "select" => ["customer.org_id", "customer.name"],
        "filters" => filters,
        "order_by" => [%{"field" => "customer.name", "direction" => "asc"}]
      }
    end

    assert {:ok, %{rows: [[8, "eight"], [8, "far"], [7, "seven"]]}} =
             Query.execute(engine, request.([]), [])

    assert {:ok, %{rows: [[7, "seven"]]}} =
             Query.execute(engine, request.([["eq", "id", 1]]), [])
  end

  test "a further scope limits every table and has to be given", %{db: db} do
    for join <- @joins do
      engine = engine(db, join, %{"customer_id" => "id"}, ["tenant", "site"])
      none = if join in ["left", "full"], do: [[4, nil]], else: []

      assert sorted(engine, ["id", "customer.name"], scopes: %{"site" => 10}) ==
               [[1, "seven"], [2, "eight"]] ++ none

      assert sorted(engine, ["id", "customer.name"], scopes: %{"site" => 20}) == [[3, "far"]]

      for scopes <- [%{}, %{"site" => nil}, %{"site" => ""}] do
        assert {:error, %{code: "no_tenant"}} =
                 Query.execute(engine, %{"select" => ["id"]}, scopes: scopes)
      end
    end
  end

  # Order 5 names a customer, and customer 4 a region, of the same tenant at the other site.
  # So does line 3 of order 1.
  test "a further scope limits what a row of the same tenant names", %{db: db} do
    for statement <- [
          "INSERT INTO orders VALUES (5,7,10,3),(6,7,10,4)",
          "INSERT INTO customers VALUES (3,7,20,'elsewhere',1),(4,7,10,'near',3)",
          "INSERT INTO regions VALUES (3,7,20,'abroad')",
          "INSERT INTO lines VALUES (3,7,20,1,9)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    here = [scopes: %{"site" => 10}]

    for join <- @joins do
      engine = engine(db, join, %{"customer_id" => "id"}, ["tenant", "site"])
      none = if join in ["left", "full"], do: [[4, nil], [5, nil]], else: []

      assert sorted(engine, ["id", "customer.name"], here) ==
               [[1, "seven"], [2, "eight"]] ++ none ++ [[6, "near"]]

      assert [6, nil] in sorted(engine, ["id", "customer.region.name"], here)

      for {filter, ids} <- [
            {["eq", "customer.name", "near"], [6]},
            {["eq", "customer.name", "elsewhere"], []},
            {["eq", "customer.region.name", "north"], [1]},
            {["eq", "customer.region.name", "abroad"], []},
            {["exists", "customer", ["eq", "name", "near"]], [6]},
            {["exists", "customer", ["eq", "name", "elsewhere"]], []},
            {["exists", "customer.region", ["eq", "name", "north"]], [1]},
            {["exists", "customer.region", ["eq", "name", "abroad"]], []},
            {["exists", "lines", ["eq", "qty", 5]], [1]},
            {["exists", "lines", ["eq", "qty", 9]], []}
          ] do
        assert {filter, ids(engine, filter, here)} == {filter, ids}
      end

      retarget = %{"retarget" => "customer", "select" => ["customer.name"]}
      assert {:ok, %{rows: rows}} = Query.execute(engine, retarget, here)
      assert Enum.sort(rows) == [["eight"], ["near"], ["seven"]]
    end
  end

  test "who is bound to one tenant is refused, and so is every write", %{db: db} do
    engine = engine(db, "left", %{"customer_id" => "id"}, ["tenant"])

    assert {:error, %{code: "operation_forbidden"}} =
             Query.execute(engine, %{"select" => ["id"]}, tenant: 7)

    lookup = %{
      "format" => "selecto.lookup",
      "format_version" => 1,
      "for" => %{"column" => "customer_id"}
    }

    assert {:error, %{status: 403, code: "operation_forbidden", message: message}} =
             Lookup.execute(engine, lookup, tenant: 7)

    assert message =~ "takes no tenant"
    assert {:error, %{status: 403}} = Lookup.execute(engine, lookup, [])

    for options <- [[], [tenant: 7]] do
      for request <- [
            %{"update" => %{"id" => 1}, "values" => %{"customer_id" => 2}},
            %{"delete" => %{"id" => 1}},
            %{"insert" => %{"id" => 9, "customer_id" => 2}}
          ] do
        assert {:error, %{code: "operation_forbidden"}} = Write.execute(engine, request, options)
      end
    end

    assert ids(engine, ["eq", "customer_id", 1]) == [1, 2]
  end

  defp engine(db, join, on, scopes) do
    rows = Map.take(%{"tenant" => "org_id", "site" => "site_no"}, scopes)

    table = fn name, columns ->
      %{
        "source_table" => name,
        "primary_key" => ["org_id", "id"],
        "rows" => rows,
        "columns" =>
          Map.merge(%{"id" => @integer, "org_id" => @integer, "site_no" => @integer}, columns)
      }
    end

    to = fn target, on, cardinality, join ->
      %{"to" => target, "on" => on, "cardinality" => cardinality, "join" => join}
    end

    Selecto.configure!(
      %{
        "schema_version" => 3,
        "name" => "orders_of_all",
        "tenants" => "all",
        "source" =>
          "orders"
          |> table.(%{"customer_id" => Map.put(@integer, "write", ["insert", "update"])})
          |> Map.put("primary_key", "id")
          |> Map.put("associations", %{
            "customer" => to.("customers", on, "one", join),
            "lines" => to.("lines", %{"id" => "order_id"}, "many", "left")
          }),
        "schemas" => %{
          "customers" =>
            "customers"
            |> table.(%{"name" => %{"type" => "string"}, "region_id" => @integer})
            |> Map.merge(%{
              "label_field" => "name",
              "lookup" => %{},
              "associations" => %{
                "region" => to.("regions", %{"region_id" => "id"}, "one", "left")
              }
            }),
          "regions" => table.("regions", %{"name" => %{"type" => "string"}}),
          "lines" => table.("lines", %{"order_id" => @integer, "qty" => @integer})
        },
        "retarget" => %{"targets" => %{"customer" => %{}}}
      },
      db,
      adapter: Adapter
    )
  end

  defp ids(engine, filter, options \\ []) do
    request = %{"select" => ["id"], "filters" => [filter]}
    assert {:ok, %{rows: rows}} = Query.execute(engine, request, options)
    rows |> List.flatten() |> Enum.sort()
  end

  defp sorted(engine, fields, options \\ []) do
    assert {:ok, %{rows: rows}} = Query.execute(engine, %{"select" => fields}, options)
    Enum.sort(rows)
  end
end
