defmodule Selecto.SubqueryParamBindingRegressionTest do
  use ExUnit.Case

  @domain %{
    name: "Subquery Param Binding",
    source: %{
      source_table: "orders",
      primary_key: :id,
      fields: [:id, :order_number, :customer_id, :status, :total],
      redact_fields: [],
      columns: %{
        id: %{type: :integer},
        order_number: %{type: :string},
        customer_id: %{type: :integer},
        status: %{type: :string},
        total: %{type: :decimal}
      },
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }

  test "parameterized IN subquery keeps its params and placeholder ordering" do
    query =
      Selecto.configure!(@domain, :mock_connection, validate: false)
      |> Selecto.select(["order_number", "customer_id", "status"])
      |> Selecto.filter(
        {"customer_id", {:subquery, :in, "SELECT id FROM customers WHERE tier = $1", ["silver"]}}
      )
      |> Selecto.filter({"status", "delivered"})

    {sql, params} = Selecto.to_sql(query)

    assert sql =~ ~r/in\s*\(SELECT id FROM customers WHERE tier = \$1\)/i
    assert sql =~ ~r/status\s*=\s*\$2/i
    assert params == ["silver", "delivered"]
  end

  test "an IN subquery that is a set operation without parameters is parenthesized whole" do
    ids =
      Selecto.configure!(@domain, :compile_only,
        adapter: SelectoDBPostgreSQL.Adapter,
        validate: false
      )
      |> Selecto.select(["customer_id"])

    {sql, []} =
      ids
      |> Selecto.filter({"customer_id", {:subquery, :in, Selecto.except(ids, ids)}})
      |> Selecto.to_sql()

    sql = String.replace(sql, ~r/\s+/, " ")
    operand = "\\( ?select subq_\\w+\\.customer_id from orders subq_\\w+ ?\\)"
    assert sql =~ ~r/ in \(\s*#{operand} except #{operand}\s*\)/i
  end

  test "parameterized EXISTS subquery keeps its params and placeholder ordering" do
    query =
      Selecto.configure!(@domain, :mock_connection, validate: false)
      |> Selecto.select(["order_number", "customer_id", "status"])
      |> Selecto.filter({
        :exists,
        "SELECT 1 FROM customers c WHERE c.id = selecto_root.customer_id AND c.tier = $1",
        ["gold"]
      })
      |> Selecto.filter({"status", "delivered"})

    {sql, params} = Selecto.to_sql(query)

    assert sql =~
             ~r/exists\s*\(SELECT 1 FROM customers c WHERE c\.id = selecto_root\.customer_id AND c\.tier = \$1\)/i

    assert sql =~ ~r/status\s*=\s*\$2/i
    assert params == ["gold", "delivered"]
  end
end
