defmodule Selecto.JsonColumnSchemaTest do
  @moduledoc "A path into a JSON column has the type that the column's `schema:` declares."
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  @schema %{
    n: %{type: :integer},
    ok: %{type: :boolean},
    day: %{type: :date},
    at: %{type: :datetime},
    price: %{type: :decimal},
    note: %{type: :string},
    box: %{type: :object, schema: %{x: %{type: :integer}}}
  }

  @text_schema %{
    "n" => %{"type" => "integer"},
    "ok" => %{"type" => "boolean"},
    "day" => %{"type" => "date"},
    "at" => %{"type" => "datetime"},
    "price" => %{"type" => "decimal"},
    "note" => %{"type" => "string"},
    "box" => %{"type" => "object", "schema" => %{"x" => %{"type" => "integer"}}}
  }

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE docs (id INTEGER PRIMARY KEY, metadata TEXT)",
          ~s|INSERT INTO docs VALUES (1, '{"n":2,"ok":true,"day":"2026-01-02","at":"2026-01-02T10:00:00Z","price":"1.50","note":"5","box":{"x":3}}')|,
          ~s|INSERT INTO docs VALUES (2, '{"n":10,"ok":false,"day":"2026-02-02","at":"2026-01-02T12:00:00+05:00","price":12.25,"note":"10","box":{"x":20}}')|,
          "INSERT INTO docs VALUES (3, '{}')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  for {name, schema} <- [atom: @schema, text: @text_schema] do
    test "filters compare the declared type (#{name} keys)", %{connection: connection} do
      docs = configure(connection, unquote(Macro.escape(schema)))

      for {filter, ids} <- [
            {{"metadata.n", {:gt, 5}}, [2]},
            {{"metadata.n", 10}, [2]},
            {{"metadata.n", "10"}, [2]},
            {{"metadata.n", {:ne, 2}}, [2]},
            {{"metadata.n", {:in, [2, 3]}}, [1]},
            {{"metadata.n", {:not_in, [2, 3]}}, [2]},
            {{"metadata.n", {:between, 1, 5}}, [1]},
            {{"metadata.n", nil}, [3]},
            {{"metadata.n", :not_null}, [1, 2]},
            {{"metadata.box.x", {:lt, 5}}, [1]},
            {{"metadata.day", {:gt, ~D[2026-01-15]}}, [2]},
            {{"metadata.note", {:gt, 10}}, [1]},
            {{"metadata.note", 5}, [1]},
            {{"metadata.none", nil}, [1, 2, 3]}
          ] do
        assert {filter, ids(docs, filter)} == {filter, ids}
      end
    end
  end

  test "values are selected, sorted and added as the declared type", %{connection: connection} do
    docs = configure(connection, @schema)

    assert rows(
             docs
             |> Selecto.select(["metadata.n", "metadata.note"])
             |> Selecto.order_by({"metadata.n", :desc})
             |> Selecto.filter({"metadata.n", :not_null})
           ) == [[10, "10"], [2, "5"]]

    assert rows(Selecto.select(docs, [{:sum, "metadata.n"}])) == [[12]]
  end

  test "a value that is not of the type is refused", %{connection: connection} do
    query =
      connection
      |> configure(@schema)
      |> Selecto.select(["id"])
      |> Selecto.filter({"metadata.n", {:gt, "many"}})

    assert {:error, %Selecto.Error{type: :validation_error}} = Selecto.execute(query)
  end

  defp ids(docs, filter) do
    docs
    |> Selecto.select(["id"])
    |> Selecto.filter(filter)
    |> Selecto.order_by("id")
    |> rows()
    |> List.flatten()
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp configure(connection, schema) do
    Selecto.configure!(
      %{
        name: "Docs",
        source: %{
          source_table: "docs",
          primary_key: :id,
          fields: [:id, :metadata],
          redact_fields: [],
          columns: %{id: %{type: :integer}, metadata: %{type: :jsonb, schema: schema}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      },
      connection,
      adapter: Adapter
    )
  end
end
