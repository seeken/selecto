defmodule Selecto.WriteTenantRequiredTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  @domain %{
    name: "Orders",
    schema_version: 1,
    source: %{
      source_table: "orders",
      primary_key: :id,
      tenant_field: :org,
      fields: [:id, :org, :site],
      columns: %{id: %{type: :integer}, org: %{type: :integer}, site: %{type: :integer}},
      associations: %{}
    },
    schemas: %{},
    joins: %{},
    writes: %{operations: %{delete: %{enabled: true}}}
  }

  test "every write needs both tenants even when required is omitted" do
    for %{"tenant" => tenant, "valid" => valid} <-
          "test/fixtures/tenant-required.json" |> File.read!() |> Jason.decode!() do
      domain = put_in(@domain, [:writes, :scope], %{tenant: tenant})
      document = domain |> Jason.encode!() |> Jason.decode!()
      check = Domain.Check.check(document)
      assert check["valid"] == valid, inspect(check)

      if valid do
        assert {:ok, %{scope: %{tenant: %{required: true}}}} =
                 Domain.WriteContract.compile(domain)

        assert :ok = SelectoUpdato.validate_domain(domain)
        assert {:ok, _} = Domain.contract_json(domain)
        assert {:ok, _} = Domain.SchemaV2.migrate(document)
        operation = SelectoUpdato.new(domain)
        assert SelectoUpdato.tenant_required?(operation)
        assert SelectoUpdato.tenant_required?(operation, require_tenant: false)
      else
        assert Enum.any?(check["errors"], fn error ->
                 error["code"] == "invalid_domain" and
                   error["pointer"] == "/writes/scope/tenant/required" and
                   error["message"] =~ "leave it out"
               end),
               inspect(check)

        assert {:error, %{type: :invalid_domain, message: message}} =
                 Domain.WriteContract.compile(domain)

        assert message =~ "leave it out"
        assert {:error, %{code: :invalid_domain}} = SelectoUpdato.validate_domain(domain)
        assert {:error, _} = Domain.contract_json(domain)
        assert {:error, _} = SelectoUpdato.DomainContract.build(domain)
        assert {:refused, %{code: :invalid_domain}} = Domain.SchemaV2.migrate(document)
      end
    end
  end
end
