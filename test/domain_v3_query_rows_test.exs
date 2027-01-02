Code.require_file("support/selecto_db_sqlite_adapter.exs", __DIR__)

defmodule Selecto.DomainV3QueryRowsTest do
  @moduledoc """
  Which rows a format 3 query gives: its limit, what the domain adds to every query, and fields
  of an association that has several rows.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Check, Lookup, Query, Write}

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}
  @boolean %{"type" => "boolean"}
  @me [tenant: 7]

  # Tenant 7 has the orders 1, 2 and 3, and tenant 8 the order 4. The order 3 has no line of its
  # own tenant. Its line 5 and its tag 6 are of tenant 8, and nobody may see them through it.
  @rows [
    "CREATE TABLE orders(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, note TEXT)",
    "CREATE TABLE lines(id INTEGER PRIMARY KEY, org INTEGER, order_id INTEGER, product_id INTEGER,
       qty INTEGER, most INTEGER)",
    # The database reads the lines of an order by this, the largest first.
    "CREATE INDEX lines_of_order ON lines(order_id, qty DESC)",
    "CREATE TABLE products(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE tags(id INTEGER PRIMARY KEY, org INTEGER, order_id INTEGER, kind TEXT,
       live BOOLEAN)",
    "CREATE TABLE customers(id INTEGER PRIMARY KEY, org INTEGER, name TEXT)",
    "CREATE TABLE calls(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, topic TEXT)",
    "INSERT INTO customers VALUES (10, 7, 'ann'), (11, 7, 'bob'), (12, 8, 'cy')",
    "INSERT INTO calls VALUES (1, 7, 10, 'price'), (2, 7, 10, 'delay'), (3, 8, 11, 'price')",
    "INSERT INTO products VALUES (1, 'pen'), (2, 'cup')",
    "INSERT INTO orders VALUES (1, 7, 10, 'x'), (2, 7, 11, 'y'), (3, 7, 10, 'x'), (4, 8, 12, 'x')",
    "INSERT INTO lines VALUES (1, 7, 1, 1, 5, 9), (2, 7, 1, 2, 7, 7), (3, 7, 2, 1, 7, 9),
       (4, 8, 4, 1, 7, 9), (5, 8, 3, 1, 7, 9)",
    "INSERT INTO tags VALUES (1, 7, 1, 'color', false), (2, 7, 1, 'size', true),
       (3, 7, 2, 'color', true), (4, 7, 2, 'size', true), (5, 8, 4, 'color', true),
       (6, 8, 3, 'color', true)"
  ]

  describe "pagination" do
    test "no request has more rows than the domain allows" do
      engine = engine(%{"pagination" => %{"default_limit" => 1, "max_limit" => 2}})
      ids = %{"select" => ["id"]}

      assert rows(engine, ids) == [[1]]
      assert rows(engine, Map.put(ids, "limit", 2)) == [[1], [2]]
      assert rows(engine, Map.put(ids, "limit", 0)) == []
      assert refused(engine, Map.put(ids, "limit", 3)) == "invalid_query"

      most = engine(%{"pagination" => %{"max_limit" => 2}})
      assert rows(most, ids) == [[1], [2]]
      assert refused(most, Map.put(ids, "limit", 3)) == "invalid_query"

      first = engine(%{"pagination" => %{"default_limit" => 2}})
      assert rows(first, ids) == [[1], [2]]
      assert rows(first, Map.put(ids, "limit", 50)) == [[1], [2], [3]]
      assert rows(engine(), ids) == [[1], [2], [3]]
    end

    test "it counts groups, subtotals, retargeted rows and rows below" do
      engine = engine(%{"pagination" => %{"max_limit" => 1}})
      count = %{"aggregate" => "count"}
      grouped = %{"select" => ["note", count], "group_by" => ["note"]}

      assert rows(engine, grouped) == [["x", 2]]
      assert rows(engine, Map.put(grouped, "rollup", true)) == [["x", 2]]
      assert rows(engine, %{"retarget" => "customer", "select" => ["customer.name"]}) == [["ann"]]
      assert rows(engine, %{"select" => ["id", "lines.qty"]}) == [[1, 5]]
      assert rows(engine, %{"select" => [count]}) == [[3]]
    end
  end

  describe "required_selected" do
    test "stands after what the query shows, once" do
      engine = engine(%{"required_selected" => ["note", "customer.name"]})

      assert rows(engine, %{"select" => ["id"], "limit" => 2}) == [
               [1, "x", "ann"],
               [2, "y", "bob"]
             ]

      assert rows(engine, %{"select" => ["note", "id"], "limit" => 1}) == [["x", 1, "ann"]]
      assert rows(engine, %{"limit" => 1}) == [[1, "x", "ann"]]
    end

    test "is left out for a caller who lacks its capability and does not ask for it" do
      engine =
        engine(%{
          "required_selected" => ["note"],
          "capabilities" => %{"notes" => %{"operations" => ["select"]}},
          "source" => %{"columns" => %{"note" => Map.put(@string, "capability", "notes")}}
        })

      assert rows(engine, %{"select" => ["id"], "limit" => 1}) == [[1]]
      assert refused(engine, %{"select" => ["id", "note"]}) == "not_allowed"
      assert refused(engine, %{"select" => [%{"aggregate" => "count"}]}) == "no_group"

      assert {:ok, %{rows: [[1, "x"]]}} =
               Query.execute(
                 engine,
                 %{"select" => ["id"], "limit" => 1},
                 @me ++ [capabilities: ["notes"]]
               )
    end

    test "needs a group beside groups and aggregates" do
      engine = engine(%{"required_selected" => ["note"]})
      count = %{"aggregate" => "count"}

      assert refused(engine, %{"select" => [count]}) == "no_group"
      assert refused(engine, %{"select" => ["id", count], "group_by" => ["id"]}) == "no_group"

      assert rows(engine, %{"select" => [count], "group_by" => ["note"]}) == [[2, "x"], [1, "y"]]
    end

    test "has only the fields at the target of a retarget" do
      engine = engine(%{"required_selected" => ["note", "customer.name"]})

      assert rows(engine, %{"retarget" => "customer", "select" => ["customer.id"]}) ==
               [[10, "ann"], [11, "bob"]]

      assert refused(engine, %{
               "retarget" => "customer",
               "select" => [%{"aggregate" => "count"}]
             }) == "no_group"
    end
  end

  describe "required_group_by" do
    test "stands before the groups of the query" do
      engine = engine(%{"required_group_by" => ["note"]})
      count = %{"aggregate" => "count"}

      assert rows(engine, %{"select" => ["note", count]}) == [["x", 2], ["y", 1]]
      assert rows(engine, %{"select" => [count]}) == [[2], [1]]
      assert rows(engine, %{"select" => ["note"]}) == [["x"], ["y"]]
      assert refused(engine, %{"select" => ["id"]}) == "no_group"

      by_customer = %{
        "select" => ["customer_id", "note", count],
        "group_by" => ["customer_id"],
        "order_by" => [%{"field" => "note", "direction" => "desc"}]
      }

      assert rows(engine, by_customer) == [[11, "y", 1], [10, "x", 2]]

      # Each subtotal is one of a note.
      assert rows(engine, Map.merge(by_customer, %{"rollup" => true, "order_by" => []})) ==
               [[10, "x", 2], [nil, "x", 2], [11, "y", 1], [nil, "y", 1], [nil, nil, 3]]
    end

    test "is refused with a retarget to the table that it groups" do
      ask = %{"retarget" => "customer", "select" => ["customer.name"]}

      assert rows(engine(%{"required_group_by" => ["note"]}), ask) == [["ann"], ["bob"]]

      assert refused(engine(%{"required_group_by" => ["customer.name"]}), ask) ==
               "unsupported_feature"
    end
  end

  describe "a filter on a field with several values" do
    test "asks whether there is such a row" do
      engine = engine()

      for {filters, ids} <- [
            {[["eq", "lines.qty", 7]], [1, 2]},
            {[["eq", "lines.qty", 5]], [1]},
            {[["eq", "lines.qty", 9]], []},
            {[["in", "lines.qty", [5, 9]]], [1]},
            {[["ne", "lines.qty", 7]], [1]},
            {[["eq", "lines.product.name", "pen"]], [1, 2]},
            {[["eq", "lines.qty", ["field", "lines.most"]]], [1]},
            {[["starts_with", "tags.kind", "col"]], [1, 2]},
            {[["eq", "customer.calls.topic", "delay"]], [1, 3]},
            {[["eq", "customer.calls.topic", "price"]], [1, 3]},
            # Without a line its fields are empty.
            {[["is_null", "lines.id"]], [3]},
            {[["not_null", "lines.id"]], [1, 2]},
            {[["or", [["eq", "lines.qty", 5], ["eq", "note", "y"]]]], [1, 2]},
            {[["or", [["eq", "lines.qty", 5], ["eq", "id", 3]]]], [1, 3]},
            {[["or", ["is_null", "lines.id"], ["eq", "lines.qty", 5]]], [1, 3]},
            {[["exists", "customer", ["eq", "calls.topic", "delay"]]], [1, 3]},
            {[["not", ["exists", "lines", ["eq", "qty", 7]]]], [3]}
          ] do
        assert {filters, Enum.map(ids, &[&1])} ==
                 {filters, rows(engine, %{"select" => ["id"], "filters" => filters})}
      end

      assert {:ok, %{rows: [[4]]}} =
               Query.execute(
                 engine,
                 %{"select" => ["id"], "filters" => [["eq", "lines.qty", 7]]},
                 tenant: 8
               )
    end

    test "filters of one list mean one row, and two exists may mean two" do
      engine = engine()
      ids = &rows(engine, %{"select" => ["id"], "filters" => &1})
      both = [["eq", "tags.live", true], ["eq", "tags.kind", "color"]]

      assert ids.(both) == [[2]]
      assert ids.([["and", both]]) == [[2]]
      assert ids.([["and" | both]]) == [[2]]
      assert ids.([["or", [["and", both], ["eq", "id", 3]]]]) == [[2], [3]]

      assert ids.([
               ["exists", "tags", ["eq", "live", true]],
               ["exists", "tags", ["eq", "kind", "color"]]
             ]) == [[1], [2]]

      # Rows of two associations need not belong together.
      assert ids.([["eq", "tags.kind", "size"], ["eq", "lines.qty", 5]]) == [[1]]
    end

    test "counts each row once" do
      engine = engine()
      filters = [["gt", "lines.qty", 1]]
      count = %{"aggregate" => "count"}

      assert rows(engine, %{"select" => [count], "filters" => filters}) == [[2]]

      assert rows(engine, %{
               "select" => ["note", count],
               "group_by" => ["note"],
               "filters" => filters
             }) == [["x", 1], ["y", 1]]

      assert rows(engine, %{
               "retarget" => "customer",
               "select" => ["customer.name"],
               "filters" => [["eq", "lines.qty", 5]]
             }) == [["ann"]]
    end

    test "is refused under not, where nobody can say which is meant" do
      engine = engine()

      for filter <- [
            ["not", ["eq", "lines.qty", 7]],
            ["not", ["or", [["eq", "id", 1], ["eq", "lines.qty", 7]]]],
            ["or", [["eq", "id", 1], ["not", ["eq", "id", ["field", "lines.qty"]]]]],
            ["exists", "customer", ["not", ["eq", "calls.topic", "delay"]]]
          ] do
        assert {filter, "invalid_query"} ==
                 {filter, refused(engine, %{"select" => ["id"], "filters" => [filter]})}
      end
    end

    test "holds for the row that a required filter means" do
      engine = engine(%{"required_filters" => [["eq", "tags.live", true]]})
      ids = &rows(engine, %{"select" => ["id"], "filters" => &1})

      assert ids.([]) == [[1], [2]]
      assert ids.([["eq", "tags.kind", "color"]]) == [[2]]
      assert ids.([["eq", "tags.kind", "size"]]) == [[1], [2]]
    end

    test "keeps the where of the association" do
      engine =
        engine(%{
          "source" => %{"associations" => %{"lines" => %{"where" => [["lt", "qty", 7]]}}}
        })

      ids = &rows(engine, %{"select" => ["id"], "filters" => [&1]})
      assert ids.(["gt", "lines.qty", 1]) == [[1]]
      assert ids.(["is_null", "lines.id"]) == [[2], [3]]
      assert rows(engine, %{"select" => ["id", "lines.qty"]}) == [[1, 5], [2, nil], [3, nil]]
    end

    test "with an inner join an order without such a row is none" do
      empty = %{"select" => ["id"], "filters" => [["is_null", "lines.id"]]}
      assert rows(engine(), empty) == [[3]]
      assert rows(engine(joined("lines", "inner")), empty) == []
    end
  end

  describe "a field with several values that the query shows" do
    test "gives a row for each, in a fixed order" do
      engine = engine()

      assert rows(engine, %{"select" => ["id", "lines.qty"]}) == [
               [1, 5],
               [1, 7],
               [2, 7],
               [3, nil]
             ]

      assert rows(engine, %{
               "select" => ["id", "lines.product.name"],
               "order_by" => [%{"field" => "lines.product.name", "direction" => "asc"}],
               "filters" => [["eq", "id", 1]]
             }) == [[1, "cup"], [1, "pen"]]

      assert {:ok, %{rows: [[4, 7]]}} =
               Query.execute(engine, %{"select" => ["id", "lines.qty"]}, tenant: 8)

      inner = engine(joined("lines", "inner"))
      assert rows(inner, %{"select" => ["id", "lines.qty"]}) == [[1, 5], [1, 7], [2, 7]]
      assert rows(inner, %{"select" => ["id"]}) == [[1], [2], [3]]
    end

    test "a filter of the caller chooses orders, and a required one leaves out rows below" do
      ask = %{"select" => ["id", "tags.kind"]}
      live = ["eq", "tags.live", true]

      assert rows(engine(), Map.put(ask, "filters", [live])) ==
               [[1, "color"], [1, "size"], [2, "color"], [2, "size"]]

      engine = engine(%{"required_filters" => [live]})
      assert rows(engine, ask) == [[1, "size"], [2, "color"], [2, "size"]]

      assert rows(engine, Map.put(ask, "filters", [["eq", "tags.kind", "color"]])) ==
               [[2, "color"], [2, "size"]]

      # `exists` only chooses the orders.
      engine = engine(%{"required_filters" => [["exists", "tags", ["eq", "live", true]]]})
      assert length(rows(engine, ask)) == 4
    end

    test "keeps the tenants apart in a domain over all of them" do
      engine = engine(%{"tenants" => "all"})
      ask = %{"select" => ["id", "lines.id"]}

      assert {:ok, %{rows: [[1, 1], [1, 2], [2, 3], [3, nil], [4, 4]]}} =
               Query.execute(engine, ask, [])

      assert {:ok, %{rows: [[1], [2], [4]]}} =
               Query.execute(
                 engine,
                 %{"select" => ["id"], "filters" => [["eq", "lines.qty", 7]]},
                 []
               )
    end

    test "has one value in a retarget to its association" do
      engine = engine()

      assert rows(engine, %{
               "retarget" => "lines",
               "select" => ["lines.id", "lines.product.name"],
               "order_by" => [%{"field" => "lines.qty", "direction" => "desc"}]
             }) == [[2, "cup"], [3, "pen"], [1, "pen"]]

      most = %{"aggregate" => "sum", "field" => "lines.qty"}
      assert rows(engine, %{"retarget" => "lines", "select" => [most]}) == [[19]]

      calls = %{"retarget" => "customer.calls", "select" => ["customer.calls.topic"]}
      assert rows(engine, calls) == [["price"], ["delay"]]
      assert {:ok, %{rows: []}} = Query.execute(engine, calls, tenant: 8)
    end

    test "is refused where a row has one value" do
      engine = engine()
      count = %{"aggregate" => "count"}

      for request <- [
            %{"select" => ["lines.qty", count], "group_by" => ["lines.qty"]},
            %{"select" => ["lines.qty", count], "group_by" => ["lines.qty"], "rollup" => true},
            %{"select" => [%{"aggregate" => "sum", "field" => "lines.qty"}]},
            %{
              "select" => ["note", %{"aggregate" => "count", "field" => "lines.id"}],
              "group_by" => ["note"]
            },
            %{"select" => ["id", "customer.calls.topic"]},
            %{"retarget" => "customer", "select" => ["customer.calls.topic"]}
          ] do
        assert {request, "unsupported_feature"} == {request, refused(engine, request)}
      end

      order = %{"select" => ["id"], "order_by" => [%{"field" => "lines.qty"}]}
      assert refused(engine, order) == "order_many"

      named = %{"orderings" => %{"by_qty" => %{"order_by" => [["lines.qty", "asc"]]}}}
      engine = engine(%{"query_library" => named})
      assert refused(engine, %{"select" => ["id"], "ordering" => "by_qty"}) == "order_many"
      assert length(rows(engine, %{"select" => ["lines.id"], "ordering" => "by_qty"})) == 4
    end
  end

  test "a right or full join shows no row that the filters leave out" do
    customers = %{"select" => ["id", "customer.name"]}

    for join <- ~w(right full) do
      change = joined("customer", join)
      bob = [["eq", "id", 2]]

      assert rows(engine(change), customers) == [[1, "ann"], [2, "bob"], [3, "ann"]]
      assert rows(engine(Map.put(change, "required_filters", bob)), customers) == [[2, "bob"]]
      assert rows(engine(change), Map.put(customers, "filters", bob)) == [[2, "bob"]]
    end
  end

  test "a write keeps a required filter over several rows" do
    engine =
      engine(%{
        "source" => %{"columns" => %{"note" => Map.put(@string, "write", ["update"])}},
        "writes" => %{"update" => %{}},
        "required_filters" => [["eq", "tags.live", true], ["eq", "tags.kind", "color"]]
      })

    change =
      &Write.execute(engine, %{"update" => %{"id" => &1}, "values" => %{"note" => "z"}}, @me)

    # The order 1 has a live tag and another one of a color.
    assert {:error, %{code: "no_row"}} = change.(1)
    assert {:ok, _} = change.(2)
    assert {:error, %{code: "no_row"}} = change.(3)
  end

  test "a lookup keeps the required filters over several rows of the domain that it asks" do
    engine =
      engine(%{
        "source" => %{"columns" => %{"customer_id" => Map.put(@integer, "write", ["update"])}},
        "schemas" => %{
          "customers" => %{"label_field" => "name", "lookup" => %{"domain" => "customers"}}
        },
        "writes" => %{"update" => %{}}
      })

    request = %{
      "format" => "selecto.lookup",
      "format_version" => 1,
      "for" => %{"column" => "customer_id"}
    }

    found = fn filters ->
      other = %{
        "schema_version" => 3,
        "name" => "customers",
        "source" =>
          Map.merge(domain()["schemas"]["customers"], %{"label_field" => "name", "lookup" => %{}}),
        "schemas" => %{"calls" => domain()["schemas"]["calls"]},
        "required_filters" => filters
      }

      assert Check.check(other) == []
      others = %{"customers" => %{"tenant" => 7, "capabilities" => []}}
      opts = @me ++ [domains: [other], others: others]
      assert {:ok, %{"rows" => rows}} = Lookup.execute(engine, request, opts)
      Enum.map(rows, & &1["label"])
    end

    # Ann has a call about the price, and another call 2. Bob has none of his tenant.
    assert found.([["eq", "calls.topic", "delay"]]) == ["ann"]
    assert found.([["eq", "calls.topic", "price"]]) == ["ann"]
    assert found.([["eq", "calls.topic", "price"], ["eq", "calls.id", 2]]) == []
    assert found.([["is_null", "calls.id"]]) == ["bob"]
  end

  defp joined(name, join),
    do: %{"source" => %{"associations" => %{name => %{"join" => join}}}}

  defp domain do
    one = &%{"to" => &1, "on" => &2, "cardinality" => "one", "join" => "left"}
    many = &Map.put(one.(&1, &2), "cardinality", "many")

    table = fn name, columns, associations ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "rows" => %{"tenant" => "org"},
        "columns" => Map.merge(%{"id" => @integer, "org" => @integer}, columns),
        "associations" => associations
      }
    end

    %{
      "schema_version" => 3,
      "name" => "orders",
      "default_selected" => ["id"],
      "source" =>
        table.("orders", %{"customer_id" => @integer, "note" => @string}, %{
          "customer" => one.("customers", %{"customer_id" => "id"}),
          "lines" => many.("lines", %{"id" => "order_id"}),
          "tags" => many.("tags", %{"id" => "order_id"})
        }),
      "schemas" => %{
        "customers" =>
          table.("customers", %{"name" => @string}, %{
            "calls" => many.("calls", %{"id" => "customer_id"})
          }),
        "calls" => table.("calls", %{"customer_id" => @integer, "topic" => @string}, %{}),
        "lines" =>
          table.(
            "lines",
            %{
              "order_id" => @integer,
              "product_id" => @integer,
              "qty" => @integer,
              "most" => @integer
            },
            %{"product" => one.("products", %{"product_id" => "id"})}
          ),
        "tags" =>
          table.("tags", %{"order_id" => @integer, "kind" => @string, "live" => @boolean}, %{}),
        "products" => %{
          "source_table" => "products",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => @integer, "name" => @string}
        }
      },
      "retarget" => %{"targets" => %{"customer" => %{}, "customer.calls" => %{}, "lines" => %{}}}
    }
  end

  defp engine(change \\ %{}) do
    domain = merge(domain(), change)
    assert Check.check(domain) == []
    Selecto.configure!(domain, db(@rows), adapter: SelectoDBSQLite.Adapter)
  end

  # A nil takes the key away.
  defp merge(%{} = old, %{} = new) do
    old
    |> Map.merge(new, fn _key, a, b -> if is_map(a) and is_map(b), do: merge(a, b), else: b end)
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  defp db(statements) do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)
    for statement <- statements, do: :ok = Exqlite.Sqlite3.execute(db, statement)
    db
  end

  defp rows(engine, request) do
    assert {:ok, %{rows: rows}} = Query.execute(engine, request, @me)
    rows
  end

  defp refused(engine, request) do
    case Query.execute(engine, request, @me) do
      {:error, %{code: code}} -> code
      answer -> answer
    end
  end
end
