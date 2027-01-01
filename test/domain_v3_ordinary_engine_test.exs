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

  test "an action with a word that the engine cannot keep has no execution or plan" do
    close = %{"label" => "Close", "update" => %{"amount" => 1}}
    kind = %{"kind" => %{"type" => "string", "required" => true}}
    list = %{"type" => "collection", "required" => true, "item" => %{"sku" => %{}}}
    cases = [%{"when" => %{"kind" => "a"}, "update" => %{"customer_id" => 1}}]

    actions = %{
      "plain" => close,
      "cases" => Map.merge(close, %{"inputs" => kind, "cases" => cases}),
      "targets" => Map.put(close, "targets", %{"min" => 2, "max" => 50}),
      "collection_patches" =>
        Map.merge(close, %{
          "inputs" => %{"lines" => list},
          "collection_patches" => %{"lines" => %{"target" => "lines", "from_input" => "lines"}}
        })
    }

    domain =
      domain([
        {["actions"], actions},
        {["source", "associations", "lines"],
         %{
           "to" => "lines",
           "on" => %{"id" => "order_id"},
           "join" => "left",
           "cardinality" => "many",
           "owned" => true,
           "write" => ["insert", "update", "delete"],
           "left_out" => "delete"
         }},
        {["schemas", "lines"],
         %{
           "source_table" => "lines",
           "primary_key" => "id",
           "rows" => "owned",
           "columns" => %{
             "id" => @integer,
             "order_id" => @integer,
             "sku" => %{"type" => "string", "write" => ["insert", "update"]}
           }
         }}
      ])

    assert domain.actions["plain"]["execution"]["operation"] == "update"

    for word <- ["cases", "targets", "collection_patches"] do
      assert domain.actions[word]["execution"] == nil

      # Whatever the caller sends, the answer names the word.
      for intent <- [%{target: %{"id" => 1}, inputs: %{"kind" => "a"}}, %{}] do
        assert {:error, error} =
                 SelectoUpdato.plan_domain_action(domain, Map.put(intent, :action, word))

        assert {error.code, error.details} == {:unsupported_feature, %{unsupported: word}}
      end
    end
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

  @source ["source", "source_table"]
  @customers ["schemas", "customers", "source_table"]

  test "each part of the name of a table is a name of its own" do
    for {name, written} <- [
          {"orders", ~s("?orders"?)},
          {"shop.orders", ~S("?shop"?\."?orders"?)},
          {"main.shop.orders", ~S("?main"?\."?shop"?\."?orders"?)},
          {"Shop.Order", ~S("Shop"\."Order")}
        ] do
      assert {name, sql([{@source, name}])} |> elem(1) =~ ~r/from #{written} selecto_root/i
      assert {name, sql([{@customers, name}])} |> elem(1) =~ ~r/join #{written} customer/i
    end
  end

  test "a name that the engine cannot write is reported as such, whatever is joined" do
    associations =
      for n <- 1..20, into: %{} do
        {"customer_#{n}",
         %{
           "to" => "customers",
           "on" => %{"customer_id" => "id"},
           "join" => "left",
           "cardinality" => "one"
         }}
      end

    domain = domain([{@source, "shop.or+ders"}, {["source", "associations"], associations}])

    for {run, reported} <- [
          {&Selecto.execute/1, "Invalid Table/Column/Alias Name"},
          {&Selecto.execute_stream/1, "Operation failed"},
          {&Selecto.execute_with_metadata/1, "Operation failed"}
        ] do
      {:ok, connection} = SelectoDBSQLite.Adapter.connect(database: ":memory:")

      query =
        domain
        |> Selecto.configure!(connection, adapter: SelectoDBSQLite.Adapter)
        |> Selecto.with_tenant(7)
        |> Selecto.select(["id"])

      answer =
        try do
          inspect(run.(query))
        rescue
          error -> Exception.message(error)
        end

      assert answer =~ reported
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
