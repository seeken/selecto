defmodule Selecto.SharedTableWriteTest do
  use ExUnit.Case, async: true

  # In Domain v3, `rows: "shared"` declares that all tenants share a table so a
  # tenant-scoped table may reference it directly; a tenant-scoped reference must
  # pair the tenant scope (`on_scopes: ["tenant"]`), and an undeclared table does
  # not load.

  alias Selecto.Domain
  alias Selecto.Runtime.Context

  defp base_orders(product_schema, assoc_extra \\ %{}) do
    %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer", "write" => ["insert"]},
          "tenant_id" => %{"type" => "integer"},
          "product_id" => %{"type" => "integer", "write" => ["insert", "update"]}
        },
        "associations" => %{
          "product" =>
            Map.merge(
              %{
                "to" => "product",
                "on" => %{"product_id" => "id"},
                "join" => "left",
                "cardinality" => "one"
              },
              assoc_extra
            )
        }
      },
      "schemas" => %{
        "product" => product_schema
      },
      "writes" => %{"insert" => %{}, "update" => %{}}
    }
  end

  defp shared_product do
    %{
      "source_table" => "products",
      "primary_key" => "id",
      "rows" => "shared",
      "columns" => %{"id" => %{"type" => "integer"}, "code" => %{"type" => "integer"}}
    }
  end

  defp tenant_product do
    %{
      "source_table" => "products",
      "primary_key" => "id",
      "rows" => %{"tenant" => "tenant_id"},
      "columns" => %{
        "id" => %{"type" => "integer"},
        "tenant_id" => %{"type" => "integer"},
        "code" => %{"type" => "integer"}
      }
    }
  end

  test "a tenant-scoped write referencing a shared table loads and compiles from both domain and engine" do
    doc = base_orders(shared_product())
    assert {:ok, domain} = doc |> Jason.encode!() |> Domain.load_json()

    adapter = SelectoDBPostgreSQL.Adapter

    {:ok, engine} =
      Selecto.configure(domain, Context.new(adapter, :compile_only), adapter: adapter)

    for target <- [domain, Selecto.domain(engine)] do
      insert_op =
        target
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.insert(%{"id" => 1, "product_id" => 2})

      assert {:ok, _command, _context} = SelectoUpdato.PortableCommand.compile(insert_op)

      update_op =
        target
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.update(%{"product_id" => 3})
        |> SelectoUpdato.filter({"id", 1})
        |> SelectoUpdato.expected_cardinality({:exactly, 1})

      assert {:ok, _command, _context} = SelectoUpdato.PortableCommand.compile(update_op)
    end
  end

  test "a tenant-scoped reference automatically pairs the tenant scope and carries the tenant FK guard" do
    doc = base_orders(tenant_product())
    assert {:ok, domain} = doc |> Jason.encode!() |> Domain.load_json()

    insert_op =
      domain
      |> SelectoUpdato.new(tenant: %{tenant_id: 7})
      |> SelectoUpdato.insert(%{"id" => 1, "product_id" => 2})

    assert {:ok, command, _context} = SelectoUpdato.PortableCommand.compile(insert_op)

    assert Enum.any?(command.metadata.foreign_key_guards, fn guard ->
             guard.field == "product_id" and guard.relation == "products" and
               guard.tenant_field == "tenant_id" and guard.tenant_value == 7
           end)
  end

  test "an association to a table with an invalid tenant scope column does not load" do
    bad_product = put_in(tenant_product(), ["rows", "tenant"], "missing_tenant_col")
    doc = base_orders(bad_product)

    assert {:error, %Selecto.Error{code: :invalid_domain}} =
             doc |> Jason.encode!() |> Domain.load_json()
  end

  test "an association to a table with undeclared rows does not load" do
    undeclared = Map.delete(shared_product(), "rows")
    doc = base_orders(undeclared)

    assert {:error, %Selecto.Error{code: :invalid_domain}} =
             doc |> Jason.encode!() |> Domain.load_json()
  end

  test "a shared table cannot join into a tenant-scoped table" do
    shared_to_tenant = %{
      "schema_version" => 3,
      "name" => "products",
      "source" => %{
        "source_table" => "products",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "order_id" => %{"type" => "integer"}},
        "associations" => %{
          "order" => %{
            "to" => "orders",
            "on" => %{"order_id" => "id"},
            "join" => "left",
            "cardinality" => "one"
          }
        }
      },
      "schemas" => %{
        "orders" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{"id" => %{"type" => "integer"}, "tenant_id" => %{"type" => "integer"}}
        }
      }
    }

    assert {:error, %Selecto.Error{code: :invalid_domain}} =
             shared_to_tenant |> Jason.encode!() |> Domain.load_json()
  end
end
