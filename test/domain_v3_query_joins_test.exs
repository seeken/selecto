Code.require_file("support/selecto_db_sqlite_adapter.exs", __DIR__)

defmodule Selecto.DomainV3QueryJoinsTest do
  @moduledoc """
  Which rows a format 3 query, lookup or write counts as there: `inner`, `right` and `full` joins,
  also where only a filter or a group uses them, and the required filters for every row that a
  retarget, an added row or an `exists` means.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Check, Lookup, Query, Write}

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}
  @boolean %{"type" => "boolean"}
  @count %{"aggregate" => "count"}
  @me [tenant: 7]

  # Tenant 7 has the orders 1 to 4, and tenant 8 the order 5. The order 3 has no line and the
  # customer ann. The order 4 has a customer that is not there. The customer dee has no order, and
  # bob no region. The line 4 has no product, and the line 5 no order. Both tenants have a line
  # with the shared product 1. The line 6, the tag 6 and the call 4 are of tenant 8, and lead to
  # rows of tenant 7.
  @rows [
    "CREATE TABLE orders(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, note TEXT)",
    "CREATE TABLE lines(id INTEGER PRIMARY KEY, org INTEGER, order_id INTEGER, product_id INTEGER,
       qty INTEGER)",
    "CREATE TABLE products(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE tags(id INTEGER PRIMARY KEY, org INTEGER, order_id INTEGER, kind TEXT,
       live BOOLEAN)",
    "CREATE TABLE regions(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE customers(id INTEGER PRIMARY KEY, org INTEGER, region_id INTEGER, name TEXT)",
    "CREATE TABLE calls(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, topic TEXT)",
    "INSERT INTO regions VALUES (1, 'north')",
    "INSERT INTO customers VALUES (10, 7, 1, 'ann'), (11, 7, 99, 'bob'), (12, 8, 1, 'cy'),
       (13, 7, 1, 'dee')",
    "INSERT INTO calls VALUES (1, 7, 10, 'price'), (2, 7, 10, 'delay'), (3, 7, 13, 'price'),
       (4, 8, 11, 'price')",
    "INSERT INTO products VALUES (1, 'pen'), (2, 'cup')",
    "INSERT INTO orders VALUES (1, 7, 10, 'x'), (2, 7, 11, 'y'), (3, 7, 10, 'x'), (4, 7, 99, 'z'),
       (5, 8, 12, 'x')",
    "INSERT INTO lines VALUES (1, 7, 1, 1, 5), (2, 7, 1, 2, 7), (3, 7, 2, 1, 7), (4, 7, 2, 99, 3),
       (5, 7, 99, 1, 5), (6, 8, 3, 1, 5), (7, 8, 5, 1, 5)",
    "INSERT INTO tags VALUES (1, 7, 1, 'color', false), (2, 7, 1, 'size', true),
       (3, 7, 2, 'color', true), (4, 7, 3, 'color', false), (5, 8, 5, 'color', true),
       (6, 8, 4, 'color', true)"
  ]

  describe "an inner join" do
    test "leaves out the same orders in a list, a count, groups and subtotals" do
      engine = engine(joined(["customer"], "inner"))

      names =
        &Map.merge(%{"select" => ["customer.name", @count], "group_by" => ["customer.name"]}, &1)

      assert rows(engine, %{"select" => ["id", "customer.name"]}) ==
               [[1, "ann"], [2, "bob"], [3, "ann"]]

      assert rows(engine, names.(%{})) == [["ann", 2], ["bob", 1]]
      assert rows(engine, names.(%{"rollup" => true})) == [["ann", 2], ["bob", 1], [nil, 3]]
      assert rows(engine, %{"select" => [@count, calls("count", "customer.name")]}) == [[3, 3]]

      # A query that does not use the association has every order.
      assert rows(engine, %{"select" => [@count]}) == [[4]]
      assert rows(engine, %{"select" => ["id"]}) == [[1], [2], [3], [4]]
    end

    test "leaves them out where only a filter names the association" do
      none = ["is_null", "customer.id"]
      other = ["or", [["eq", "customer.name", "bob"], ["eq", "id", 4]]]
      engine = engine(joined(["customer"], "inner"))

      for ask <- [%{"select" => ["id"]}, %{"select" => ["id", "customer.name"]}] do
        ids = &(engine |> rows(Map.put(ask, "filters", [&1])) |> Enum.map(fn row -> hd(row) end))
        assert ids.(none) == []
        assert ids.(other) == [2]
        assert ids.(["not", ["eq", "customer.name", "bob"]]) == [1, 3]
      end

      assert rows(engine, %{"select" => [@count], "filters" => [other]}) == [[1]]
      assert rows(engine(), %{"select" => ["id"], "filters" => [none]}) == [[4]]
      assert rows(engine(), %{"select" => ["id"], "filters" => [other]}) == [[2], [4]]

      engine = engine(Map.put(joined(["customer"], "inner"), "required_filters", [none]))
      assert rows(engine, %{"select" => ["id"]}) == []
      assert rows(engine, %{"select" => [@count]}) == [[0]]
    end

    test "along several rows leaves out an order without one, and repeats none" do
      engine = engine(joined(["lines"], "inner"))
      either = ["or", [["eq", "lines.qty", 5], ["gt", "id", 1]]]

      assert rows(engine, %{"select" => ["id"], "filters" => [either]}) == [[1], [2]]
      assert rows(engine, %{"select" => [@count], "filters" => [either]}) == [[2]]
      assert rows(engine(), %{"select" => ["id"], "filters" => [either]}) == [[1], [2], [3], [4]]
    end

    test "behind a left one leaves out the line, and its order stays" do
      engine = engine(joined(["lines", "product"], "inner"))
      pens = %{"select" => ["id", "lines.id", "lines.product.name"]}

      assert rows(engine, pens) ==
               [[1, 1, "pen"], [1, 2, "cup"], [2, 3, "pen"], [3, nil, nil], [4, nil, nil]]

      assert rows(engine(), pens) |> Enum.at(3) == [2, 4, nil]

      # The line 4 has the 3, and is not there for a query that uses its product.
      used = [["is_null", "lines.product.id"]]
      assert rows(engine, %{"select" => ["id"], "filters" => used}) == [[3], [4]]
      assert rows(engine(), %{"select" => ["id"], "filters" => used}) == [[2], [3], [4]]

      three = ["eq", "lines.qty", 3]
      assert rows(engine, %{"select" => ["id"], "filters" => [three]}) == [[2]]
      either = ["or", [three, ["eq", "lines.product.name", "cup"]]]
      assert rows(engine, %{"select" => ["id"], "filters" => [either]}) == [[1]]

      assert rows(engine, %{"select" => ["id", "lines.id"], "filters" => [either]}) == [
               [1, 1],
               [1, 2]
             ]
    end

    test "behind a left one empties all fields of a customer that does not count" do
      engine = engine(joined(["customer", "region"], "inner"))
      both = %{"select" => ["id", "customer.name", "customer.region.name"]}

      assert rows(engine, both) ==
               [[1, "ann", "north"], [2, nil, nil], [3, "ann", "north"], [4, nil, nil]]

      assert rows(engine(), both) |> Enum.at(1) == [2, "bob", nil]
      assert rows(engine, %{"select" => ["id", "customer.name"]}) |> Enum.at(1) == [2, "bob"]

      # With a row for each line the customer is joined.
      assert rows(engine, %{both | "select" => both["select"] ++ ["lines.id"]}) |> Enum.at(2) ==
               [2, nil, nil, 3]

      engine = engine(joined(["customer", "calls"], "inner"))
      either = ["or", [["eq", "customer.calls.topic", "delay"], ["eq", "id", 2]]]
      assert rows(engine, %{"select" => ["id"], "filters" => [either]}) == [[1], [2], [3]]

      # Bob has no call of his tenant.
      assert rows(engine, %{
               "select" => ["id", "customer.name"],
               "filters" => [["is_null", "customer.calls.id"]]
             }) == [[2, nil], [4, nil]]
    end

    test "holds at the target of a retarget and behind it" do
      engine = engine(joined(["lines", "product"], "inner"))
      lines = %{"retarget" => "lines", "select" => ["lines.id", "lines.product.name"]}
      assert rows(engine, lines) == [[1, "pen"], [2, "cup"], [3, "pen"]]
      assert rows(engine(), lines) == [[1, "pen"], [2, "cup"], [3, "pen"], [4, nil]]

      # Only the pen has a region.
      engine = engine(joined(["product", "region"], "inner"))
      from = %{lines | "select" => lines["select"] ++ ["lines.product.region.name"]}

      assert rows(engine, from) == [
               [1, "pen", "north"],
               [2, nil, nil],
               [3, "pen", "north"],
               [4, nil, nil]
             ]

      assert rows(engine(), from) |> Enum.at(1) == [2, "cup", nil]
    end

    test "holds in a lookup and a write" do
      change = %{
        "source" => %{
          "columns" => %{
            "customer_id" => Map.put(@integer, "write", ["update"]),
            "note" => Map.put(@string, "write", ["update"])
          },
          "associations" => %{"customer" => %{"where" => [["ne", "name", "dee"]]}}
        },
        "schemas" => %{"customers" => %{"label_field" => "name", "lookup" => %{}}},
        "required_filters" => [["is_null", "customer.name"]],
        "writes" => %{"update" => %{}}
      }

      request = %{
        "format" => "selecto.lookup",
        "format_version" => 1,
        "for" => %{"column" => "customer_id"}
      }

      offered = fn engine ->
        assert {:ok, %{"rows" => rows}} = Lookup.execute(engine, request, @me)
        Enum.map(rows, & &1["label"])
      end

      write =
        &Write.execute(&1, %{"update" => %{"id" => 4}, "values" => %{"note" => "w"}}, @me)

      # Dee does not meet the `where`. So the order has no customer, or is not there at all.
      assert offered.(engine(change)) == ["dee"]
      assert {:ok, _} = write.(engine(change))

      inner = merge(change, joined(["customer"], "inner"))
      assert offered.(engine(inner)) == []
      assert {:error, %{code: "no_row"}} = write.(engine(inner))

      inner =
        Map.put(inner, "required_filters", [
          ["not", ["exists", "customer", ["eq", "name", "ann"]]]
        ])

      assert offered.(engine(inner)) == ["bob"]

      # A customer without a region does not count for an entry that asks for it.
      empty = [["is_null", "customer.name"], ["is_null", "customer.region.id"]]

      region =
        change
        |> merge(joined(["customer", "region"], "inner"))
        |> Map.put("required_filters", empty)

      assert offered.(engine(region)) == ["bob", "dee"]
      assert offered.(engine(Map.put(change, "required_filters", empty))) == ["dee"]
    end
  end

  describe "a right or full join" do
    test "adds rows, for which the filters hold as for every other" do
      for join <- ~w(right full) do
        asks = fn filter ->
          ask = %{"select" => ["id", "customer.name"]}
          required = engine(Map.put(joined(["customer"], join), "required_filters", [filter]))
          asked = engine(joined(["customer"], join))
          {rows(required, ask), rows(asked, Map.put(ask, "filters", [filter]))}
        end

        assert asks.(["eq", "customer.name", "dee"]) == {[[nil, "dee"]], [[nil, "dee"]]}

        none = if join == "full", do: [[4, nil]], else: []
        assert asks.(["is_null", "customer.name"]) == {none, none}

        assert asks.(["ne", "customer.name", "dee"]) ==
                 {[[1, "ann"], [2, "bob"], [3, "ann"]], [[1, "ann"], [2, "bob"], [3, "ann"]]}

        assert asks.(["eq", "id", 2]) == {[[2, "bob"]], [[2, "bob"]]}
      end
    end

    test "adds no customer because a caller leaves out the orders" do
      engine = engine(joined(["customer"], "right"))
      ask = %{"select" => ["customer.name"], "filters" => [["is_null", "id"]]}
      assert rows(engine, ask) == [["dee"]]
    end

    test "counts and groups the added rows" do
      for {join, all} <- [{"right", 4}, {"full", 5}] do
        engine = engine(joined(["customer"], join))
        assert rows(engine, %{"select" => [calls("count", "customer.name")]}) == [[4]]
        assert rows(engine, %{"select" => [@count, calls("count", "customer.id")]}) == [[all, 4]]
        by_name = %{"select" => ["customer.name", @count], "group_by" => ["customer.name"]}
        none = if join == "full", do: [[nil, 1]], else: []
        assert rows(engine, by_name) == none ++ [["ann", 2], ["bob", 1], ["dee", 1]]

        assert rows(engine, %{"select" => ["id"], "filters" => [["eq", "customer.name", "dee"]]}) ==
                 [[nil]]
      end
    end

    test "over several rows adds those without an order" do
      for join <- ~w(right full) do
        engine = engine(joined(["lines"], join))
        ask = %{"select" => ["id", "lines.id"]}
        assert [nil, 5] in rows(engine, ask)

        five = [["eq", "lines.qty", 5]]
        assert rows(engine, Map.put(ask, "filters", five)) == [[nil, 5], [1, 1], [1, 2]]
        refute [nil, 5] in rows(engine, Map.put(ask, "filters", [["is_null", "lines.qty"]]))

        engine = engine(Map.put(joined(["lines"], join), "required_filters", five))
        assert rows(engine, ask) == [[nil, 5], [1, 1]]
        assert refused(engine, %{"select" => ["id"]}) == "unsupported_feature"
        assert refused(engine, %{"select" => [@count]}) == "unsupported_feature"
      end
    end

    test "leaves every customer beside an inner join that leaves out the order" do
      engine = engine(merge(joined(["customer"], "full"), joined(["lines"], "inner")))
      found = rows(engine, %{"select" => ["id", "customer.name", "lines.id"]})

      assert found == [
               [nil, "dee", nil],
               [1, "ann", 1],
               [1, "ann", 2],
               [2, "bob", 3],
               [2, "bob", 4]
             ]

      # The order 3 is the only one of ann here.
      engine = engine(merge(joined(["customer"], "full"), joined(["tags"], "inner")))

      ask = %{
        "select" => ["customer.name"],
        "filters" => [["is_null", "id"], ["not_null", "customer.id"]]
      }

      assert rows(engine, ask) == [["dee"]]
    end

    test "is refused where its rows cannot be added" do
      two = engine(merge(joined(["customer"], "right"), joined(["lines"], "right")))
      assert refused(two, %{"select" => ["customer.name", "lines.id"]}) == "unsupported_feature"

      for join <- ~w(right full) do
        engine = engine(joined(["lines", "product"], join))
        ask = %{"select" => ["id", "lines.product.name"]}
        assert refused(engine, ask) == "unsupported_feature"
        assert length(rows(engine, %{"select" => ["id", "lines.id"]})) == 6

        # No order leads to a product that is added.
        lines = %{"retarget" => "lines", "select" => ["lines.id", "lines.product.name"]}
        assert length(rows(engine, lines)) == if(join == "right", do: 3, else: 4)
      end
    end

    test "has empty computed fields where there is no row" do
      engine = engine(joined(["customer"], "full"))
      ask = %{"select" => ["id", "size", "customer.rank"]}

      assert rows(engine, ask) == [
               [nil, nil, "other"],
               [1, "small", "first"],
               [2, "large", "other"],
               [3, "large", "first"],
               [4, "large", nil]
             ]
    end
  end

  test "a computed field is empty where a left join has no row, in every form of query" do
    engine = engine()
    fourth = ["eq", "id", 4]

    for shown <- [
          ["id", "lines.size"],
          ["id", "customer.rank"],
          ["id", "customer.rank", "lines.id"]
        ] do
      assert rows(engine, %{"select" => shown, "filters" => [fourth]}) ==
               [[4 | Enum.map(tl(shown), fn _ -> nil end)]]
    end

    large = ["eq", "lines.size", "low"]
    assert rows(engine, %{"select" => ["id"], "filters" => [large]}) == [[1], [2]]
    either = ["or", [large, ["eq", "id", 99]]]
    assert rows(engine, %{"select" => ["id"], "filters" => [either]}) == [[1], [2]]
  end

  describe "a required filter over several rows" do
    test "holds for the rows that a retarget shows, and for those on its way" do
      ask = %{"retarget" => "lines", "select" => ["lines.id"]}
      engine = &engine(%{"required_filters" => &1})

      assert rows(engine.([["eq", "lines.qty", 7]]), ask) == [[2], [3]]
      assert rows(engine.([["and", [["eq", "lines.qty", 7], ["eq", "note", "x"]]]]), ask) == [[2]]
      assert rows(engine.([["eq", "tags.live", true]]), ask) == [[1], [2], [3], [4]]
      assert rows(engine.([["exists", "lines", ["eq", "qty", 5]]]), ask) == [[1], [2]]

      # The pen is in a line with the 7 too, the cup in no other.
      products = %{"retarget" => "lines.product", "select" => ["lines.product.name"]}
      assert rows(engine.([["eq", "lines.qty", 5]]), products) == [["pen"]]
      assert rows(engine.([["eq", "lines.qty", 7]]), products) == [["pen"], ["cup"]]

      calls = %{"retarget" => "customer.calls", "select" => ["customer.calls.id"]}
      assert rows(engine.([["eq", "customer.calls.topic", "delay"]]), calls) == [[2]]
      assert rows(engine.([["eq", "lines.qty", 7]]), Map.put(ask, "select", [@count])) == [[2]]
    end

    test "holds for the row that an exists of the caller means" do
      live = ["eq", "tags.live", true]
      color = ["exists", "tags", ["eq", "kind", "color"]]
      engine = engine(%{"required_filters" => [live]})
      ids = &(engine |> rows(%{"select" => ["id"], "filters" => [&1]}) |> List.flatten())

      assert ids.(color) == [2]
      assert ids.(["not", color]) == [1]
      assert ids.(["or", [color, ["eq", "id", 4]]]) == [2]
      assert ids.(["exists", "tags", ["eq", "live", false]]) == []

      assert rows(engine, %{
               "select" => ["note", @count],
               "group_by" => ["note"],
               "filters" => [color]
             }) ==
               [["y", 1]]

      assert rows(engine, %{"retarget" => "tags", "select" => ["tags.id"], "filters" => [color]}) ==
               [[3]]

      # The same of the domain only chooses orders.
      engine = engine(%{"required_filters" => [live, ["exists", "tags", ["eq", "live", false]]]})
      assert rows(engine, %{"select" => ["id"]}) == [[1]]
      assert rows(engine, %{"select" => ["id"], "filters" => [color]}) == []
    end

    test "holds for such a row further on, by every way to it" do
      engine = engine(%{"required_filters" => [["eq", "customer.calls.topic", "price"]]})
      ids = &(engine |> rows(%{"select" => ["id"], "filters" => [&1]}) |> List.flatten())
      second = &["eq", &1, 2]

      assert ids.(["exists", "customer.calls"]) == [1, 3]
      assert ids.(["exists", "customer.calls", second.("id")]) == []
      assert ids.(["exists", "customer", ["exists", "calls", second.("id")]]) == []
      assert ids.(["exists", "customer", second.("calls.id")]) == []
      assert ids.(["exists", "customer", ["eq", "calls.id", 1]]) == [1, 3]

      assert ids.(["exists", "customer", ["or", [second.("calls.id"), ["eq", "name", "bob"]]]]) ==
               []

      assert ids.(["exists", "customer", ["is_null", "calls.id"]]) == []
    end
  end

  test "what the domain groups by counts as a group of the query" do
    engine = engine(%{"required_group_by" => ["note"]})
    named = Map.put(@count, "alias", "number")

    assert rows(engine, %{
             "select" => ["note", named],
             "order_by" => [
               %{"field" => "number", "direction" => "desc"},
               %{"field" => "note", "direction" => "desc"}
             ]
           }) == [["x", 2], ["z", 1], ["y", 1]]

    assert rows(engine, %{"select" => ["note", @count], "rollup" => true}) ==
             [["x", 2], ["y", 1], ["z", 1], [nil, 4]]
  end

  test "an order by a group of the domain is not by an aggregate with its name" do
    engine = engine(%{"required_order_by" => [["note", "desc"]]})
    ask = %{"select" => ["note", Map.put(@count, "alias", "note")], "group_by" => ["note"]}
    assert rows(engine, ask) == [["z", 1], ["y", 1], ["x", 2]]
  end

  test "a query that shows a line sorts by what the line leads to" do
    by =
      &%{"select" => ["id", &1], "order_by" => [%{"field" => &2}], "filters" => [["eq", "id", 1]]}

    engine = engine()
    assert rows(engine, by.("lines.qty", "lines.product.name")) == [[1, 7], [1, 5]]
    assert rows(engine, by.("lines.product.name", "lines.qty")) == [[1, "pen"], [1, "cup"]]
    assert refused(engine, by.("tags.kind", "lines.qty")) == "order_many"

    # One row has no order.
    engine = engine(%{"required_order_by" => [["lines.qty", "asc"]]})
    assert rows(engine, %{"select" => [@count]}) == [[4]]
    assert refused(engine, %{"select" => ["id"]}) == "order_many"
  end

  test "a list of nothing leaves out every order, and not_in of it none" do
    for field <- ["lines.qty", "customer.name"], {op, count} <- [{"in", 0}, {"not_in", 4}] do
      ask = %{"select" => [@count], "filters" => [[op, field, []]]}
      assert {field, op, [[count]]} == {field, op, rows(engine(), ask)}
    end
  end

  test "keeps the tenants apart where a domain has all of them" do
    engine = engine(merge(joined(["customer"], "inner"), %{"tenants" => "all"}))
    all = &Query.execute(engine, &1, [])

    assert {:ok, %{rows: [[1], [2], [3], [5]]}} =
             all.(%{"select" => ["id"], "filters" => [["not", ["eq", "customer.name", "q"]]]})

    # The call 4 is of tenant 8, and bob of tenant 7.
    calls = ["exists", "customer", ["eq", "calls.topic", "price"]]
    assert {:ok, %{rows: [[1], [3]]}} = all.(%{"select" => ["id"], "filters" => [calls]})

    engine = engine(merge(joined(["lines"], "right"), %{"tenants" => "all"}))
    assert {:ok, %{rows: rows}} = Query.execute(engine, %{"select" => ["id", "lines.id"]}, [])
    assert Enum.sort(rows) == [[1, 1], [1, 2], [2, 3], [2, 4], [5, 7], [nil, 5], [nil, 6]]
  end

  defp calls(name, field), do: %{"aggregate" => name, "field" => field}

  # How the association at the end of this path joins.
  defp joined([name], join), do: %{"source" => %{"associations" => %{name => %{"join" => join}}}}

  defp joined([first, second], join) do
    table = %{"customer" => "customers", "lines" => "lines", "product" => "products"}[first]
    %{"schemas" => %{table => %{"associations" => %{second => %{"join" => join}}}}}
  end

  defp chosen(type, filter, yes, no) do
    expression = ["case", [filter, ["literal", yes]], ["else", ["literal", no]]]
    %{"type" => type, "computed" => %{"kind" => "expression", "expression" => expression}}
  end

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

    shared = fn name ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => @integer, "name" => @string}
      }
    end

    %{
      "schema_version" => 3,
      "name" => "orders",
      "default_selected" => ["id"],
      "source" =>
        table.(
          "orders",
          %{
            "customer_id" => @integer,
            "note" => @string,
            "size" => chosen("string", ["eq", "id", 1], "small", "large")
          },
          %{
            "customer" => one.("customers", %{"customer_id" => "id"}),
            "lines" => many.("lines", %{"id" => "order_id"}),
            "tags" => many.("tags", %{"id" => "order_id"})
          }
        ),
      "schemas" => %{
        "customers" =>
          table.(
            "customers",
            %{
              "name" => @string,
              "region_id" => @integer,
              "rank" => chosen("string", ["eq", "name", "ann"], "first", "other")
            },
            %{
              "calls" => many.("calls", %{"id" => "customer_id"}),
              "region" => one.("regions", %{"region_id" => "id"})
            }
          ),
        "calls" => table.("calls", %{"customer_id" => @integer, "topic" => @string}, %{}),
        "lines" =>
          table.(
            "lines",
            %{
              "order_id" => @integer,
              "product_id" => @integer,
              "qty" => @integer,
              "size" => chosen("string", ["gt", "qty", 6], "high", "low")
            },
            %{"product" => one.("products", %{"product_id" => "id"})}
          ),
        "tags" =>
          table.("tags", %{"order_id" => @integer, "kind" => @string, "live" => @boolean}, %{}),
        "products" =>
          Map.put(shared.("products"), "associations", %{
            "region" => one.("regions", %{"id" => "id"})
          }),
        "regions" => shared.("regions")
      },
      "retarget" => %{
        "targets" => Map.new(~w(customer customer.calls lines lines.product tags), &{&1, %{}})
      }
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
