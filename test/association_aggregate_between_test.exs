defmodule Selecto.AssociationAggregateBetweenTest do
  @moduledoc "`between` on a column computed from an association compares the computed value."
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE people (id INTEGER PRIMARY KEY)",
          "CREATE TABLE notes (id INTEGER PRIMARY KEY, person_id INTEGER)",
          "INSERT INTO people VALUES (1), (2), (3)",
          "INSERT INTO notes VALUES (10, 1), (11, 1), (12, 2)"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{engine: Selecto.configure!(domain(), connection, adapter: Adapter)}
  end

  test "both bounds count", %{engine: engine} do
    for {filter, expected} <- [
          {Expr.between("note_count", 2, 3), [1]},
          {Expr.between("note_count", 1, 1), [2]},
          {Expr.between("note_count", 1, 2), [1, 2]},
          {{"note_count", {:between, [2, 3]}}, [1]}
        ] do
      query = engine |> Selecto.select(["id"]) |> Selecto.filter(filter)
      assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
      assert {filter, expected} == {filter, rows |> List.flatten() |> Enum.sort()}
    end
  end

  defp domain do
    notes = %{
      queryable: :notes,
      field: :notes,
      owner_key: :id,
      related_key: :person_id,
      cardinality: :many
    }

    count = %{
      type: :integer,
      computed: %{kind: :association_aggregate, association: :notes, function: :count, field: :id}
    }

    people = relation("people", %{id: %{type: :integer}, note_count: count})
    schema = relation("notes", %{id: %{type: :integer}, person_id: %{type: :integer}})

    %{
      name: "People",
      source: %{people | associations: %{notes: notes}},
      schemas: %{notes: schema},
      joins: %{}
    }
  end

  defp relation(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }
  end
end
