defmodule Selecto.MySQLFamilyQueryShapesTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defp query(adapter, table \\ "orders") do
    Selecto.configure!(
      %{
        name: "orders",
        source: %{
          source_table: table,
          primary_key: :id,
          fields: [:id, :name],
          columns: %{id: %{type: :integer}, name: %{type: :string}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      },
      nil,
      validate: false
    )
    |> Map.put(:adapter, adapter)
    |> Selecto.select(["id"])
  end

  defp cte(query, name, value) do
    inner = query(query.adapter)
    Selecto.with_cte(query, name, fn -> Selecto.filter(inner, {"id", value}) end, columns: ["id"])
  end

  defp sql(query) do
    {sql, params} = Selecto.to_sql(query)
    {sql |> String.replace(~r/\s+/, " ") |> String.trim(), params}
  end

  describe "a CTE that nothing reads" do
    test "is left out for MySQL, with its values" do
      {sql, params} =
        SelectoDBMySQL.Adapter
        |> query()
        |> cte("extra", 7)
        |> Selecto.filter({"id", 3})
        |> sql()

      refute sql =~ "extra"
      refute sql =~ "WITH"
      assert params == [3]
    end

    test "is left out also where a column or an alias has its name" do
      {sql, params} =
        SelectoDBMySQL.Adapter
        |> query()
        |> Selecto.select(["name"])
        |> cte("name", 7)
        |> sql()

      refute sql =~ "WITH"
      assert params == []
    end

    test "stays on the other databases" do
      {sql, params} = SelectoDBMariaDB.Adapter |> query() |> cte("extra", 7) |> sql()
      assert sql =~ ~r/\AWITH/i
      assert params == [7]
    end
  end

  test "a CTE that the query or a kept CTE reads stays for MySQL" do
    reader = query(SelectoDBMySQL.Adapter, "second")
    second = query(SelectoDBMySQL.Adapter, "first")

    {sql, params} =
      reader
      |> cte("first", 7)
      |> Selecto.with_cte("second", fn -> Selecto.filter(second, {"id", 8}) end,
        columns: ["id"],
        dependencies: ["first"]
      )
      |> cte("third", 9)
      |> sql()

    assert sql =~ "first"
    assert sql =~ "second"
    refute sql =~ "third"
    assert params == [7, 8]
  end

  describe "a set operation whose operand has a CTE" do
    test "reads the operand as a derived table on MariaDB" do
      left = SelectoDBMariaDB.Adapter |> query() |> cte("extra", 7)
      {sql, params} = left |> Selecto.union(query(SelectoDBMariaDB.Adapter)) |> sql()

      assert sql =~ ~r/\(SELECT \* FROM \( ?WITH .*\) AS selecto_set_operand\) UNION \( ?select/i
      assert params == [7]
    end

    test "keeps the bracketed operand without a CTE" do
      query = query(SelectoDBMariaDB.Adapter)
      {sql, _params} = query |> Selecto.union(query) |> sql()
      refute sql =~ "selecto_set_operand"
    end
  end

  describe "a limited subquery in IN, ANY and ALL" do
    for {name, adapter} <- [mysql: SelectoDBMySQL.Adapter, mariadb: SelectoDBMariaDB.Adapter] do
      test "is refused as unsupported on #{name}" do
        base = query(unquote(adapter))

        for limited <- [Selecto.limit(base, 2), Selecto.offset(base, 1)],
            filter <- [
              {"id", {:subquery, :in, limited}},
              {:not, {"id", {:subquery, :in, limited}}},
              {"id", :>, {:subquery, :any, limited}},
              {"id", "=", {:subquery, :any, limited}},
              {"id", :>=, {:subquery, :all, limited}}
            ] do
          refusal =
            assert_raise Selecto.Builder.ScopeRefusal, fn ->
              base |> Selecto.filter(filter) |> Selecto.to_sql()
            end

          assert %Error{details: %{reason: :unsupported_feature, adapter: unquote(name)}} =
                   Error.from_reason(refusal)
        end
      end

      test "is taken without a limit, and in EXISTS, on #{name}" do
        base = query(unquote(adapter))

        assert {_sql, _} =
                 base |> Selecto.filter({"id", {:subquery, :in, base}}) |> Selecto.to_sql()

        assert {_sql, _} =
                 base
                 |> Selecto.filter({:exists, Selecto.limit(base, 1)})
                 |> Selecto.to_sql()
      end
    end

    test "is taken by the other databases" do
      base = query(SelectoDBPostgreSQL.Adapter)

      assert {sql, _} =
               base
               |> Selecto.filter({"id", {:subquery, :in, Selecto.limit(base, 2)}})
               |> Selecto.to_sql()

      assert sql =~ ~r/limit 2/i
    end
  end

  test "the category of a missing FULLTEXT index reaches the caller" do
    raw = %{code: 1191}

    normalized =
      Error.query_error("MySQL text search needs a FULLTEXT index", nil, [], %{
        adapter: :mysql,
        category: :fulltext_index_missing,
        code: 1191
      })

    assert %Error{details: %{category: :fulltext_index_missing, code: 1191}} =
             Error.from_driver(raw, normalized)
  end
end
