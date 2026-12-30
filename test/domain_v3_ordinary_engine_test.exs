defmodule Selecto.DomainV3OrdinaryEngineTest do
  @moduledoc """
  What the compiler makes of the limits of a format 3 domain for the ordinary engine. That
  they hold in reads and writes is tested by the adapters, with
  `test/support/ordinary_engine_cases.exs`.
  """
  use ExUnit.Case, async: true

  @integer %{"type" => "integer"}
  @document %{
    "schema_version" => 3,
    "name" => "orders",
    "domain_version" => "1",
    "source" => %{
      "source_table" => "orders",
      "primary_key" => "id",
      "rows" => %{"tenant" => "tenant_id"},
      "columns" => %{
        "id" => @integer,
        "tenant_id" => @integer,
        "site_id" => @integer,
        "amount" => @integer,
        "customer_id" => @integer
      },
      "associations" => %{
        "customer" => %{
          "to" => "customers",
          "on" => %{"customer_id" => "id"},
          "join" => "left",
          "cardinality" => "one"
        }
      }
    },
    "schemas" => %{
      "customers" => %{
        "source_table" => "customers",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => @integer,
          "tenant_id" => @integer,
          "level" => @integer,
          "name" => %{"type" => "string"}
        }
      }
    }
  }
  @where ["source", "associations", "customer", "where"]

  test "a where limits the table that the association reads" do
    assert sql([{@where, [["eq", "level", 2]]}]) =~
             ~r/left join \(select \* from customers selecto_rows where .*selecto_rows\."?level"? = /i

    # Each association has a schema of its own, so another one reads the whole table.
    domain = domain([{@where, [["eq", "level", 2]]}])
    assert domain.source.associations["customer"].queryable != "customers"
    assert domain.schemas["customers"][:required_filters] == nil
  end

  test "a comparison with this stands in the join" do
    for {op, sign} <- [{"lte", ">="}, {"gt", "<"}, {"eq", "="}] do
      assert sql([{@where, [[op, "level", ["this", "amount"]]]}]) =~
               ~r/selecto_root\."?amount"? #{sign} customer\."?level"?/
    end
  end

  test "a query that meets a limit which the engine cannot keep is refused" do
    sites = %{"tenant" => "tenant_id", "site" => "site_id"}

    for change <- [
          {@where, [["starts_with", "name", "a"]]},
          {@where, [["not", ["eq", "level", ["this", "amount"]]]]},
          {["source", "rows"], sites},
          {["required_filters"], [["ne", "amount", ["context", "limit"]]]}
        ] do
      assert_raise Selecto.Builder.ScopeRefusal, ~r/unsupported/, fn -> sql([change]) end
    end
  end

  defp domain(change) do
    document =
      Enum.reduce(change, @document, fn {path, value}, acc -> put_in(acc, path, value) end)

    {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()
    domain
  end

  defp sql(change) do
    {sql, _params} =
      change
      |> domain()
      |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
      |> Selecto.with_tenant(7)
      |> Selecto.select(["id", "customer.name"])
      |> Selecto.to_sql()

    String.replace(sql, ~r/\s+/, " ")
  end
end
