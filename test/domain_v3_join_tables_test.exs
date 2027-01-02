defmodule Selecto.DomainV3JoinTablesTest do
  @moduledoc """
  Ann has tag 2, and Bea has none. The modules of format 3 do not read a join table
  (`through`), so they refuse the association: nobody is shown a tag that is not theirs.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.{Lookup, Query, Write}
  alias SelectoDBSQLite.Adapter

  @integer %{"type" => "integer"}
  @string %{"type" => "string"}

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE people(id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, friend_id INTEGER)",
          "CREATE TABLE tags(id INTEGER PRIMARY KEY, tenant_id INTEGER, word TEXT)",
          "CREATE TABLE links(id INTEGER PRIMARY KEY, tenant_id INTEGER, person_id INTEGER, tag_id INTEGER)",
          "INSERT INTO people VALUES (1,10,'Ann',1),(2,10,'Bea',1)",
          "INSERT INTO tags VALUES (1,10,'one'),(2,10,'two'),(3,20,'far')",
          "INSERT INTO links VALUES (1,10,1,2)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  for join <- ~w(left inner) do
    test "a query through a join table by a #{join} join is refused", %{db: db} do
      engine = engine(db, [], unquote(join))

      for request <- [
            %{"select" => ["id", "tags.word"]},
            %{"select" => ["id"], "filters" => [["exists", "tags"]]},
            %{"select" => ["id"], "filters" => [["not", ["exists", "tags"]]]},
            %{"select" => ["id"], "filters" => [["exists", "friend.tags"]]},
            %{
              "select" => ["name", %{"aggregate" => "count"}],
              "group_by" => ["name"],
              "filters" => [["eq", "tags.word", "two"]]
            },
            %{"select" => ["tags.word"], "retarget" => "tags"}
          ] do
        assert {request, :refused} ==
                 {request, outcome(Query.execute(engine, request, tenant: 10))}
      end

      assert {:ok, %{rows: [[1, "Ann"], [2, "Ann"]]}} =
               Query.execute(engine, %{"select" => ["id", "friend.name"]}, tenant: 10)
    end
  end

  test "a required filter through a join table refuses each query and write", %{db: db} do
    tagged = engine(db, [["exists", "tags"]])
    names = %{"select" => ["name"]}
    change = %{"update" => %{"id" => 2}, "values" => %{"name" => "Changed"}}

    assert outcome(Query.execute(tagged, names, tenant: 10)) == :refused
    assert outcome(Write.execute(tagged, change, tenant: 10)) == :refused

    engine = engine(db, [])
    assert {:ok, %{rows: [["Ann"], ["Bea"]]}} = Query.execute(engine, names, tenant: 10)
    assert {:ok, _} = Write.execute(engine, change, tenant: 10)
  end

  test "a lookup whose filter goes through a join table is refused", %{db: db} do
    request = %{
      "format" => "selecto.lookup",
      "format_version" => 1,
      "for" => %{"column" => "friend_id"}
    }

    assert {:error, %{status: 501}} =
             refusal =
             Lookup.execute(engine(db, []), request,
               tenant: 10,
               filters: [["exists", "friend.tags"]]
             )

    assert outcome(refusal) == :refused
  end

  defp outcome({:error, %{code: "unsupported_feature", message: message}}) do
    if message =~ "join table", do: :refused, else: message
  end

  defp outcome(other), do: other

  defp engine(db, filters, join \\ "left") do
    table = fn name, columns ->
      %{
        "source_table" => name,
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => Map.merge(%{"id" => @integer, "tenant_id" => @integer}, columns)
      }
    end

    tags = fn join ->
      %{
        "to" => "tags",
        "cardinality" => "many",
        "join" => join,
        "through" => %{
          "schema" => "links",
          "from" => %{"id" => "person_id"},
          "to" => %{"tag_id" => "id"}
        }
      }
    end

    friend = %{
      "to" => "friends",
      "on" => %{"friend_id" => "id"},
      "cardinality" => "one",
      "join" => "left"
    }

    written = %{"write" => ["update"]}

    Selecto.configure!(
      %{
        "schema_version" => 3,
        "name" => "tagged",
        "retarget" => %{"targets" => %{"tags" => %{}}},
        "required_filters" => filters,
        "writes" => %{"update" => %{}},
        "source" =>
          "people"
          |> table.(%{
            "name" => Map.merge(@string, written),
            "friend_id" => Map.merge(@integer, written)
          })
          |> Map.put("associations", %{"tags" => tags.(join), "friend" => friend}),
        "schemas" => %{
          "friends" =>
            "people"
            |> table.(%{"name" => @string})
            |> Map.merge(%{
              "label_field" => "name",
              "lookup" => %{},
              "associations" => %{"tags" => tags.("left")}
            }),
          "tags" => table.("tags", %{"word" => @string}),
          "links" => table.("links", %{"person_id" => @integer, "tag_id" => @integer})
        }
      },
      db,
      adapter: Adapter
    )
  end
end
