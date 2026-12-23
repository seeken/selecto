defmodule Selecto.QueryDefinedJoinFieldTest do
  use ExUnit.Case, async: true

  # A column of the domain may read what the domain withholds; a column that a
  # query defines for its join may not.

  @columns %{
    id: %{type: :integer},
    name: %{type: :string},
    ssn: %{type: :string},
    boss_id: %{type: :integer}
  }

  defp query do
    masked = %{
      type: :string,
      computed: %{kind: "expression", expression: ["concat", ["literal", "X"], ["field", "ssn"]]}
    }

    Selecto.configure!(
      %{
        name: "people",
        source: %{
          source_table: "people",
          primary_key: :id,
          fields: [:id, :name, :ssn, :boss_id, :masked],
          redact_fields: [:ssn],
          columns: Map.put(@columns, :masked, masked),
          associations: %{
            boss: %{queryable: :bosses, field: :boss, owner_key: :boss_id, related_key: :id}
          }
        },
        schemas: %{
          bosses: %{
            source_table: "people",
            primary_key: :id,
            fields: [:id, :name, :ssn, :boss_id],
            redact_fields: [:ssn],
            columns: @columns,
            associations: %{}
          }
        },
        joins: %{boss: %{type: :left}}
      },
      self(),
      adapter: SelectoDBPostgreSQL.Adapter
    )
  end

  defp sql(query, field), do: query |> Selecto.select([field]) |> Selecto.to_sql() |> elem(0)

  defp leak(select),
    do: %{
      "leak" => %{name: "leak", type: :string, requires_join: :selecto_root, select: select}
    }

  @reads [
    {:field, "ssn"},
    {:field, "boss.ssn"},
    {:func, "lower", ["ssn"]},
    {:computed_value, ["concat", ["literal", ""], ["field", "ssn"]]}
  ]

  defp refused(run) do
    error = catch_error(run.())
    assert Exception.message(error) =~ ~r/Field '(boss\.)?ssn' not found/
  end

  test "a select of a query's own join field reads no withheld column" do
    for select <- @reads do
      refused(fn ->
        query() |> Selecto.join(:boss, fields: leak(select)) |> sql("leak")
      end)

      refused(fn ->
        query()
        |> Selecto.join(:other,
          source: "people",
          on: [%{left: "boss_id", right: "id"}],
          fields: %{leak: %{type: :string, select: select, defined_by_query: false}}
        )
        |> sql("other.leak")
      end)

      refused(fn ->
        query()
        |> Selecto.join_parameterize(:boss, "p",
          fields: %{"leak" => %{name: "leak", field: "leak", type: :string, select: select}}
        )
        |> sql("boss:p.leak")
      end)
    end
  end

  test "a field of a declared join gives no withheld column another name" do
    for {name, owner} <- [{"boss.ssn", :boss}, {"boss.other", :boss}, {"other", :selecto_root}] do
      fields = %{name => %{name: "other", field: "ssn", type: :string, requires_join: owner}}

      assert_raise ArgumentError, ~r/withholds/, fn ->
        Selecto.join(query(), :boss, fields: fields)
      end

      assert_raise ArgumentError, ~r/withholds/, fn ->
        Selecto.join_parameterize(query(), :boss, "p", fields: fields)
      end
    end
  end

  test "other fields of a query's join, and the domain's own columns, still read" do
    joined = Selecto.join(query(), :boss, fields: leak({:func, "lower", ["name"]}))
    assert sql(joined, "leak") =~ "name"
    assert sql(joined, "masked") =~ "ssn"
    refute sql(joined, "leak") =~ "ssn"

    renamed = %{"boss.title" => %{field: "name", type: :string, requires_join: :boss}}
    assert query() |> Selecto.join(:boss, fields: renamed) |> sql("boss.title") =~ "name"
  end
end
