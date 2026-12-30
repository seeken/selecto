defmodule Selecto.DomainV3CapabilityTest do
  @moduledoc """
  What a caller may not read, they may not find out by a filter or an order either.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Query
  alias SelectoDBSQLite.Adapter

  # Tenants 42 and 7 have an order of the same product, which all tenants share.
  @document %{
    "schema_version" => 3,
    "name" => "orders",
    "capabilities" => %{
      "orders.status" => %{"operations" => ["select"]},
      "customers.phone" => %{"operations" => ["select"]}
    },
    "default_selected" => ["id"],
    "required_filters" => [["ne", "status", "draft"]],
    "required_order_by" => [["status", "desc"]],
    "query_library" => %{
      "orderings" => %{"by_status" => %{"order_by" => [["status", "asc"]]}},
      "views" => %{"sorted" => %{"ordering" => "by_status"}}
    },
    "source" => %{
      "source_table" => "orders",
      "primary_key" => "id",
      "rows" => %{"tenant" => "tenant_id"},
      "columns" => %{
        "id" => %{"type" => "integer"},
        "tenant_id" => %{"type" => "integer"},
        "customer_id" => %{"type" => "integer"},
        "product_id" => %{"type" => "integer"},
        "status" => %{"type" => "string", "capability" => "orders.status"}
      },
      "associations" => %{
        "customer" => %{
          "to" => "customers",
          "on" => %{"customer_id" => "id"},
          "cardinality" => "one",
          "join" => "left"
        },
        "product" => %{
          "to" => "products",
          "on" => %{"product_id" => "id"},
          "cardinality" => "one",
          "join" => "left"
        }
      }
    },
    "schemas" => %{
      "customers" => %{
        "source_table" => "customers",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "name" => %{"type" => "string"},
          "phone" => %{"type" => "string", "capability" => "customers.phone"},
          "pin" => %{"type" => "string", "hidden" => true}
        }
      },
      "products" => %{
        "source_table" => "products",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
      }
    }
  }
  @both ["orders.status", "customers.phone"]

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, product_id INTEGER, status TEXT)",
          "CREATE TABLE customers(id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, phone TEXT, pin TEXT)",
          "CREATE TABLE products(id INTEGER PRIMARY KEY, name TEXT)",
          "INSERT INTO products VALUES (1,'bread')",
          "INSERT INTO customers VALUES (1,42,'Kim','555-1','11'),(2,42,'Lee','555-2','22'),(3,7,'Zoe','555-3','33')",
          "INSERT INTO orders VALUES (1,42,1,1,'done'),(2,42,2,1,'open'),(3,7,3,1,'open'),(4,42,1,1,'draft')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    {:ok, selecto} = Selecto.configure(@document, db, adapter: Adapter)
    %{selecto: selecto}
  end

  for {name, part} <- [
        {"a filter", %{"filters" => [["eq", "status", "open"]]}},
        {"one of several",
         %{"filters" => [["and", ["gt", "id", 0], ["or", [["not", ["is_null", "status"]]]]]]}},
        {"the other side", %{"filters" => [["ne", "id", ["field", "status"]]]}},
        {"behind an association", %{"filters" => [["eq", "customer.phone", "555-1"]]}},
        {"inside an exists", %{"filters" => [["exists", "customer", ["eq", "phone", "555-1"]]]}},
        {"an order", %{"order_by" => [%{"field" => "status", "direction" => "asc"}]}},
        {"a named ordering", %{"ordering" => "by_status"}},
        {"the ordering of a view", %{"view" => "sorted"}},
        {"an order behind an association",
         %{"order_by" => [%{"field" => "customer.phone", "direction" => "asc"}]}}
      ] do
    @request Map.put(part, "select", ["id"])
    test "#{name} needs the capability of its column", %{selecto: selecto} do
      for opts <- [[], [capabilities: []], [capabilities: ["other"]]] do
        assert {:error, %{code: "not_allowed"}} =
                 Query.execute(selecto, @request, [tenant: 42] ++ opts)
      end

      assert {:ok, %{rows: [_ | _] = rows}} =
               Query.execute(selecto, @request, tenant: 42, capabilities: @both)

      assert rows -- [[1], [2]] == []
    end
  end

  test "a hidden column inside an exists is refused, with every capability", %{selecto: selecto} do
    for inner <- [["eq", "pin", "11"], ["not", ["eq", "id", ["field", "pin"]]]] do
      request = %{"select" => ["id"], "filters" => [["exists", "customer", inner]]}

      assert {:error, %{code: "not_read"}} =
               Query.execute(selecto, request, tenant: 42, capabilities: @both)
    end
  end

  test "the author may filter and sort by the column, and a value may be spelled like it",
       %{selecto: selecto} do
    # The domain leaves the draft out and sorts by the status.
    assert {:ok, %{rows: [[2], [1]]}} = Query.execute(selecto, %{"select" => ["id"]}, tenant: 42)
    assert {:ok, %{rows: [[3]]}} = Query.execute(selecto, %{"select" => ["id"]}, tenant: 7)

    request = %{
      "select" => ["id"],
      "filters" => [["in", "customer.name", ["field", "Kim"]], ["exists", "product"]]
    }

    assert {:ok, %{rows: [[1]]}} = Query.execute(selecto, request, tenant: 42)
  end
end
