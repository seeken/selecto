Code.require_file("support/selecto_db_sqlite_adapter.exs", __DIR__)

defmodule Selecto.DomainV3QueryRequestTest do
  @moduledoc "What a format 3 query may ask, and the limits that a retarget and a write keep."
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Check, Lookup, Query, Write}

  defmodule ExactSQLite do
    @behaviour Selecto.DB.Adapter
    alias SelectoDBSQLite.Adapter, as: SQLite

    def supports?(:exact_tenant_compare), do: true
    defdelegate supports?(feature), to: SQLite
    defdelegate name, to: SQLite
    defdelegate dialect, to: SQLite
    defdelegate connect(options), to: SQLite
    defdelegate execute(connection, query, params, options), to: SQLite
    defdelegate placeholder(index), to: SQLite
    defdelegate quote_identifier(name), to: SQLite
  end

  defmodule Backticks do
    @behaviour Selecto.DB.Adapter
    def name, do: :mysql
    def dialect, do: :mysql
    def connect(pid), do: {:ok, pid}
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(name), do: "`#{name}`"

    def execute(pid, sql, _params, _options) do
      send(pid, {:sql, sql})
      {:ok, %{columns: [], rows: []}}
    end
  end

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}
  @me [tenant: 7]

  # Tenant 7 has the orders 1 and 2, and tenant 8 the order 3. `salary` is a column of the table
  # that the domain does not declare. Customer 10 has the region 100, and nobody has 101.
  @rows [
    "CREATE TABLE orders(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, note TEXT,
       pin TEXT, rank INTEGER, salary INTEGER)",
    "CREATE TABLE customers(id INTEGER PRIMARY KEY, org INTEGER, name TEXT, ssn TEXT,
       secret TEXT, active INTEGER, region_id INTEGER)",
    "CREATE TABLE regions(code INTEGER PRIMARY KEY, org INTEGER, name TEXT)",
    "CREATE TABLE tags(id INTEGER PRIMARY KEY, org INTEGER, word TEXT)",
    "CREATE TABLE links(id INTEGER PRIMARY KEY, org INTEGER, customer_id INTEGER, tag_id INTEGER)",
    "CREATE TABLE visits(id INTEGER PRIMARY KEY, org INTEGER, site TEXT, order_id INTEGER)",
    "INSERT INTO orders VALUES (1, 7, 10, 'x', '4711', 1, 900), (2, 7, 11, 'y', '4712', 2, 100),
       (3, 8, 12, 'x', '4713', 3, 500)",
    "INSERT INTO customers VALUES (10, 7, 'ann', 's10', 'c10', 1, 100),
       (11, 7, 'bob', 's11', 'c11', 0, 101), (12, 8, 'cy', 's12', 'c12', 1, 102),
       (13, 7, 'dee', 's13', 'c13', 1, 101)",
    "INSERT INTO regions VALUES (100, 7, 'north'), (101, 7, 'south'), (102, 8, 'east')",
    "INSERT INTO tags VALUES (1, 7, 'unused'), (2, 7, 'used')",
    "INSERT INTO links VALUES (1, 7, 10, 2)",
    "INSERT INTO visits VALUES (1, 7, 's1', 1), (2, 7, '', 2)"
  ]

  describe "a field that the domain does not open" do
    test "is refused wherever the caller names it" do
      engine = engine(domain())

      for field <- ~w(salary nothing pin customer.ssn customer.secret customer.nothing
                      quiet.name customer.region.nothing nobody.name) ++ ["", "ID", "\0001\0"],
          request <- [
            %{"select" => ["id", field]},
            %{"select" => ["id"], "filters" => [["eq", field, "x"]]},
            %{"select" => ["id"], "filters" => [["not", ["is_null", field]]]},
            %{"select" => ["id"], "filters" => [["or", [["eq", "id", 1], ["gt", field, 1]]]]},
            %{"select" => ["id"], "filters" => [["eq", "note", ["field", field]]]},
            %{"select" => ["id"], "order_by" => [%{"field" => field, "direction" => "asc"}]},
            %{"select" => [%{"aggregate" => "max", "field" => field}]},
            %{"select" => [field, %{"aggregate" => "count"}], "group_by" => [field]}
          ] do
        code = refused(engine, request)
        assert {request, true} == {request, code in ["not_read", "invalid_query"]}
      end
    end

    test "is refused inside an exists, where names start at its table" do
      engine = engine(domain())

      for field <- ~w(ssn secret nothing salary id.id) do
        request = %{"select" => ["id"], "filters" => [["exists", "customer", ["eq", field, "x"]]]}
        assert refused(engine, request) == "not_read"
      end

      for path <- ~w(quiet nobody customer.nobody customer.) do
        request = %{"select" => ["id"], "filters" => [["exists", path]]}
        assert refused(engine, request) == "not_read"
      end

      within = ["exists", "customer", ["exists", "region", ["eq", "name", "north"]]]
      assert rows(engine, %{"select" => ["id"], "filters" => [within]}) == [[1]]
    end

    test "is refused for the one use that its column closes" do
      closed = fn words -> put_in(domain(), ["source", "columns", "rank"], words) |> engine() end
      order = %{"select" => ["id"], "order_by" => [%{"field" => "rank"}]}
      filter = %{"select" => ["id"], "filters" => [["gt", "rank", 1]]}
      shown = %{"select" => ["rank"]}
      group = %{"select" => ["rank"], "group_by" => ["rank"]}
      most = %{"select" => [%{"aggregate" => "max", "field" => "rank"}]}

      for {word, request} <- [
            {%{"selectable" => false}, shown},
            {%{"filterable" => false}, filter},
            {%{"sortable" => false}, order},
            {%{"groupable" => false}, group},
            {%{"aggregatable" => false}, most},
            {%{"comparators" => ["eq"]}, filter},
            {%{"aggregate_functions" => ["min"]}, most}
          ] do
        engine = @integer |> Map.merge(word) |> closed.()
        assert {word, "not_read"} == {word, refused(engine, request)}

        for other <- [shown, filter, order, most] -- [request],
            do: assert({:ok, _} = Query.execute(engine, other, @me))
      end
    end
  end

  test "a request that says something the function does not know is refused" do
    engine = engine(domain())
    ask = &Map.merge(%{"select" => ["id"]}, &1)

    for request <- [
          ask.(%{"filter" => [["eq", "id", 99]]}),
          ask.(%{"filters" => ["bogus"]}),
          ask.(%{"filters" => [[]]}),
          ask.(%{"filters" => ["eq", "id", 99]}),
          ask.(%{"filters" => %{"id" => 99}}),
          ask.(%{"filters" => [%{"field" => "id", "op" => "eq", "value" => 99}]}),
          ask.(%{"filters" => [["eq", "id"]]}),
          ask.(%{"filters" => [["eq", "id", 1, 2]]}),
          ask.(%{"filters" => [["eq", "id", [1]]]}),
          ask.(%{"filters" => [["in", "id", 1]]}),
          ask.(%{"filters" => [["not_in", "id", "1"]]}),
          ask.(%{"filters" => [["not_in", "note", ["context", "x"]]]}),
          ask.(%{"filters" => [["eq", "note", ["context", "x"]]]}),
          ask.(%{"filters" => [["starts_with", "note", 1]]}),
          ask.(%{"filters" => [["not", ["eq", "id", 1], ["eq", "id", 2]]]}),
          ask.(%{"filters" => [["and"]]}),
          ask.(%{"filters" => [["exists", ""]]}),
          ask.(%{"filters" => [["exists", "customer", nil]]}),
          ask.(%{"limit" => -1}),
          ask.(%{"limit" => "1"}),
          ask.(%{"order_by" => [%{"field" => "id", "direction" => "up"}]}),
          ask.(%{"order_by" => ["id"]}),
          ask.(%{"view" => "nobody"}),
          ask.(%{"ordering" => "nobody"}),
          ask.(%{"projection" => "nobody"}),
          ask.(%{"rollup" => true}),
          ask.(%{"select" => [%{"field" => "id"}]}),
          ask.(%{"select" => [%{"aggregate" => "median", "field" => "id"}]})
        ] do
      assert {request, "invalid_query"} == {request, refused(engine, request)}
    end

    grouped = %{"select" => ["note", %{"aggregate" => "count"}], "group_by" => ["note"]}

    for {change, code} <- [
          {%{"select" => ["id"]}, "no_group"},
          {%{"order_by" => [%{"field" => "id"}]}, "no_group"},
          {%{"select" => [%{"aggregate" => "max", "field" => "id"}], "rollup" => true},
           "unsupported_feature"},
          {%{"filters" => [["between", "id", 1, 2]]}, "unsupported_feature"}
        ] do
      assert {change, code} == {change, refused(engine, Map.merge(grouped, change))}
    end

    assert rows(engine, grouped) == [["x", 1], ["y", 1]]

    count = %{"aggregate" => "count"}
    assert refused(engine, %{"select" => ["id", count]}) == "no_group"
    assert rows(engine, %{"select" => [count]}) == [[2]]
  end

  test "a comparison with an empty text or value finds nothing that it should not" do
    engine = engine(domain())

    for filter <- [["starts_with", "note", nil], ["not", ["starts_with", "note", nil]]],
        do: assert(rows(engine, %{"select" => ["id"], "filters" => [filter]}) == [])
  end

  describe "a view or a limit of the domain that the function cannot keep" do
    test "a view with segments" do
      library = %{
        "segments" => %{"first" => %{"filters" => [["eq", "id", 1]]}},
        "views" => %{"first" => %{"segments" => ["first"]}}
      }

      engine = domain() |> Map.put("query_library", library) |> engine()
      assert refused(engine, %{"select" => ["id"], "view" => "first"}) == "unsupported_feature"
    end

    test "a value of the host that is missing, and a list of them" do
      engine =
        domain() |> Map.put("required_filters", [["in", "note", ["context", "n"]]]) |> engine()

      ask = %{"select" => ["id"]}
      assert refused(engine, ask) == "missing_context"
      assert {:ok, %{rows: [[1]]}} = Query.execute(engine, ask, @me ++ [context: %{"n" => ["x"]}])
      assert {:error, _} = Query.execute(engine, ask, @me ++ [context: %{"n" => "x"}])
    end

    test "a where that asks for the row before" do
      engine =
        domain()
        |> put_in(["source", "associations", "customer", "where"], [["eq", "id", ["this", "id"]]])
        |> engine()

      assert refused(engine, %{"select" => ["customer.name"]}) == "unsupported_feature"
    end

    test "a computed column of a kind that it does not build" do
      column = %{
        "type" => "bigint",
        "computed" => %{
          "kind" => "association_aggregate",
          "association" => "visits",
          "function" => "count",
          "field" => "id"
        }
      }

      engine = domain() |> put_in(["source", "columns", "visited"], column) |> engine()
      assert refused(engine, %{"select" => ["visited"]}) == "unsupported_feature"
    end
  end

  describe "a retarget" do
    test "follows the whole path, with the where of each association" do
      engine = engine(domain())
      names = &%{"retarget" => &1, "select" => [&1 <> ".name"]}

      # Bob is not active, and no order leads to Dee.
      assert rows(engine, names.("customer")) == [["ann"]]
      assert rows(engine, names.("customer.region")) == [["north"]]
      assert {:ok, %{rows: [["cy"]]}} = Query.execute(engine, names.("customer"), tenant: 8)

      assert {:ok, %{rows: [["east"]]}} =
               Query.execute(engine, names.("customer.region"), tenant: 8)

      filtered = Map.put(names.("customer.region"), "filters", [["eq", "note", "y"]])
      assert rows(engine, filtered) == []
    end

    test "keeps the tenants apart in a domain over all of them" do
      engine = domain() |> Map.put("tenants", "all") |> engine()
      ask = %{"retarget" => "customer.region", "select" => ["customer.region.name"]}
      assert {:ok, %{rows: [["north"], ["east"]]}} = Query.execute(engine, ask, [])
    end

    test "shows the fields at its target by their path, and no hidden one" do
      engine = engine(domain())

      for field <- ~w(ssn secret name customer.ssn customer.secret id note),
          request <- [
            %{"retarget" => "customer", "select" => [field]},
            %{"retarget" => "customer", "select" => [%{"aggregate" => "max", "field" => field}]},
            %{
              "retarget" => "customer",
              "select" => ["customer.id"],
              "order_by" => [%{"field" => field}]
            }
          ] do
        code = refused(engine, request)
        assert {request, true} == {request, code in ["not_read", "invalid_query"]}
      end

      behind = %{"retarget" => "customer", "select" => ["customer.name", "customer.region.name"]}
      assert rows(engine, behind) == [["ann", "north"]]
    end

    test "goes only where the domain says" do
      engine = engine(domain())

      for target <- ~w(quiet visits nobody customer.nobody id) do
        request = %{"retarget" => target, "select" => [%{"aggregate" => "count"}]}
        assert {target, "retarget_not_allowed"} == {target, refused(engine, request)}
      end

      through = %{"retarget" => "customer.tags", "select" => ["customer.tags.word"]}
      assert refused(engine, through) == "unsupported_feature"

      grouped = %{
        "retarget" => "customer",
        "select" => ["customer.name"],
        "group_by" => ["customer.name"]
      }

      assert refused(engine, grouped) == "unsupported_feature"
    end

    test "shows its own default fields" do
      engine = engine(domain())
      assert rows(engine, %{"retarget" => "customer"}) == [["ann"]]
      assert refused(engine, %{"retarget" => "customer.region"}) == "no_field"
    end
  end

  describe "a further scope of another table" do
    test "is asked for before a query, a filter or a lookup reads the table" do
      engine = engine(domain())

      for scopes <- [%{}, %{"site" => nil}, %{"site" => ""}],
          request <- [
            %{"select" => ["id"], "filters" => [["not", ["exists", "visits"]]]},
            %{"select" => ["id", "visits.id"]}
          ] do
        assert {:error, %{code: "no_tenant"}} =
                 Query.execute(engine, request, @me ++ [scopes: scopes])
      end

      none = %{"select" => ["id"], "filters" => [["not", ["exists", "visits"]]]}

      assert {:ok, %{rows: [[2]]}} =
               Query.execute(engine, none, @me ++ [scopes: %{"site" => "s1"}])

      assert rows(engine, %{"select" => ["id"]}) == [[1], [2]]
    end

    test "is asked for before a lookup" do
      domain =
        domain()
        |> put_in(["schemas", "customers", "rows"], %{"tenant" => "org", "site" => "name"})
        |> put_in(["schemas", "customers", "label_field"], "name")
        |> put_in(["schemas", "customers", "lookup"], %{})
        |> put_in(["source", "columns", "customer_id", "write"], ["update"])
        |> update_in(["source", "associations", "customer"], &Map.delete(&1, "where"))
        |> Map.put("writes", %{"update" => %{}})
        |> Map.delete("retarget")

      engine = engine(domain, :no_quiet)
      request = %{"format" => "selecto.lookup", "format_version" => 1}
      request = Map.put(request, "for", %{"column" => "customer_id"})

      for site <- [nil, ""] do
        assert {:error, %{code: "missing_tenant_scope"}} =
                 Lookup.execute(engine, request, @me ++ [scopes: %{"site" => site}])
      end

      assert {:ok, %{"rows" => [%{"label" => "ann"}]}} =
               Lookup.execute(engine, request, @me ++ [scopes: %{"site" => "ann"}])
    end
  end

  test "subtotals quote their names as the database does" do
    domain = domain()
    engine = Selecto.configure!(domain, self(), adapter: Backticks)

    ask = %{
      "select" => ["note", %{"aggregate" => "count"}],
      "group_by" => ["note"],
      "rollup" => true
    }

    assert {:ok, _} = Query.execute(engine, ask, @me)
    assert_received {:sql, sql}
    assert sql =~ "`__base`"
    refute sql =~ "\""
  end

  describe "under a collation that takes a for A" do
    test "a pair with the tenant of the first table compares by its bytes" do
      db =
        db([
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, place TEXT COLLATE NOCASE)",
          "CREATE TABLE plans(owner TEXT COLLATE NOCASE PRIMARY KEY, name TEXT)",
          "INSERT INTO orders VALUES (1, 'a'), (2, 'A')",
          "INSERT INTO plans VALUES ('A', 'of A')"
        ])

      domain = %{
        "schema_version" => 3,
        "name" => "plans",
        "source" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "rows" => %{"tenant" => "place"},
          "columns" => %{"id" => @integer, "place" => @string},
          "associations" => %{
            "plan" => %{
              "to" => "plans",
              "on" => %{"place" => "owner"},
              "cardinality" => "one",
              "join" => "left"
            }
          }
        },
        "schemas" => %{
          "plans" => %{
            "source_table" => "plans",
            "primary_key" => "owner",
            "rows" => "shared",
            "columns" => %{"owner" => @string, "name" => @string}
          }
        }
      }

      assert Check.check(domain) == []
      engine = Selecto.configure!(domain, db, adapter: ExactSQLite)
      ask = %{"select" => ["id", "plan.name"]}
      assert {:ok, %{rows: [[1, nil]]}} = Query.execute(engine, ask, tenant: "a")
      assert {:ok, %{rows: [[2, "of A"]]}} = Query.execute(engine, ask, tenant: "A")
    end

    # The order 1 of `a` has the line 1. The line 2 names the same order of the tenant `A`.
    test "a write finds rows by the exact tenant" do
      db =
        db([
          "CREATE TABLE customers(id INTEGER, place TEXT COLLATE NOCASE, PRIMARY KEY(place, id))",
          "CREATE TABLE orders(id INTEGER, place TEXT COLLATE NOCASE, customer_id INTEGER,
             buyer_place TEXT COLLATE NOCASE, PRIMARY KEY(place, id))",
          "CREATE TABLE lines(id INTEGER PRIMARY KEY, place TEXT COLLATE NOCASE,
             order_id INTEGER, qty INTEGER)",
          "INSERT INTO customers VALUES (11, 'a')",
          "INSERT INTO orders VALUES (1, 'a', 11, 'a'), (2, 'a', 11, 'a'), (3, 'A', 11, 'a')",
          "INSERT INTO lines VALUES (1, 'a', 1, 10), (2, 'A', 1, 20), (3, 'a', 2, 30)"
        ])

      engine = Selecto.configure!(places(), db, adapter: ExactSQLite)
      write = &Write.execute(engine, &1, tenant: "a")
      change = &%{"update" => %{"id" => 1}, "values" => &1}

      assert {:error, %{code: "no_reference"}} = write.(change.(%{"buyer_place" => "A"}))
      assert {:ok, _} = write.(change.(%{"buyer_place" => "a"}))

      assert {:error, %{code: "no_row"}} = write.(%{"delete" => %{"id" => 2, "place" => "A"}})
      assert {:error, %{code: "no_row"}} = write.(%{"delete" => %{"id" => 3}})

      of_A = %{"lines" => %{"update" => [%{"id" => 2, "qty" => 99}]}}
      assert {:error, %{code: "no_row_below"}} = write.(change.(of_A))

      # The database takes the line 2 for one of the order, so a delete stops there.
      assert {:error, %{code: "rows_below"}} = write.(%{"delete" => %{"id" => 1}})

      assert {:ok, _} = write.(change.(%{"lines" => %{"update" => [%{"id" => 1, "qty" => 11}]}}))
      assert {:ok, _} = write.(%{"delete" => %{"id" => 2, "place" => "a"}})

      assert {:ok, %{rows: [[1, 11], [2, 20]]}} =
               ExactSQLite.execute(db, "SELECT id, qty FROM lines ORDER BY id", [], [])

      assert {:ok, %{rows: [[1], [3]]}} =
               ExactSQLite.execute(db, "SELECT id FROM orders ORDER BY id", [], [])
    end
  end

  defp places do
    link = %{
      "to" => "customers",
      "on" => %{"customer_id" => "id", "buyer_place" => "place"},
      "cardinality" => "one",
      "join" => "left"
    }

    lines = %{
      "to" => "lines",
      "on" => %{"place" => "place", "id" => "order_id"},
      "cardinality" => "many",
      "join" => "left",
      "owned" => true,
      "key_compare" => "same",
      "write" => ["update", "delete"]
    }

    domain = %{
      "schema_version" => 3,
      "name" => "places",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => ["place", "id"],
        "rows" => %{"tenant" => "place"},
        "columns" => %{
          "id" => @integer,
          "place" => @string,
          "customer_id" => Map.put(@integer, "write", ["update"]),
          "buyer_place" => Map.put(@string, "write", ["update"])
        },
        "associations" => %{"buyer" => link, "lines" => lines}
      },
      "schemas" => %{
        "customers" => %{
          "source_table" => "customers",
          "primary_key" => ["place", "id"],
          "rows" => %{"tenant" => "place"},
          "columns" => %{"id" => @integer, "place" => @string}
        },
        "lines" => %{
          "source_table" => "lines",
          "primary_key" => "id",
          "rows" => "owned",
          "columns" => %{
            "id" => @integer,
            "place" => @string,
            "order_id" => @integer,
            "qty" => Map.put(@integer, "write", ["update"])
          }
        }
      },
      "writes" => %{"update" => %{}, "delete" => %{}}
    }

    assert Check.check(domain) == []
    domain
  end

  defp domain do
    one = &%{"to" => &1, "on" => &2, "cardinality" => "one", "join" => "left"}
    many = &Map.put(one.(&1, &2), "cardinality", "many")
    hidden = Map.put(@string, "hidden", true)

    table = fn name, key, columns, associations ->
      %{
        "source_table" => name,
        "primary_key" => key,
        "rows" => %{"tenant" => "org"},
        "columns" => Map.merge(%{key => @integer, "org" => @integer}, columns),
        "associations" => associations
      }
    end

    links = %{
      "schema" => "links",
      "from" => %{"id" => "customer_id"},
      "to" => %{"tag_id" => "id"}
    }

    %{
      "schema_version" => 3,
      "name" => "orders",
      "hidden_paths" => ["customer.secret"],
      "source" =>
        table.(
          "orders",
          "id",
          %{"customer_id" => @integer, "note" => @string, "pin" => hidden, "rank" => @integer},
          %{
            "customer" =>
              Map.put(one.("customers", %{"customer_id" => "id"}), "where", [
                ["eq", "active", true]
              ]),
            "quiet" => Map.put(one.("customers", %{"customer_id" => "id"}), "hidden", true),
            "visits" => many.("visits", %{"id" => "order_id"})
          }
        ),
      "schemas" => %{
        "customers" =>
          table.(
            "customers",
            "id",
            %{
              "name" => @string,
              "ssn" => hidden,
              "secret" => @string,
              "active" => %{"type" => "boolean"},
              "region_id" => @integer
            },
            %{
              "region" => one.("regions", %{"region_id" => "code"}),
              "tags" => "tags" |> many.(%{}) |> Map.delete("on") |> Map.put("through", links)
            }
          ),
        "regions" => table.("regions", "code", %{"name" => @string}, %{}),
        "tags" => table.("tags", "id", %{"word" => @string}, %{}),
        "links" => table.("links", "id", %{"customer_id" => @integer, "tag_id" => @integer}, %{}),
        "visits" =>
          "visits"
          |> table.("id", %{"site" => @string, "order_id" => @integer}, %{})
          |> Map.put("rows", %{"tenant" => "org", "site" => "site"})
      },
      "retarget" => %{
        "targets" => %{
          "customer" => %{"default_selected" => ["name"]},
          "customer.region" => %{},
          "customer.tags" => %{}
        }
      }
    }
  end

  defp engine(domain, quiet \\ nil) do
    domain =
      if quiet == :no_quiet,
        do: domain |> pop_in(["source", "associations", "quiet"]) |> elem(1),
        else: domain

    assert Check.check(domain) == []
    Selecto.configure!(domain, db(@rows), adapter: SelectoDBSQLite.Adapter)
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
