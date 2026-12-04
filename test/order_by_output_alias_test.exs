defmodule Selecto.OrderByOutputAliasTest do
  use ExUnit.Case, async: true

  import Selecto.Expr, only: [as: 2, asc: 1, asc_nulls_last: 1, count: 0, desc: 1, max: 1]

  setup do
    domain = %{
      name: "order_by_output_alias_domain",
      source: %{
        source_table: "products",
        primary_key: :id,
        fields: [:id, :name, :category, :search_document],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          category: %{type: :string},
          search_document: %{type: :tsvector}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    {:ok, selecto: Selecto.configure!(domain, [], validate: false)}
  end

  test "orders by a text_search_rank alias through its select-list position", %{selecto: s} do
    query =
      s
      |> Selecto.select(["name"])
      |> Selecto.text_search_rank(["search_document"], as: "relevance", query: "lathe")
      |> Selecto.order_by(desc("relevance"))

    {sql, params} = Selecto.to_sql(query)

    assert sql =~ ~r/order by 2 desc/i
    refute sql =~ ~r/order by[^)]*relevance/i
    assert params == ["lathe"]
  end

  test "accepts every order spec shape for an output alias", %{selecto: s} do
    ranked =
      s
      |> Selecto.select(["name"])
      |> Selecto.text_search_rank(["search_document"], as: :score, query: "lathe")

    for order <- ["score", :score, {"score", :desc}, {:desc, "score"}, asc_nulls_last("score")] do
      {sql, params} = ranked |> Selecto.order_by(order) |> Selecto.to_sql()
      assert sql =~ ~r/order by 2/i, inspect(order)
      assert params == ["lathe"], inspect(order)
    end

    {sql, _params} = ranked |> Selecto.order_by([desc("score"), asc("name")]) |> Selecto.to_sql()
    assert sql =~ ~r/order by 2 desc, selecto_root\.name asc/i
  end

  test "orders by an aliased aggregate expression", %{selecto: s} do
    {sql, _params} =
      s
      |> Selecto.select(["category", as(count(), "total")])
      |> Selecto.group_by(["category"])
      |> Selecto.order_by(desc("total"))
      |> Selecto.to_sql()

    assert sql =~ ~r/order by count\(\*\) desc/i
  end

  test "a field of the same name wins over an output alias", %{selecto: s} do
    {sql, _params} =
      s
      |> Selecto.select([as(count(), "name")])
      |> Selecto.order_by(asc("name"))
      |> Selecto.to_sql()

    assert sql =~ ~r/order by selecto_root\.name asc/i
  end

  test "an unknown or ambiguous name is still refused", %{selecto: s} do
    assert_raise ArgumentError, ~r/not found/i, fn ->
      s |> Selecto.select(["name"]) |> Selecto.order_by(desc("relevance"))
    end

    twice =
      s
      |> Selecto.select([as(count(), "total"), as(max("id"), "total")])

    assert_raise ArgumentError, ~r/not found/i, fn -> Selecto.order_by(twice, desc("total")) end
  end

  test "an alias selected after the ordering is not resolved", %{selecto: s} do
    assert_raise ArgumentError, ~r/not found/i, fn ->
      s
      |> Selecto.order_by(desc("relevance"))
      |> Selecto.text_search_rank(["search_document"], as: "relevance", query: "lathe")
    end
  end
end
