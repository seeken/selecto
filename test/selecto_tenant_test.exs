defmodule Selecto.TenantTest do
  use ExUnit.Case, async: true

  defmodule Adapter do
    def placeholder(_index), do: "?"
    def execute(:ok, _query, _params, _opts), do: {:ok, %{rows: [[1]], columns: ["id"]}}
  end

  defp domain do
    %{
      name: "Accounts",
      source: %{
        source_table: "accounts",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :name, :active, :tenant_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          active: %{type: :boolean},
          tenant_id: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      required_filters: [{"active", true}]
    }
  end

  defp selecto(domain_map),
    do: Selecto.configure!(domain_map, [hostname: "localhost"], validate: false)

  defp tenant_required_domain do
    Map.put(domain(), :tenant_required, true)
  end

  test "with_tenant stores normalized context" do
    query =
      domain()
      |> selecto()
      |> Selecto.with_tenant(tenant_id: "acme", prefix: "tenant_acme")

    assert Selecto.tenant(query) == %{
             tenant_id: "acme",
             tenant_mode: nil,
             tenant_field: "tenant_id",
             prefix: "tenant_acme",
             namespace: "tenant",
             required: nil,
             required_filters: []
           }
  end

  test "scalar tenant binding derives the custom domain field and preserves obligations" do
    custom = put_in(domain(), [:source, :tenant_field], :account_key)
    base = selecto(custom)
    bound = Selecto.with_tenant(base, 8)
    assert is_nil(Selecto.tenant(base))
    assert Selecto.tenant(bound).tenant_id === 8
    assert Selecto.tenant(bound).tenant_field == "account_key"
    assert {"active", true} in Selecto.required_filters(bound)
    assert {"account_key", 8} in Selecto.required_filters(bound)
    assert Selecto.with_tenant(bound, 8) == bound

    prefixed =
      base
      |> Selecto.with_tenant(prefix: "tenant_eight", namespace: "customers")
      |> Selecto.with_tenant(8)

    assert Selecto.tenant(prefixed).prefix == "tenant_eight"
    assert Selecto.tenant(prefixed).tenant_field == "account_key"
    assert Selecto.tenant(prefixed).namespace == "customers"

    for conflicting <- [9, "8"] do
      assert_raise ArgumentError, ~r/conflicts/, fn -> Selecto.with_tenant(bound, conflicting) end
    end

    assert_raise Selecto.Error, ~r/a tenant id must be/, fn -> Selecto.with_tenant(bound, 8.0) end

    assert_raise ArgumentError, ~r/source.tenant_field/, fn ->
      custom
      |> update_in([:source], &Map.delete(&1, :tenant_field))
      |> selecto()
      |> Selecto.with_tenant(8)
    end

    assert_raise ArgumentError, ~r/nonblank/, fn -> Selecto.with_tenant(base, " ") end
  end

  test "scalar tenant binding rejects contradictory required conjuncts" do
    for predicate <- [
          {"tenant_id", 9},
          {:and, [{"tenant_id", :eq, 9}]},
          {"tenant_id", {:in, [9, 10]}}
        ] do
      assert_raise ArgumentError, ~r/required predicates/, fn ->
        domain() |> Map.put(:required_filters, [predicate]) |> selecto() |> Selecto.with_tenant(8)
      end
    end
  end

  test "structured compatibility calls cannot remove or replace a binding" do
    bound = domain() |> selecto() |> Selecto.with_tenant(8)
    assert Selecto.with_tenant(bound, nil) == bound

    assert_raise ArgumentError, ~r/conflicts/, fn ->
      Selecto.with_tenant(bound, %{tenant_id: 9})
    end
  end

  test "host predicate inspection can omit only the implicit tenant without changing authority" do
    bound = domain() |> selecto() |> Selecto.with_tenant(tenant_id: "acme")
    assert {"tenant_id", "acme"} in Selecto.query_filters(bound)
    assert Selecto.query_filters(bound, include_engine_tenant: false) == [{"active", true}]
    assert Selecto.tenant(bound).tenant_id == "acme"
    required = Selecto.require_tenant_filter(bound, "tenant_id", "acme")
    assert {"tenant_id", "acme"} in Selecto.query_filters(required, include_engine_tenant: false)
  end

  test "materialized scalar tenant context never becomes independent host authority" do
    for bind <- [
          &Selecto.with_tenant(&1, "acme"),
          fn query ->
            query |> Selecto.with_tenant(tenant_id: "acme") |> Selecto.apply_tenant_scope()
          end
        ] do
      bound = domain() |> selecto() |> bind.()
      assert {"tenant_id", "acme"} in Selecto.required_filters(bound)
      assert {"tenant_id", "acme"} in Selecto.query_filters(bound)
      assert Selecto.query_filters(bound, include_engine_tenant: false) == [{"active", true}]
      reapplied = Selecto.apply_tenant_scope(bound)
      assert Selecto.query_filters(reapplied, include_engine_tenant: false) == [{"active", true}]
      authored = Selecto.require_tenant_filter(bound, "tenant_id", "acme")

      assert {"tenant_id", "acme"} in Selecto.query_filters(authored,
               include_engine_tenant: false
             )
    end

    authored =
      domain()
      |> Map.put(:required_filters, [{"tenant_id", "acme"}])
      |> selecto()
      |> Selecto.with_tenant("acme")

    assert Selecto.query_filters(authored, include_engine_tenant: false) == [
             {"tenant_id", "acme"}
           ]
  end

  test "apply_tenant_scope adds tenant filter as required filter" do
    query =
      domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme"})
      |> Selecto.apply_tenant_scope()

    assert Selecto.required_filters(query) == [{"active", true}, {"tenant_id", "acme"}]
  end

  test "transaction connection rebinding retains authorization and query state" do
    scoped =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})
      |> Selecto.apply_tenant_scope()
      |> Selecto.filter({"name", "Ada"})
      |> Selecto.limit(1)

    rebound = Selecto.with_runtime_connection(scoped, :transaction_handle)
    assert rebound.runtime.connection == :transaction_handle
    assert rebound.connection == :transaction_handle
    assert rebound.runtime.adapter == scoped.runtime.adapter
    assert rebound.domain == scoped.domain
    assert rebound.policy == scoped.policy
    assert rebound.tenant == scoped.tenant
    assert rebound.set == scoped.set
    assert scoped.connection != :transaction_handle
  end

  test "unpaginate keeps authorized filtered membership for a separate exact count" do
    page =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})
      |> Selecto.apply_tenant_scope()
      |> Selecto.filter({"name", "Ada"})
      |> Selecto.select(["id"])
      |> Selecto.order_by([{"id", :asc}])
      |> Selecto.limit(1)
      |> Selecto.offset(2)

    full_filtered = Selecto.unpaginate(page)

    assert page.set.limit == 1
    assert page.set.offset == 2
    refute Map.has_key?(full_filtered.set, :limit)
    refute Map.has_key?(full_filtered.set, :offset)
    assert full_filtered.set.selected == page.set.selected
    assert full_filtered.set.order_by == page.set.order_by
    assert Selecto.required_filters(full_filtered) == Selecto.required_filters(page)
    assert Selecto.query_filters(full_filtered) == Selecto.query_filters(page)
    assert :ok == Selecto.validate_tenant_scope(full_filtered)

    {sql, _aliases, params} = Selecto.gen_sql(full_filtered, [])
    refute sql =~ ~r/\b(?:LIMIT|OFFSET)\b/i
    assert length(params) >= 2

    count_input = Selecto.root_count_query(page, "id")
    assert count_input.set.selected == ["id"]
    assert count_input.set.order_by == []
    assert count_input.set.subselected == []
    assert Selecto.required_filters(count_input) == Selecto.required_filters(page)
    assert Selecto.query_filters(count_input) == Selecto.query_filters(page)
    assert :ok == Selecto.validate_tenant_scope(count_input)

    {count_sql, _aliases, count_params} = Selecto.gen_sql(count_input, [])
    refute count_sql =~ ~r/\b(?:ORDER BY|LIMIT|OFFSET)\b/i
    assert count_params == params

    assert_raise ArgumentError, "root count requires an ungrouped detail query", fn ->
      page |> Selecto.group_by(["name"]) |> Selecto.root_count_query("id")
    end
  end

  test "apply_tenant_scope supports an explicit tenant id without prior context" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.apply_tenant_scope(tenant_id: "acme")

    assert Selecto.tenant(query).tenant_id == "acme"
    assert {"tenant_id", "acme"} in Selecto.required_filters(query)
    assert :ok = Selecto.validate_tenant_scope(query)
  end

  test "compatible partial tenant overrides preserve required scope metadata" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{
        tenant_id: "acme",
        prefix: "tenant_acme",
        required: true,
        required_filters: [{"active", true}]
      })
      |> Selecto.apply_tenant_scope(tenant: %{tenant_id: "acme"})

    assert %{tenant_id: "acme", prefix: "tenant_acme", required: true} = Selecto.tenant(query)
    assert {"active", true} in Selecto.required_filters(query)
    assert {"tenant_id", "acme"} in Selecto.required_filters(query)
  end

  test "query_filters includes runtime required tenant filters" do
    query =
      domain()
      |> selecto()
      |> Selecto.require_tenant_filter("tenant_id", "acme")

    assert Selecto.query_filters(query) == [{"active", true}, {"tenant_id", "acme"}]
  end

  test "tenant prefix is merged into execute options when missing" do
    query =
      domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", prefix: "tenant_acme"})

    assert Selecto.Tenant.merge_execution_opts(query, timeout: 1000) ==
             [prefix: "tenant_acme", timeout: 1000]

    assert Selecto.Tenant.merge_execution_opts(query, prefix: "tenant_acme") ==
             [prefix: "tenant_acme"]

    assert_raise Selecto.Error, ~r/execution prefix conflicts/, fn ->
      Selecto.Tenant.merge_execution_opts(query, prefix: "tenant_other")
    end
  end

  test "tenant required filters appear in generated sql" do
    {sql, params} =
      domain()
      |> selecto()
      |> Selecto.select(["name"])
      |> Selecto.with_tenant(%{tenant_id: "acme"})
      |> Selecto.apply_tenant_scope()
      |> Selecto.to_sql()

    assert sql =~ ~r/where/i
    assert sql =~ "active"
    assert sql =~ "tenant_id"
    assert true in params
    assert "acme" in params
  end

  test "to_sql enforces required tenant scope unless explicitly disabled" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.select(["name"])

    assert_raise Selecto.Error, ~r/Tenant scope is required but missing/, fn ->
      Selecto.to_sql(query)
    end

    assert {_sql, _params} = Selecto.to_sql(query, validate_tenant: false)
  end

  test "gen_sql enforces tenant scope as to_sql does" do
    required = tenant_required_domain() |> selecto() |> Selecto.select(["name"])

    unapplied =
      domain()
      |> selecto()
      |> Selecto.select(["name"])
      |> Selecto.with_tenant(%{tenant_id: "acme"})

    mismatched = Selecto.require_tenant_filter(unapplied, {"tenant_id", "other"})

    for query <- [required, mismatched] do
      assert_raise Selecto.Error, ~r/Tenant scope is/, fn -> Selecto.gen_sql(query, []) end
      assert {_sql, _aliases, _params} = Selecto.gen_sql(query, validate_tenant: false)
    end

    # A trusted tenant is bound onto the root of every read.
    for query <- [unapplied, Selecto.apply_tenant_scope(unapplied)] do
      assert {_sql, _aliases, params} = Selecto.gen_sql(query, [])
      assert "acme" in params
    end
  end

  test "validate_tenant_scope returns error when tenant is required but missing" do
    query =
      tenant_required_domain()
      |> selecto()

    assert {:error, %Selecto.Error{type: :validation_error}} =
             Selecto.validate_tenant_scope(query)
  end

  test "a trusted tenant context id is bound onto the root without an explicit filter" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})

    # the engine tenant limits every read, binding the root.
    assert :ok = Selecto.validate_tenant_scope(query)
    assert {_sql, params} = query |> Selecto.select(["name"]) |> Selecto.to_sql()
    assert "acme" in params

    assert :ok =
             query
             |> Selecto.apply_tenant_scope()
             |> Selecto.validate_tenant_scope()
  end

  test "tenant validation rejects mismatched and ambiguous required row scope" do
    base =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})

    mismatched = Selecto.require_tenant_filter(base, "tenant_id", "other")

    assert {:error,
            %Selecto.Error{
              details: %{code: :tenant_scope_mismatch, expected_tenant_id: "acme"}
            }} = Selecto.validate_tenant_scope(mismatched)

    ambiguous =
      base
      |> Selecto.require_tenant_filter("tenant_id", "acme")
      |> Selecto.require_tenant_filter("tenant_id", "other")

    assert {:error, %Selecto.Error{details: %{code: :tenant_scope_ambiguous}}} =
             Selecto.validate_tenant_scope(ambiguous)
  end

  test "compound prefix and row scope requires an applied matching row identity" do
    compound =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{
        prefix: "tenant_acme",
        tenant_id: "acme",
        required: true
      })

    # The attached row identity is bound onto the root of every read.
    assert :ok = Selecto.validate_tenant_scope(compound)

    assert :ok =
             compound
             |> Selecto.apply_tenant_scope()
             |> Selecto.validate_tenant_scope()

    assert {:error, %Selecto.Error{details: %{code: :tenant_scope_mismatch}}} =
             compound
             |> Selecto.require_tenant_filter("tenant_id", "other")
             |> Selecto.validate_tenant_scope()
  end

  test "tenant context aliases and scope overrides fail closed on conflicts" do
    query = domain() |> selecto()

    assert_raise ArgumentError, ~r/conflicting tenant context aliases/, fn ->
      Selecto.with_tenant(query, %{"tenant_id" => "other", tenant_id: "acme"})
    end

    assert_raise ArgumentError, ~r/conflicting tenant context keys :tenant_id and :id/, fn ->
      Selecto.with_tenant(query, %{tenant_id: "acme", id: "other"})
    end

    attached = Selecto.with_tenant(query, %{tenant_id: "acme", tenant_field: "tenant_id"})

    assert_raise ArgumentError, ~r/tenant_id override conflicts/, fn ->
      Selecto.apply_tenant_scope(attached, tenant_id: "other")
    end

    assert_raise ArgumentError, ~r/tenant_field override conflicts/, fn ->
      Selecto.apply_tenant_scope(attached, tenant_field: "account_id")
    end

    assert_raise ArgumentError, ~r/tenant override conflicts/, fn ->
      Selecto.apply_tenant_scope(attached, tenant: %{tenant_id: "other"})
    end
  end

  test "query_filters raises when tenant is required and missing" do
    query =
      tenant_required_domain()
      |> selecto()

    assert_raise Selecto.Error, ~r/Tenant scope is required but missing/, fn ->
      Selecto.query_filters(query)
    end
  end

  test "query_filters works when tenant required scope is present" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})
      |> Selecto.apply_tenant_scope()

    assert {"tenant_id", "acme"} in Selecto.query_filters(query)
  end

  test "execute fails early when tenant required scope is missing" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.select(["id"])
      |> Map.put(:adapter, Adapter)
      |> Map.put(:connection, :ok)

    assert {:error, %Selecto.Error{type: :validation_error}} =
             Selecto.execute(query, analyze_complexity: false)
  end

  defp tenant_field_domain(required_filters, writes \\ nil) do
    domain =
      domain()
      |> put_in([:source, :tenant_field], :tenant_id)
      |> Map.put(:required_filters, required_filters)

    if writes, do: Map.put(domain, :writes, writes), else: domain
  end

  defp scoped_writes,
    do: %{scope: %{tenant: %{required: true, field: :tenant_id}}}

  describe "tenant boundary (specification 2.19.0)" do
    test "tenant_conjunct? admits only positive equality or nonempty IN at top level or beneath AND" do
      admitted = [
        [{"tenant_id", "acme"}],
        [{:tenant_id, 7}],
        [{"tenant_id", {:eq, "acme"}}],
        [{"tenant_id", {:=, "acme"}}],
        [{"tenant_id", {"=", "acme"}}],
        [{"tenant_id", {:in, ["acme", "beta"]}}],
        [{"tenant_id", ["acme"]}],
        [{"active", true}, {"tenant_id", "acme"}],
        [{:and, [{"active", true}, {:and, [{"tenant_id", {:in, ["acme"]}}]}]}]
      ]

      for filters <- admitted do
        assert Selecto.Tenant.tenant_conjunct?(filters, "tenant_id"), inspect(filters)
        assert Selecto.Tenant.tenant_conjunct?(filters, :tenant_id), inspect(filters)
      end

      refused = [
        [],
        [{"id", 4}],
        [{"active", true}],
        [{:or, [{"tenant_id", "acme"}, {"id", 4}]}],
        [{:not, {"tenant_id", "beta"}}],
        [{:and, [{:or, [{"tenant_id", "acme"}]}]}],
        [{"tenant_id", nil}],
        [{"tenant_id", {:eq, nil}}],
        [{"tenant_id", :not_null}],
        [{"tenant_id", {:in, []}}],
        [{"tenant_id", []}],
        [{"tenant_id", {:in, ["acme", nil]}}],
        [{"tenant_id", {:ref, "id"}}],
        [{"tenant_id", {:eq, {:ref, "id"}}}],
        [{"tenant_id", {:not_in, ["beta"]}}],
        [{"tenant_id", {:!=, "beta"}}],
        [{"tenant_id", {:gt, "a"}}],
        [{"tenant_id", {:like, "a%"}}],
        [{"other.tenant_id", "acme"}],
        [{:and, []}]
      ]

      for filters <- refused do
        refute Selecto.Tenant.tenant_conjunct?(filters, "tenant_id"), inspect(filters)
      end
    end

    test "domains without tenant_field need no boundary" do
      shared = update_in(domain(), [:source], &Map.delete(&1, :tenant_field))
      assert Selecto.Tenant.domain_tenant_field(shared) == nil
      assert {:ok, :not_required} = Selecto.Tenant.tenant_boundary(selecto(shared))

      assert {:ok, :not_required} =
               Selecto.Tenant.tenant_boundary(selecto(shared), access: :write)

      # A trusted tenant binds only a DECLARED tenant_field: a shared root that
      # merely has a tenant_id column is refused.
      attached = shared |> selecto() |> Selecto.with_tenant(%{tenant_id: "acme"})

      assert {:error, %Selecto.Error{details: %{code: :missing_tenant_scope}}} =
               Selecto.Tenant.tenant_boundary(attached)

      assert {:error, %Selecto.Error{details: %{code: :missing_tenant_scope}}} =
               attached |> Selecto.apply_tenant_scope() |> Selecto.validate_tenant_scope()
    end

    test "a tenant column that only the write scope names limits reads" do
      domain =
        domain()
        |> update_in([:source], &Map.delete(&1, :tenant_field))
        |> Map.put(:writes, %{scope: %{tenant: %{required: true, field: :tenant_id}}})

      query = Selecto.select(selecto(domain), ["id"])
      assert Selecto.Tenant.domain_tenant_field(domain) == "tenant_id"

      for query <- [query, Selecto.filter(query, {:or, [{"tenant_id", "acme"}, {"id", 4}]})] do
        assert {:error, %Selecto.Error{details: %{code: :missing_tenant_scope}}} =
                 Selecto.Tenant.require_read_boundary(query)
      end

      assert {:ok, :not_required} = Selecto.Tenant.tenant_boundary(query, access: :write)
      {sql, _params} = Selecto.to_sql(query)
      refute sql =~ "tenant_id"

      # A write takes its tenant from the operation, so a guard needs none.
      conditions = [{"tenant_id", {:!=, "other"}}, {"tenant_id", {:!=, "third"}}]
      guard = selecto(Map.put(domain, :required_filters, conditions))
      assert conditions -- Selecto.query_filters(guard, access: :write) == []

      for limited <- [
            Selecto.with_tenant(query, "acme"),
            Selecto.with_tenant(query, %{tenant_id: "acme", tenant_field: "tenant_id"}),
            Selecto.filter(query, {"tenant_id", "acme"})
          ] do
        {sql, params} = Selecto.to_sql(limited)
        assert sql =~ "tenant_id"
        assert "acme" in params
        assert {:ok, _query} = Selecto.Tenant.require_read_boundary(limited)
      end

      missing = put_in(domain, [:writes, :scope, :tenant, :field], :elsewhere)
      assert Selecto.Tenant.domain_tenant_field(missing) == nil
      both = put_in(domain, [:source, :tenant_field], :id)
      assert Selecto.Tenant.domain_tenant_field(both) == "id"
    end

    test "a tenant conjunct in the trusted host scope bounds reads and writes" do
      for required <- [
            [{"tenant_id", "acme"}],
            [{:and, [{"tenant_id", {:in, ["acme"]}}, {"id", {:in, [1, 2]}}]}]
          ],
          access <- [:read, :write] do
        query = selecto(tenant_field_domain(required))
        assert Selecto.Tenant.domain_tenant_field(query) == "tenant_id"
        assert {:ok, :host_scope} = Selecto.Tenant.tenant_boundary(query, access: access)
      end

      host_filtered =
        tenant_field_domain([]) |> selecto() |> Selecto.filter({"tenant_id", "acme"})

      assert {:ok, :host_scope} = Selecto.Tenant.tenant_boundary(host_filtered, access: :write)

      assert {:ok, :host_scope} =
               Selecto.Tenant.tenant_boundary(selecto(tenant_field_domain([])),
                 scope: {"tenant_id", "acme"}
               )
    end

    test "non-tenant, OR, NOT and absent host scopes fail with missing_tenant_scope" do
      for required <- [
            [{"id", 4}],
            [{"active", true}],
            [{:or, [{"tenant_id", "acme"}, {"id", 4}]}],
            [{:not, {"tenant_id", "beta"}}],
            []
          ],
          access <- [:read, :write] do
        query = selecto(tenant_field_domain(required))

        assert {:error, %Selecto.Error{details: %{code: :missing_tenant_scope}}} =
                 Selecto.Tenant.tenant_boundary(query, access: access)

        assert {:error, %Selecto.Error{details: %{code: :missing_tenant_scope}}} =
                 Selecto.Tenant.require_read_boundary(query, scope: [{"id", 4}])
      end
    end

    test "a trusted tenant bounds reads and writes, with or without writes.scope.tenant" do
      attached =
        tenant_field_domain([])
        |> selecto()
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "tenant_id"})

      assert {:ok, {:tenant, "acme"}} = Selecto.Tenant.tenant_boundary(attached)

      # the write executor binds the declared tenant_field.
      assert {:ok, {:tenant, "acme"}} = Selecto.Tenant.tenant_boundary(attached, access: :write)

      scoped =
        tenant_field_domain([], scoped_writes())
        |> selecto()
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "tenant_id"})

      assert {:ok, {:tenant, "acme"}} = Selecto.Tenant.tenant_boundary(scoped, access: :write)

      # A tenant attached for another field is not this domain's boundary.
      other =
        tenant_field_domain([], scoped_writes())
        |> selecto()
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "account_id"})

      assert {:error, _} = Selecto.Tenant.tenant_boundary(other)
      assert {:error, _} = Selecto.Tenant.tenant_boundary(other, access: :write)
    end

    test "require_read_boundary ANDs a trusted tenant into the read" do
      attached =
        tenant_field_domain([])
        |> selecto()
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "tenant_id"})
        |> Selecto.select(["id"])

      assert {:ok, bounded} = Selecto.Tenant.require_read_boundary(attached)
      assert {"tenant_id", "acme"} in Selecto.required_filters(bounded)
      {_sql, params} = Selecto.to_sql(bounded)
      assert "acme" in params

      conjunct = tenant_field_domain([{"tenant_id", "acme"}]) |> selecto()
      assert {:ok, ^conjunct} = Selecto.Tenant.require_read_boundary(conjunct)
    end

    test "direct reads stay permissive" do
      query =
        tenant_field_domain([])
        |> selecto()
        |> Selecto.select(["id"])
        |> Map.put(:adapter, Adapter)
        |> Map.put(:connection, :ok)

      assert {:ok, {[[1]], ["id"], _aliases}} = Selecto.execute(query, analyze_complexity: false)
    end
  end

  test "execute succeeds when tenant required scope is present" do
    query =
      tenant_required_domain()
      |> selecto()
      |> Selecto.select(["id"])
      |> Selecto.with_tenant(%{tenant_id: "acme", required: true})
      |> Selecto.apply_tenant_scope()
      |> Map.put(:adapter, Adapter)
      |> Map.put(:connection, :ok)

    assert {:ok, {[[1]], ["id"], aliases}} =
             Selecto.execute(query, analyze_complexity: false)

    assert length(aliases) == 1
  end

  describe "a tenant id of another type" do
    defp limited(tenant, type \\ :integer, opts \\ []) do
      domain = %{
        name: "Accounts",
        source: %{
          source_table: "accounts",
          primary_key: :id,
          fields: [:id, :tenant_id],
          columns: %{id: %{type: :integer}, tenant_id: %{type: type}},
          associations: %{},
          tenant_field: :tenant_id
        },
        schemas: %{},
        joins: %{}
      }

      domain
      |> Selecto.configure!(nil, validate: false)
      |> Selecto.with_tenant(tenant)
      |> Selecto.Tenant.apply_tenant_scope(opts)
      |> Selecto.select(["id"])
      |> Selecto.to_sql()
      |> elem(1)
    end

    test "limits the query when it is a Decimal or an atom" do
      for {id, type, bound} <- [
            {Decimal.new(5), :integer, 5},
            {Decimal.new("5.00"), :integer, 5},
            {Decimal.new("5.5"), :decimal, "5.5"},
            {:five, :string, "five"},
            {5, :integer, 5}
          ],
          tenant <- [id, %{tenant_id: id}, %{"id" => id}, [tenant_id: id]] do
        assert limited(tenant, type) == [bound]
        assert Selecto.Tenant.normalize_context(tenant).tenant_id == bound
        assert SelectoUpdato.Tenant.normalize_context(tenant).tenant_id == bound
      end
    end

    test "is refused when nothing can be compared with it" do
      for id <- [
            true,
            false,
            ~D[2026-01-05],
            %{},
            [5],
            {5},
            Decimal.new("NaN"),
            self(),
            5.0,
            "",
            " ",
            :""
          ] do
        for normalize <- [
              &Selecto.Tenant.normalize_context/1,
              &SelectoUpdato.Tenant.normalize_context/1,
              &limited(&1)
            ] do
          error = assert_raise Selecto.Error, fn -> normalize.(%{tenant_id: id}) end
          assert error.details.code == :invalid_tenant_scope
        end
      end

      for tenant <- [true, false, ~D[2026-01-05], {5}, Decimal.new("Infinity")] do
        assert_raise Selecto.Error, ~r/a tenant id must be/, fn -> limited(tenant) end
      end

      assert_raise Selecto.Error, ~r/a tenant id must be/, fn ->
        limited(nil, :integer, tenant_id: ~D[2026-01-05])
      end
    end

    test "is refused when an empty list or map stands for it" do
      for tenant <- [[], %{}],
          bind <- [
            &Selecto.Tenant.normalize_context/1,
            &SelectoUpdato.Tenant.normalize_context/1,
            &limited(&1),
            &SelectoUpdato.with_tenant(SelectoUpdato.new(%{}), &1)
          ] do
        assert_raise Selecto.Error, ~r/an empty tenant context names no tenant/, fn ->
          bind.(tenant)
        end
      end

      assert limited(nil) == []
    end
  end
end
