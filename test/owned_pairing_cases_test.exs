Code.require_file("support/owned_pairing_cases.exs", __DIR__)

defmodule Selecto.OwnedPairingCasesTest do
  use ExUnit.Case, async: true
  use SelectoTest.OwnedPairingCases

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{db: %{adapter: Adapter, connection: connection}}
  end

  test "Domain v3 refuses a table with a secondary scope and no tenant scope" do
    doc = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "os_orders",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"}
        },
        "associations" => %{
          "items" => %{
            "to" => "item",
            "on" => %{"id" => "order_id"},
            "cardinality" => "many",
            "join" => "left"
          }
        }
      },
      "schemas" => %{
        "item" => %{
          "source_table" => "os_items",
          "primary_key" => "id",
          "rows" => %{"site" => "site_id"},
          "columns" => %{
            "id" => %{"type" => "integer"},
            "order_id" => %{"type" => "integer"},
            "site_id" => %{"type" => "integer"}
          }
        }
      }
    }

    assert {:error, diagnostics} = Selecto.Domain.validate(doc)
    assert Enum.any?(diagnostics.errors, &(&1.code == "scope_without_tenant"))
  end
end
