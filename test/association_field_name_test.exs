defmodule Selecto.AssociationFieldNameTest do
  use ExUnit.Case, async: false

  alias SelectoDBSQLite.Adapter

  # A joined column is read under the id of its association. The association's
  # `field` is metadata, and may name nothing or another join.

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE af_people(id INTEGER PRIMARY KEY,name TEXT,partner_id INTEGER)",
          "CREATE TABLE af_orders(id INTEGER PRIMARY KEY,buyer_id INTEGER,seller_id INTEGER)",
          "CREATE TABLE af_lines(id INTEGER PRIMARY KEY,order_id INTEGER,person_id INTEGER)",
          "INSERT INTO af_people VALUES(1,'Bob',2),(2,'Sue',1)",
          "INSERT INTO af_orders VALUES(1,1,2)",
          "INSERT INTO af_lines VALUES(1,1,2)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  for {name, field} <- [
        {"its own id", :buyer},
        {"no join", :client},
        {"another join", :seller}
      ] do
    test "computed columns read their own join where field is #{name}", %{db: db} do
      for type <- [:left, :star_dimension] do
        query = unquote(field) |> domain(type) |> configure(db)

        assert value(query, "buyer.name") == "Bob"
        assert value(query, "buyer.loud") == "BOB"
        assert value(query, "buyer.is_bob") == 1
        assert value(query, "seller.loud") == "SUE"
        assert value(query, "buyer.partner.loud") == "SUE"
        assert value(query, "people.loud") == "SUE"
        if type == :star_dimension, do: assert(value(query, "buyer_display") == "Bob")
      end
    end
  end

  test "authored columns over a hidden column read their own join", %{db: db} do
    lowered = %{
      type: :string,
      computed: %{kind: :expression, expression: ["lower", ["field", "name"]]}
    }

    for field <- [:buyer, :client, :seller], hide <- [:path, :relation] do
      base =
        field
        |> domain(:left)
        |> update_in([:schemas, :people, :fields], &[:lowered | &1])
        |> put_in([:schemas, :people, :columns, :lowered], lowered)
        |> put_in([:joins, :buyer, :custom_columns], %{
          "nick" => %{name: "Nick", field: "name"},
          "low" => %{name: "Low", select: {:lower, "buyer.name"}}
        })

      hidden =
        case hide do
          :path -> Map.put(base, :redact_fields, ["buyer.name"])
          :relation -> put_in(base, [:schemas, :people, :redact_fields], [:name])
        end

      query = configure(hidden, db)
      assert value(query, "buyer.lowered") == "bob"
      assert value(query, "seller.lowered") == "sue"
      assert value(query, "nick") == "Bob"
      assert value(query, "low") == "bob"

      for name <- ["buyer.name", "client.name"],
          do: assert({:error, _} = Selecto.resolve_field(query, name))
    end
  end

  test "a tagging join reads its own tags, and field names no field", %{db: db} do
    query = :seller |> domain(:tagging) |> configure(db)
    assert {:string_agg, "buyer.name", _} = query.config.columns["buyer_list"].select

    query = :client |> domain(:left) |> configure(db)
    refute is_map_key(query.config.columns, "client.name")
  end

  defp value(query, field) do
    assert {:ok, {[[value]], _, _}} = query |> Selecto.select([field]) |> Selecto.execute()
    value
  end

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp domain(field, type) do
    people = %{
      id: %{type: :integer},
      partner_id: %{type: :integer},
      name: %{type: :string},
      loud: %{
        type: :string,
        computed: %{kind: :expression, expression: ["upper", ["field", "name"]]}
      },
      is_bob: %{type: :boolean, computed: %{kind: :predicate, expression: ["eq", "name", "Bob"]}}
    }

    %{
      name: "orders",
      source:
        relation("af_orders", integers([:id, :buyer_id, :seller_id]), %{
          buyer: one(:people, field, :buyer_id),
          seller: one(:people, :seller, :seller_id),
          lines: %{
            queryable: :lines,
            field: :lines,
            owner_key: :id,
            related_key: :order_id,
            cardinality: :many
          },
          people: %{
            queryable: :people,
            field: :people,
            through: [:lines, :person],
            owner_key: :id,
            related_key: :id
          }
        }),
      schemas: %{
        people: relation("af_people", people, %{partner: one(:people, :mate, :partner_id)}),
        lines:
          relation("af_lines", integers([:id, :order_id, :person_id]), %{
            person: one(:people, :person, :person_id)
          })
      },
      joins: %{
        buyer: %{type: type, joins: %{partner: %{type: :left}}},
        seller: %{type: :left},
        people: %{type: :left}
      }
    }
  end

  defp integers(names), do: Map.new(names, &{&1, %{type: :integer}})

  defp relation(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: columns,
      associations: associations,
      redact_fields: []
    }
  end

  defp one(schema, field, key),
    do: %{queryable: schema, field: field, owner_key: key, related_key: :id, cardinality: :one}
end
