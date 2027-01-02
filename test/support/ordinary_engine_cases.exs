defmodule SelectoTest.OrdinaryEngineCases do
  @moduledoc """
  Each limit of a format 3 domain holds in the ordinary engine (`Selecto.execute/1`,
  `SelectoUpdato.execute/3`), or what it cannot keep is refused. The rows are those of two
  tenants, 7 and 8. Order 3 and customer 3 belong to tenant 8.
  """

  # The tests of an adapter that writes load this file and give the `adapter`, which has to
  # open a database in memory. With `in_schema: "main"` the domain names each table with that
  # schema, and everything else has to be the same.
  defmacro __using__(opts) do
    quote location: :keep do
      @adapter unquote(opts[:adapter])
      @in_schema unquote(opts[:in_schema])

      @setup [
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INT, site_id INT, name TEXT, status TEXT, note TEXT, amount INT, customer_id INT)",
        "CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INT, name TEXT, active INT)",
        "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INT, sku TEXT, open INT)",
        "CREATE TABLE links (id INTEGER PRIMARY KEY, tenant_id INT, order_id INT, tag_id INT, live INT)",
        "CREATE TABLE tags (id INTEGER PRIMARY KEY, tenant_id INT, word TEXT)",
        "INSERT INTO customers VALUES (1,7,'live',1),(2,7,'gone',0),(3,8,'other',1)",
        "INSERT INTO orders VALUES (1,7,70,'a','open','N1',10,1),(2,7,71,'b','closed','N2',20,2),(3,8,80,'c','open','N3',30,3)",
        "INSERT INTO lines VALUES (1,1,'L1',1),(2,1,'L2',0),(3,3,'L3',1)",
        "INSERT INTO tags VALUES (1,7,'red'),(2,7,'blue')",
        "INSERT INTO links VALUES (1,7,1,1,1),(2,7,1,2,0)"
      ]

      @integer %{"type" => "integer"}
      @both ["insert", "update"]
      @domain %{
        "schema_version" => 3,
        "name" => "orders",
        "domain_version" => "1",
        "source" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{
            "id" => %{"type" => "integer", "write" => ["insert"]},
            "tenant_id" => @integer,
            "site_id" => @integer,
            "name" => %{"type" => "string", "write" => @both},
            "status" => %{"type" => "string", "write" => @both},
            "note" => %{"type" => "string"},
            "amount" => %{"type" => "integer", "write" => @both},
            "customer_id" => %{"type" => "integer", "write" => @both}
          },
          "associations" => %{
            "customer" => %{
              "to" => "customers",
              "on" => %{"customer_id" => "id"},
              "join" => "left",
              "cardinality" => "one"
            },
            "lines" => %{
              "to" => "lines",
              "on" => %{"id" => "order_id"},
              "join" => "left",
              "cardinality" => "many",
              "owned" => true
            }
          }
        },
        "schemas" => %{
          "customers" => %{
            "source_table" => "customers",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => @integer,
              "tenant_id" => @integer,
              "name" => %{"type" => "string"},
              "active" => %{"type" => "boolean", "hidden" => true}
            }
          },
          "lines" => %{
            "source_table" => "lines",
            "primary_key" => "id",
            "rows" => "owned",
            "columns" => %{
              "id" => @integer,
              "order_id" => @integer,
              "sku" => %{"type" => "string"},
              "open" => %{"type" => "boolean"}
            }
          }
        },
        "writes" => %{"insert" => %{}, "update" => %{}, "delete" => %{}}
      }

      @customer ["source", "associations", "customer"]
      @lines ["source", "associations", "lines"]
      @active [["eq", "active", true]]
      @open [["eq", "open", true]]
      @steps %{"open" => ["closed"], "closed" => []}

      setup do
        {:ok, connection} = @adapter.connect(database: ":memory:")
        for sql <- @setup, do: {:ok, _} = @adapter.execute(connection, sql, [], [])
        %{connection: connection}
      end

      describe "a read" do
        test "by an association gives the rows of its where, and no other association does", %{
          connection: connection
        } do
          any = @domain |> get_in(@customer) |> Map.put("where", [["not_null", "id"]])

          for where <- [
                @active,
                [["not_in", "name", ["gone"]]],
                [["not", ["eq", "name", "gone"]]]
              ] do
            change = [{@customer ++ ["where"], where}, {["source", "associations", "any"], any}]

            assert read(connection, change, ["id", "customer.name", "any.name"]) ==
                     [[1, "live", "live"], [2, nil, "gone"]]
          end

          closed = [{@lines ++ ["where"], @open}]
          assert read(connection, closed, ["id", "lines.sku"]) == [[1, "L1"], [2, nil]]
        end

        test "compares with the row before", %{connection: connection} do
          for {filter, names} <- [
                {["eq", "id", ["this", "customer_id"]], ["live", "gone"]},
                {["gt", "id", ["this", "amount"]], [nil, nil]},
                {["or", [["is_null", "id"], ["lte", "id", ["this", "amount"]]]], ["live", "gone"]}
              ] do
            rows = read(connection, [{@customer ++ ["where"], [filter]}], ["id", "customer.name"])
            assert {filter, Enum.map(rows, &List.last/1)} == {filter, names}
          end
        end

        test "is refused where the engine cannot keep the where, and only there", %{
          connection: connection
        } do
          for where <- [
                [["starts_with", "name", "li"]],
                [["not", ["eq", "id", ["this", "customer_id"]]]],
                [["ne", "name", ["context", "me"]]]
              ] do
            change = [{@customer ++ ["where"], where}]
            assert read(connection, change, ["id", "customer.name"]) == :unsupported_feature
            assert read(connection, change, ["id"]) == [[1], [2]]
          end
        end

        test "is refused by a join table with a where", %{connection: connection} do
          links = %{
            "source_table" => "links",
            "primary_key" => ["order_id", "tag_id"],
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "tenant_id" => @integer,
              "order_id" => @integer,
              "tag_id" => @integer,
              "live" => %{"type" => "boolean"}
            }
          }

          tags = %{
            "source_table" => "tags",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => @integer,
              "tenant_id" => @integer,
              "word" => %{"type" => "string"}
            }
          }

          through = %{
            "schema" => "links",
            "from" => %{"id" => "order_id"},
            "to" => %{"tag_id" => "id"}
          }

          change = fn through ->
            [
              {["schemas", "links"], links},
              {["schemas", "tags"], tags},
              {["source", "associations", "tags"],
               %{"to" => "tags", "join" => "left", "cardinality" => "many", "through" => through}}
            ]
          end

          assert connection |> read(change.(through), ["id", "tags.word"]) |> Enum.sort() ==
                   [[1, "blue"], [1, "red"], [2, nil]]

          # The join table is no obstacle to a write.
          assert write(connection, change.(through), &update(&1, 1, %{"name" => "x"})) == :ok
          assert write(connection, change.(through), &update(&1, 3, %{"name" => "x"})) != :ok

          limited = Map.put(through, "where", [["eq", "live", true]])
          assert read(connection, change.(limited), ["id", "tags.word"]) == :unsupported_feature
        end

        test "is refused of a table with a further scope, and of a derived table", %{
          connection: connection
        } do
          sites = [{["source", "rows"], %{"tenant" => "tenant_id", "site" => "site_id"}}]
          assert read(connection, sites, ["id"]) == :unsupported_feature

          joined = [
            {["schemas", "customers", "columns", "active", "hidden"], nil},
            {["schemas", "customers", "rows"], %{"tenant" => "tenant_id", "site" => "active"}}
          ]

          assert read(connection, joined, ["id", "customer.name"]) == :unsupported_feature
          assert read(connection, joined, ["id"]) == [[1], [2]]

          totals = %{
            "query" => %{
              "from" => "source",
              "group_by" => ["customer_id"],
              "select" => ["customer_id", %{"aggregate" => "count", "as" => "n"}]
            },
            "primary_key" => "customer_id",
            "columns" => %{"customer_id" => @integer, "n" => @integer}
          }

          derived = [
            {["schemas", "totals"], totals},
            {["source", "associations", "total"],
             %{
               "to" => "totals",
               "on" => %{"customer_id" => "customer_id"},
               "cardinality" => "one",
               "join" => "left"
             }}
          ]

          assert read(connection, derived, ["id", "total.n"]) == :unsupported_feature
        end

        test "keeps the required filters, or is refused", %{connection: connection} do
          for {filter, rows} <- [
                {["not_in", "status", ["closed"]], [[1]]},
                {["exists", "lines", ["eq", "open", true]], [[1]]},
                {["eq", "note", ["context", "me"]], :unsupported_feature},
                {["ne", "note", ["context", "me"]], :unsupported_feature},
                {["in", "note", ["context", "me"]], :unsupported_feature},
                {["exists", "lines", ["ne", "sku", ["context", "me"]]], :unsupported_feature},
                {["starts_with", "note", "N1"], :unsupported_feature}
              ] do
            change = [{["required_filters"], [filter]}]
            assert {filter, read(connection, change, ["id"])} == {filter, rows}

            if rows == :unsupported_feature,
              do: assert(write(connection, change, &update(&1, 1, %{"name" => "x"})) == rows)
          end
        end

        test "counts below an association within its where and that of the column", %{
          connection: connection
        } do
          count = %{
            "kind" => "association_aggregate",
            "association" => "lines",
            "function" => "count",
            "field" => "id"
          }

          column = &{["source", "columns", "n"], %{"type" => "integer", "computed" => &1}}
          assert [[1, 2] | _] = read(connection, [column.(count)], ["id", "n"])

          assert [[1, 1] | _] =
                   read(connection, [column.(Map.put(count, "where", @open))], ["id", "n"])

          assert [[1, 1] | _] =
                   read(connection, [{@lines ++ ["where"], @open}, column.(count)], ["id", "n"])
        end

        test "does not take a hidden association, except where the author does", %{
          connection: connection
        } do
          hidden = fn change ->
            change = [{@customer ++ ["hidden"], true}, {@lines ++ ["hidden"], true} | change]
            change |> domain() |> engine(connection, [])
          end

          for ask <- [
                &Selecto.select(&1, ["customer.name"]),
                &Selecto.filter(&1, {"customer.name", "live"}),
                &Selecto.order_by(&1, "customer.name"),
                &Selecto.filter(&1, {:related_exists, "customer"}),
                &Selecto.filter(&1, {:not, {:related_exists, "lines"}}),
                &Selecto.select(&1, [{:count, "lines.id"}]),
                &(&1 |> Selecto.retarget("customer") |> Selecto.select(["id"])),
                &Selecto.subselect(&1, [
                  %{target_schema: "lines", join_path: ["lines"], fields: [], alias: "below"}
                ])
              ] do
            answer = fn engine ->
              try do
                engine |> Selecto.select(["id"]) |> ask.() |> Selecto.execute() |> elem(0)
              rescue
                _error in [ArgumentError, Selecto.Error, Selecto.Retarget.Error] -> :error
              end
            end

            assert {ask, answer.(engine(domain([]), connection, []))} == {ask, :ok}
            assert {ask, answer.(hidden.([]))} == {ask, :error}
          end

          count = %{
            "kind" => "association_aggregate",
            "association" => "lines",
            "function" => "count",
            "field" => "id"
          }

          live = %{
            "kind" => "predicate",
            "expression" => ["exists", "customer", ["eq", "name", "live"]]
          }

          columns = [
            {["source", "columns", "count"], %{"type" => "integer", "computed" => count}},
            {["source", "columns", "live"], %{"type" => "boolean", "computed" => live}}
          ]

          own = Selecto.select(hidden.(columns), ["id", "count", "live"])
          assert {:ok, {rows, _, _}} = own |> Selecto.order_by("id") |> Selecto.execute()

          assert Enum.map(rows, fn [id, n, live] -> [id, n, live in [1, true]] end) == [
                   [1, 2, true],
                   [2, 0, false]
                 ]

          for filter <- [
                ["eq", "customer.name", "live"],
                ["exists", "customer", ["eq", "name", "live"]]
              ] do
            limited = Selecto.select(hidden.([{["required_filters"], [filter]}]), ["id"])
            assert {:ok, {[[1]], _, _}} = Selecto.execute(limited)
          end
        end

        test "calls a function only for a caller who has its capability", %{
          connection: connection
        } do
          change = [
            {["capabilities"], %{"math" => %{"operations" => ["read"]}}},
            {["functions"],
             %{
               "size" => %{
                 "kind" => "scalar",
                 "sql_name" => "abs",
                 "reads" => "none",
                 "returns" => "integer",
                 "args" => [%{"name" => "n", "type" => "integer", "source" => "selector"}],
                 "allowed_in" => ["select"],
                 "capability" => "math"
               }
             }}
          ]

          call = [{:udf, "size", ["amount"]}]
          assert_raise ArgumentError, ~r/size/, fn -> read(connection, change, call) end
          assert read(connection, change, call, capabilities: ["math"]) == [[10], [20]]
        end
      end

      describe "a write" do
        test "of a domain without further limits works", %{connection: connection} do
          assert write(connection, [], &insert(&1, %{"id" => 9, "customer_id" => 1})) == :ok
          assert write(connection, [], &update(&1, 1, %{"name" => "x"})) == :ok
          assert write(connection, [], &update(&1, 3, %{"name" => "x"})) == :cardinality_mismatch
        end

        test "is refused of a table with a further scope", %{connection: connection} do
          sites = [{["source", "rows"], %{"tenant" => "tenant_id", "site" => "site_id"}}]

          assert write(connection, sites, &update(&1, 1, %{"name" => "x"})) ==
                   :unsupported_feature

          assert write(connection, sites, &insert(&1, %{"id" => 9})) == :unsupported_feature
        end

        test "keeps the rules of a column, and never empties a required one", %{
          connection: connection
        } do
          range = [
            {["source", "columns", "amount", "rules"],
             [%{"between" => %{"min" => 1, "max" => 5}}]}
          ]

          assert write(connection, range, &insert(&1, %{"id" => 9, "amount" => 99})) != :ok
          assert write(connection, range, &update(&1, 1, %{"amount" => 99})) != :ok
          assert write(connection, range, &update(&1, 1, %{"amount" => 5})) == :ok

          required = [{["source", "columns", "name", "required"], true}]
          empty = &update(&1, 1, %{"name" => nil})
          assert write(connection, required, empty) == :missing_required_write_fields
          assert write(connection, required, &update(&1, 1, %{"amount" => 1})) == :ok
          assert stored(connection, "SELECT name, amount FROM orders WHERE id = 1") == [["a", 1]]
        end

        test "takes only the steps of a column", %{connection: connection} do
          change = [{["source", "columns", "status", "transitions"], @steps}]
          assert write(connection, change, &update(&1, 2, %{"status" => "open"})) != :ok
          assert write(connection, change, &update(&1, 1, %{"status" => "lost"})) != :ok
          assert write(connection, change, &update(&1, 1, %{"status" => nil})) != :ok
          assert write(connection, change, &update(&1, 2, %{"status" => "closed"})) == :ok
          assert write(connection, change, &update(&1, 1, %{"status" => "closed"})) == :ok
          assert write(connection, change, &insert(&1, %{"id" => 9, "status" => "closed"})) == :ok

          numbers = [{["source", "columns", "amount", "transitions"], %{"10" => ["11"]}}]
          assert write(connection, numbers, &update(&1, 2, %{"amount" => 11})) != :ok
          assert write(connection, numbers, &update(&1, 1, %{"amount" => 11})) == :ok
        end

        test "names a row that is there and the tenant's own", %{connection: connection} do
          key = {["source", "columns", "customer_id", "refers_to"], "customers"}
          gone = {["source", "associations", "customer"], nil}

          for change <- [[], [gone, key], [{@customer ++ ["where"], @active}]] do
            assert write(connection, change, &update(&1, 1, %{"customer_id" => 3})) != :ok
            # The where of an association says what is read by it, not what a key may name.
            assert write(connection, change, &update(&1, 1, %{"customer_id" => 2})) == :ok
          end

          limited = %{"schema" => "customers", "where" => [["eq", "name", "live"]]}
          change = [gone, put_elem(key, 1, limited)]
          assert write(connection, change, &update(&1, 1, %{"customer_id" => 2})) != :ok
        end

        test "names a row of a join table that is there and the tenant's own", %{
          connection: connection
        } do
          # An order leads through its customer to a site, which all tenants share.
          sites = %{
            "source_table" => "tags",
            "primary_key" => "id",
            "rows" => "shared",
            "columns" => %{"id" => @integer, "word" => %{"type" => "string"}}
          }

          through = %{
            "schema" => "customers",
            "from" => %{"customer_id" => "id"},
            "to" => %{"active" => "id"}
          }

          site = %{
            "to" => "sites",
            "cardinality" => "one",
            "join" => "left",
            "through" => through
          }

          change = [
            {["schemas", "sites"], sites},
            {["schemas", "customers", "columns", "active"], @integer},
            {["source", "associations", "site"], site}
          ]

          for change <- [change, [{@customer, nil} | change]] do
            assert write(connection, change, &update(&1, 1, %{"customer_id" => 3})) != :ok
            assert write(connection, change, &update(&1, 1, %{"customer_id" => 99})) != :ok
            assert write(connection, change, &insert(&1, %{"id" => 9, "customer_id" => 3})) != :ok
            assert write(connection, change, &update(&1, 1, %{"customer_id" => 2})) == :ok
            assert write(connection, change, &update(&1, 1, %{"customer_id" => nil})) == :ok
          end
        end

        test "names a row at each end of the join table that it writes", %{
          connection: connection
        } do
          stored(connection, "INSERT INTO tags VALUES (3,8,'theirs')")

          links = %{
            "source_table" => "links",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => @integer,
              "tenant_id" => @integer,
              "order_id" => @integer,
              "tag_id" => %{"type" => "integer", "write" => ["insert"]}
            }
          }

          tags = %{
            "source_table" => "tags",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{"id" => @integer, "tenant_id" => @integer}
          }

          through = %{
            "schema" => "links",
            "from" => %{"id" => "order_id"},
            "to" => %{"tag_id" => "id"}
          }

          change = [
            {["schemas", "links"], links},
            {["schemas", "tags"], tags},
            {["source", "associations", "tags"],
             %{"to" => "tags", "join" => "left", "cardinality" => "many", "through" => through}},
            {["source", "associations", "links"],
             %{
               "to" => "links",
               "on" => %{"id" => "order_id"},
               "join" => "left",
               "cardinality" => "many",
               "owned" => true,
               "write" => ["insert"]
             }}
          ]

          link = &insert(&1, %{"id" => &2, "links" => [%{"tag_id" => &3}]})
          assert write(connection, change, &link.(&1, 9, 3)) != :ok
          assert write(connection, change, &link.(&1, 9, 99)) != :ok
          assert write(connection, change, &link.(&1, 9, 2)) == :ok

          assert stored(connection, "SELECT order_id, tag_id FROM links WHERE order_id > 1") ==
                   [[9, 2]]
        end

        test "does not delete a row that may have rows below it", %{connection: connection} do
          delete = &(&1 |> SelectoUpdato.filter({"id", 1}) |> SelectoUpdato.delete())
          assert write(connection, [], delete) == :unsupported_feature
          assert write(connection, [{@lines, nil}], delete) == :ok
        end

        test "gets the values of the host, in the writes that the column names", %{
          connection: connection
        } do
          column = &{["source", "columns", "note"], %{"type" => "string", "value_from" => &1}}
          me = %{user_id: "me"}

          for {on, inserted, updated} <- [
                {%{}, "me", "N1"},
                {%{"on" => ["insert", "update"]}, "me", "me"},
                {%{"on" => ["update"]}, nil, "me"}
              ] do
            change = [column.(Map.put(on, "context", "user_id"))]
            assert write(connection, change, &insert(&1, %{"id" => 9, "note" => "x"}), me) != :ok
            assert write(connection, change, &insert(&1, %{"id" => 9}), me) == :ok
            assert write(connection, change, &update(&1, 1, %{"amount" => 1}), me) == :ok

            assert stored(connection, "SELECT note FROM orders WHERE id IN (1, 9) ORDER BY id") ==
                     [[updated], [inserted]]

            stored(connection, "DELETE FROM orders WHERE id = 9")
            stored(connection, "UPDATE orders SET note = 'N1' WHERE id = 1")
          end

          # A value that the host has to give and does not refuses the write.
          change = [column.(%{"context" => "user_id"})]
          assert write(connection, change, &insert(&1, %{"id" => 9})) != :ok
        end

        test "stores the default of a column in a new row that has no value for it", %{
          connection: connection
        } do
          note = &{["source", "columns", "note"], Map.merge(%{"type" => "string"}, &1)}
          hidden = note.(%{"default" => "std", "hidden" => true, "required" => true})
          open = note.(%{"default" => "std", "write" => @both, "required" => true})
          only_std = {["required_filters"], [["in", "note", ["std", "N1"]]]}
          upserts = {["writes", "upsert"], %{"conflict_targets" => [["tenant_id", "id"]]}}
          note_of = &stored(connection, "SELECT note FROM orders WHERE id = #{&1}")

          for change <- [[hidden], [open], [hidden, only_std]] do
            assert write(connection, change, &insert(&1, %{"id" => 9})) == :ok
            assert note_of.(9) == [["std"]]
            stored(connection, "DELETE FROM orders WHERE id = 9")

            # An update does not go back to it.
            assert write(connection, change, &update(&1, 1, %{"amount" => 11})) == :ok
            assert note_of.(1) == [["N1"]]
          end

          # A value that is given stays, NULL is no way round `required`, and nobody sets a
          # hidden column.
          assert write(connection, [open], &insert(&1, %{"id" => 9, "note" => "own"})) == :ok
          assert note_of.(9) == [["own"]]
          stored(connection, "DELETE FROM orders WHERE id = 9")
          assert write(connection, [open], &insert(&1, %{"id" => 9, "note" => nil})) != :ok
          assert write(connection, [hidden], &insert(&1, %{"id" => 9, "note" => "own"})) != :ok
          assert note_of.(9) == []

          # Rows below too.
          rows =
            &insert(&1, %{"id" => 9, "lines" => [%{"id" => 7}, %{"id" => 8, "sku" => "own"}]})

          id =
            {["schemas", "lines", "columns", "id"], %{"type" => "integer", "write" => ["insert"]}}

          assert write(connection, [id | lines(%{}, %{"default" => "std"})], rows) == :ok
          assert stored(connection, "SELECT sku FROM lines WHERE id > 6") == [["std"], ["own"]]

          # An upsert stores it in a new row and leaves the row that it finds as it is. The
          # key of this table has the tenant in it.
          for sql <- [
                "DROP TABLE orders",
                "CREATE TABLE orders (id INT, tenant_id INT, note TEXT, amount INT, PRIMARY KEY (tenant_id, id))",
                "INSERT INTO orders VALUES (1, 7, 'N1', 10)"
              ],
              do: stored(connection, sql)

          upserts = {["writes", "upsert"], %{"conflict_targets" => [["tenant_id", "id"]]}}

          upsert = fn row ->
            &(&1
              |> SelectoUpdato.upsert(row)
              |> SelectoUpdato.conflict_target(["tenant_id", "id"]))
          end

          for {column, id} <- [{hidden, 8}, {open, 9}], given <- [1, id] do
            row = upsert.(%{"id" => given, "amount" => given})
            assert write(connection, [upserts, column], row) == :ok
          end

          assert stored(connection, "SELECT id, note, amount FROM orders ORDER BY id") ==
                   [[1, "N1", 1], [8, "std", 8], [9, "std", 9]]
        end

        test "does an action for the row that it names, within the limits of the action", %{
          connection: connection
        } do
          close = %{
            "if" => [["eq", "status", "open"]],
            "inputs" => %{"amount" => %{"required" => true}},
            "update" => %{"status" => "closed", "amount" => ["input", "amount"]}
          }

          before = stored(connection, "SELECT id, status, amount FROM orders ORDER BY id")

          # Order 2 is closed already, order 3 is another tenant's, and an input is missing.
          for {id, inputs} <- [{2, %{"amount" => 5}}, {3, %{"amount" => 5}}, {1, %{}}] do
            assert {id, {:error, _code}} = {id, act(connection, close, id, inputs)}

            assert stored(connection, "SELECT id, status, amount FROM orders ORDER BY id") ==
                     before
          end

          assert act(connection, close, 1, %{"amount" => 5}) == :ok

          assert stored(connection, "SELECT id, status, amount FROM orders ORDER BY id") ==
                   [[1, "closed", 5], [2, "closed", 20], [3, "open", 30]]
        end

        test "refuses an action with cases or targets, and writes nothing", %{
          connection: connection
        } do
          kind = %{"kind" => %{"type" => "string", "required" => true}}
          closed = %{"status" => "closed"}

          fast = %{
            "id" => "fast",
            "when" => %{"kind" => "fast"},
            "update" => %{"amount" => 1}
          }

          slow = %{
            "id" => "slow",
            "when" => %{"kind" => "slow"},
            "update" => %{"amount" => 2}
          }

          before = stored(connection, "SELECT id, status, amount FROM orders ORDER BY id")

          for {word, action, inputs} <- [
                # The case sets a column beside those of the action.
                {"cases", %{"inputs" => kind, "update" => closed, "cases" => [fast, slow]},
                 %{"kind" => "fast"}},
                # No case matches.
                {"cases", %{"inputs" => kind, "update" => closed, "cases" => [fast, slow]},
                 %{"kind" => "other"}},
                # Only the cases say what the action does.
                {"cases", %{"inputs" => kind, "cases" => [fast, slow]}, %{"kind" => "fast"}},
                # One row is too few.
                {"targets", %{"targets" => %{"min" => 2, "max" => 50}, "update" => closed}, %{}},
                {"targets", %{"targets" => %{"max" => 50}, "update" => closed}, %{}},
                {"targets", %{"targets" => %{"max" => 1}, "update" => closed}, %{}},
                {"targets", %{"targets" => %{"max" => 50}, "delete" => true}, %{}}
              ],
              phase <- [:execute, :preview] do
            assert {word, action, phase, act(connection, action, 1, inputs, phase)} ==
                     {word, action, phase, {:error, :unsupported_feature}}

            assert stored(connection, "SELECT id, status, amount FROM orders ORDER BY id") ==
                     before

            # A host that plans by itself gets the same answer, with the word that is refused.
            intent = %{action: "act", target: %{"id" => 1}, inputs: inputs}
            engine = action |> acting() |> engine(connection, [])
            assert {:error, error} = SelectoUpdato.plan_domain_action(engine, intent)
            assert {error.code, error.details.unsupported} == {:unsupported_feature, word}
          end
        end

        test "refuses an action with collection_patches, and writes nothing", %{
          connection: connection
        } do
          below =
            lines(%{"left_out" => "delete"}, %{}) ++
              [{["schemas", "lines", "columns", "id"], Map.put(@integer, "write", ["insert"])}]

          list = %{
            "type" => "collection",
            "required" => true,
            "item" => %{"id" => %{}, "sku" => %{"required" => true}}
          }

          action = %{
            "inputs" => %{"lines" => list},
            "collection_patches" => %{
              "lines" => %{"target" => "lines", "from_input" => "lines"}
            }
          }

          rows = fn ->
            {stored(connection, "SELECT id, status FROM orders ORDER BY id"),
             stored(connection, "SELECT id, order_id, sku FROM lines ORDER BY id")}
          end

          before = rows.()

          for {id, write, line} <- [
                {1, %{"update" => %{"status" => "closed"}}, %{"id" => 1, "sku" => "new"}},
                {nil, %{"insert" => %{"id" => 9, "name" => "x"}}, %{"sku" => "new"}}
              ],
              phase <- [:execute, :preview] do
            action = Map.merge(action, write)

            assert {write, phase, act(connection, action, id, %{"lines" => [line]}, phase, below)} ==
                     {write, phase, {:error, :unsupported_feature}}

            assert rows.() == before
          end
        end
      end

      describe "an action" do
        test "is done only for a row that meets its if, with the values of the host", %{
          connection: connection
        } do
          done = %{"status" => "done"}
          act = &perform(connection, %{"if" => [&1], "update" => done}, %{"id" => &2}, %{}, &3)

          # Order 1 is open and has the amount 10 and the customer 1. Order 2 is closed and has
          # 20 and 2.
          for {condition, context, met} <- [
                {["eq", "amount", ["context", "most"]], %{most: 10}, [1]},
                {["ne", "amount", ["context", "most"]], %{most: 10}, [2]},
                {["lt", "amount", ["context", "most"]], %{most: 20}, [1]},
                {["gte", "amount", ["context", "most"]], %{most: 20}, [2]},
                {["between", "amount", 1, ["context", "most"]], %{most: 10}, [1]},
                {["in", "name", ["context", "names"]], %{names: ["a"]}, [1]},
                {["in", "name", ["context", "names"]], %{names: []}, []},
                {["not_in", "name", ["context", "names"]], %{names: ["a"]}, [2]},
                {["not_in", "name", ["context", "names"]], %{names: []}, [1, 2]},
                {["gt", "amount", ["field", "customer_id"]], %{}, [1, 2]},
                {["eq", "amount", ["field", "customer_id"]], %{}, []},
                {["lt", "amount", ["field", "customer_id"]], %{}, []},
                {["or", [["eq", "status", "open"], ["eq", "amount", 20]]], %{}, [1, 2]},
                {["and", [["eq", "status", "open"], ["eq", "amount", 20]]], %{}, []},
                {["not", ["eq", "status", "open"]], %{}, [2]},
                {["not_in", "status", ["open"]], %{}, [2]},
                {["not_null", "note"], %{}, [1, 2]},
                {["is_null", "note"], %{}, []}
              ],
              id <- [1, 2, 3] do
            before = orders(connection)
            right = if id in met, do: :ok, else: {:error, :cardinality_mismatch}

            assert {condition, id, act.(condition, id, context: context)} ==
                     {condition, id, right}

            assert orders(connection) == before or id in met

            stored(connection, "UPDATE orders SET status = 'open' WHERE id = 1")
            stored(connection, "UPDATE orders SET status = 'closed' WHERE id = 2")
            assert orders(connection) == before
          end
        end

        test "is refused if nobody knows what its if compares with", %{connection: connection} do
          before = orders(connection)

          for {condition, context, code} <- [
                {["ne", "name", ["context", "user"]], %{}, :missing_action_context_reference},
                {["ne", "name", ["context", "user"]], %{user: nil},
                 :missing_action_context_reference},
                {["lt", "name", ["context", "user"]], %{user: ["x"]},
                 :invalid_action_context_reference},
                {["in", "name", ["context", "names"]], %{}, :missing_action_context_reference},
                {["not_in", "name", ["context", "names"]], %{},
                 :missing_action_context_reference},
                {["not_in", "name", ["context", "names"]], %{names: "x"},
                 :invalid_action_context_reference},
                {["not_in", "name", ["x", ["context", "user"]]], %{},
                 :missing_action_context_reference},
                {["starts_with", "name", "a"], %{}, :unsupported_feature},
                {["exists", "lines"], %{}, :unsupported_feature},
                {["not", ["exists", "lines"]], %{}, :unsupported_feature}
              ],
              phase <- [:execute, :preview] do
            action = %{"if" => [condition], "update" => %{"status" => "done"}}
            opts = [context: context, phase: phase]

            assert {condition, context, perform(connection, action, %{"id" => 1}, %{}, opts)} ==
                     {condition, context, {:error, code}}

            assert orders(connection) == before
          end
        end

        test "names by an input only a row that a column could name", %{connection: connection} do
          stored(connection, "CREATE TABLE kinds (id INTEGER PRIMARY KEY, word TEXT)")
          stored(connection, "INSERT INTO kinds VALUES (5, 'both tenants use it')")

          # The association of the column would check the customer as well.
          change = [
            {@customer, nil},
            {["schemas", "kinds"],
             %{
               "source_table" => "kinds",
               "primary_key" => "id",
               "rows" => "shared",
               "columns" => %{"id" => @integer, "word" => %{"type" => "string"}}
             }}
          ]

          before = orders(connection)

          for {to, right} <- [
                {"kinds", %{5 => :ok, 6 => :cardinality_mismatch}},
                # Customer 3 is another tenant's, and there is no customer 9.
                {"customers", %{2 => :ok, 3 => :cardinality_mismatch, 9 => :cardinality_mismatch}}
              ],
              {id, right} <- right,
              {write, target} <- [
                {%{"update" => %{"customer_id" => ["input", "to"]}}, %{"id" => 1}},
                {%{"insert" => %{"id" => 9, "name" => "x", "customer_id" => ["input", "to"]}},
                 nil}
              ] do
            action = Map.put(write, "inputs", %{"to" => %{"refers_to" => to}})
            answer = perform(connection, action, target, %{"to" => id}, change: change)
            right = if right == :ok, do: :ok, else: {:error, right}
            assert {to, id, write, answer} == {to, id, write, right}

            assert orders(connection) == before or right == :ok
            stored(connection, "DELETE FROM orders WHERE id = 9")
            stored(connection, "UPDATE orders SET customer_id = 1 WHERE id = 1")
          end
        end

        test "is refused if a word of an input cannot be kept", %{connection: connection} do
          before = orders(connection)
          live = %{"schema" => "customers", "where" => @active}
          into = &%{"update" => %{&1 => ["input", "to"]}}
          item = %{"id" => %{"type" => "integer", "refers_to" => "customers"}}
          offered = %{"id" => %{"type" => "integer", "lookup_source" => "customers"}}
          note = %{"update" => %{"name" => "x"}}

          for {input, write, code} <- [
                {%{"refers_to" => live}, into.("customer_id"),
                 :foreign_key_condition_unsupported},
                # Nothing looks for a row that no column names.
                {Map.put(@integer, "refers_to", "customers"), note, :unsupported_feature},
                {Map.put(@integer, "refers_to", "customers"), %{"delete" => true},
                 :unsupported_feature},
                {%{"type" => "collection", "item" => item}, note, :unsupported_feature},
                # The host checks the rows that it offers, and is not asked here.
                {%{"lookup_source" => "customers"}, into.("customer_id"), :unsupported_feature},
                {%{"type" => "collection", "item" => offered}, note, :unsupported_feature}
              ],
              phase <- [:execute, :preview] do
            action = Map.put(write, "inputs", %{"to" => input})
            sent = if input["item"], do: [%{"id" => 1}], else: 1
            opts = [phase: phase, change: [{@customer, nil}]]
            answer = perform(connection, action, %{"id" => 1}, %{"to" => sent}, opts)
            assert {input, write, answer} == {input, write, {:error, code}}
            assert orders(connection) == before
          end
        end

        test "takes no null for a required input, and an input that is not sent leaves its column",
             %{connection: connection} do
          inputs = %{"name" => %{"required" => true}, "amount" => %{}}
          set = %{"name" => ["input", "name"], "amount" => ["input", "amount"]}
          change = [{["source", "columns", "amount", "default"], 4}]
          update = %{"inputs" => inputs, "update" => set}
          insert = %{"inputs" => inputs, "insert" => Map.put(set, "id", 9)}
          before = orders(connection)

          for {action, target} <- [{update, %{"id" => 1}}, {insert, nil}],
              sent <- [%{}, %{"name" => nil}, %{"name" => nil, "amount" => 1}] do
            assert perform(connection, action, target, sent, change: change) ==
                     {:error, :missing_required_action_input}

            assert orders(connection) == before
          end

          amounts = fn -> stored(connection, "SELECT amount FROM orders WHERE id IN (1, 9)") end

          assert perform(connection, update, %{"id" => 1}, %{"name" => "z"}, change: change) ==
                   :ok

          assert perform(connection, insert, nil, %{"name" => "z"}, change: change) == :ok
          assert amounts.() == [[10], [4]]

          null = %{"name" => "z", "amount" => nil}
          assert perform(connection, update, %{"id" => 1}, null, change: change) == :ok
          assert amounts.() == [[nil], [4]]

          # An update without anything to set looks for no row.
          optional = %{"inputs" => %{"amount" => %{}}, "update" => Map.take(set, ["amount"])}

          for id <- [1, 3, 99] do
            assert perform(connection, optional, %{"id" => id}, %{}, []) ==
                     {:error, :missing_action_changes}
          end
        end

        test "says so if it does not know what is asked for", %{connection: connection} do
          action = %{"inputs" => %{"name" => %{}}, "update" => %{"name" => ["input", "name"]}}
          before = orders(connection)

          for {target, inputs, opts, code} <- [
                {%{"id" => 1}, %{"name" => "z", "status" => "closed"}, [],
                 :invalid_action_intent},
                {%{"id" => 1, "site_id" => 99}, %{"name" => "z"}, [], :invalid_action_intent},
                {%{"id" => 1}, %{"name" => "z"}, [retry_key: "k"], :unsupported_feature},
                # The table has no revisions.
                {%{"id" => 1}, %{"name" => "z"}, [row_revision: "sr1_x"], :invalid_row_revision}
              ],
              phase <- [:execute, :preview] do
            answer = perform(connection, action, target, inputs, [phase: phase] ++ opts)
            assert {target, inputs, opts, answer} == {target, inputs, opts, {:error, code}}
            assert orders(connection) == before
          end

          engine = action |> acting() |> engine(connection, [])

          for {member, value, code} <- [
                {:context, %{user: 1}, :invalid_action_intent},
                {:confirmed, true, :invalid_action_intent},
                {:retry_key, "k", :unsupported_feature}
              ] do
            intent = %{:action => "act", :target => %{"id" => 1}, member => value}
            assert {:error, %{code: ^code}} = SelectoUpdato.plan_domain_action(engine, intent)
          end
        end

        test "compares the revision of its row", %{connection: connection} do
          action = %{"inputs" => %{"name" => %{}}, "update" => %{"name" => ["input", "name"]}}
          change = [{["source", "row_revision"], %{"columns" => ["amount"], "required" => true}}]

          # A revision is one of the domain, which says what the actions are.
          domain = acting(action, change)
          now = &Selecto.RowRevision.token(domain, @adapter, %{"id" => 1, "amount" => &1})
          before = orders(connection)

          for phase <- [:execute, :preview],
              {target, opts, code} <- [
                {%{"id" => 1}, [], :row_revision_required},
                {%{"id" => 1, "row_revision" => now.(9)}, [], :stale_revision},
                {%{"id" => 1}, [row_revision: now.(9)], :stale_revision},
                {%{"id" => 1, "row_revision" => now.(10)}, [row_revision: now.(9)],
                 :invalid_action_intent}
              ] do
            opts = [change: change, phase: phase] ++ opts

            assert {target, perform(connection, action, target, %{"name" => "z"}, opts)} ==
                     {target, {:error, code}}

            assert orders(connection) == before
          end

          for {target, opts} <- [
                {%{"id" => 1, "row_revision" => now.(10)}, []},
                {%{"id" => 1}, [row_revision: now.(10)]}
              ] do
            opts = [change: change] ++ opts
            assert perform(connection, action, target, %{"name" => "z"}, opts) == :ok
          end
        end

        test "deletes no row that may have rows below", %{connection: connection} do
          for owned <- [[], lines(%{}, %{})], id <- [1, 2], phase <- [:execute, :preview] do
            opts = [change: owned, phase: phase]

            assert perform(connection, %{"delete" => true}, %{"id" => id}, %{}, opts) ==
                     {:error, :unsupported_feature}
          end

          assert stored(connection, "SELECT id FROM orders ORDER BY id") == [[1], [2], [3]]
          assert stored(connection, "SELECT id FROM lines ORDER BY id") == [[1], [2], [3]]

          none = [change: [{@lines, nil}]]
          assert perform(connection, %{"delete" => true}, %{"id" => 2}, %{}, none) == :ok
          assert stored(connection, "SELECT id FROM orders ORDER BY id") == [[1], [3]]
        end

        test "gives one answer for a row that is not there, withheld or another tenant's", %{
          connection: connection
        } do
          change = [
            {["required_filters"], [["eq", "status", "open"]]},
            {@lines, nil}
          ]

          confirmed = %{"confirmation" => %{"required" => true}}

          for {action, phase} <- [
                {%{"update" => %{"name" => "x"}}, :execute},
                {%{"delete" => true}, :execute},
                {Map.put(confirmed, "update", %{"name" => "x"}), :execute},
                {Map.put(confirmed, "update", %{"name" => "x"}), :preview}
              ] do
            # Order 2 is closed, 3 is another tenant's, and there is no order 9.
            answers =
              for id <- [2, 3, 9] do
                engine = action |> acting(change) |> engine(connection, [])
                act = engine |> Selecto.action("act") |> SelectoUpdato.target(%{"id" => id})
                allowed = [capability_resolver: fn _request, _context -> :enabled end]
                assert {:error, error} = apply(SelectoUpdato, phase, [act, allowed])
                {error.code, error.message, error.details}
              end

            assert {action, length(Enum.uniq(answers))} == {action, 1}
          end
        end
      end

      describe "a column that says which table another one refers to" do
        test "is part of the reference", %{connection: connection} do
          to = fn table ->
            %{
              "to" => table,
              "on" => %{"amount" => "id"},
              "join" => "left",
              "cardinality" => "one",
              "where" => [["eq", "kind", ["this", "name"]]]
            }
          end

          kind = fn word ->
            %{
              "type" => "string",
              "computed" => %{"kind" => "expression", "expression" => ["literal", word]}
            }
          end

          tags = %{
            "source_table" => "tags",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{"id" => @integer, "tenant_id" => @integer, "kind" => kind.("tag")}
          }

          change = [
            {["schemas", "tags"], tags},
            {["schemas", "customers", "columns", "kind"], kind.("customer")},
            {["source", "associations", "about_tag"], to.("tags")},
            {["source", "associations", "about_customer"], to.("customers")}
          ]

          before = orders(connection)

          for row <- [%{"name" => "tag"}, %{"name" => nil}, %{"name" => "tag", "amount" => 1}] do
            assert write(connection, change, &update(&1, 1, row)) ==
                     :foreign_key_condition_unsupported

            assert orders(connection) == before
          end

          assert write(connection, change, &update(&1, 1, %{"status" => "x"})) == :ok

          # One association names one table, whatever its where says.
          one = Enum.drop(change, -1)
          assert write(connection, one, &update(&1, 1, %{"name" => "tag"})) == :ok
        end
      end

      describe "a revision over a column that the caller may not read" do
        test "is not given, and not taken", %{connection: connection} do
          amount = ["source", "columns", "amount"]
          revision = {["source", "row_revision"], %{"columns" => ["amount"]}}
          money = {["capabilities"], %{"money" => %{"operations" => ["select", "update"]}}}

          ask = fn change, opts ->
            engine = change |> domain() |> engine(connection, opts)

            {:ok, _rows, metadata} =
              engine |> Selecto.select(["id"]) |> Selecto.execute_with_metadata()

            token =
              Selecto.RowRevision.token(engine.domain, @adapter, %{"id" => 1, "amount" => 10})

            answer =
              engine.domain
              |> SelectoUpdato.new()
              |> update(1, %{"name" => "z"})
              |> SelectoUpdato.row_revision(token)
              |> SelectoUpdato.execute(engine, context: %{tenant_id: 7})

            {metadata[:row_revisions] != nil,
             with({:error, error} <- answer, do: error.code, else: (_ok -> :ok))}
          end

          assert ask.([revision], []) == {true, :ok}
          before = orders(connection)

          for change <- [
                [{amount, %{"type" => "integer", "hidden" => true}}],
                [{amount, Map.put(@integer, "selectable", false)}],
                [{amount, Map.put(@integer, "capability", "money")}, money]
              ] do
            assert {change, ask.([revision | change], [])} ==
                     {change, {false, :operation_forbidden}}

            assert orders(connection) == before
          end
        end
      end

      describe "rows below" do
        test "are inserted with the row above and within its limits", %{connection: connection} do
          with_lines = fn lines -> &insert(&1, %{"id" => 9, "name" => "x", "lines" => lines}) end

          for {more, columns, lines, right} <- [
                {%{}, %{}, [%{"sku" => "a"}, %{"sku" => "b"}], :ok},
                {%{"max_items" => 1}, %{}, [%{"sku" => "a"}, %{"sku" => "b"}], :refused},
                {%{"min_items" => 1}, %{}, [], :refused},
                {%{"max_changes" => 1}, %{}, [%{"sku" => "a"}, %{"sku" => "b"}], :refused},
                {%{"unique_by" => [["sku"]]}, %{}, [%{"sku" => "a"}, %{"sku" => "a"}], :refused},
                {%{}, %{"rules" => [%{"one_of" => ["a"]}]}, [%{"sku" => "b"}], :refused},
                {%{}, %{"required" => true}, [%{"sku" => nil}], :refused},
                {%{"where" => [["eq", "sku", "a"]]}, %{}, [%{"sku" => "b"}], :refused},
                {%{"where" => [["eq", "sku", "a"]]}, %{}, [%{"sku" => "a"}], :ok}
              ] do
            got = write(connection, lines(more, columns), with_lines.(lines))

            assert {more, columns, lines, if(got == :ok, do: :ok, else: :refused)} ==
                     {more, columns, lines, right}

            left = stored(connection, "SELECT count(*) FROM lines WHERE order_id = 9")
            assert left == [[if(right == :ok, do: length(lines), else: 0)]]
            stored(connection, "DELETE FROM lines WHERE order_id = 9")
            stored(connection, "DELETE FROM orders WHERE id = 9")
          end
        end

        test "are changed only below their own row, within the where and by a step", %{
          connection: connection
        } do
          change = &%{"update" => [%{"id" => &1, "sku" => &2}]}
          steps = %{"transitions" => %{"L1" => ["L9"], "L9" => []}}

          for {more, columns, order, sent} <- [
                {%{}, %{}, 1, change.(3, "z")},
                {%{}, %{}, 3, change.(3, "z")},
                {%{"where" => @open}, %{}, 1, change.(2, "z")},
                {%{"where" => @open}, %{}, 1, %{"delete" => [%{"id" => 2}]}},
                {%{"min_items" => 2}, %{}, 1, %{"delete" => [%{"id" => 1}]}},
                {%{"write" => @both}, %{}, 1, %{"delete" => [%{"id" => 1}]}},
                {%{}, steps, 1, change.(1, "z")},
                {%{}, %{"required" => true}, 1, change.(1, nil)}
              ] do
            got =
              write(
                connection,
                lines(more, columns),
                &update(&1, order, %{"amount" => 1, "lines" => sent})
              )

            assert {more, columns, got != :ok} == {more, columns, true}

            assert stored(connection, "SELECT id, sku FROM lines ORDER BY id") ==
                     [[1, "L1"], [2, "L2"], [3, "L3"]]
          end

          assert write(
                   connection,
                   lines(%{}, steps),
                   &update(&1, 1, %{"amount" => 1, "lines" => change.(1, "L9")})
                 ) ==
                   :ok

          assert stored(connection, "SELECT sku FROM lines WHERE id = 1") == [["L9"]]
        end

        test "are sent as a full list only where left_out says what happens", %{
          connection: connection
        } do
          full =
            &update(&1, 1, %{
              "amount" => 1,
              "lines" => %{mode: "full_set", items: [%{"id" => 1, "sku" => "z"}]}
            })

          for more <- [
                %{},
                %{"left_out" => "refuse"},
                %{"left_out" => "delete", "max_changes" => 5}
              ] do
            assert write(connection, lines(more, %{}), full) != :ok
          end

          assert write(connection, lines(%{"left_out" => "keep"}, %{}), full) == :ok
          assert stored(connection, "SELECT id FROM lines ORDER BY id") == [[1], [2], [3]]

          # The where keeps the closed line 2 from it.
          open = %{"left_out" => "delete", "where" => @open}
          none = &update(&1, 1, %{"amount" => 1, "lines" => %{mode: "full_set", items: []}})
          assert write(connection, lines(open, %{}), none) == :ok
          assert stored(connection, "SELECT id FROM lines ORDER BY id") == [[2], [3]]
        end
      end

      defp lines(more, columns) do
        association =
          @domain
          |> get_in(@lines)
          |> Map.merge(%{"write" => ["insert", "update", "delete"]})
          |> Map.merge(more)

        column = Map.merge(%{"type" => "string", "write" => @both}, columns)
        [{@lines, association}, {["schemas", "lines", "columns", "sku"], column}]
      end

      defp domain(change) do
        document =
          Enum.reduce(change, @domain, fn
            {path, nil}, document -> document |> pop_in(path) |> elem(1)
            {path, value}, document -> put_in(document, path, value)
          end)

        {:ok, domain} = document |> in_schema() |> Jason.encode!() |> Selecto.Domain.load_json()
        domain
      end

      defp in_schema(%{} = part) do
        Map.new(part, fn
          {"source_table", table} when @in_schema != nil ->
            {"source_table", "#{@in_schema}.#{table}"}

          {key, value} ->
            {key, in_schema(value)}
        end)
      end

      defp in_schema(part), do: part

      defp engine(domain, connection, opts),
        do:
          domain
          |> Selecto.configure!(connection, [adapter: @adapter] ++ opts)
          |> Selecto.with_tenant(7)

      defp read(connection, change, fields, opts \\ []) do
        query = change |> domain() |> engine(connection, opts) |> Selecto.select(fields)

        case query |> Selecto.order_by("id") |> Selecto.execute() do
          {:ok, {rows, _columns, _aliases}} -> Enum.map(rows, &Enum.to_list/1)
          {:error, error} -> error.code
        end
      end

      defp write(connection, change, build, context \\ %{}) do
        domain = domain(change)
        context = Map.put(context, :tenant_id, 7)

        case domain
             |> SelectoUpdato.new()
             |> build.()
             |> SelectoUpdato.execute(engine(domain, connection, []), context: context) do
          {:ok, _result} -> :ok
          {:error, error} -> error.code
        end
      end

      defp insert(operation, row), do: SelectoUpdato.insert(operation, row)

      defp update(operation, id, row),
        do: operation |> SelectoUpdato.filter({"id", id}) |> SelectoUpdato.update(row)

      defp acting(action, more \\ []) do
        action = Map.merge(%{"label" => "Act", "capability" => "act"}, action)

        domain(
          more ++
            [
              {["capabilities"], %{"act" => %{"operations" => ["action"]}}},
              {["actions"], %{"act" => action}}
            ]
        )
      end

      defp act(connection, action, id, inputs, phase \\ :execute, more \\ []) do
        target = id && %{"id" => id}
        perform(connection, action, target, inputs, phase: phase, change: more)
      end

      defp perform(connection, action, target, inputs, opts) do
        {phase, opts} = Keyword.pop(opts, :phase, :execute)
        {change, opts} = Keyword.pop(opts, :change, [])

        operation =
          action
          |> acting(change)
          |> engine(connection, [])
          |> SelectoUpdato.action("act")
          |> SelectoUpdato.target(target)
          |> SelectoUpdato.inputs(inputs)

        allowed = [capability_resolver: fn _request, _context -> :enabled end]

        case apply(SelectoUpdato, phase, [operation, allowed ++ opts]) do
          {:ok, _result} -> :ok
          {:error, error} -> {:error, error.code}
        end
      end

      defp orders(connection), do: stored(connection, "SELECT * FROM orders ORDER BY id")

      defp stored(connection, sql) do
        {:ok, result} = @adapter.execute(connection, sql, [], [])
        result.rows
      end
    end
  end
end
