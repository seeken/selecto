defmodule SelectoTest.DomainV3TenantBytesCases do
  @moduledoc """
  `Selecto.Domain.V3.Query`, `Lookup` and `Write` take tenants, and sites, that a column's
  collation finds equal for different ones. The column types are those of
  `tenant_bytes_cases.json`. The module that uses this gives a `db` for each test.

  Customer 12 and line 21 are of the second tenant, customer 13 and line 22 of the third,
  and rows of the first name them.
  """
  import ExUnit.Assertions

  alias Selecto.Domain.V3.{Lookup, Query, Write}

  @file_name Path.join(__DIR__, "tenant_bytes_cases.json")
  @external_resource @file_name
  @cases @file_name |> File.read!() |> Jason.decode!()

  @integer %{"type" => "integer"}
  @written %{"type" => "integer", "write" => ["insert", "update"]}
  @tables ~w(vb_lines vb_orders vb_customers)

  defmacro __using__(opts) do
    quote do
      alias SelectoTest.DomainV3TenantBytesCases, as: Cases

      for column <- Cases.columns(unquote(opts[:database])),
          scope <- ["tenant", "site"],
          declared <- ["string", "citext"] do
        @tag column: column, scope: scope, declared: declared
        test "#{scope} as #{column["name"]}, declared #{declared}", %{db: db} = context do
          Cases.check(db, context.column, context.scope, context.declared)
        end
      end

      test "a number compares as a number", %{db: db} do
        Cases.check_numbers(db)
      end
    end
  end

  def columns(database), do: @cases["columns"][database]

  def check(db, column, scope, declared) do
    tenants = column["tenants"] || @cases["tenants"]
    Enum.each(column["setup"] || [], &sql!(db, &1))
    fill(db, column["type"], tenants)
    engine = Selecto.configure!(domain(scope, declared), db.connection, adapter: db.adapter)

    for {name, orders, customers} <- [
          {"a", [[1, "first"], [4, nil], [5, nil]], [11]},
          {"b", [[2, "second"]], [12]},
          {"c", [[3, "third"]], [13]}
        ] do
      check_reads(engine, caller(scope, tenants[name]), orders, customers)
    end

    me = caller(scope, tenants["a"])
    assert read(engine, me, exists("lines", ["eq", "qty", 1])) == [[1]]
    assert read(engine, me, exists("lines", ["eq", "qty", 2])) == []
    assert read(engine, me, %{"filters" => [["eq", "customer.name", "second"]]}) == []

    inner =
      scope
      |> domain(declared)
      |> put_in(["source", "associations", "customer", "join"], "inner")
      |> Selecto.configure!(db.connection, adapter: db.adapter)

    assert read(inner, me, %{"select" => ["id", "customer.name"]}) == [[1, "first"]]
    if scope == "tenant", do: check_all_tenants(db, declared)

    for other <- ["b", "c"] do
      check_named_places(db, column["type"], scope, declared, tenants, other)
      fill(db, column["type"], tenants)
    end

    for {name, request, code} <- refused() do
      before = rows(db)
      assert {^name, {:error, %{code: ^code}}} = {name, Write.execute(engine, request, me)}
      assert {name, rows(db)} == {name, before}
    end

    for {name, request, change} <- accepted() do
      fill(db, column["type"], tenants)
      before = rows(db)
      assert {^name, {:ok, _}} = {name, Write.execute(engine, request, me)}
      assert {name, rows(db)} == {name, change.(before)}
    end

    check_repeated_ids(db, engine, me, tenants)
    Enum.each(@tables, &sql!(db, "DROP TABLE #{&1}"))
    Enum.each(column["reset"] || [], &sql!(db, &1))
  end

  # An id that the second tenant has too. The database itself would take both rows for
  # one under a unique index on the tenant and the id.
  defp check_repeated_ids(db, engine, me, tenants) do
    sql!(db, "DELETE FROM vb_lines")
    sql!(db, "DELETE FROM vb_orders")

    sql!(
      db,
      "INSERT INTO vb_orders VALUES (1, 7, #{literal(tenants["b"])}, 12, 1), (1, 7, #{literal(tenants["a"])}, 11, 2)"
    )

    assert {:ok, _} = Write.execute(engine, update(%{"qty" => 9}), me)
    assert orders(db) == [[1, 11, 9], [1, 12, 1]]
    assert {:ok, _} = Write.execute(engine, %{"delete" => %{"id" => 1}}, me)
    assert orders(db) == [[1, 12, 1]]
  end

  # A report over all tenants: order 4 names a customer of the second tenant, order 5 one
  # of the third, and order 6 has no tenant.
  defp check_all_tenants(db, declared) do
    for join <- ~w(left inner right full), on <- [~w(customer_id), ~w(customer_id place)] do
      domain =
        "tenant"
        |> domain(declared)
        |> Map.delete("writes")
        |> Map.put("tenants", "all")
        |> put_in(["source", "associations"], %{
          "buyer" => %{
            "to" => "customers",
            "on" => Map.take(%{"customer_id" => "id", "place" => "place"}, on),
            "cardinality" => "one",
            "join" => join
          }
        })
        |> Map.delete("retarget")

      engine = Selecto.configure!(domain, db.connection, adapter: db.adapter)
      none = if join in ["left", "full"], do: [[4, nil], [5, nil], [6, nil]], else: []

      assert read(engine, [], %{"select" => ["id", "buyer.name"]}) ==
               [[1, "first"], [2, "second"], [3, "third"]] ++ none

      assert read(engine, [], %{"filters" => [["eq", "buyer.name", "second"]]}) == [[2]]
      assert read(engine, [], exists("buyer", ["eq", "name", "third"])) == [[3]]
    end
  end

  # Orders that name the place of their customer in a column of their own. Order 1 names
  # customer 11 by the place of another tenant, order 4 by its right one, and order 5
  # names customer 13, of the third, by the place of the first.
  defp check_named_places(db, type, scope, declared, tenants, other) do
    [right, wrong] = Enum.map(["a", other], &literal(tenants[&1]))

    for statement <- [
          "ALTER TABLE vb_orders ADD COLUMN buyer_place #{type}",
          "UPDATE vb_orders SET buyer_place = #{right}",
          "UPDATE vb_orders SET buyer_place = #{wrong} WHERE id = 1",
          "UPDATE vb_orders SET customer_id = 11 WHERE id = 4"
        ],
        do: sql!(db, statement)

    for join <- ~w(left inner right full) do
      buyer = %{
        "to" => "customers",
        "on" => %{"customer_id" => "id", "buyer_place" => "place"},
        "cardinality" => "one",
        "join" => join
      }

      engine =
        scope
        |> domain(declared)
        |> Map.delete("writes")
        |> put_in(["source", "columns", "buyer_place"], %{"type" => declared})
        |> put_in(["source", "associations"], %{"buyer" => buyer})
        |> Map.put("retarget", %{"targets" => %{"buyer" => %{}}})
        |> Selecto.configure!(db.connection, adapter: db.adapter)

      me = caller(scope, tenants["a"])
      found = read(engine, me, %{"select" => ["id", "buyer.name"]})

      assert {join, found} ==
               {join,
                if(join in ["left", "full"],
                  do: [[1, nil], [4, "first"], [5, nil]],
                  else: [[4, "first"]]
                )}

      assert read(engine, me, %{"filters" => [["eq", "buyer.name", "first"]]}) == [[4]]
      assert read(engine, me, exists("buyer", ["eq", "name", "first"])) == [[4]]

      for {order, customers} <- [{1, []}, {4, [[11]]}, {5, []}] do
        retarget = %{
          "retarget" => "buyer",
          "select" => ["buyer.id"],
          "filters" => [["eq", "id", order]]
        }

        assert {:ok, %{rows: rows}} = Query.execute(engine, retarget, me)
        assert {order, rows} == {order, customers}
      end
    end
  end

  def check_numbers(db) do
    fill(db, "INTEGER", %{"a" => 1, "b" => 2, "c" => 3})

    for scope <- ["tenant", "site"], declared <- ["integer", "bigint"] do
      engine = Selecto.configure!(domain(scope, declared), db.connection, adapter: db.adapter)
      check_reads(engine, caller(scope, 2), [[2, "second"]], [12])

      assert {:ok, _} =
               Write.execute(
                 engine,
                 %{"update" => %{"id" => 2}, "values" => %{"qty" => 2}},
                 caller(scope, 2)
               )
    end

    Enum.each(@tables, &sql!(db, "DROP TABLE #{&1}"))
  end

  defp check_reads(engine, caller, orders, customers) do
    assert read(engine, caller, %{}) == Enum.map(orders, &Enum.take(&1, 1))
    assert read(engine, caller, %{"select" => ["id", "customer.name"]}) == orders

    retarget = %{
      "retarget" => "customer",
      "select" => ["customer.id"],
      "order_by" => [%{"field" => "customer.id", "direction" => "asc"}]
    }

    assert {:ok, %{rows: rows}} = Query.execute(engine, retarget, caller)
    assert List.flatten(rows) == customers

    lookup = %{
      "format" => "selecto.lookup",
      "format_version" => 1,
      "for" => %{"column" => "customer_id"}
    }

    assert {:ok, %{"rows" => found}} = Lookup.execute(engine, lookup, caller)
    assert Enum.map(found, & &1["key"]) == customers
  end

  # Each of these names a row of another tenant.
  defp refused do
    [
      {"an update", %{"update" => %{"id" => 2}, "values" => %{"qty" => 9}}, "no_row"},
      {"a delete", %{"delete" => %{"id" => 3}}, "no_row"},
      {"a reference", update(%{"customer_id" => 12}), "no_reference"},
      {"a line below", lines(%{"delete" => [%{"id" => 21}]}), "no_row_below"},
      {"a list of lines", lines(%{"all" => [%{"id" => 22, "qty" => 9}]}), "write_failed"},
      {"a delete above lines of others", %{"delete" => %{"id" => 1}}, "rows_below"}
    ]
  end

  defp accepted do
    [
      {"an own update", update(%{"qty" => 9, "customer_id" => 11}),
       fn {[[1, 11, 1] | orders], lines} -> {[[1, 11, 9] | orders], lines} end},
      {"an own upsert", %{"upsert" => %{"id" => 1, "qty" => 9}},
       fn {[[1, 11, 1] | orders], lines} -> {[[1, 11, 9] | orders], lines} end},
      {"an own delete", %{"delete" => %{"id" => 4}},
       fn {orders, lines} -> {List.delete(orders, [4, 12, 4]), lines} end},
      {"an own list of lines", lines(%{"all" => [%{"id" => 20, "qty" => 9}]}),
       fn {orders, [_ | lines]} -> {orders, [[20, 1, 9] | lines]} end},
      {"no lines", lines(%{"all" => []}), fn {orders, [_ | lines]} -> {orders, lines} end}
    ]
  end

  defp update(values), do: %{"update" => %{"id" => 1}, "values" => values}
  defp lines(changes), do: update(%{"lines" => changes})
  defp exists(path, filter), do: %{"filters" => [["exists", path, filter]]}

  defp read(engine, caller, request) do
    ask =
      Map.merge(
        %{"select" => ["id"], "order_by" => [%{"field" => "id", "direction" => "asc"}]},
        request
      )

    assert {:ok, %{rows: rows}} = Query.execute(engine, ask, caller)
    rows
  end

  defp caller("tenant", value), do: [tenant: value]
  defp caller("site", value), do: [tenant: 7, scopes: %{"site" => value}]

  defp domain(scope, declared) do
    rows =
      if scope == "tenant",
        do: %{"tenant" => "place"},
        else: %{"tenant" => "org_id", "site" => "place"}

    table = fn name, columns ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "rows" => rows,
        "columns" =>
          Map.merge(
            %{
              "id" => %{"type" => "integer", "write" => ["insert"]},
              "org_id" => @integer,
              "place" => %{"type" => declared}
            },
            columns
          )
      }
    end

    customers =
      "vb_customers"
      |> table.(%{"name" => %{"type" => "string"}})
      |> Map.merge(%{"label_field" => "name", "lookup" => %{}})

    orders = table.("vb_orders", %{"qty" => @written, "customer_id" => @written})

    associations = %{
      "customer" => %{
        "to" => "customers",
        "on" => %{"customer_id" => "id"},
        "cardinality" => "one",
        "join" => "left"
      },
      "lines" => %{
        "to" => "lines",
        "on" => %{"id" => "order_id"},
        "cardinality" => "many",
        "join" => "left",
        "owned" => true,
        "write" => ["insert", "update", "delete"],
        "left_out" => "delete"
      }
    }

    %{
      "schema_version" => 3,
      "name" => "places",
      "source" => Map.put(orders, "associations", associations),
      "schemas" => %{
        "customers" => customers,
        "lines" => table.("vb_lines", %{"order_id" => @integer, "qty" => @written})
      },
      "retarget" => %{"targets" => %{"customer" => %{}}},
      "writes" => %{
        "insert" => %{},
        "update" => %{},
        "delete" => %{},
        "upsert" => %{"conflict_targets" => [["id"]]}
      }
    }
  end

  defp fill(db, type, tenants) do
    [a, b, c] = Enum.map(~w(a b c), &literal(tenants[&1]))
    head = "id INTEGER PRIMARY KEY, org_id INTEGER, place #{type}"

    for statement <-
          Enum.map(@tables, &"DROP TABLE IF EXISTS #{&1}") ++
            [
              "CREATE TABLE vb_customers (#{head}, name VARCHAR(20))",
              "CREATE TABLE vb_orders (id INTEGER, org_id INTEGER, place #{type}, customer_id INTEGER, qty INTEGER)",
              "CREATE TABLE vb_lines (#{head}, order_id INTEGER, qty INTEGER)",
              "INSERT INTO vb_customers VALUES (11, 7, #{a}, 'first'), (12, 7, #{b}, 'second'), (13, 7, #{c}, 'third')",
              "INSERT INTO vb_orders VALUES (1, 7, #{a}, 11, 1), (2, 7, #{b}, 12, 2), (3, 7, #{c}, 13, 3), (4, 7, #{a}, 12, 4), (5, 7, #{a}, 13, 5), (6, 7, NULL, 11, 6)",
              "INSERT INTO vb_lines VALUES (20, 7, #{a}, 1, 1), (21, 7, #{b}, 1, 2), (22, 7, #{c}, 1, 3)"
            ],
        do: sql!(db, statement)
  end

  defp literal(value) when is_integer(value), do: value
  defp literal(value), do: "'#{value}'"

  defp rows(db) do
    {orders(db), sql!(db, "SELECT id, order_id, qty FROM vb_lines ORDER BY id")}
  end

  defp orders(db),
    do: sql!(db, "SELECT id, customer_id, qty FROM vb_orders ORDER BY id, customer_id")

  defp sql!(db, statement) do
    assert {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    Map.get(result, :rows)
  end
end
