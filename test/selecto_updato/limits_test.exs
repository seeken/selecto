defmodule SelectoUpdato.LimitsTest do
  @moduledoc """
  Who limits a write, and where each limit has to hold.
  """
  use ExUnit.Case, async: true

  alias Selecto.Tenant
  alias SelectoUpdato.Limits
  alias SelectoUpdato.Limits.Source
  alias SelectoUpdato.PortableCommand

  @tenant {"org_id", 8}
  @open {"status", "open"}
  @region {"region", "eu"}
  @site {"site_id", 42}
  @name {"name", "x"}

  test "a guarding query holds the write to the host's limits, and matches the caller's" do
    query =
      engine([@open])
      |> Tenant.with_tenant(8)
      |> Tenant.require_tenant_filter(@site)
      |> Tenant.host_filter(@region)
      |> Selecto.filter(@name)

    limits = guard(query)
    everyone = Enum.sort([@tenant, @open, @region, @site, @name])
    host = everyone -- [@name]

    assert limits |> Limits.at(:match) |> Enum.sort() == everyone
    assert limits |> Limits.at(:store) |> Enum.sort() == host
    assert limits |> Limits.held() |> Enum.sort() == host
    assert Limits.from(limits, [:caller]) == [@name]

    # The domain that is written requires its own conditions of the rows below.
    assert limits |> Limits.host() |> Enum.sort() == host -- [@open]
    assert Limits.bound(limits) == [@tenant]
    assert Limits.trusted(limits) == []
  end

  test "what a query of the host's own adds binds this write, and may pin its site" do
    query = engine([@open]) |> Tenant.with_tenant(8) |> Selecto.filter(@site)
    limits = guard(query, host_scope: true)

    assert limits |> Limits.trusted() |> Enum.sort() == Enum.sort([@tenant, @open, @site])
    assert limits |> Limits.bound() |> Enum.sort() == Enum.sort([@tenant, @open, @site])
    assert Limits.host(limits) == [@tenant]
    assert Limits.from(limits, [:caller]) == []
  end

  test "a condition of two guards has the places of both" do
    query = Selecto.filter(engine([]), @name)
    caller = guard(query)
    host = guard(query, host_scope: true)

    assert Limits.held(caller) == []

    for limits <- [Limits.merge(caller, host), Limits.merge(host, caller)] do
      assert Limits.at(limits, :match) == [@name]
      assert Limits.held(limits) == [@name]
      assert Limits.bound(limits) == [@name]
      assert Limits.from(limits, [:caller]) == [@name]
    end
  end

  test "an engine limits a write that was not built from it" do
    engine =
      engine([@open])
      |> Tenant.with_tenant(%{tenant_id: 8, required_filters: [@site]})
      |> Tenant.host_filter(@region)

    limits = Source.engine(engine, domain([]))
    # The bound tenant itself comes with the write's context.
    assert limits |> Limits.at(:match) |> Enum.sort() == Enum.sort([@open, @site, @region])
    assert Limits.at(Source.engine(engine, domain([@open])), :match) -- [@site, @region] == []

    other = put_in(domain([]), [:source, :source_table], "others")
    assert Limits.at(Source.engine(engine, other), :match) -- [@site, @region] == []
  end

  test "an engine adds what the guards of the write do not hold it to" do
    engine = Tenant.host_filter(engine([]), @region)
    limits = Source.engine(engine, domain([]))
    guards = guard(Selecto.filter(engine([]), @region))

    # An equal filter of the caller's is no limit of the host's.
    assert %Limits{} |> Limits.bind_engine(limits, guards) |> Limits.at(:store) == [@region]
    assert %Limits{} |> Limits.bind_engine(limits, guard(engine)) |> Limits.at(:store) == []

    once = Limits.bind_engine(%Limits{}, limits, guards)
    assert Limits.bind_engine(once, limits, guards) == once
  end

  test "the filters of the context hold for the stored row, and only once" do
    limits = %Limits{} |> Limits.trust([@site, @site], :context) |> Limits.trust([@site], :owner)

    assert Limits.at(limits, :store) == [@site]
    assert Limits.at(limits, :reference) == [@site]
    # The write's own filters have taken it.
    assert Limits.at(limits, :match) == []
  end

  test "a row below takes the limits from above with their origins, not in its domain" do
    engine =
      engine([@open])
      |> Tenant.with_tenant(%{tenant_id: 8, required_filters: [@site]})
      |> Tenant.host_filter(@region)

    {entries, kept} = Source.for_child(Source.graph(engine), domain([]).source, [])

    assert Enum.map(entries, &{&1.origin, &1.condition}) == [
             tenant_filter: @site,
             engine_domain: @open
           ]

    limits = Limits.carry(%Limits{}, entries, kept)
    assert Enum.sort(limits.kept_fields) == ["site_id", "status"]
    assert Enum.all?(limits.carried, &(&1.places == [:match, :store, :reference]))
    # It asks for them as for its own, and once.
    assert Limits.Source.required(domain([@name, @site]), limits) == [@name, @site, @open]
    assert Limits.Source.required(domain([@name]), %Limits{}) == [@name]
    # They are none that the write itself was given.
    assert Limits.at(limits, :match) == []
  end

  test "the limits of a parent say who set them" do
    query =
      engine([@open]) |> Tenant.with_tenant(8) |> Tenant.host_filter({:and, [@tenant, @region]})

    operation = query |> SelectoUpdato.new() |> SelectoUpdato.update(%{name: "y"})
    {:ok, contract} = Selecto.Domain.WriteContract.compile(operation.domain)
    origins = fn {_columns, limits} -> Enum.map(limits, &{&1.origin, &1.condition}) end

    # The tenant's id is set by the tenant and by the host's filter.
    tenant = origins.(PortableCommand.graph_tenant_limits(operation, contract, %{}))
    assert {:tenant, @tenant} in tenant and {:host_filter, @tenant} in tenant
    assert Enum.all?(tenant, &(elem(&1, 1) == @tenant))

    host = origins.(PortableCommand.graph_host_limits(operation, contract))
    assert {:domain, @open} in host and {:host_filter, @region} in host
  end

  test "no option of a caller's sets a limit" do
    options = [graph_limits: :mine, limits: :mine, column_metadata: %{}]

    assert PortableCommand.public_options(options) |> Keyword.get(:graph_limits) ==
             nil

    operation = domain([]) |> SelectoUpdato.new() |> SelectoUpdato.update(%{name: "y"})
    assert operation.limits == %Limits{}
  end

  defp guard(query, opts \\ []),
    do: SelectoUpdato.QueryEnforcement.capture(query, opts).limits

  defp engine(required) do
    Selecto.configure!(domain(required), [database: ":memory:"],
      adapter: SelectoDBSQLite.Adapter,
      validate: false
    )
  end

  defp domain(required) do
    types = [id: :integer, org_id: :integer, site_id: :integer] ++ [region: :string]
    types = Map.new(types ++ [status: :string, name: :string], fn {k, t} -> {k, %{type: t}} end)

    %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        tenant_field: :org_id,
        fields: Map.keys(types),
        redact_fields: [],
        columns: types,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      required_filters: required,
      writes: %{operations: %{update: %{enabled: true}}, fields: %{name: %{updatable: true}}}
    }
  end
end
