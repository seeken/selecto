defmodule Selecto.WriteTenantRequiredTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  defp v3_orders(rows \\ %{"tenant" => "org"}) do
    %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => rows,
        "columns" => %{
          "id" => %{"type" => "integer"},
          "org" => %{"type" => "integer"},
          "site" => %{"type" => "integer"}
        }
      },
      "writes" => %{"delete" => %{}}
    }
  end

  test "every tenant-scoped Domain v3 write always requires its tenant scope" do
    for rows <- [%{"tenant" => "org"}, %{"tenant" => "org", "site" => "site"}] do
      doc = v3_orders(rows)
      check = Domain.Check.check(doc)
      assert check["valid"], inspect(check)

      assert {:ok, %{scope: %{tenant: %{required: true, field: "org"}}}} =
               Domain.WriteContract.compile(doc)

      assert {:ok, compiled} = doc |> Jason.encode!() |> Domain.load_json()
      assert :ok = SelectoUpdato.validate_domain(compiled)
      assert {:ok, _} = Domain.contract_json(doc)

      operation = SelectoUpdato.new(compiled)
      assert SelectoUpdato.tenant_required?(operation)
      assert SelectoUpdato.tenant_required?(operation, require_tenant: false)
    end
  end

  test "Domain v3 refuses writes when source.rows is undeclared or invalid" do
    undeclared = update_in(v3_orders(), ["source"], &Map.delete(&1, "rows"))
    check = Domain.Check.check(undeclared)
    refute check["valid"]
    assert Enum.any?(check["errors"], &(&1["code"] == "rows_undeclared"))
    assert {:error, %{type: :invalid_domain}} = Domain.WriteContract.compile(undeclared)
    assert {:error, _} = Domain.contract_json(undeclared)

    # Legacy v1 writes.scope.tenant.required: false is rejected by the v3-only cutover
    v1_opt_out = %{
      "schema_version" => 1,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "tenant_field" => "org",
        "fields" => ["id", "org"],
        "columns" => %{"id" => %{"type" => "integer"}, "org" => %{"type" => "integer"}}
      },
      "writes" => %{
        "operations" => %{"delete" => %{"enabled" => true}},
        "scope" => %{"tenant" => %{"field" => "org", "required" => false}}
      }
    }

    assert {:error, %{type: :invalid_domain}} = Domain.WriteContract.compile(v1_opt_out)
    refute Domain.Check.check(v1_opt_out)["valid"]
  end
end
