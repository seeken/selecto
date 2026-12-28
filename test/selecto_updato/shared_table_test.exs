defmodule SelectoUpdato.SharedTableTest do
  @moduledoc """
  A domain says with `writes.scope.shared` that all tenants share its table. The
  adapters run the shared write-safety cases for the stored rows.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Decode

  defmodule Overlay do
    use Selecto.Config.OverlayDSL

    defwrite_shared(true)
    defwrite_may_leave([:status])
  end

  test "the mark is true alone, in every spelling" do
    for {value, valid?} <-
          [{true, true}] ++ Enum.map(["true", 1, false, nil, [], %{}], &{&1, false}),
        section <- [:scope, :scopes],
        key <- [:shared, "shared"] do
      domain = put_in(domain(), [:writes, section], %{key => value})
      name = {value, section, key}

      assert {name, valid?} == {name, valid?(domain)}
      assert {name, valid?} == {name, compiled(domain) == {:ok, true}}
      if not valid?, do: assert({name, compiled(domain)} == {name, {:error, :invalid_domain}})
    end

    assert compiled(domain()) == {:ok, nil}
  end

  test "it stands beside no tenant, also in the other spelling of the section" do
    tenant = %{field: :org, required: true}

    for change <- [
          &put_in(&1, [:source, :tenant_field], :org),
          &put_in(&1, [:source, "tenant_field"], "org"),
          &put_in(&1, [:writes, :scope, :tenant], tenant),
          &put_in(&1, [:writes, :scopes], %{tenant: tenant}),
          &Map.put(&1, :tenant_required, true),
          &Map.put(&1, "require_tenant", 1)
        ] do
      domain = change.(shared())
      refute valid?(domain)
      assert compiled(domain) == {:error, :invalid_domain}

      # A loaded domain that is changed later is refused when it is written.
      changed = %{engine(shared()) | domain: domain}
      assert {:error, %{type: :invalid_domain}} = write(changed)
    end

    for change <- [
          &put_in(&1, [:writes, :scope, :may_leave], [:status]),
          &Map.put(&1, :tenant_required, false)
        ] do
      assert shared() |> change.() |> compiled() == {:ok, true}
    end
  end

  test "it is in the contracts, the fingerprint and Domain v3" do
    {:ok, contract, _warnings} = SelectoUpdato.domain_contract(shared())
    assert inspect(contract, limit: :infinity) =~ "shared: true"

    v3 = %{
      "schema_version" => 3,
      "name" => "countries",
      "source" => %{
        "source_table" => "countries",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "name" => %{"type" => "string", "write" => ["insert", "update"]},
          "org" => %{"type" => "integer"}
        }
      },
      "writes" => %{"insert" => %{}, "update" => %{}}
    }

    assert {:ok, document} = Selecto.Domain.contract_json(v3)
    assert document["source"]["rows"] == "shared"
    assert {:ok, loaded} = document |> Jason.encode!() |> Selecto.Domain.load_json()
    assert compiled(loaded) == {:ok, true}

    tenant = put_in(v3, ["source", "rows"], %{"tenant" => "org"})
    refute Decode.fingerprint(v3) == Decode.fingerprint(tenant)

    undeclared = update_in(v3, ["source"], &Map.delete(&1, "rows"))
    assert {:error, _error} = undeclared |> Jason.encode!() |> Selecto.Domain.load_json()
  end

  test "the overlay DSL states it and the fields that a row may leave" do
    assert Overlay.overlay().writes.scope == %{shared: true, may_leave: [:status]}
    domain = Selecto.Config.Overlay.merge(domain(), Overlay.overlay())
    assert compiled(domain) == {:ok, true}
    assert Selecto.Domain.WriteScope.may_leave(domain) == ["status"]
  end

  test "without it, the refusal names both ways out" do
    for source <- [
          fn domain -> {engine(domain), []} end,
          fn domain -> {configured(domain), [context: %{tenant_id: "T1"}]} end
        ] do
      {engine, options} = source.(domain())
      assert {:error, error} = write(engine, options)
      assert error.type == :missing_tenant_scope
      assert error.message =~ "tenant_field"
      assert error.message =~ "writes.scope.shared"
    end
  end

  # Reads of a domain that reaches shared tables only have nothing to limit.
  test "a tenant is taken, by its id alone too" do
    for tenant <- ["T1", %{tenant_id: "T1"}] do
      engine = shared() |> configured() |> Selecto.with_tenant(tenant)
      assert :ok = Selecto.Tenant.validate_scope(engine)
      assert {:ok, _engine} = Selecto.Tenant.require_read_boundary(engine)
      assert Selecto.Tenant.tenant_boundary(engine, access: :write) == {:ok, {:tenant, "T1"}}
    end

    engine = domain() |> configured() |> Selecto.with_tenant("T1")
    assert {:ok, _engine} = Selecto.Tenant.require_read_boundary(engine)
  end

  test "it is no limit of the write" do
    engine = engine(shared())
    operation = engine |> Selecto.write() |> SelectoUpdato.update(%{note: "n"})
    assert {:ok, bound, _opts} = SelectoUpdato.Executor.bind_engine_tenant(operation, engine, [])
    assert bound.limits.entries == []
  end

  defp write(engine, options \\ []) do
    engine.domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.update(%{note: "n"})
    |> SelectoUpdato.execute(engine, options)
  end

  defp engine(domain),
    do: domain |> configured() |> Selecto.with_tenant(%{tenant_id: "T1", tenant_field: "org"})

  defp configured(domain), do: Selecto.configure!(domain, nil, validate: false)

  defp valid?(domain),
    do: Selecto.DomainValidator.validate_domain(domain, normalize: true) == :ok

  defp compiled(domain) do
    case Selecto.Domain.WriteContract.compile(domain) do
      {:ok, contract} -> {:ok, contract.scope[:shared]}
      {:error, error} -> {:error, error.type}
    end
  end

  defp shared, do: put_in(domain(), [:writes, :scope], %{shared: true})

  defp domain do
    columns = [id: :integer, org: :string, status: :string, note: :string]

    %{
      name: "Units",
      source: %{
        source_table: "units",
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{update: %{enabled: true}},
        fields: %{note: %{updatable: true}, status: %{updatable: true}}
      }
    }
  end
end
