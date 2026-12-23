defmodule Selecto.TaggingListTest do
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE tl_posts(id INTEGER PRIMARY KEY,title TEXT)",
          "CREATE TABLE tl_tags(id INTEGER PRIMARY KEY,name TEXT,code TEXT)",
          "CREATE TABLE tl_post_tags(post_id INTEGER,tag_id INTEGER)",
          "INSERT INTO tl_posts VALUES(1,'one'),(2,'two'),(3,'none')",
          "INSERT INTO tl_tags VALUES(1,'red','R'),(2,'blue','B')",
          "INSERT INTO tl_post_tags VALUES(1,1),(1,2),(2,2)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  test "a tagging join lists the tags of each row", %{db: db} do
    assert lists(configure(domain(), db), "tags_list", ", ") == [~w(blue red), ["blue"], nil]

    coded = put_in(domain(), [:joins, :tags, :tag_field], :code)
    assert lists(configure(coded, db), "tags_list", ", ") == [~w(B R), ["B"], nil]
  end

  test "a filter on the tags narrows the list", %{db: db} do
    query = domain() |> configure(db) |> Selecto.filter({"tags.name", "blue"})
    assert lists(query, "tags_list", ", ") == [["blue"], ["blue"]]
  end

  test "a query names the field and the delimiter itself", %{db: db} do
    query = configure(domain(), db)
    assert lists(query, {:string_agg, "tags.name", "|"}, "|") == [~w(blue red), ["blue"], nil]
    assert lists(query, {:string_agg, "tags.name", "'"}, "'") == [~w(blue red), ["blue"], nil]
  end

  test "a filtered aggregate still takes a filter in the third place", %{db: db} do
    query =
      domain()
      |> configure(db)
      |> Selecto.select([{:count, "tags.id", [{"tags.name", "blue"}]}])

    assert {:ok, {[[2]], _, _}} = Selecto.execute(query)
  end

  test "a withheld tag field is not listed", %{db: db} do
    query = domain() |> Map.put(:redact_fields, ["tags.name"]) |> configure(db)

    for selector <- ["tags_list", {:string_agg, "tags.name", ", "}] do
      assert_raise ArgumentError, ~r/not found/, fn -> lists(query, selector, ", ") end
    end
  end

  defp lists(query, selector, delimiter) do
    query =
      query
      |> Selecto.select(["id", selector])
      |> Selecto.group_by(["id"])
      |> Selecto.order_by(["id"])

    assert {:ok, {rows, _, _}} = Selecto.execute(query)
    for [_id, list] <- rows, do: list && list |> String.split(delimiter) |> Enum.sort()
  end

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp domain do
    tags = %{
      queryable: :tags,
      field: :tags,
      cardinality: :many,
      join_through: "tl_post_tags",
      join_keys: [{:post_id, :id}, {:tag_id, :id}]
    }

    %{
      name: "posts",
      source: relation("tl_posts", %{id: :integer, title: :string}, %{tags: tags}),
      schemas: %{tags: relation("tl_tags", %{id: :integer, name: :string, code: :string}, %{})},
      joins: %{tags: %{type: :tagging, tag_field: :name}}
    }
  end

  defp relation(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: associations,
      redact_fields: []
    }
  end
end
