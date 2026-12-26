Code.require_file("support/bound_group_cases.exs", __DIR__)

defmodule Selecto.BoundGroupTest do
  # A grouped expression with values of the query is one expression for the
  # database wherever the statement repeats it.
  use ExUnit.Case, async: true

  alias Selecto.SQL.Params
  alias SelectoTest.BoundGroupCases

  defmodule Numbered do
    def connect(connection), do: {:ok, connection}
    def supports?(feature), do: feature in [:rollup, :cube, :grouping_sets]
    def placeholder(index), do: "$#{index}"
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def rollup_sql(clauses), do: ["rollup( ", clauses, " )"]
  end

  defmodule Unnumbered do
    defdelegate connect(connection), to: Numbered
    def placeholder(_index), do: "?"
  end

  test "SQLite" do
    {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(connection) end)

    for statement <- BoundGroupCases.statements(),
        do: {:ok, _} = SelectoDBSQLite.Adapter.execute(connection, statement, [], [])

    BoundGroupCases.check(SelectoDBSQLite.Adapter, connection, BoundGroupCases.plain())
  end

  test "numbered placeholders bind the value of a repeated group once" do
    {_name, selected, groups, _rows} =
      List.keyfind(BoundGroupCases.subtotals(), "rollup of a case", 0)

    {sql, params} =
      Numbered
      |> BoundGroupCases.query(:mock)
      |> Selecto.select(selected)
      |> Selecto.group_by(groups)
      |> Selecto.to_sql()

    assert Enum.count(params, &(&1 == "A")) == 1, inspect({sql, params})
    numbers = for [_all, number] <- Regex.scan(~r/\$(\d+)/, sql), do: String.to_integer(number)
    assert Enum.uniq(numbers) == Enum.to_list(1..length(params))
    assert length(numbers) > length(params)
  end

  test "equal values of other expressions keep their own placeholders" do
    key = ["(a = ", {:param, 1}, " or b = ", {:param, 1}, ")"]
    clauses = [key, ", c = ", {:param, 1}, " group by ", [key, ", d"]]

    shared = Params.share(clauses, [key])

    assert Params.finalize(shared, adapter: Numbered) ==
             {"(a = $1 or b = $2), c = $3 group by (a = $1 or b = $2), d", [1, 1, 1]}

    assert Params.finalize(shared, adapter: Unnumbered) ==
             {"(a = ? or b = ?), c = ? group by (a = ? or b = ?), d", [1, 1, 1, 1, 1]}
  end

  test "a statement inside another keeps its shared values" do
    sql = "select a + $1, $2 group by a + $1"
    nested = Params.rebind_finalized(sql, [5, 6], Numbered)

    assert Params.finalize([{:param, 0}, " ", nested], adapter: Numbered) ==
             {"$1 select a + $2, $3 group by a + $2", [0, 5, 6]}
  end
end
