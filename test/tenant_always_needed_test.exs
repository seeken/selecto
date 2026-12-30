defmodule Selecto.TenantAlwaysNeededTest do
  # A document of format 3 says whose rows a table holds. A query of a tenant's rows needs a
  # value for the tenant from the host, and nothing lifts that.
  use ExUnit.Case, async: true

  alias Selecto.Runtime.Context

  defp orders(filters \\ []) do
    text = %{"type" => "string"}

    document = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{"id" => %{"type" => "integer"}, "tenant_id" => text, "name" => text}
      }
    }

    document =
      if filters == [], do: document, else: Map.put(document, "required_filters", filters)

    {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()
    Selecto.configure!(domain, Context.new(SelectoDBPostgreSQL.Adapter, :compile_only))
  end

  defp read(query, opts \\ []), do: query |> Selecto.select(["id"]) |> Selecto.to_sql(opts)

  defp refused(query, opts \\ []) do
    assert {:error, _missing} = Selecto.validate_tenant_scope(query, opts)
    assert_raise Selecto.Error, fn -> read(query, opts) end
  end

  test "no filter of the domain stands for the tenant" do
    for filter <- [
          ["not_null", "tenant_id"],
          ["ne", "tenant_id", "b"],
          ["eq", "tenant_id", "a"],
          ["in", "tenant_id", ["a", "b"]]
        ] do
      refused(orders([filter]))
      assert {_sql, params} = [filter] |> orders() |> Selecto.with_tenant("a") |> read()
      assert "a" in List.flatten(params)
    end
  end

  test "a condition of the host has to name a tenant" do
    for condition <- [:not_null, {"!=", "b"}, {:not_in, ["b"]}, {:in, ["a", nil]}, {">", "a"}] do
      refused(Selecto.with_tenant(orders(), %{required_filters: [{"tenant_id", condition}]}))
    end

    for value <- ["a", {:in, ["a", "b"]}] do
      query = Selecto.with_tenant(orders(), %{required_filters: [{"tenant_id", value}]})
      assert {_sql, _params} = read(query)
    end
  end

  test "no setting lifts it" do
    refused(orders(), require_tenant: false)
    refused(Selecto.with_tenant(orders(), %{required: false}))
    refused(Selecto.with_tenant(orders(), %{require_tenant: false}))
  end

  test "no other column stands for the tenant's" do
    names = %{required_filters: [{"name", "y"}]}
    refused(Selecto.with_tenant(orders(), names), tenant_field: "name")
    refused(Selecto.with_tenant(orders(), Map.put(names, :tenant_field, "name")))
    refused(Selecto.with_tenant(orders(), %{tenant_field: "name", tenant_id: "y"}))
  end
end
