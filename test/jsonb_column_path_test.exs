defmodule Selecto.JsonbColumnPathTest do
  @moduledoc """
  A dot path into a `:jsonb` column is what it is into a `:json` one. In front of a
  path, the name of a join is always the join's.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @path "metadata.warehouse.zone"

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE docs (id INTEGER PRIMARY KEY, metadata TEXT, owner_id INTEGER)",
          "CREATE TABLE owners (id INTEGER PRIMARY KEY, zone TEXT, ssn TEXT)",
          "INSERT INTO owners VALUES (1, 'theirs', 'secret')",
          ~s|INSERT INTO docs VALUES (1, '{"warehouse":{"zone":"b"},"zone":"ours","n":2,"ssn":"x"}', 1)|,
          ~s|INSERT INTO docs VALUES (2, '{"warehouse":{"zone":"a"},"n":10}', 1)|
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  for type <- [:json, :jsonb] do
    test "a path into a #{type} column is a field in every clause", %{connection: connection} do
      docs = configure(connection, domain(unquote(type)))

      assert rows(Selecto.select(docs, [@path]) |> Selecto.order_by("id")) == [["b"], ["a"]]

      assert rows(Selecto.select(docs, [Expr.as(@path, "z")]) |> Selecto.order_by(@path))
             |> length() == 2

      assert rows(docs |> Selecto.select(["id"]) |> Selecto.order_by(@path)) == [[2], [1]]
      assert rows(docs |> Selecto.select(["id"]) |> Selecto.filter({@path, "a"})) == [[2]]

      assert rows(docs |> Selecto.select(["id"]) |> Selecto.filter({@path, {:in, ["b"]}})) == [
               [1]
             ]

      assert [_, _] =
               rows(docs |> Selecto.select([@path, {:count, "*"}]) |> Selecto.group_by([@path]))
    end

    test "a join with the name of a #{type} column keeps its fields", %{connection: connection} do
      docs = configure(connection, domain(unquote(type), :metadata))

      assert rows(Selecto.select(docs, ["metadata.zone"])) == [["theirs"], ["theirs"]]

      assert rows(docs |> Selecto.select(["id"]) |> Selecto.filter({"metadata.zone", "ours"})) ==
               []

      # What the join withholds is not looked for in the column.
      assert_raise ArgumentError, ~r/not found/, fn ->
        docs |> Selecto.select(["metadata.ssn"]) |> Selecto.to_sql()
      end
    end

    test "a path into a withheld #{type} column is unknown", %{connection: connection} do
      docs =
        configure(
          connection,
          put_in(domain(unquote(type)), [:source, :redact_fields], [:metadata])
        )

      assert_raise ArgumentError, ~r/not found/, fn ->
        docs |> Selecto.select([@path]) |> Selecto.to_sql()
      end
    end
  end

  defp configure(connection, domain), do: Selecto.configure!(domain, connection, adapter: Adapter)

  defp rows(query) do
    {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp domain(type, association \\ :owner) do
    %{
      name: "Docs",
      source: %{
        source_table: "docs",
        primary_key: :id,
        fields: [:id, :metadata, :owner_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          metadata: %{type: type},
          owner_id: %{type: :integer}
        },
        associations: %{
          association => %{
            queryable: :owners,
            field: association,
            owner_key: :owner_id,
            related_key: :id,
            cardinality: :one
          }
        }
      },
      schemas: %{
        owners: %{
          source_table: "owners",
          primary_key: :id,
          fields: [:id, :zone, :ssn],
          redact_fields: [:ssn],
          columns: %{id: %{type: :integer}, zone: %{type: :string}, ssn: %{type: :string}},
          associations: %{}
        }
      },
      joins: %{association => %{type: :left}}
    }
  end
end
