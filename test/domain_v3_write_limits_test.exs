defmodule Selecto.DomainV3WriteLimitsTest do
  @moduledoc """
  Each statement of a write keeps the tenant and the further scopes, also where an
  id exists once for each of them and the domain names only the id as its key.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Write
  alias SelectoDBSQLite.Adapter

  @rows %{"tenant" => "org_id", "site" => "site_no"}
  @plain %{"type" => "integer"}
  @writable %{"type" => "integer", "write" => ["insert", "update"]}
  @places [{7, 10}, {7, 20}, {8, 10}]

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE orders(id INTEGER, org_id INTEGER, site_no INTEGER, note INTEGER, PRIMARY KEY(org_id, site_no, id))",
          "CREATE TABLE lines(id INTEGER, org_id INTEGER, site_no INTEGER, order_id INTEGER, qty INTEGER, PRIMARY KEY(org_id, site_no, id))"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    for {org, site} <- @places, do: run(db, "INSERT INTO orders VALUES (1,?,?,0)", [org, site])

    %{db: db}
  end

  for {org, site} <- @places do
    @org org
    @site site

    test "an update by #{org}/#{site} changes its own row only", %{db: db} do
      assert {:ok, %{row: %{"org_id" => @org, "site_no" => @site, "note" => 5}}} =
               write(db, domain(), {@org, @site}, %{
                 "update" => %{"id" => 1},
                 "values" => %{"note" => 5},
                 "returning" => "all"
               })

      assert orders(db) == for({o, s} <- @places, do: [1, o, s, note({o, s}, {@org, @site})])
    end

    test "an upsert by #{org}/#{site} changes its own row only", %{db: db} do
      assert {:ok, _} =
               write(db, domain(), {@org, @site}, %{"upsert" => %{"id" => 1, "note" => 5}})

      assert orders(db) == for({o, s} <- @places, do: [1, o, s, note({o, s}, {@org, @site})])
    end

    test "a delete by #{org}/#{site} removes its own row only", %{db: db} do
      assert {:ok, _} = write(db, domain(), {@org, @site}, %{"delete" => %{"id" => 1}})
      assert orders(db) == for({o, s} <- @places, {o, s} != {@org, @site}, do: [1, o, s, 0])
    end

    test "rows below of #{org}/#{site} are changed and removed alone", %{db: db} do
      for {o, s} <- @places, id <- [1, 2], do: line(db, id, o, s, 0)
      entries = [%{"id" => 1, "qty" => 9}]

      assert {:ok, _} = write(db, domain(), {@org, @site}, below(%{"all" => entries}))

      assert lines(db) ==
               Enum.flat_map(@places, fn
                 {@org, @site} -> [[1, @org, @site, 9]]
                 {o, s} -> [[1, o, s, 0], [2, o, s, 0]]
               end)

      assert {:ok, _} =
               write(db, domain(), {@org, @site}, below(%{"delete" => [%{"id" => 1}]}))

      assert lines(db) ==
               for({o, s} <- @places, {o, s} != {@org, @site}, id <- [1, 2], do: [id, o, s, 0])
    end
  end

  test "a row of another tenant does not meet a required filter for this one", %{db: db} do
    domain = Map.put(domain(), "required_filters", [["eq", "note", 0]])
    run(db, "UPDATE orders SET note = 3 WHERE org_id = 7 AND site_no = 10", [])
    before = orders(db)

    for request <- [
          %{"update" => %{"id" => 1}, "values" => %{"note" => 0}},
          %{"delete" => %{"id" => 1}}
        ] do
      assert {:error, %{code: "no_row"}} = write(db, domain, {7, 10}, request)
      assert orders(db) == before
    end

    request = %{"update" => %{"id" => 1}, "values" => %{"note" => 4}}
    assert {:error, %{code: "left_filter"}} = write(db, domain, {7, 20}, request)
    assert orders(db) == before
  end

  test "a write with a member that it does not know is refused", %{db: db} do
    before = orders(db)

    for {member, value} <- [
          {"row_revision", "sr1_x"},
          {"retry_key", "k"},
          {"expected_count", 2},
          {"filters", [["eq", "note", 9]]},
          {"operation", "delete"}
        ],
        request <- [
          %{"update" => %{"id" => 1}, "values" => %{"note" => 5}},
          %{"upsert" => %{"id" => 1, "note" => 5}},
          %{"delete" => %{"id" => 1}}
        ] do
      assert {:error, %{code: "invalid_write"}} =
               write(db, domain(), {7, 10}, Map.put(request, member, value))

      assert orders(db) == before
    end

    request = %{"delete" => %{"id" => 1}, "values" => %{"note" => 5}}
    assert {:error, %{code: "invalid_write"}} = write(db, domain(), {7, 10}, request)
    assert orders(db) == before
  end

  test "without the name of its table a reference is to no row", %{db: db} do
    kind = fn word ->
      %{
        "type" => "string",
        "computed" => %{"kind" => "expression", "expression" => ["literal", word]}
      }
    end

    to =
      &%{
        "to" => &1,
        "on" => %{"about" => "id"},
        "cardinality" => "one",
        "join" => "left",
        "where" => [["eq", "kind", ["this", "kind"]]]
      }

    table = fn name, word ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "rows" => %{"tenant" => "org_id"},
        "columns" => %{"id" => @plain, "org_id" => @plain, "kind" => kind.(word)}
      }
    end

    domain = %{
      "schema_version" => 3,
      "name" => "notes",
      "source" => %{
        "source_table" => "notes",
        "primary_key" => "id",
        "rows" => %{"tenant" => "org_id"},
        "columns" => %{
          "id" => @plain,
          "org_id" => @plain,
          "about" => @writable,
          "kind" => %{"type" => "string", "write" => ["insert", "update"]}
        },
        "associations" => %{"buyer" => to.("buyers"), "vendor" => to.("vendors")}
      },
      "schemas" => %{"buyers" => table.("buyers", "b"), "vendors" => table.("vendors", "v")},
      "writes" => %{"insert" => %{}, "update" => %{}}
    }

    for statement <- [
          "CREATE TABLE notes(id INTEGER PRIMARY KEY, org_id INTEGER, about INTEGER, kind TEXT)",
          "CREATE TABLE buyers(id INTEGER PRIMARY KEY, org_id INTEGER)",
          "CREATE TABLE vendors(id INTEGER PRIMARY KEY, org_id INTEGER)",
          "INSERT INTO buyers VALUES (1,7),(2,8)",
          "INSERT INTO vendors VALUES (2,7),(1,8)",
          "INSERT INTO notes VALUES (1,7,1,'b')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    change = &write(db, domain, {7, nil}, %{"update" => %{"id" => 1}, "values" => &1})
    notes = fn -> run(db, "SELECT about, kind FROM notes", []) end

    # Vendor 1 and buyer 2 are another tenant's, and no table has the name x.
    for values <- [
          %{"kind" => "v"},
          %{"kind" => nil},
          %{"kind" => "x"},
          %{"about" => 2},
          %{"about" => 2, "kind" => "b"}
        ] do
      assert {values, {:error, "no_reference"}} ==
               {values, with({:error, error} <- change.(values), do: {:error, error.code})}

      assert notes.() == [[1, "b"]]
    end

    assert {:ok, _} = change.(%{"about" => 2, "kind" => "v"})
    assert notes.() == [[2, "v"]]
    assert {:ok, _} = change.(%{"about" => nil, "kind" => nil})
  end

  test "a row of another tenant does not meet the association's conditions for this one",
       %{db: db} do
    domain =
      put_in(domain(), ["source", "associations", "lines", "where"], [["eq", "qty", 0]])

    line(db, 1, 7, 10, 3)
    line(db, 1, 8, 10, 0)
    before = lines(db)

    assert {:error, %{code: "no_row_below"}} =
             write(db, domain, {7, 10}, below(%{"delete" => [%{"id" => 1}]}))

    assert lines(db) == before
  end

  test "a referenced row of another tenant does not meet the conditions for this one",
       %{db: db} do
    run(db, "ALTER TABLE orders ADD COLUMN customer_id INTEGER", [])

    run(
      db,
      "CREATE TABLE customers(id INTEGER, org_id INTEGER, site_no INTEGER, active INTEGER)",
      []
    )

    for {org, site, active} <- [{7, 10, 0}, {7, 20, 1}, {8, 10, 1}],
        do: run(db, "INSERT INTO customers VALUES (1,?,?,?)", [org, site, active])

    domain =
      domain()
      |> put_in(
        ["source", "columns", "customer_id"],
        Map.put(@writable, "refers_to", %{
          "schema" => "customers",
          "where" => [["eq", "active", 1]]
        })
      )
      |> put_in(["schemas", "customers"], %{
        "source_table" => "customers",
        "primary_key" => "id",
        "rows" => @rows,
        "columns" => columns(%{"active" => %{"type" => "integer"}})
      })

    request = %{"update" => %{"id" => 1}, "values" => %{"customer_id" => 1}}
    assert {:error, %{code: "no_reference"}} = write(db, domain, {7, 10}, request)
    assert {:ok, _} = write(db, domain, {8, 10}, request)

    assert run(db, "SELECT org_id, site_no, customer_id FROM orders ORDER BY 1, 2", []) ==
             [[7, 10, nil], [7, 20, nil], [8, 10, 1]]
  end

  defp domain do
    %{
      "schema_version" => 3,
      "name" => "RepeatedIds",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => @rows,
        "columns" => columns(%{"note" => @writable}),
        "associations" => %{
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
      },
      "schemas" => %{
        "lines" => %{
          "source_table" => "lines",
          "primary_key" => "id",
          "rows" => @rows,
          "columns" => columns(%{"order_id" => %{"type" => "integer"}, "qty" => @writable})
        }
      },
      "writes" => %{
        "insert" => %{},
        "update" => %{"returning" => "all"},
        "upsert" => %{"conflict_targets" => [["id"]]},
        "delete" => %{}
      }
    }
  end

  defp columns(more) do
    Map.merge(
      %{
        "id" => %{"type" => "integer", "write" => ["insert"]},
        "org_id" => %{"type" => "integer"},
        "site_no" => %{"type" => "integer"}
      },
      more
    )
  end

  defp below(changes), do: %{"update" => %{"id" => 1}, "values" => %{"lines" => changes}}

  defp write(db, domain, {org, site}, request) do
    {:ok, engine} = Selecto.configure(domain, db, adapter: Adapter)
    Write.execute(engine, request, tenant: org, scopes: %{"site" => site})
  end

  defp note(same, same), do: 5
  defp note(_place, _writer), do: 0

  defp line(db, id, org, site, qty),
    do: run(db, "INSERT INTO lines VALUES (?,?,?,1,?)", [id, org, site, qty])

  defp orders(db), do: run(db, "SELECT * FROM orders ORDER BY org_id, site_no, id", [])

  defp lines(db),
    do: run(db, "SELECT id, org_id, site_no, qty FROM lines ORDER BY org_id, site_no, id", [])

  defp run(db, sql, params) do
    {:ok, result} = Adapter.execute(db, sql, params, [])
    result.rows
  end
end
