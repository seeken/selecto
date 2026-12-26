defmodule Selecto.TenantJoinedLimitTest do
  @moduledoc """
  A domain on a table without a tenant can limit a relation that it joins to one.
  That limit holds for every relation with a tenant that a query on it reaches.

  Labels are shared. Items and notes are tenants': a and na of 10, b and nb of
  20, c and nc of 30.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @columns %{
    id: %{type: :integer},
    tenant_id: %{type: :integer},
    label_id: %{type: :integer},
    name: %{type: :string}
  }

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE labels (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, label_id INTEGER, name TEXT)",
          "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, label_id INTEGER, name TEXT)",
          "INSERT INTO labels VALUES (1, 'one'), (2, 'two')",
          "INSERT INTO items VALUES (1, 10, 1, 'a'), (2, 20, 1, 'b'), (3, 30, 2, 'c')",
          "INSERT INTO notes VALUES (1, 10, 1, 'na'), (2, 20, 1, 'nb'), (3, 30, 2, 'nc')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  test "every read of a tenant's relation is held to the ids", %{connection: connection} do
    for {filter, items, notes} <- [
          {{"items.tenant_id", 10}, ["a"], ["na"]},
          {{"items.tenant_id", "10"}, ["a"], ["na"]},
          {{"items.tenant_id", {:in, [10, 30]}}, ["a", "c"], ["na", "nc"]},
          {{:and, [{"items.tenant_id", {:in, [10, 30]}}, {"items.tenant_id", 10}]}, ["a"], ["na"]}
        ] do
      query = query(connection, [filter])

      for {relation, names} <- [{"items", items}, {"notes", notes}] do
        joined = Selecto.select(query, [relation <> ".name"])
        assert {filter, relation, values(joined)} == {filter, relation, names}

        related = Selecto.select(query, [Expr.as(Expr.related_rows(relation, ["name"]), "rows")])
        found = related |> values() |> Enum.flat_map(&Jason.decode!/1)
        assert {filter, relation, found} == {filter, relation, names}

        for name <- ["a", "b", "c", "na", "nb", "nc"] do
          exists = Selecto.filter(query, Expr.related_exists(relation, {"name", name}))
          found? = values(Selecto.select(exists, ["id"])) != []
          assert {filter, relation, name, found?} == {filter, relation, name, name in names}
        end
      end

      counts = query |> Selecto.select(["note_count"]) |> values()
      assert {filter, counts} == {filter, Enum.map(notes, fn _name -> 1 end)}
    end
  end

  test "a condition that names no ids is refused where it cannot go", %{connection: connection} do
    for filter <- [
          {"items.tenant_id", {:!=, 20}},
          {:or, [{"items.tenant_id", 10}, {"name", "two"}]}
        ] do
      query = query(connection, [filter])
      assert [_ | _] = query |> Selecto.select(["items.name"]) |> values()

      for read <- [
            Selecto.select(query, ["notes.name"]),
            Selecto.select(query, [Expr.as(Expr.related_rows("items", ["name"]), "rows")]),
            Selecto.select(query, ["note_count"]),
            Selecto.filter(query, Expr.related_exists("items", {"name", "b"}))
          ] do
        error = assert_raise Selecto.Builder.ScopeRefusal, fn -> Selecto.to_sql(read) end
        assert {filter, error.reason} == {filter, :missing_tenant_scope}
      end
    end
  end

  test "another filter on a joined relation is no limit", %{connection: connection} do
    for filters <- [[], [{"items.name", "a"}]] do
      query = connection |> query(filters) |> Selecto.filter({"id", 1})
      assert query |> Selecto.select(["notes.name"]) |> values() |> Enum.uniq() == ["na", "nb"]
    end

    # A caller's filter narrows its own query.
    query = connection |> query([]) |> Selecto.filter({"items.tenant_id", 10})
    assert query |> Selecto.select(["notes.name"]) |> values() == ["na", "nb"]
  end

  defp values(query) do
    {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows |> List.flatten() |> Enum.sort()
  end

  defp query(connection, filters) do
    counted = %{
      type: :integer,
      computed: %{kind: :association_aggregate, association: :notes, function: :count, field: :id}
    }

    labels = %{
      source_table: "labels",
      primary_key: :id,
      fields: [:id, :name, :note_count],
      redact_fields: [],
      columns: %{id: %{type: :integer}, name: %{type: :string}, note_count: counted},
      associations: %{items: many(:items), notes: many(:notes)}
    }

    %{
      name: "Labels",
      source: labels,
      schemas: %{items: tenants("items"), notes: tenants("notes")},
      joins: %{items: %{type: :left, name: "items"}, notes: %{type: :left, name: "notes"}},
      required_filters: filters
    }
    |> SelectoTest.RefusedDomains.refused!(connection, adapter: Adapter)
  end

  defp many(relation) do
    %{
      queryable: relation,
      field: relation,
      owner_key: :id,
      related_key: :label_id,
      cardinality: :many
    }
  end

  defp tenants(table) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Map.keys(@columns),
      redact_fields: [],
      columns: @columns,
      associations: %{}
    }
  end
end
