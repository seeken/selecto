defmodule Selecto.OwnedLineTenantTest do
  @moduledoc """
  Order 1 of tenant 7 has a line and a part that point to an item of tenant 8. No read of
  the order shows that item, with a tenant or as host code without one.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(db) end)
    for sql <- statements(), do: {:ok, _} = Adapter.execute(db, sql, [], [])
    host = Selecto.configure!(domain(), db, adapter: Adapter)
    %{host: host, engines: [host, Selecto.with_tenant(host, 7)]}
  end

  test "joined fields and aggregates", %{engines: engines} do
    for engine <- engines do
      assert [[nil], ["mine"]] == read(engine, &Selecto.select(&1, ["lines.item.name"]))

      assert [[nil], [nil], ["mine"]] ==
               read(engine, &Selecto.select(&1, ["lines.parts.item.name"]))

      assert [["mine"]] == read(engine, &Selecto.select(&1, [{:max, "lines.item.name"}]))

      # Items of the line: one of two is the tenant's.
      assert [[1, 1], [2, nil]] == read(engine, &Selecto.select(&1, ["lines.id", "lines.items"]))
    end
  end

  test "filters", %{engines: engines} do
    theirs = {"name", "theirs"}

    for engine <- engines,
        filter <- [
          {"lines.item.name", "theirs"},
          Expr.related_exists("lines.item", theirs),
          Expr.related_exists("lines", Expr.related_exists("item", theirs)),
          Expr.related_exists("lines", {"item.name", "theirs"}),
          Expr.related_exists("lines.parts.item", theirs)
        ] do
      read = fn filter ->
        read(engine, &(&1 |> Selecto.filter(filter) |> Selecto.select(["id"])))
      end

      assert {filter, []} == {filter, read.(filter)}
    end

    for engine <- engines do
      absent = {:not, Expr.related_exists("lines.item", theirs)}

      assert [[1]] ==
               read(engine, &(&1 |> Selecto.filter(absent) |> Selecto.select(["id"])))
    end
  end

  test "collections, also nested", %{engines: engines} do
    item = collection(:item, [:lines, :item], [:name])
    part = collection(:item, [:lines, :parts, :item], [:name])
    parts = Map.put(collection(:parts, [:lines, :parts], [:id]), :nested, [part])
    lines = &Map.put(collection(:lines, [:lines], [:id]), :nested, [&1])
    limited = Map.merge(lines.(item), %{limit: 5, order_by: [{:asc, :id}]})

    nested = [%{"id" => 1, "item" => ["mine"]}, %{"id" => 2, "item" => []}]

    for engine <- engines,
        {collection, expected} <- [
          {item, ["mine"]},
          {part, ["mine"]},
          {lines.(item), nested},
          {limited, nested},
          {lines.(parts),
           [
             %{
               "id" => 1,
               "parts" => [%{"id" => 1, "item" => ["mine"]}, %{"id" => 2, "item" => []}]
             },
             %{"id" => 2, "parts" => []}
           ]}
        ] do
      assert [[1, json]] =
               read(engine, &(&1 |> Selecto.select(["id"]) |> Selecto.subselect([collection])))

      assert expected == Jason.decode!(json)
    end
  end

  test "a list of all orders shows each with its own items", %{host: host} do
    query = Selecto.select(host, ["id", "lines.item.name"])
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    assert [[1, nil], [1, "mine"], [2, "theirs"]] == Enum.sort(rows)
  end

  test "holding the rows of a nested query runs no builder again", %{host: host} do
    orders = fn ->
      send(self(), :built)
      host |> Selecto.filter({"tenant_id", 7}) |> Selecto.select(["id"])
    end

    query =
      host
      |> Selecto.filter({"tenant_id", 7})
      |> Selecto.with_cte("mine", orders,
        join: [owner_key: :id, related_key: :id, fields: %{id: %{type: :integer}}]
      )
      |> Selecto.select(["id"])

    assert builds() > 0
    Selecto.Builder.Sql.build_with_joins(query, [])
    assert builds() == 1
  end

  defp builds do
    receive do
      :built -> 1 + builds()
    after
      0 -> 0
    end
  end

  defp read(engine, query) do
    assert {:ok, {rows, _columns, _aliases}} =
             engine |> Selecto.filter({"id", 1}) |> query.() |> Selecto.execute()

    Enum.sort(rows)
  end

  defp collection(schema, path, fields) do
    %{
      target_schema: schema,
      join_path: path,
      fields: fields,
      format: :json_agg,
      alias: to_string(schema),
      filters: []
    }
  end

  defp domain do
    item = %{queryable: :item, field: :item, owner_key: :item_id, related_key: :id}
    count = %{kind: :association_aggregate, association: :all, function: :count, field: :id}

    lines =
      relation("ol_lines", [:id, :order_id, :item_id], %{
        associations: %{
          item: item,
          all: Map.put(item, :cardinality, :many),
          parts: owned(:parts, :line_id)
        }
      })

    %{
      name: "Orders",
      source:
        relation("ol_orders", [:id, :tenant_id], %{
          tenant_field: :tenant_id,
          associations: %{lines: owned(:lines, :order_id)}
        }),
      schemas: %{
        lines:
          lines
          |> Map.update!(:fields, &(&1 ++ [:items]))
          |> put_in([:columns, :items], %{type: :integer, computed: count}),
        parts: relation("ol_parts", [:id, :line_id, :item_id], %{associations: %{item: item}}),
        item: relation("ol_items", [:id, :tenant_id, :name], %{tenant_field: :tenant_id})
      },
      joins: %{
        lines: %{
          type: :left,
          joins: %{
            item: %{type: :left},
            parts: %{type: :left, joins: %{item: %{type: :left}}}
          }
        }
      }
    }
  end

  defp owned(queryable, key) do
    %{
      queryable: queryable,
      field: queryable,
      owner_key: :id,
      related_key: key,
      cardinality: :many,
      ownership: :owned
    }
  end

  defp relation(table, fields, more) do
    Map.merge(
      %{
        source_table: table,
        primary_key: :id,
        fields: fields,
        redact_fields: [],
        columns: Map.new(fields, &{&1, %{type: if(&1 == :name, do: :string, else: :integer)}}),
        associations: %{}
      },
      more
    )
  end

  defp statements do
    [
      "CREATE TABLE ol_orders (id INT, tenant_id INT)",
      "CREATE TABLE ol_lines (id INT, order_id INT, item_id INT)",
      "CREATE TABLE ol_parts (id INT, line_id INT, item_id INT)",
      "CREATE TABLE ol_items (id INT, tenant_id INT, name TEXT)",
      "INSERT INTO ol_orders VALUES (1, 7), (2, 8)",
      "INSERT INTO ol_lines VALUES (1, 1, 1), (2, 1, 2), (3, 2, 2)",
      "INSERT INTO ol_parts VALUES (1, 1, 1), (2, 1, 2), (3, 3, 2)",
      "INSERT INTO ol_items VALUES (1, 7, 'mine'), (2, 8, 'theirs')"
    ]
  end
end
