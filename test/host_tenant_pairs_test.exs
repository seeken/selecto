defmodule Selecto.HostTenantPairsTest do
  @moduledoc """
  Host code may read without a tenant. Each row then has the related rows of its own
  tenant, as in a query for that tenant, also where a reference points elsewhere.

  Order 1 is of tenant 7, order 2 of tenant 8. Tenant 8 also stored the label blue and
  a note for order 1.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER)",
          "CREATE TABLE labels (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE order_labels (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, label_id INTEGER)",
          "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, name TEXT)",
          "INSERT INTO orders VALUES (1, 7), (2, 8)",
          "INSERT INTO labels VALUES (1, 'red'), (2, 'blue')",
          "INSERT INTO order_labels VALUES (1, 7, 1, 1), (2, 8, 1, 2), (3, 8, 2, 2)",
          "INSERT INTO notes VALUES (1, 7, 1, 'red'), (2, 8, 1, 'blue'), (3, 8, 2, 'blue')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  # Each table has its name with its database schema, or without. The schema is part of
  # the name of a join table, which queries read by the name in `through`.
  @names [
    plain: %{},
    root: %{source: %{source_schema: "main"}},
    related: %{
      notes: %{source_schema: "main"},
      order_labels: %{source_table: "main.order_labels"}
    },
    bridge: %{order_labels: %{source_schema: "main"}}
  ]

  for relation <- ["labels", "notes"], {name, names} <- @names do
    test "#{relation} belong to the tenant of their order, #{name} names",
         %{connection: connection} do
      engine =
        unquote(Macro.escape(names))
        |> Enum.reduce(domain(), fn
          {:source, name}, domain -> Map.update!(domain, :source, &Map.merge(&1, name))
          {schema, name}, domain -> update_in(domain, [:schemas, schema], &Map.merge(&1, name))
        end)
        |> Selecto.configure!(connection, adapter: Adapter)

      relation = unquote(relation)

      for {tenant, expected} <- [{nil, [[1, "red"], [2, "blue"]]}, {7, [[1, "red"]]}] do
        query = if tenant, do: Selecto.with_tenant(engine, tenant), else: engine
        assert {tenant, expected} == {tenant, read(query, ["id", relation <> ".name"])}

        rows = Expr.as(Expr.related_rows(relation, ["name"]), "rows")

        collected =
          for [id, json] <- read(query, ["id", rows]),
              row <- Jason.decode!(json),
              do: [id, if(is_map(row), do: row["name"], else: row |> List.wrap() |> hd())]

        assert {tenant, expected} == {tenant, collected}

        blue = Selecto.filter(query, Expr.related_exists(relation, {"name", "blue"}))

        assert {tenant, tl(expected)} ==
                 {tenant, blue |> read(["id"]) |> Enum.map(&(&1 ++ ["blue"]))}

        counts = for [id, _name] <- expected, do: [id, 1]
        assert {tenant, counts} == {tenant, read(query, ["id", relation <> "_count"])}
      end
    end
  end

  defp read(query, fields) do
    {:ok, {rows, _columns, _aliases}} = query |> Selecto.select(fields) |> Selecto.execute()
    Enum.sort(rows)
  end

  defp domain do
    associations = %{
      labels:
        Map.put(many(:labels, :id), :through, %{
          table: "order_labels",
          owner_key: :order_id,
          related_key: :label_id
        }),
      notes: many(:notes, :order_id)
    }

    orders =
      relation("orders", [tenant_id: :integer], associations)
      |> tenant()
      |> Map.update!(:fields, &([:labels_count, :notes_count] ++ &1))
      |> Map.update!(:columns, fn columns ->
        Map.merge(columns, %{labels_count: count(:labels), notes_count: count(:notes)})
      end)

    keys = [tenant_id: :integer, order_id: :integer]

    %{
      name: "Orders",
      source: orders,
      schemas: %{
        labels: relation("labels", name: :string),
        notes: tenant(relation("notes", keys ++ [name: :string])),
        order_labels: tenant(relation("order_labels", keys ++ [label_id: :integer]))
      },
      joins: %{labels: %{type: :left, name: "labels"}, notes: %{type: :left, name: "notes"}}
    }
  end

  defp tenant(relation), do: Map.put(relation, :tenant_field, :tenant_id)

  defp count(association) do
    %{
      type: :integer,
      computed: %{
        kind: :association_aggregate,
        association: association,
        function: :count,
        field: :id
      }
    }
  end

  defp many(relation, key) do
    %{
      queryable: relation,
      field: relation,
      owner_key: :id,
      related_key: key,
      cardinality: :many
    }
  end

  defp relation(table, columns, associations \\ %{}) do
    columns = [{:id, :integer} | columns]

    %{
      source_table: table,
      primary_key: :id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: associations
    }
  end
end
