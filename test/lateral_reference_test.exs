defmodule Selecto.LateralReferenceTest do
  use ExUnit.Case, async: true
  alias Selecto.Expr, as: E

  defp query do
    domain = %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :label],
        redact_fields: [:secret],
        columns: %{
          id: %{type: :integer},
          label: %{type: :string},
          secret: %{type: :string, internal: true}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    Selecto.configure!(domain, :mock_connection, adapter: SelectoDBPostgreSQL.Adapter)
  end

  defp lateral(base, alias_name \\ "stats") do
    child = Selecto.select(base, E.count())
    Selecto.lateral_join(base, :left, fn _ -> child end, alias_name)
  end

  test "derived aggregate outputs use the core qualified-reference grammar" do
    query = query() |> lateral() |> Selecto.select(["id", E.lateral_field("stats", "count")])
    {sql, []} = Selecto.to_sql(query)
    assert sql =~ ~s("stats"."count")
    assert sql =~ "LATERAL"
    assert sql =~ "count(*)"
    assert E.normalize(E.lateral_field(:stats, :count)) == {:ref, "stats.count"}
  end

  test "lateral references preserve quoted alias case" do
    query = query() |> lateral("Stats") |> Selecto.select(E.lateral_field("Stats", "count"))
    {sql, []} = Selecto.to_sql(query)
    assert sql =~ ~s("Stats"."count")
    assert sql =~ ~s(AS "Stats")
  end

  test "unknown aliases and malformed names cannot become lateral references" do
    assert_raise ArgumentError, fn ->
      query() |> lateral() |> Selecto.select(E.lateral_field("missing", "count"))
    end

    for {alias_name, column} <- [
          {"stats;DROP TABLE items", "count"},
          {"stats", "count;SELECT 1"},
          {"stats", "other.secret"}
        ] do
      assert_raise ArgumentError, fn -> E.lateral_field(alias_name, column) end
    end

    assert_raise ArgumentError, fn ->
      query() |> lateral() |> Selecto.select({:ref, "stats.count;SELECT 1"})
    end
  end

  test "lateral references do not bypass root hidden-field validation" do
    for alias_name <- ["selecto_root", "items"] do
      assert_raise ArgumentError, fn ->
        query() |> lateral(alias_name) |> Selecto.select(E.lateral_field(alias_name, "secret"))
      end
    end
  end

  test "a table function takes apart no column that the domain withholds" do
    for sources <- [
          &{:unnest, &1},
          &{:json_each, &1, "$"},
          &{:json_tree, &1, "$"},
          &{:json_table, &1, "$[*]", [%{name: "a", type: :integer, path: "$.a"}]},
          &{:function, :lower, [{:ref, &1}]}
        ] do
      join = &Selecto.lateral_join(query(), :inner, sources.(&1), "t")

      for open <- ["label", "selecto_root.label"], do: assert(%Selecto{} = join.(open))

      for secret <- ["secret", "selecto_root.secret", ~s("secret")] do
        assert_raise Selecto.Advanced.LateralJoin.CorrelationError, ~r/secret/, fn ->
          join.(secret)
        end
      end
    end

    # As an atom too. A text that a function takes is a value.
    assert %Selecto{} = Selecto.lateral_join(query(), :inner, {:unnest, :label}, "t")

    assert_raise Selecto.Advanced.LateralJoin.CorrelationError, fn ->
      Selecto.lateral_join(query(), :inner, {:unnest, :secret}, "t")
    end

    assert {_sql, ["secret"]} =
             query()
             |> Selecto.lateral_join(:inner, {:function, :lower, ["secret"]}, "t")
             |> Selecto.select(["id"])
             |> Selecto.to_sql()
  end
end
