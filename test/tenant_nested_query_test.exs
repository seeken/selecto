defmodule Selecto.TenantNestedQueryTest do
  @moduledoc """
  A query limited to a tenant refuses a nested query that is not. The live
  two-tenant rows for every nesting kind are in `selecto_db_postgresql`.
  """
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Expr

  # The tenants of accounts and ledgers are in `tenant_id`, all others in `org_id`.
  defp query(name, tenant_field \\ nil) do
    fields = [:id, if(name in ["Accounts", "Ledgers"], do: :tenant_id, else: :org_id)]

    source = %{
      source_table: String.downcase(name),
      primary_key: :id,
      fields: fields,
      redact_fields: [],
      columns: Map.new(fields, &{&1, %{type: :integer}}),
      associations: %{}
    }

    source = if tenant_field, do: Map.put(source, :tenant_field, tenant_field), else: source

    %{name: name, source: source, schemas: %{}, joins: %{}}
    |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
    |> Selecto.select(["id"])
  end

  # A shared table whose associations reach tenant relations.
  defp regions do
    relation = fn table, tenant_field, associations ->
      query(table, tenant_field).domain.source |> Map.put(:associations, associations)
    end

    link = &%{queryable: &1, field: &1, owner_key: :id, related_key: :id}
    left = &Map.merge(%{type: :left, name: "joined"}, Map.new(&1))

    source =
      relation.("regions", nil, %{
        invoices: Map.put(link.(:invoices), :cardinality, :many),
        sites: link.(:sites),
        tagged:
          Map.put(link.(:invoices), :field, :tagged)
          |> Map.put(:through, %{table: "region_tags", owner_key: :id, related_key: :org_id}),
        tree: Map.put(link.(:invoices), :field, :tree),
        linked:
          Map.put(link.(:offices), :field, :linked)
          |> Map.put(:through, %{table: "invoices", owner_key: :id, related_key: :org_id})
      })
      |> Map.update!(:fields, &[:invoice_count | &1])
      |> put_in([:columns, :invoice_count], %{
        type: :integer,
        computed: %{
          kind: :association_aggregate,
          association: :invoices,
          function: :count,
          field: :id,
          default: 0
        }
      })

    %{
      name: "Regions",
      source: source,
      schemas: %{
        invoices: relation.("invoices", :org_id, %{offices: link.(:offices)}),
        sites: relation.("sites", nil, %{bills: Map.put(link.(:invoices), :field, :bills)}),
        offices: relation.("offices", nil, %{})
      },
      joins: %{
        invoices: left.(joins: %{offices: left.([])}),
        sites: left.(joins: %{bills: left.([])}),
        tagged: left.([]),
        linked: left.([]),
        tree: left.(type: :hierarchical, hierarchy_type: :adjacency_list, parent_field: :org_id)
      }
    }
    |> SelectoTest.RefusedDomains.refused!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
    |> Selecto.select(["id"])
  end

  @org_id %{tenant_id: 1, tenant_field: "org_id"}

  # Every way a query on a shared table can read a tenant relation.
  defp reaches do
    [
      joined_column: &Selecto.select(&1, ["invoices.id"]),
      joined_filter: &Selecto.filter(&1, {"invoices.id", 1}),
      joined_order: &Selecto.order_by(&1, ["invoices.id"]),
      joined_group: &Selecto.group_by(&1, ["invoices.id"]),
      joined_beyond: &Selecto.filter(&1, {"invoices.offices.id", 1}),
      deeper_join: &Selecto.filter(&1, {"sites.bills.id", 1}),
      bridge: &Selecto.filter(&1, {"tagged.id", 1}),
      tenant_bridge: &Selecto.filter(&1, {"linked.id", 1}),
      tenant_bridge_exists: &Selecto.filter(&1, Expr.related_exists("linked")),
      hierarchy: &Selecto.filter(&1, {"tree.id", 1}),
      related_exists: &Selecto.filter(&1, Expr.related_exists("invoices")),
      negated_exists: &Selecto.filter(&1, Expr.not(Expr.related_exists("invoices"))),
      deeper_exists: &Selecto.filter(&1, Expr.related_exists("sites.bills")),
      subselect: &Selecto.subselect(&1, ["invoices.id"]),
      related_rows: &Selecto.select(&1, [Expr.as(Expr.related_rows("invoices", ["id"]), "rows")]),
      association_aggregate: &Selecto.select(&1, ["invoice_count"]),
      retarget: &(&1 |> Selecto.retarget("invoices.offices") |> Selecto.select(["id"]))
    ]
  end

  defp accounts, do: query("Accounts", :tenant_id)
  defp invoices, do: query("Invoices", :org_id)

  defp kinds do
    [
      in: &Selecto.filter(&1, Expr.subquery_in("id", &2)),
      not_in: &Selecto.filter(&1, Expr.not(Expr.subquery_in("id", &2))),
      nested_in_or: &Selecto.filter(&1, {:or, [{"id", 1}, {:and, [Expr.subquery_in("id", &2)]}]}),
      any: &Selecto.filter(&1, Expr.compare_any(:eq, "id", &2)),
      all: &Selecto.filter(&1, Expr.compare_all(:gt, "id", &2)),
      exists: &Selecto.filter(&1, {:exists, &2}),
      cte: fn outer, nested -> Selecto.with_cte(outer, "n", fn -> nested end) end,
      join_subquery: fn outer, nested ->
        Selecto.join_subquery(outer, :n, nested, on: [%{left: "id", right: "id"}])
      end,
      lateral: fn outer, nested ->
        Selecto.lateral_join(outer, :cross, fn _outer -> nested end, "n")
      end
    ]
  end

  for kind <-
        ~w(in not_in nested_in_or any all exists cte join_subquery lateral)a do
    describe "#{kind}" do
      @describetag nest: kind

      setup %{nest: kind}, do: %{nest: kinds()[kind], kind: kind}

      test "refuses an unbound nested query when added and when compiled", %{nest: nest} do
        error =
          assert_raise ScopeRefusal,
                       ~r/query on "Invoices" has no tenant.*with_tenant/,
                       fn ->
                         accounts() |> Selecto.with_tenant(1) |> nest.(invoices())
                       end

        assert error.error.details == %{
                 code: :missing_tenant_scope,
                 domain: "Invoices",
                 tenant_field: "org_id"
               }

        assert_raise ScopeRefusal, ~r/has no tenant/, fn ->
          accounts() |> nest.(invoices()) |> Selecto.with_tenant(1) |> Selecto.to_sql()
        end
      end

      test "accepts the same tenant, refuses another", %{nest: nest} do
        {sql, params} =
          accounts()
          |> Selecto.with_tenant(1)
          |> nest.(Selecto.with_tenant(invoices(), 1))
          |> Selecto.to_sql()

        assert sql =~ "org_id"
        assert Enum.count(params, &(&1 == 1)) >= 2

        assert_raise ScopeRefusal, ~r/bound to another tenant/, fn ->
          accounts() |> Selecto.with_tenant(1) |> nest.(Selecto.with_tenant(invoices(), 2))
        end
      end

      test "leaves a shared table and an outer query without a tenant alone", %{nest: nest} do
        for {outer, nested} <- [
              {Selecto.with_tenant(accounts(), 1), query("Regions")},
              {query("Regions"), invoices()},
              {query("Regions"), Selecto.with_tenant(invoices(), 2)}
            ] do
          assert {sql, _params} = outer |> nest.(nested) |> Selecto.to_sql()
          assert is_binary(sql)
        end
      end

      test "pairs no rows of every tenant with a tenant's", %{nest: nest, kind: kind} do
        for nested <- [invoices(), Selecto.with_tenant(invoices(), 2)] do
          build = fn -> accounts() |> nest.(nested) |> Selecto.to_sql() end

          # EXISTS and a CTE that nothing joins compare no rows.
          if kind in [:exists, :cte],
            do: assert({_sql, _params} = build.()),
            else: assert_raise(ScopeRefusal, ~r/is not held to the tenant_id/, build)
        end
      end

      test "looks through a shared table", %{nest: nest} do
        regions = Selecto.filter(query("Regions"), Expr.subquery_in("id", invoices()))

        assert_raise ScopeRefusal, ~r/"Invoices"/, fn ->
          accounts() |> Selecto.with_tenant(1) |> nest.(regions) |> Selecto.to_sql()
        end
      end
    end
  end

  test "a nested set operation is checked operand by operand" do
    union = Selecto.union(invoices(), query("Regions"))

    assert_raise ScopeRefusal, ~r/"Invoices"/, fn ->
      accounts() |> Selecto.with_tenant(1) |> Selecto.filter(Expr.subquery_in("id", union))
    end
  end

  test "a query nested in a set operand is held to the operands' tenant" do
    shared = Selecto.filter(query("Regions"), Expr.subquery_in("id", invoices()))
    union = Selecto.union(Selecto.with_tenant(accounts(), 1), shared)

    assert_raise ScopeRefusal, ~r/"Invoices"/, fn -> Selecto.to_sql(union) end
  end

  test "a query member written as a function binds its own tenant" do
    member = fn builder ->
      accounts().domain
      |> Map.put(:query_members, %{
        ctes: %{
          billed: %{
            query: builder,
            columns: ["id"],
            join: [owner_key: :id, related_key: :id, fields: :infer]
          }
        }
      })
      |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
      |> Selecto.select(["id"])
      |> Selecto.with_tenant(1)
      |> Selecto.with_cte(:billed)
      |> Selecto.to_sql()
    end

    assert_raise ScopeRefusal, ~r/"Invoices"/, fn -> member.(fn _outer -> invoices() end) end

    assert {sql, [1, 1]} = member.(fn _outer -> Selecto.with_tenant(invoices(), 1) end)
    assert sql =~ "org_id"

    # A builder that starts from the outer query already carries its tenant.
    assert {_sql, [1, 1]} = member.(fn outer -> Selecto.select(outer, ["id"]) end)
  end

  test "execute answers the refusal as a validation error" do
    query =
      accounts() |> Selecto.filter(Expr.subquery_in("id", invoices())) |> Selecto.with_tenant(1)

    assert {:error, %Selecto.Error{type: :validation_error, code: :missing_tenant_scope}} =
             Selecto.execute(query)
  end

  describe "a shared table that reaches a tenant relation" do
    for reach <- ~w(joined_column joined_filter joined_order joined_group joined_beyond
                    deeper_join bridge tenant_bridge tenant_bridge_exists hierarchy related_exists negated_exists deeper_exists
                    subselect related_rows association_aggregate retarget)a do
      test "is refused through #{reach} when added and when compiled" do
        nested = reaches()[unquote(reach)].(regions())
        cte = &Selecto.with_cte(&1, "n", fn -> nested end)

        assert {sql, _params} = accounts() |> cte.() |> Selecto.to_sql()
        assert sql =~ "invoices"

        for build <- [
              fn -> accounts() |> Selecto.with_tenant(1) |> cte.() end,
              fn -> accounts() |> cte.() |> Selecto.with_tenant(1) |> Selecto.to_sql() end
            ] do
          error = assert_raise ScopeRefusal, ~r/reads a relation that belongs to one/, build
          assert error.error.details.code == :missing_tenant_scope
          assert error.message =~ ~s("Regions")
          assert error.message =~ ~s(tenant_field: "org_id")
          assert error.message =~ "related_exists"
        end
      end
    end

    for kind <- ~w(in not_in any all exists cte join_subquery lateral)a do
      test "is refused in #{kind}, and accepted once bound through related_exists" do
        nest = kinds()[unquote(kind)]
        joined = Selecto.filter(regions(), {"invoices.id", 1})

        assert_raise ScopeRefusal, ~r/reads a relation/, fn ->
          accounts() |> Selecto.with_tenant(1) |> nest.(joined)
        end

        assert_raise ScopeRefusal, ~r/reads a relation/, fn ->
          accounts() |> nest.(joined) |> Selecto.with_tenant(1) |> Selecto.to_sql()
        end

        exists = Selecto.filter(regions(), Expr.related_exists("invoices"))
        bound = Selecto.with_tenant(exists, @org_id)

        assert {sql, params} =
                 accounts() |> Selecto.with_tenant(1) |> nest.(bound) |> Selecto.to_sql()

        assert sql =~ "org_id"
        assert Enum.count(params, &(&1 == 1)) >= 2

        assert_raise ScopeRefusal, ~r/bound to another tenant/, fn ->
          accounts()
          |> Selecto.with_tenant(1)
          |> nest.(Selecto.with_tenant(exists, %{@org_id | tenant_id: 2}))
        end

        # The attached tenant does not reach a plain join.
        assert_raise ScopeRefusal, ~r/cannot be applied to everything it reads/, fn ->
          accounts()
          |> Selecto.with_tenant(1)
          |> nest.(Selecto.filter(bound, {"invoices.id", 1}))
        end
      end
    end

    test "is refused as a set operand beside a bound one, in either order" do
      joined = Selecto.filter(regions(), {"invoices.id", 1})
      bound = Selecto.with_tenant(accounts(), 1)

      for {left, right} <- [{joined, bound}, {bound, joined}],
          operation <- [:union, :intersect, :except] do
        assert_raise ScopeRefusal, ~r/reads a relation/, fn ->
          apply(Selecto, operation, [left, right])
        end
      end

      assert {_sql, _params} = joined |> Selecto.union(accounts()) |> Selecto.to_sql()
    end

    test "stays a shared table while it reads only shared relations" do
      nested = Selecto.filter(regions(), {"sites.id", 1})

      assert {_sql, [1, 1]} =
               accounts()
               |> Selecto.with_tenant(1)
               |> Selecto.filter(Expr.subquery_in("id", nested))
               |> Selecto.to_sql()
    end
  end

  describe "a public read of a shared table without a tenant" do
    defp public(query) do
      {:ok, query} = Selecto.Tenant.require_read_boundary(query)
      query
    end

    defp refused?(query) do
      error = assert_raise ScopeRefusal, ~r/reads a relation/, fn -> Selecto.to_sql(query) end
      assert error.error.details.code == :missing_tenant_scope

      assert {:error, %Selecto.Error{code: :missing_tenant_scope}} =
               Selecto.Tenant.rehearse_read(query)
    end

    for reach <- ~w(joined_column joined_filter joined_order joined_group joined_beyond
                    deeper_join bridge tenant_bridge tenant_bridge_exists hierarchy related_exists negated_exists deeper_exists
                    subselect related_rows association_aggregate retarget)a do
      test "is refused through #{reach}, also below a nested query" do
        reach = reaches()[unquote(reach)]
        refused?(reach.(public(regions())))

        for {_kind, nest} <- kinds(), do: refused?(nest.(public(regions()), reach.(regions())))
      end
    end

    test "is refused through a nested query or a set operand on a tenant table" do
      for {_kind, nest} <- kinds(), do: refused?(nest.(public(regions()), invoices()))

      for operation <- [:union, :intersect, :except],
          operands <- [[public(regions()), invoices()], [public(regions()), joined()]],
          do: refused?(apply(Selecto, operation, operands))
    end

    test "is refused when a retarget starts from the tenant table" do
      refused?(regions() |> public() |> Selecto.retarget("invoices") |> Selecto.select(["id"]))
    end

    test "may read shared relations, with the same SQL" do
      read = &Selecto.select(&1, ["sites.id"])
      assert Selecto.to_sql(read.(public(regions()))) == Selecto.to_sql(read.(regions()))
      assert :ok = Selecto.Tenant.rehearse_read(read.(public(regions())))
    end

    test "leaves the host's own query and a read with a tenant alone" do
      for {_reach, reach} <- reaches(), do: assert({_, _} = Selecto.to_sql(reach.(regions())))

      bound = public(Selecto.with_tenant(invoices(), 1))
      refute Selecto.Tenant.shared_only?(bound)
      assert :ok = Selecto.Tenant.rehearse_read(bound, [], fn _ -> flunk("not rehearsed") end)
    end

    test "is rehearsed statement by statement, and keeps a refusal that the read turns" do
      read = fn query ->
        {:ok, {[], [], []}} = query |> Selecto.select(["sites.id"]) |> Selecto.execute()
        {:ok, {[], [], []}, _} = Selecto.execute_with_metadata(query)
        {:ok, 0, _} = Selecto.execute_count_with_metadata(query)
        send(self(), :shared_statements)
        {:error, _} = query |> Selecto.select(["invoices.id"]) |> Selecto.execute()
        :own_answer
      end

      assert {:error, %Selecto.Error{code: :missing_tenant_scope}} =
               Selecto.Tenant.rehearse_read(public(regions()), [], read)

      assert_received :shared_statements
      assert :ok = Selecto.Tenant.rehearse_read(public(regions()), [], fn _ -> raise "other" end)
    end

    defp joined, do: Selecto.filter(regions(), {"invoices.id", 1})
  end

  describe "an outer query whose root declares no tenant field" do
    defp attached,
      do:
        regions()
        |> Selecto.with_tenant(@org_id)
        |> Selecto.filter(Expr.related_exists("invoices"))

    for kind <- [:in, :all, :exists, :cte, :join_subquery, :lateral] do
      test "limits #{kind} by the tenant attached to it" do
        nest = kinds()[unquote(kind)]

        assert_raise ScopeRefusal, ~r/"Invoices" has no tenant/, fn ->
          nest.(attached(), invoices())
        end

        assert_raise ScopeRefusal, ~r/bound to another tenant/, fn ->
          nest.(attached(), Selecto.with_tenant(invoices(), 2))
        end

        same = nest.(attached(), Selecto.with_tenant(invoices(), 1))

        if unquote(kind != :in) do
          # A shared root with an attached tenant reads nothing but related rows.
          assert_raise Selecto.Error, ~r/not bindable/, fn -> Selecto.to_sql(same) end
        else
          {_sql, params} = Selecto.to_sql(same)
          assert Enum.count(List.flatten(params), &(&1 == 1)) >= 2
        end
      end
    end

    for kind <- [:in, :all, :exists, :cte, :join_subquery, :lateral] do
      test "refuses #{kind} of a query whose tenant has no column" do
        bound = Selecto.with_tenant(regions(), @org_id)

        for outer <- [accounts(), regions()] do
          error = catch_error(outer |> kinds()[unquote(kind)].(bound) |> Selecto.to_sql())
          assert Exception.message(error) =~ ~r/cannot be applied|not bindable/
        end
      end
    end

    for kind <- [:in, :all, :exists, :cte, :join_subquery, :lateral] do
      test "refuses #{kind} of a query whose domain requires a tenant" do
        required = fn query ->
          %{query | domain: Map.put(query.domain, :tenant_required, true)}
        end

        unbound = required.(invoices())
        bound = Selecto.with_tenant(unbound, 1)
        nest = kinds()[unquote(kind)]

        for outer <- [accounts(), regions()] do
          error = catch_error(outer |> nest.(unbound) |> Selecto.to_sql())
          assert Exception.message(error) =~ "Tenant scope is required but missing"
        end

        for outer <- [Selecto.with_tenant(accounts(), 1), regions()],
            do: assert({_sql, _params} = outer |> nest.(bound) |> Selecto.to_sql())
      end
    end

    test "refuses a second operand whose domain requires a tenant" do
      unbound = %{invoices() | domain: Map.put(invoices().domain, :tenant_required, true)}
      union = &(&1 |> Selecto.union(&2) |> Selecto.to_sql())
      bound = &Selecto.with_tenant(&1, 1)

      assert_raise ScopeRefusal, ~r/Tenant scope is required/, fn ->
        union.(regions(), unbound)
      end

      assert {_sql, _params} = union.(bound.(invoices()), bound.(unbound))
    end

    test "leaves the step of a recursive query limited as its anchor is" do
      limited = &Selecto.Tenant.host_filter(&1, {"org_id", 1})
      bound = &Selecto.with_tenant(&1, 1)
      other = &Selecto.with_tenant(&1, 2)
      plain = & &1

      for {anchor, step, accepted?} <- [
            {plain, plain, true},
            {bound, bound, true},
            {bound, limited, true},
            {bound, plain, false},
            {plain, bound, false},
            {limited, plain, false},
            {bound, other, false}
          ] do
        recursive = fn ->
          regions()
          |> Selecto.with_recursive_cte("walk",
            base_query: fn -> anchor.(invoices()) end,
            recursive_query: fn _walk -> step.(invoices()) end
          )
          |> Selecto.to_sql()
        end

        if accepted?,
          do: assert({_sql, _params} = recursive.()),
          else: assert_raise(ScopeRefusal, ~r/step of a recursive query/, recursive)
      end
    end

    test "is checked again when the tenant comes last" do
      query =
        regions()
        |> Selecto.filter(Expr.subquery_in("id", invoices()))
        |> Selecto.with_tenant(@org_id)
        |> Selecto.filter(Expr.related_exists("invoices"))

      assert_raise ScopeRefusal, ~r/"Invoices" has no tenant/, fn -> Selecto.to_sql(query) end
    end

    test "speaks for its sibling set operands" do
      for {left, right} <- [{attached(), invoices()}, {invoices(), attached()}] do
        assert_raise Selecto.PolicyViolation, ~r/cannot mix tenant scopes/, fn ->
          Selecto.union(left, right)
        end
      end

      assert {_sql, _params} =
               attached() |> Selecto.union(Selecto.with_tenant(accounts(), 1)) |> Selecto.to_sql()
    end
  end

  describe "a required filter on a root without a tenant field" do
    @limited ~r/query on "Regions" is limited by a required tenant filter.*source\.tenant_field on the domain "Regions"/

    # Every host call that limits such a query; the column is not inferred.
    defp limits do
      [
        field: &Selecto.Tenant.require_tenant_filter(&1, "org_id", 1),
        several: &Selecto.Tenant.require_tenant_filter(&1, {"org_id", {:in, [1, 2]}}),
        negated: &Selecto.Tenant.require_tenant_filter(&1, {:not, {"org_id", 2}}),
        not_a_tenant: &Selecto.Tenant.require_tenant_filter(&1, "id", 3),
        context: &Selecto.with_tenant(&1, %{required_filters: [{"org_id", 1}]})
      ]
    end

    defp limited(query, filter \\ {"org_id", 1}),
      do: Selecto.Tenant.require_tenant_filter(query, filter)

    # Some of these do not load, as a shared table leads to a tenant's. The limit is kept
    # without that too.
    defp configured(domain),
      do:
        domain
        |> SelectoTest.RefusedDomains.configure!(:compile_only,
          adapter: SelectoDBPostgreSQL.Adapter
        )
        |> Selecto.select(["id"])

    for reach <- ~w(joined_column joined_filter joined_order joined_group joined_beyond
                    deeper_join bridge tenant_bridge tenant_bridge_exists hierarchy related_exists
                    negated_exists deeper_exists subselect related_rows association_aggregate
                    retarget)a do
      test "refuses a tenant relation reached through #{reach}, before and after the limit" do
        read = reaches()[unquote(reach)]
        assert {_sql, _params} = regions() |> read.() |> Selecto.to_sql()

        for limit <- Keyword.values(limits()),
            build <- [&(&1 |> read.() |> limit.()), &(&1 |> limit.() |> read.())] do
          error =
            assert_raise ScopeRefusal, @limited, fn ->
              regions() |> build.() |> Selecto.to_sql()
            end

          assert error.error.details.code == :missing_tenant_scope
        end
      end
    end

    test "is not lost when the domain declares the same filter" do
      query =
        regions().domain
        |> Map.put(:required_filters, [{"org_id", 1}])
        |> configured()
        |> Selecto.select(["invoices.id"])

      assert {_sql, _params} = Selecto.to_sql(query)
      assert_raise ScopeRefusal, @limited, fn -> query |> limited() |> Selecto.to_sql() end
    end

    test "is kept on either side of a retarget to a shared table" do
      before = regions() |> limited() |> Selecto.retarget(:sites)
      later = regions() |> Selecto.retarget(:sites) |> limited()

      for query <- [before, later] do
        query = Selecto.select(query, ["id"])
        assert {_sql, _params} = Selecto.to_sql(query)

        for read <- [
              &Selecto.select(&1, ["bills.id"]),
              &Selecto.filter(&1, Expr.related_exists("bills")),
              &Selecto.filter(&1, Expr.subquery_in("id", Selecto.with_tenant(invoices(), 1)))
            ] do
          assert_raise ScopeRefusal, ~r/limited by a required tenant filter/, fn ->
            query |> read.() |> Selecto.to_sql()
          end
        end

        for operation <- [:union, :intersect, :except],
            sibling <- [Selecto.with_tenant(accounts(), 1), accounts()],
            operands <- [[query, sibling], [sibling, query]] do
          assert_raise Selecto.PolicyViolation, ~r/source\.tenant_field/, fn ->
            apply(Selecto, operation, operands)
          end
        end
      end
    end

    test "leaves a query that reads only shared relations alone" do
      query = Selecto.filter(regions(), {"sites.id", 1})

      for limit <- Keyword.values(limits()),
          do: assert({_sql, _params} = query |> limit.() |> Selecto.to_sql())
    end

    for kind <- ~w(in not_in nested_in_or any all exists cte join_subquery lateral)a do
      test "refuses a tenant query around it or inside it through #{kind}" do
        nest = kinds()[unquote(kind)]
        bound = Selecto.with_tenant(accounts(), 1)
        one = limited(regions())

        for nested <- [invoices(), Selecto.with_tenant(invoices(), 1), regions()] do
          assert_raise ScopeRefusal, @limited, fn -> nest.(one, nested) end

          assert_raise ScopeRefusal, @limited, fn ->
            regions() |> nest.(nested) |> limited() |> Selecto.to_sql()
          end
        end

        assert_raise ScopeRefusal, @limited, fn -> nest.(bound, one) end

        assert_raise ScopeRefusal, @limited, fn ->
          accounts() |> nest.(one) |> Selecto.with_tenant(1) |> Selecto.to_sql()
        end

        assert_raise ScopeRefusal, @limited, fn ->
          nest.(one, limited(regions(), {"org_id", 2}))
        end

        # The same limit, or a shared table of another domain.
        for nested <- [one, query("Sites")],
            do: assert({_sql, _params} = one |> nest.(nested) |> Selecto.to_sql())
      end
    end

    for operation <- [:union, :intersect, :except] do
      test "refuses a #{operation} with anything but the same limit" do
        one = limited(regions())

        for sibling <- [
              invoices(),
              Selecto.with_tenant(invoices(), 1),
              Selecto.with_tenant(accounts(), 1),
              Selecto.filter(accounts(), {"tenant_id", 1}),
              regions(),
              limited(regions(), {"org_id", 2})
            ],
            operands <- [[one, sibling], [sibling, one]] do
          error =
            assert_raise Selecto.PolicyViolation,
                         ~r/source\.tenant_field on the domain "Regions"/,
                         fn ->
                           apply(Selecto, unquote(operation), operands)
                         end

          assert error.type == :mixed_tenant_scopes
        end

        same = limited(query("Sites"))

        assert {_sql, _params} =
                 Selecto |> apply(unquote(operation), [one, same]) |> Selecto.to_sql()
      end
    end
  end

  describe "a required filter that a domain without a tenant field declares" do
    defp declared(id),
      do:
        query("Ledgers").domain |> Map.put(:required_filters, [{"tenant_id", id}]) |> configured()

    test "does not limit what the query nests" do
      assert {_sql, [1]} =
               declared(1)
               |> Selecto.filter(Expr.subquery_in("id", invoices()))
               |> Selecto.to_sql()
    end

    for operation <- [:union, :intersect, :except] do
      test "keeps a #{operation} to operands under the same filter" do
        for sibling <- [
              declared(2),
              accounts(),
              Selecto.with_tenant(accounts(), 1),
              Selecto.with_tenant(accounts(), 2),
              query("Sites")
            ],
            operands <- [[declared(1), sibling], [sibling, declared(1)]] do
          assert_raise Selecto.PolicyViolation, ~r/cannot mix tenant scopes/, fn ->
            apply(Selecto, unquote(operation), operands)
          end
        end

        same = apply(Selecto, unquote(operation), [declared(1), declared(1)])
        assert {_sql, [1, 1]} = Selecto.to_sql(same)
      end
    end
  end

  test "a root without a tenant field is a tenant table when its domain says so elsewhere" do
    nested =
      query("Invoices").domain
      |> Map.put(:schemas, %{bills: invoices().domain.source})
      |> configured()

    assert {_sql, []} =
             accounts() |> Selecto.filter(Expr.subquery_in("id", nested)) |> Selecto.to_sql()

    for nest <- Keyword.values(kinds()) do
      assert_raise ScopeRefusal, ~r/declares with a tenant field under schemas/, fn ->
        accounts() |> Selecto.with_tenant(1) |> nest.(nested)
      end
    end

    for operation <- [:union, :intersect, :except] do
      assert_raise Selecto.PolicyViolation, fn ->
        apply(Selecto, operation, [Selecto.with_tenant(accounts(), 1), nested])
      end
    end
  end

  test "a tenant attached after a retarget to a shared table holds the origin too" do
    origin = fn tenant_field ->
      regions().domain
      |> update_in([:source, :fields], &[:tenant_id | &1])
      |> put_in([:source, :columns, :tenant_id], %{type: :integer})
      |> then(&if(tenant_field, do: put_in(&1, [:source, :tenant_field], tenant_field), else: &1))
      |> configured()
    end

    late = fn origin ->
      origin
      |> Selecto.retarget(:sites)
      |> Selecto.select(["id"])
      |> Selecto.with_tenant(@org_id)
      |> Selecto.filter(Expr.related_exists("bills"))
    end

    assert {_sql, [1]} = nil |> origin.() |> late.() |> Selecto.to_sql()

    assert_raise ScopeRefusal, ~r/"Regions" has no tenant/, fn ->
      :tenant_id |> origin.() |> late.() |> Selecto.to_sql()
    end

    assert_raise ScopeRefusal, ~r/"Invoices" has no tenant/, fn ->
      nil |> origin.() |> late.() |> Selecto.filter(Expr.subquery_in("id", invoices()))
    end

    for operands <- [[late.(origin.(nil)), invoices()], [invoices(), late.(origin.(nil))]],
        operation <- [:union, :intersect, :except] do
      assert_raise Selecto.PolicyViolation, ~r/cannot mix tenant scopes/, fn ->
        apply(Selecto, operation, operands)
      end
    end
  end

  test "decimal ids of different scale are one tenant" do
    decimal = fn query, field ->
      query.domain |> put_in([:source, :columns, field], %{type: :decimal}) |> configured()
    end

    nest = fn outer, nested ->
      accounts()
      |> decimal.(:tenant_id)
      |> Selecto.with_tenant(outer)
      |> Selecto.filter(
        Expr.subquery_in("id", invoices() |> decimal.(:org_id) |> Selecto.with_tenant(nested))
      )
    end

    for {outer, nested} <- [{1, "1.0"}, {"1.00", 1}, {Decimal.new("1.0"), "1"}, {10, "1e1"}],
        do: assert(%Selecto{} = nest.(outer, nested))

    assert_raise ScopeRefusal, ~r/another tenant/, fn -> nest.(1, "1.01") end
  end

  describe "a bridge table that declares a tenant field" do
    defp labelled(scope_keys, bridges) do
      through =
        Map.merge(%{table: "account_labels", owner_key: :id, related_key: :id}, scope_keys)

      labels = %{
        queryable: :labels,
        field: :labels,
        owner_key: :id,
        related_key: :id,
        through: through
      }

      schemas =
        Map.new(bridges, fn {name, field} ->
          {name, %{query("X", field).domain.source | source_table: "account_labels"}}
        end)

      accounts().domain
      |> put_in([:source, :associations], %{labels: labels})
      |> Map.put(:schemas, Map.put(schemas, :labels, query("Labels").domain.source))
      |> Map.put(:joins, %{labels: %{type: :left, name: "labels"}})
      |> SelectoTest.RefusedDomains.configure!(:compile_only,
        adapter: SelectoDBPostgreSQL.Adapter
      )
      |> Selecto.select(["id"])
    end

    defp label_reads do
      [
        &Selecto.select(&1, ["labels.id"]),
        &Selecto.filter(&1, Expr.related_exists("labels")),
        &Selecto.subselect(&1, ["labels.id"])
      ]
    end

    test "is paired with its root without scope keys, also when another schema shares it" do
      for bridges <- [[links: :org_id], [a_links: nil, links: :org_id]], read <- label_reads() do
        query = %{} |> labelled(bridges) |> read.()

        # Without a tenant as well: a link belongs to the tenant of the row it links.
        for query <- [Selecto.with_tenant(query, 1), query] do
          {sql, _params} = Selecto.to_sql(query)
          assert sql =~ ~r/_bridge"?\."?org_id"? = \S+\."?tenant_id/
        end
      end
    end

    test "is left to scope keys that already pair it" do
      keys = %{
        source_scope_key: :tenant_id,
        through_scope_key: :org_id,
        target_scope_key: :org_id
      }

      for read <- label_reads() do
        {sql, _params} =
          keys
          |> labelled(links: :org_id)
          |> read.()
          |> Selecto.with_tenant(1)
          |> Selecto.to_sql()

        assert length(Regex.scan(~r/_bridge"?\."?org_id/, sql)) == 1
      end
    end
  end

  test "an outer filter on a subquery of tenants says how to write it" do
    visible = fn source ->
      Selecto.filter(accounts(), Expr.subquery_in("tenant_id", source))
    end

    for refused <- [
          fn -> visible.(invoices()) end,
          fn -> visible.(query("Members")) |> Selecto.filter({:exists, invoices()}) end
        ] do
      error = assert_raise ScopeRefusal, ~r/with a subquery, so/, refused
      assert error.error.details.code == :missing_tenant_scope
      assert error.message =~ "a list of their ids"
      assert error.message =~ "a domain that declares no tenant_field"
    end

    assert {_sql, []} = query("Members") |> visible.() |> Selecto.to_sql()

    assert {_sql, _params} =
             accounts()
             |> Selecto.filter({"tenant_id", {:in, [1, 2]}})
             |> Selecto.with_tenant(1)
             |> Selecto.filter(Expr.subquery_in("id", Selecto.with_tenant(invoices(), 1)))
             |> Selecto.to_sql()
  end

  test "set operands may have different ordinary tenant filters, in either order" do
    one = Selecto.filter(accounts(), {"tenant_id", 1})
    two = Selecto.filter(accounts(), {"tenant_id", 2})
    open = Selecto.filter(accounts(), {"tenant_id", {:gt, 0}})

    for {left, right} <- [{one, two}, {one, invoices()}, {open, invoices()}],
        operation <- [:union, :intersect, :except],
        operands <- [[left, right], [right, left]] do
      build = fn -> Selecto |> apply(operation, operands) |> Selecto.to_sql() end

      # UNION compares no rows. The others would compare those of two tenants by `id`.
      if operation == :union,
        do: assert(build.() |> elem(0) =~ "UNION"),
        else: assert_raise(ScopeRefusal, ~r/is not held to the/, build)
    end
  end

  describe "a query that host code runs inside a builder" do
    defp reading(test) do
      fn ->
        # A query of its own, not part of the statement.
        send(test, {:read, Selecto.to_sql(invoices())})
        Selecto.with_tenant(invoices(), 1)
      end
    end

    test "is not held to the statement's tenant" do
      for nest <- [
            &Selecto.with_cte(&1, "n", reading(self())),
            &Selecto.lateral_join(&1, :cross, fn _ -> reading(self()).() end, "n")
          ] do
        assert {_sql, [1, 1]} =
                 accounts() |> nest.() |> Selecto.with_tenant(1) |> Selecto.to_sql()

        assert_received {:read, {sql, []}}
        assert sql =~ "invoices"
      end
    end

    test "leaves the statement's tenant in force when the builder raises" do
      failing = fn ->
        assert {_sql, []} = Selecto.to_sql(invoices())
        raise "builder failed"
      end

      rescued = fn ->
        # The inner statement's builder raises; the outer one goes on.
        assert_raise RuntimeError, "builder failed", fn ->
          accounts() |> Selecto.with_cte("m", failing) |> Selecto.to_sql()
        end

        invoices()
      end

      query = accounts() |> Selecto.with_cte("n", rescued) |> Selecto.with_tenant(1)
      assert_raise ScopeRefusal, ~r/"Invoices" has no tenant/, fn -> Selecto.to_sql(query) end
      assert {_sql, []} = Selecto.to_sql(invoices())
    end
  end

  describe "tenant ids" do
    defp with_column_type(query, field, type) do
      put_in(query.domain.source.columns[field].type, type)
      |> Map.fetch!(:domain)
      |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
      |> Selecto.select(["id"])
    end

    test "are the same when the column type makes them equal" do
      text = with_column_type(invoices(), :org_id, :string)

      for nested <- [invoices(), text],
          {outer_id, nested_id} <- [{1, "1"}, {"1", 1}, {"1", "1"}],
          {_kind, nest} <- kinds() do
        assert {_sql, _params} =
                 accounts()
                 |> Selecto.with_tenant(outer_id)
                 |> nest.(Selecto.with_tenant(nested, nested_id))
                 |> Selecto.to_sql()

        assert_raise ScopeRefusal, ~r/bound to another tenant/, fn ->
          accounts()
          |> Selecto.with_tenant(outer_id)
          |> nest.(Selecto.with_tenant(nested, "2"))
        end
      end

      assert %Selecto{} =
               Selecto.union(
                 Selecto.with_tenant(accounts(), 1),
                 Selecto.with_tenant(invoices(), "1")
               )
    end

    test "are compared as the column's type also when several filters hold one" do
      both = fn id ->
        Enum.reduce([id, to_string(id)], invoices(), fn value, query ->
          Selecto.Tenant.require_tenant_filter(query, "org_id", value)
        end)
      end

      nest =
        &(accounts()
          |> Selecto.with_tenant(1)
          |> Selecto.filter(Expr.subquery_in("id", both.(&1))))

      assert %Selecto{} = nest.(1)
      assert_raise ScopeRefusal, ~r/bound to another tenant/, fn -> nest.(2) end
    end

    test "differ when the column is text" do
      text = with_column_type(invoices(), :org_id, :string)

      assert_raise ScopeRefusal, ~r/bound to another tenant/, fn ->
        accounts()
        |> Selecto.with_tenant(1)
        |> Selecto.filter(Expr.subquery_in("id", Selecto.with_tenant(text, "01")))
      end
    end

    test "are not compared where a column has another role on each side" do
      two_columns =
        accounts().domain
        |> put_in([:source, :fields], [:id, :tenant_id, :org_id])
        |> put_in([:source, :columns, :org_id], %{type: :integer})
        |> Map.put(:writes, %{scope: %{tenant: %{field: "org_id"}}})
        |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
        |> Selecto.select(["id"])

      # One declares org_id as its tenant and the other as its write scope.
      for {outer, nested, column} <- [
            {two_columns, invoices(), "tenant_id"},
            {invoices(), two_columns, "org_id"}
          ] do
        nest = fn id, limit ->
          outer
          |> Selecto.with_tenant(1)
          |> Selecto.filter(Expr.subquery_in("id", nested |> Selecto.with_tenant(id) |> limit.()))
        end

        limit = &Selecto.Tenant.require_tenant_filter(&1, column, &2)

        for limit <- [& &1, &limit.(&1, 1), &limit.(&1, 2)] do
          assert_raise ScopeRefusal, ~r/"org_id" is the tenant_field of one/, fn ->
            nest.(1, limit)
          end
        end
      end

      # A filter on the second column alone is not the attached tenant.
      assert_raise ScopeRefusal, ~r/has no tenant/, fn ->
        accounts()
        |> Selecto.with_tenant(1)
        |> Selecto.filter(Expr.subquery_in("id", Selecto.filter(two_columns, {"org_id", 1})))
      end
    end
  end

  describe "an outer filter that names no single tenant" do
    @either {:or, [{"tenant_id", 1}, {"id", 4}]}

    test "is refused when the nested query is added and when it is compiled" do
      same = Selecto.filter(accounts(), @either)
      other = Selecto.filter(accounts(), {:or, [{"tenant_id", 2}, {"id", 4}]})

      for nest <- Keyword.values(kinds()) do
        for nested <- [same, other, accounts(), invoices()] do
          assert_raise ScopeRefusal, ~r/cannot be compared/, fn ->
            accounts() |> Selecto.filter(@either) |> nest.(nested)
          end

          assert_raise ScopeRefusal, ~r/cannot be compared/, fn ->
            accounts() |> nest.(nested) |> Selecto.filter(@either) |> Selecto.to_sql()
          end
        end
      end
    end

    test "is seen when it comes with the nested query in one call" do
      nested = Expr.subquery_in("id", invoices())

      for tenant <- [{"tenant_id", 1}, @either] do
        assert_raise ScopeRefusal, fn -> Selecto.filter(accounts(), [tenant, nested]) end
        assert_raise ScopeRefusal, fn -> Selecto.filter(accounts(), [nested, tenant]) end
      end
    end
  end

  test "a retarget to a shared table speaks for its sibling operands by its origin's tenant" do
    domain =
      accounts().domain
      |> put_in([:source, :associations], %{
        sites: %{queryable: :sites, field: :sites, owner_key: :id, related_key: :id}
      })
      |> Map.put(:schemas, %{sites: %{query("Sites").domain.source | fields: [:id]}})
      |> Map.put(:joins, %{sites: %{type: :left, name: "sites"}})

    sites = fn tenant ->
      domain
      |> Selecto.configure!(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
      |> Selecto.with_tenant(tenant)
      |> Selecto.retarget(:sites)
      |> Selecto.select(["id"])
    end

    for {tenant, sibling, same?} <- [
          {1, Selecto.with_tenant(invoices(), 1), true},
          {1, query("Regions"), true},
          {2, Selecto.with_tenant(invoices(), 1), false},
          {1, invoices(), false}
        ],
        operands <- [[sites.(tenant), sibling], [sibling, sites.(tenant)]] do
      union = fn -> Selecto |> apply(:union, operands) |> Selecto.to_sql() end

      if same?,
        do: assert({_sql, _params} = union.()),
        else: assert_raise(Selecto.PolicyViolation, ~r/cannot mix tenant scopes/, union)
    end
  end

  test "a retarget bound to the tenant after it was made follows its associations" do
    domain =
      accounts().domain
      |> put_in([:source, :associations], %{
        invoices: %{queryable: :invoices, field: :invoices, owner_key: :id, related_key: :id}
      })
      |> Map.put(:schemas, %{invoices: invoices().domain.source})
      |> Map.put(:joins, %{invoices: %{type: :left, name: "invoices"}})

    origin = Selecto.configure!(domain, :compile_only, adapter: SelectoDBPostgreSQL.Adapter)
    target = origin |> Selecto.retarget(:invoices) |> Selecto.select(["id"])

    assert {sql, [1]} = target |> Selecto.with_tenant(1) |> Selecto.to_sql()
    assert sql =~ "org_id"

    for {tenant, code} <- [{1, nil}, {2, :tenant_scope_mismatch}] do
      nested =
        &(accounts() |> Selecto.with_tenant(tenant) |> Selecto.filter(Expr.subquery_in("id", &1)))

      late = Selecto.with_tenant(target, 1)

      if code,
        do: assert_raise(ScopeRefusal, ~r/another tenant/, fn -> nested.(late) end),
        else: assert({_sql, _params} = late |> nested.() |> Selecto.to_sql())
    end

    assert_raise ScopeRefusal, ~r/has no tenant/, fn ->
      accounts() |> Selecto.with_tenant(1) |> Selecto.filter(Expr.subquery_in("id", target))
    end

    bound = origin |> Selecto.with_tenant(1) |> Selecto.retarget(:invoices)

    assert {_sql, _params} =
             accounts()
             |> Selecto.with_tenant(1)
             |> Selecto.filter(Expr.subquery_in("id", Selecto.select(bound, ["id"])))
             |> Selecto.to_sql()
  end
end
