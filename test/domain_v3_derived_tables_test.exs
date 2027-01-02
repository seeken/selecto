defmodule Selecto.DomainV3DerivedTablesTest do
  @moduledoc """
  A derived table is no table of the database. Here the database has tables with the names of
  their schemas, and they hold rows of tenant 20: nothing may read them.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Lookup, Query, Write}
  alias SelectoDBSQLite.Adapter

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}
  @rows %{"tenant" => "tenant_id"}

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE customers(id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, code TEXT, friend_id INTEGER)",
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, total INTEGER, parts TEXT)",
          "CREATE TABLE latest(id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, total INTEGER)",
          "CREATE TABLE codes(code TEXT PRIMARY KEY, label TEXT)",
          "CREATE TABLE pieces(id INTEGER, customer_id INTEGER, place INTEGER, part TEXT)",
          "INSERT INTO customers VALUES (1,10,'Ann','a',1),(2,20,'Bo','a',2)",
          "INSERT INTO orders VALUES (1,10,1,5,'[]'),(2,20,2,7,'[]')",
          "INSERT INTO latest VALUES (999,20,1,999)",
          "INSERT INTO codes VALUES ('a','wrong')",
          "INSERT INTO pieces VALUES (1,1,1,'wrong')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  for join <- ~w(left inner right full) do
    test "a query that reaches a derived table by a #{join} join is refused", %{db: db} do
      engine = engine(db, [], unquote(join))

      for request <- [
            %{"select" => ["id", "latest.total"]},
            %{"select" => ["id"], "filters" => [["exists", "latest", ["gt", "total", 0]]]},
            %{"select" => ["id"], "filters" => [["not", ["exists", "latest"]]]},
            %{
              "select" => ["name", %{"aggregate" => "count"}],
              "filters" => [["gt", "latest.total", 0]],
              "group_by" => ["name"]
            },
            %{"select" => ["latest.id"], "retarget" => "latest"},
            %{"select" => ["id", "codes.label"]},
            %{"select" => ["id"], "filters" => [["eq", "codes.label", "wrong"]]},
            %{
              "select" => ["id"],
              "order_by" => [%{"field" => "codes.label", "direction" => "asc"}]
            },
            %{"select" => ["id", "pieces.part"]},
            %{"select" => ["id", "friend.codes.label"]}
          ] do
        assert {request, :refused} ==
                 {request, outcome(Query.execute(engine, request, tenant: 10))}
      end

      request = %{"select" => ["id", "orders.total", "friend.name"]}
      assert {:ok, %{rows: [[1, 5, "Ann"]]}} = Query.execute(engine, request, tenant: 10)
    end
  end

  test "a required filter that reaches one refuses each query and write", %{db: db} do
    change = %{"update" => %{"id" => 1}, "values" => %{"name" => "Changed"}}
    look = %{"select" => ["name"]}

    engine = engine(db, [["exists", "latest"]])
    assert outcome(Query.execute(engine, look, tenant: 10)) == :refused
    assert outcome(Write.execute(engine, change, tenant: 10)) == :refused

    engine = engine(db, [])
    assert {:ok, %{rows: [["Ann"]]}} = Query.execute(engine, look, tenant: 10)
    assert {:ok, _} = Write.execute(engine, change, tenant: 10)
    assert {:ok, %{rows: [["Changed"]]}} = Query.execute(engine, look, tenant: 10)
  end

  test "a lookup whose filters reach one is refused", %{db: db} do
    engine = engine(db, [])

    look = fn filter ->
      Lookup.execute(
        engine,
        %{
          "format" => "selecto.lookup",
          "format_version" => 1,
          "for" => %{"column" => "friend_id"}
        },
        tenant: 10,
        filters: [filter]
      )
    end

    assert {:ok, %{"rows" => [_]}} = look.(["eq", "friend.name", "Ann"])

    for filter <- [["exists", "friend.latest"], ["eq", "friend.codes.label", "wrong"]] do
      assert {:error, %{status: 501}} = refusal = look.(filter)
      assert outcome(refusal) == :refused
    end
  end

  defp outcome({:error, %{code: "unsupported_feature", message: message}}) do
    if message =~ "is a derived table", do: :refused, else: message
  end

  defp outcome(other), do: other

  defp engine(db, filters, join \\ "left") do
    to = fn target, on, cardinality, join ->
      %{"to" => target, "on" => on, "cardinality" => cardinality, "join" => join}
    end

    latest = to.("latest", %{"id" => "customer_id"}, "many", join)
    codes = to.("codes", %{"code" => "code"}, "one", "left")
    written = %{"write" => ["update"]}

    people = %{
      "source_table" => "customers",
      "primary_key" => "id",
      "rows" => @rows,
      "columns" => %{
        "id" => @integer,
        "tenant_id" => @integer,
        "name" => @string,
        "code" => @string
      }
    }

    Selecto.configure!(
      %{
        "schema_version" => 3,
        "name" => "derived",
        "retarget" => %{"targets" => %{"latest" => %{}}},
        "writes" => %{"update" => %{}},
        "required_filters" => filters,
        "source" =>
          people
          |> put_in(["columns", "name"], Map.merge(@string, written))
          |> put_in(["columns", "friend_id"], Map.merge(@integer, written))
          |> Map.put("associations", %{
            "latest" => latest,
            "codes" => codes,
            "pieces" => to.("pieces", %{"id" => "customer_id"}, "many", "left"),
            "orders" => to.("orders", %{"id" => "customer_id"}, "many", "left"),
            "friend" => to.("people", %{"friend_id" => "id"}, "one", "left")
          }),
        "schemas" => %{
          "people" =>
            Map.merge(people, %{
              "label_field" => "name",
              "lookup" => %{"search" => ["name"]},
              "associations" => %{"latest" => %{latest | "join" => "left"}, "codes" => codes}
            }),
          "orders" => %{
            "source_table" => "orders",
            "primary_key" => "id",
            "rows" => @rows,
            "columns" => %{
              "id" => @integer,
              "tenant_id" => @integer,
              "customer_id" => @integer,
              "total" => @integer,
              "parts" => %{"type" => "array", "items" => "string"}
            }
          },
          "latest" => %{
            "primary_key" => "id",
            "columns" => %{"id" => @integer, "customer_id" => @integer, "total" => @integer},
            "query" => %{
              "from" => "orders",
              "select" => ["id", "customer_id", "total"],
              "per" => ["customer_id"],
              "order_by" => [["id", "desc"]],
              "limit" => 1
            }
          },
          "codes" => %{
            "primary_key" => "code",
            "columns" => %{"code" => @string, "label" => @string},
            "values" => [%{"code" => "a", "label" => "right"}]
          },
          "pieces" => %{
            "primary_key" => ["id", "place"],
            "columns" => %{
              "id" => @integer,
              "customer_id" => @integer,
              "place" => @integer,
              "part" => @string
            },
            "entries" => %{
              "from" => "orders",
              "field" => "parts",
              "value" => "part",
              "position" => "place"
            }
          }
        }
      },
      db,
      adapter: Adapter
    )
  end
end
