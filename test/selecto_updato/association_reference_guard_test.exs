defmodule SelectoUpdato.AssociationReferenceGuardTest do
  @moduledoc """
  TW-05 for references that a domain declares only as a direct to-one
  association: on a tenant-scoped write the owner key may only name a parent
  row of the trusted tenant, exactly as a declared foreign key does.
  """

  use ExUnit.Case, async: true

  alias Selecto.Write.{Command, Graph}
  alias SelectoUpdato.{Error, PortableCommand}

  # The domain types site_id as an integer, so MySQL-family adapters keep the
  # plain tenant comparison (`tenant_exact: false`).
  @customer_guard %{
    field: "customer_id",
    relation: "customers",
    target_field: "id",
    tenant_field: "site_id",
    tenant_value: 10,
    tenant_exact: false
  }

  @filters [
    %{where: %{name: "active"}},
    %{conditions: [%{left: :site_id, op: :eq, right: :scope_site}]}
  ]

  describe "an association owner key is guarded like a declared foreign key" do
    test "an insert, update and upsert carry the trusted tenant for the referenced customer" do
      for variant <- [:association, :scope_keys] do
        domain = orders_domain(customer: variant)

        assert [guard] = guards(insert(domain, %{customer_id: 2}))
        assert guard == expected_customer_guard(variant)

        assert [^guard] = guards(update(domain, 1, %{customer_id: 2}))
        assert [^guard] = guards(upsert(domain, %{id: 3, code: "B", customer_id: 2}))
      end
    end

    test "a tenant id in text is the integer that the referenced column holds" do
      write = fn id ->
        orders_domain()
        |> Map.update!(:writes, &Map.delete(&1, :scope))
        |> Map.put(:required_filters, [{"site_id", id}])
        |> SelectoUpdato.new()
        |> SelectoUpdato.filter({:id, 1})
        |> SelectoUpdato.update(%{customer_id: 2})
      end

      assert [%{tenant_value: 10}] = guards(write.("10"))

      assert {:error, %Error{details: %{code: :unbound_reference_tenant}}} =
               PortableCommand.compile(write.("ten"))
    end

    test "tenant columns travel in the metadata and a text tenant keeps the exact guard" do
      # MySQL-family adapters compare these columns by their stored bytes; the
      # domain types site_id as text here, so the guard carries no opt-out.
      domain =
        Enum.reduce([[:source], [:schemas, :customer], [:schemas, :parent]], orders_domain(), fn
          path, acc -> put_in(acc, path ++ [:columns, :site_id], %{type: :string})
        end)

      operation =
        domain
        |> SelectoUpdato.new(tenant: %{tenant_id: "s1"})
        |> SelectoUpdato.insert(%{id: 3, code: "B", title: "new", customer_id: 2})

      assert {:ok, %Command{metadata: metadata}, _context} = PortableCommand.compile(operation)
      assert metadata.tenant_fields == ["site_id"]

      assert [%{tenant_field: "site_id", tenant_value: "s1"} = guard] =
               metadata.foreign_key_guards

      refute Map.has_key?(guard, :tenant_exact)
    end

    test "fields a host predicate compares at any depth join the tenant fields" do
      # A host scope on a column the domain does not declare as tenant_field
      # (code, title) decides tenant identity at any depth of the predicate
      # tree; MySQL-family adapters compare it by its stored bytes. The
      # caller's own write filters are not host scope.
      operation =
        orders_domain()
        |> Map.put(:required_filters, [
          {:or, [{"code", "B"}, {:not, {"title", "u"}}]}
        ])
        |> SelectoUpdato.new(tenant: %{tenant_id: 10})
        |> SelectoUpdato.filters([{"code", "B"}, {"customer_id", 2}])
        |> SelectoUpdato.update(%{title: "t"})

      assert {:ok, %Command{metadata: metadata}, _context} = PortableCommand.compile(operation)
      assert "code" in metadata.tenant_fields
      assert "title" in metadata.tenant_fields
      assert "site_id" in metadata.tenant_fields
      refute "customer_id" in metadata.tenant_fields
    end

    test "a null reference needs no parent" do
      assert [] == guards(update(orders_domain(), 1, %{customer_id: nil}))
      assert [] == guards(insert(orders_domain(), %{title: "no reference"}))
    end

    test "a self-reference uses the root tenant field" do
      assert [
               %{
                 field: "parent_id",
                 relation: "orders",
                 target_field: "id",
                 tenant_field: "site_id",
                 tenant_value: 10
               }
             ] = guards(insert(orders_domain(), %{parent_id: 1}))
    end

    test "a nested child's association is guarded but its bound parent key is not" do
      operation =
        orders_domain()
        |> SelectoUpdato.new(tenant: %{tenant_id: 10})
        |> SelectoUpdato.insert(%{id: 3, code: "G", notes: [%{id: 1, body: "n", customer_id: 2}]})

      assert {:ok, %Graph{} = graph, _context} = PortableCommand.compile(operation)
      [note] = Enum.find(graph.nodes, &(&1.id == "notes")).rows

      assert note.command.metadata.foreign_key_guards == [@customer_guard]
      refute Enum.any?(note.command.assignments, &(&1.field == "order_id"))
    end
  end

  describe "a field that a graph binds" do
    test "is guarded by its references to other rows than the one it comes from" do
      other = %{@customer_guard | field: "order_id"}
      declared = &%{order_id: %{source: :input, references: %{relation: &1, field: :id}}}

      assert [other] == bound_guards(&put_in(&1, [:source, :associations, :same], to_customer()))
      assert [other] == bound_guards(&put_foreign_keys(&1, declared.("customers")))
      assert [] == bound_guards(&put_foreign_keys(&1, declared.("orders")))
    end

    test "that is an order's or a customer's by a condition is the order's" do
      assert [] ==
               bound_guards(fn notes ->
                 update_in(notes, [:source, :associations], fn associations ->
                   associations
                   |> put_in([:order, :where], %{id: 1})
                   |> Map.put(:same, Map.put(to_customer(), :where, %{id: 2}))
                 end)
               end)
    end

    test "to a relation without a declared tenant is refused as when it is assigned" do
      notes =
        &(&1
          |> put_in([:source, :associations, :same], to_customer())
          |> update_in([:schemas, :customer], fn customer ->
            Map.delete(customer, :tenant_field)
          end))

      assert {:error, %Error{details: %{code: :foreign_key_tenant_scope_undeclared}}} =
               PortableCommand.compile(note_graph(notes, customer: :undeclared))
    end

    defp to_customer,
      do: %{queryable: :customer, field: :same, owner_key: :order_id, related_key: :id}

    defp put_foreign_keys(domain, keys),
      do: put_in(domain, [:writes, :constraints], %{foreign_keys: keys})

    defp bound_guards(change) do
      assert {:ok, %Graph{} = graph, _context} = PortableCommand.compile(note_graph(change))
      [note] = Enum.find(graph.nodes, &(&1.id == "notes")).rows
      Map.get(note.command.metadata, :foreign_key_guards, [])
    end

    defp note_graph(change, options \\ []) do
      orders_domain(options)
      |> update_in([:writes, :relationships, :notes, :domain], change)
      |> SelectoUpdato.new(tenant: %{tenant_id: 10})
      |> SelectoUpdato.insert(%{id: 3, code: "G", notes: [%{id: 1, body: "n"}]})
    end
  end

  describe "tenancy the domain does not record" do
    test "an undeclared target fails closed on a tenant-scoped write" do
      domain = orders_domain(customer: :undeclared)

      for operation <- [
            insert(domain, %{customer_id: 1}),
            update(domain, 1, %{customer_id: 1}),
            upsert(domain, %{id: 3, code: "B", customer_id: 1})
          ] do
        assert {:error,
                %Error{
                  type: :invalid_domain,
                  details: %{code: :foreign_key_tenant_scope_undeclared, relation: "customers"}
                }} = PortableCommand.compile(operation)
      end

      assert {:ok, %Command{}, _context} =
               PortableCommand.compile(insert(domain, %{title: "no reference"}))
    end

    test "an undeclared target is not refused outside a tenant-scoped write" do
      domain =
        orders_domain(customer: :undeclared)
        |> Map.update!(:writes, &Map.drop(&1, [:scope, :relationships]))
        |> update_in([:source], &Map.delete(&1, :tenant_field))
        |> update_in([:schemas, :parent], &Map.delete(&1, :tenant_field))

      operation =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.insert(%{id: 3, code: "B", site_id: 10, customer_id: 1})

      assert {:ok, %Command{metadata: metadata}, _context} = PortableCommand.compile(operation)
      refute Map.has_key?(metadata, :foreign_key_guards)
    end
  end

  describe "references that are not guarded" do
    test "a shared declared foreign key stays tenant-unscoped and wins over its association" do
      assert [guard] = guards(insert(orders_domain(), %{country_id: 1}))
      assert guard == %{field: "country_id", relation: "countries", target_field: "id"}
    end

    test "a declared foreign key takes precedence over an association on the same field" do
      domain =
        orders_domain()
        |> filter_customer(%{source_scope_key: :site_id, target_scope_key: :scope_site})
        |> put_in([:writes, :constraints, :foreign_keys, :customer_id], %{
          source: :input,
          references: %{relation: "customers", field: :id, tenant_field: :site_id}
        })

      assert [@customer_guard] = guards(insert(domain, %{customer_id: 2}))
    end

    test "a reverse has-one, a through, a to-many and a values association are not guarded" do
      operation =
        insert(orders_domain(), %{
          region_id: 4,
          status_id: "open",
          batch_id: 9
        })

      assert [] == guards(operation)
      assert [] == guards(update(orders_domain(), 1, %{id: 1, title: "renamed"}))
    end

    test "a filtered lookup by a key that is not the target's primary key is not guarded" do
      # The association picks one of the rows its owner key matches (a
      # customer's option in one group, the price in effect on a date), not the
      # row the key identifies.
      for filter <- @filters,
          primary_key <- [:scope_site, "scope_site", [:scope_site], [:id, :scope_site]],
          tenancy <- [:association, :undeclared] do
        domain =
          [customer: tenancy]
          |> orders_domain()
          |> put_in([:schemas, :customer, :primary_key], primary_key)
          |> filter_customer(Map.put(filter, :cardinality, :one))

        assert [] == guards(insert(domain, %{customer_id: 2}))
        assert [] == guards(update(domain, 1, %{customer_id: 2}))
        assert [] == guards(upsert(domain, %{id: 3, code: "B", customer_id: 2}))
      end
    end

    test "conditions do not bring in the row's own key, a to-many, a through or a values association" do
      domain =
        update_in(orders_domain(), [:source, :associations], fn associations ->
          Map.new(associations, fn {name, association} ->
            {name, Map.put(association, :where, %{id: 1})}
          end)
        end)

      assert [] == guards(insert(domain, %{region_id: 4, status_id: "open", batch_id: 9}))
      assert [] == guards(update(domain, 1, %{id: 1, title: "renamed"}))

      for filter <- @filters do
        many = filter_customer(orders_domain(), Map.put(filter, :cardinality, :many))
        assert [] == guards(insert(many, %{customer_id: 2}))
      end
    end
  end

  describe "an association from the row's own primary key" do
    test "to a tenant's primary key takes a missing row, but no other tenant's" do
      expected = @customer_guard |> Map.put(:field, "id") |> Map.put(:presence, :optional)
      assert [expected] == guards(insert(sharing_key(), %{id: 2}))
      assert [expected] == guards(upsert(sharing_key(), %{id: 2, code: "B"}))
    end

    test "is held to it when the row is written, where the database makes the key" do
      expected =
        @customer_guard
        |> Map.put(:field, "id")
        |> Map.merge(%{presence: :optional, generated: true})

      row = %{id: nil}
      assert [expected] == guards(insert(sharing_key(), row))
      assert [expected] == guards(upsert(sharing_key(), %{code: "B"}))
      assert [] == guards(update(sharing_key(), 1, %{title: "renamed"}))

      pair = %{source_scope_key: :site_id, target_scope_key: :site_id}
      assert [] == guards(insert(sharing_key(pair), row))
    end

    test "is not guarded where the tenants have their own rows of the key" do
      pair = %{source_scope_key: :site_id, target_scope_key: :site_id}
      assert [] == guards(insert(sharing_key(pair), %{id: 2}))

      # Another pair says nothing about the tenants.
      region = %{source_scope_key: :region_id, target_scope_key: :site_id}
      row = %{id: 2, region_id: 10}
      assert [%{presence: :optional}] = guards(insert(sharing_key(region), row))
    end

    test "is not guarded by another key of the target or beside the tenant's column" do
      by_code = %{related_key: :name}
      assert [] == guards(insert(sharing_key(by_code), %{id: 2}))

      composite = put_in(sharing_key(), [:schemas, :customer, :primary_key], [:site_id, :id])
      assert [] == guards(insert(composite, %{id: 2}))
    end

    defp sharing_key(keys \\ %{}) do
      update_in(orders_domain(), [:source, :associations, :customer], fn association ->
        association |> Map.put(:owner_key, :id) |> Map.merge(keys)
      end)
    end
  end

  describe "an association with conditions to the target's primary key" do
    test "is guarded as the same association without them" do
      for filter <- @filters, variant <- [:association, :scope_keys] do
        domain = filter_customer(orders_domain(customer: variant), filter)
        expected = [expected_customer_guard(variant)]

        assert expected == guards(insert(domain, %{customer_id: 2}))
        assert expected == guards(update(domain, 1, %{customer_id: 2}))
        assert expected == guards(upsert(domain, %{id: 3, code: "B", customer_id: 2}))
        assert [] == guards(update(domain, 1, %{customer_id: nil}))
      end
    end

    test "the primary key may be a string, a list of one or another field" do
      filter = %{where: %{name: "active"}, cardinality: :one}

      for primary_key <- [:id, "id", [:id], ["id"]] do
        domain =
          orders_domain()
          |> put_in([:schemas, :customer, :primary_key], primary_key)
          |> filter_customer(filter)

        assert [@customer_guard] == guards(insert(domain, %{customer_id: 2}))
      end

      by_name =
        orders_domain()
        |> put_in([:schemas, :customer, :primary_key], :scope_site)
        |> filter_customer(Map.put(filter, :related_key, "scope_site"))

      assert [%{@customer_guard | target_field: "scope_site"}] ==
               guards(insert(by_name, %{customer_id: 2}))
    end

    test "a composite key of the target's tenant field and the related key is its primary key" do
      for filter <- [%{} | @filters],
          {variant, tenant} <- [association: :site_id, scope_keys: :scope_site],
          primary_key <- [[tenant, :id], [:id, to_string(tenant)]],
          cardinality <- [%{}, %{cardinality: :one}] do
        domain =
          [customer: variant]
          |> orders_domain()
          |> put_in([:schemas, :customer, :primary_key], primary_key)
          |> filter_customer(Map.merge(filter, cardinality))

        expected = [expected_customer_guard(variant)]

        assert expected == guards(insert(domain, %{customer_id: 2}))
        assert expected == guards(update(domain, 1, %{customer_id: 2}))
        assert expected == guards(upsert(domain, %{id: 3, code: "B", customer_id: 2}))
      end
    end

    test "a composite key without a declared cardinality is to-one only by the whole key" do
      composite = fn variant, primary_key, extra ->
        [customer: variant]
        |> orders_domain()
        |> put_in([:schemas, :customer, :primary_key], primary_key)
        |> filter_customer(extra)
      end

      for domain <- [
            composite.(:association, [:id, :name], %{}),
            composite.(:association, [:site_id, :id, :name], %{}),
            composite.(:undeclared, [:site_id, :id], %{}),
            composite.(:association, [:site_id, :id], %{cardinality: :many}),
            composite.(:association, [:site_id, :id], %{cardinality: "many"})
          ] do
        assert [] == guards(insert(domain, %{customer_id: 2}))
        assert [] == guards(update(domain, 1, %{customer_id: 2}))
      end

      assert [@customer_guard] ==
               :association |> composite.([:id], %{}) |> insert(%{customer_id: 2}) |> guards()

      parent = put_in(orders_domain(), [:schemas, :parent, :primary_key], [:site_id, :id])

      assert [%{field: "parent_id", tenant_field: "site_id"}] =
               guards(insert(parent, %{parent_id: 1}))
    end

    test "a composite key with another column, or without a declared tenant field, is a lookup" do
      for filter <- @filters,
          {variant, primary_key} <- [
            association: [:id, :name],
            association: [:site_id, :name],
            association: [:site_id, :id, :name],
            scope_keys: [:site_id, :id],
            undeclared: [:site_id, :id]
          ] do
        domain =
          [customer: variant]
          |> orders_domain()
          |> put_in([:schemas, :customer, :primary_key], primary_key)
          |> filter_customer(Map.put(filter, :cardinality, :one))

        assert [] == guards(insert(domain, %{customer_id: 2}))
        assert [] == guards(update(domain, 1, %{customer_id: 2}))
        assert [] == guards(upsert(domain, %{id: 3, code: "B", customer_id: 2}))
      end
    end

    test "a target named only by its table fails closed as without conditions" do
      for filter <- [%{}, %{where: %{name: "active"}}] do
        domain =
          orders_domain()
          |> put_in([:schemas, :customer, :primary_key], [:site_id, :id])
          |> filter_customer(Map.merge(filter, %{cardinality: :one, table: "customers"}))
          |> update_in([:source, :associations, :customer], &Map.delete(&1, :queryable))

        assert {:error, %Error{details: %{code: :foreign_key_tenant_scope_undeclared}}} =
                 PortableCommand.compile(insert(domain, %{customer_id: 2}))
      end
    end

    test "a target named only by its table uses the primary key declared for that table" do
      filter = %{where: %{name: "active"}, cardinality: :one, related_key: :name}

      by_table = fn domain, name, table ->
        update_in(domain, [:source, :associations, name], fn association ->
          association |> Map.delete(:queryable) |> Map.put(:table, table) |> Map.merge(filter)
        end)
      end

      customers =
        orders_domain()
        |> put_in([:schemas, :customer, :primary_key], :name)
        |> by_table.(:customer, "customers")
        |> put_in([:source, :associations, :customer, :target_scope_key], :site_id)

      assert [%{@customer_guard | target_field: "name"}] ==
               guards(insert(customers, %{customer_id: 2}))

      parents =
        orders_domain()
        |> put_in([:source, :primary_key], :code)
        |> by_table.(:parent, "orders")
        |> put_in([:source, :associations, :parent, :related_key], :code)

      assert [%{field: "parent_id", relation: "orders", target_field: "code"}] =
               guards(insert(parents, %{parent_id: 2}))
    end

    test "an undeclared target fails closed on a tenant-scoped write" do
      for filter <- @filters do
        domain = filter_customer(orders_domain(customer: :undeclared), filter)

        for operation <- [
              insert(domain, %{customer_id: 1}),
              update(domain, 1, %{customer_id: 1}),
              upsert(domain, %{id: 3, code: "B", customer_id: 1})
            ] do
          assert {:error,
                  %Error{
                    type: :invalid_domain,
                    details: %{code: :foreign_key_tenant_scope_undeclared, relation: "customers"}
                  }} = PortableCommand.compile(operation)
        end
      end
    end

    test "takes a literal value only" do
      domain = filter_customer(orders_domain(), %{where: %{name: "active"}})
      value = SelectoUpdato.Mutation.coalesce([nil, 99])

      assert {:error, %Error{details: %{code: :foreign_key_value_not_literal}}} =
               PortableCommand.compile(update(domain, 1, %{customer_id: value}))
    end

    test "a declared foreign key still wins" do
      domain = fn tenant_field ->
        orders_domain()
        |> filter_customer(%{where: %{name: "active"}})
        |> put_in([:writes, :constraints, :foreign_keys, :customer_id], %{
          source: :input,
          references: %{relation: "customers", field: :id, tenant_field: tenant_field}
        })
      end

      assert [@customer_guard] == guards(insert(domain.(:site_id), %{customer_id: 2}))
      assert_tenant_conflict(insert(domain.(false), %{customer_id: 2}))
    end

    test "a nested child's reference is guarded" do
      path = [:writes, :relationships, :notes, :domain, :source, :associations, :customer]

      operation =
        orders_domain()
        |> update_in(path, &Map.put(&1, :where, %{name: "active"}))
        |> SelectoUpdato.new(tenant: %{tenant_id: 10})
        |> SelectoUpdato.insert(%{id: 3, code: "G", notes: [%{id: 1, body: "n", customer_id: 2}]})

      assert {:ok, %Graph{} = graph, _context} = PortableCommand.compile(operation)
      [note] = Enum.find(graph.nodes, &(&1.id == "notes")).rows

      assert note.command.metadata.foreign_key_guards == [@customer_guard]
    end
  end

  describe "one owner key with several targets" do
    test "is refused by field when one of the associations has conditions" do
      for {customer, vendor} <- [
            {%{where: %{name: "c"}}, %{where: %{name: "v"}}},
            {%{}, %{where: %{name: "v"}}}
          ] do
        domain = subject_domain(customer, vendor)

        for operation <- subject_writes(domain) do
          assert {:error,
                  %Error{
                    type: :invalid_domain,
                    details: %{
                      code: :foreign_key_relation_ambiguous,
                      field: "customer_id",
                      relations: ["customers", "vendors"]
                    }
                  }} = PortableCommand.compile(operation)
        end

        assert [] == guards(insert(domain, %{customer_id: nil}))
        assert [] == guards(update(domain, 1, %{title: "renamed"}))
      end
    end

    test "carries its conditions when a write changes a field that they read" do
      condition = &%{conditions: [%{left: :title, op: :eq, right: &1}]}
      both = subject_domain(condition.(:name), condition.(:name))

      assert [%{mode: :stored, field: "customer_id", associations: [customer, vendor]}] =
               conditions(update(both, 1, %{title: "renamed"}))

      assert %{relation: "customers", pairs: [{"site_id", "site_id"}]} = customer
      assert %{relation: "vendors", conditions: [%{left: "title", right: "name"}]} = vendor

      # Not a field that they read, a filter of the target, a lookup.
      for {domain, changes} <- [
            {both, %{code: "B"}},
            {subject_domain(%{where: %{name: "c"}}, %{where: %{name: "v"}}), %{title: "renamed"}},
            {subject_domain(
               condition.(:name),
               Map.put(condition.(:name), :related_key, :site_id)
             ), %{title: "renamed"}}
          ] do
        assert nil == conditions(update(domain, 1, changes))
      end

      # Beside an association without conditions no value names one table for certain.
      assert {:error, %Error{details: %{code: :foreign_key_relation_ambiguous}}} =
               condition.(:name)
               |> subject_domain(%{})
               |> update(1, %{title: "renamed"})
               |> PortableCommand.compile()
    end

    test "takes the policy of a declared foreign key, and conditions choose the row" do
      condition = [%{left: :title, op: :eq, right: :name}]

      for tenant_field <- [:site_id, nil, false],
          pair <- [%{}, %{source_scope_key: :site_id, target_scope_key: :site_id}],
          {customer, vendor} <- [
            {%{conditions: condition}, %{conditions: condition}},
            {%{where: %{name: "c"}}, %{where: %{name: "v"}}}
          ] do
        domain =
          customer
          |> Map.merge(pair)
          |> subject_domain(Map.merge(vendor, pair))
          |> put_in([:writes, :constraints, :foreign_keys, :customer_id], %{
            source: :input,
            references: %{relation: "customers", field: :id, tenant_field: tenant_field}
          })

        for operation <- subject_writes(domain) do
          cond do
            tenant_field == false ->
              assert_tenant_conflict(operation)

            Map.has_key?(customer, :where) ->
              # A filter of the targets does not say which of them the row names.
              assert {:error, %Error{details: %{code: :foreign_key_relation_ambiguous}}} =
                       PortableCommand.compile(operation)

            true ->
              assert [@customer_guard] == guards(operation)
              assert [%{field: "customer_id", foreign_key?: true}] = conditions(operation)
          end
        end
      end
    end

    test "is guarded once for several associations to one relation, and beside a lookup" do
      one = subject_domain(%{}, %{where: %{name: "v"}, queryable: :customer})
      assert [@customer_guard] == guards(insert(one, %{customer_id: 2}))

      lookup =
        %{where: %{name: "c"}}
        |> subject_domain(%{where: %{name: "v"}, cardinality: :one})
        |> put_in([:schemas, :vendor, :primary_key], :name)

      assert [@customer_guard] == guards(insert(lookup, %{customer_id: 2}))
    end

    test "without conditions needs a row in each, as before" do
      assert ["customers", "vendors"] ==
               subject_domain(%{}, %{})
               |> insert(%{customer_id: 2})
               |> guards()
               |> Enum.map(& &1.relation)
    end
  end

  # The domain names the tenant column of the table that the reference calls shared.
  defp assert_tenant_conflict(operation) do
    assert {:error,
            %Error{
              type: :invalid_domain,
              details: %{code: :foreign_key_tenant_field_conflict}
            }} = PortableCommand.compile(operation)
  end

  defp subject_domain(customer, vendor) do
    orders_domain()
    |> filter_customer(customer)
    |> put_in(
      [:source, :associations, :vendor],
      Map.merge(
        %{queryable: :vendor, field: :vendor, owner_key: :customer_id, related_key: :id},
        vendor
      )
    )
    |> put_in(
      [:schemas, :vendor],
      "vendors"
      |> relation(id: :integer, site_id: :integer, name: :string)
      |> Map.put(:tenant_field, :site_id)
    )
  end

  defp subject_writes(domain) do
    [
      insert(domain, %{customer_id: 2}),
      update(domain, 1, %{customer_id: 2}),
      upsert(domain, %{id: 3, code: "B", customer_id: 2})
    ]
  end

  defp filter_customer(domain, extra),
    do: update_in(domain, [:source, :associations, :customer], &Map.merge(&1, extra))

  defp guards(operation) do
    case PortableCommand.compile(operation) do
      {:ok, %Command{metadata: metadata}, _context} -> Map.get(metadata, :foreign_key_guards, [])
      other -> flunk("expected a command, got #{inspect(other)}")
    end
  end

  defp conditions(operation) do
    {:ok, %Command{metadata: metadata}, _context} = PortableCommand.compile(operation)
    metadata[:reference_conditions]
  end

  defp expected_customer_guard(:association), do: @customer_guard
  defp expected_customer_guard(:scope_keys), do: %{@customer_guard | tenant_field: "scope_site"}

  defp insert(domain, attrs) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 10})
    |> SelectoUpdato.insert(Map.merge(%{id: 3, code: "B", title: "new"}, attrs))
  end

  defp update(domain, id, changes) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 10})
    |> SelectoUpdato.filter({:id, id})
    |> SelectoUpdato.update(changes)
  end

  defp upsert(domain, attrs) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 10})
    |> SelectoUpdato.upsert(Map.merge(%{title: "up"}, attrs))
  end

  @doc false
  def orders_domain(opts \\ []) do
    customer = Keyword.get(opts, :customer, :association)

    customer_schema =
      relation("customers", id: :integer, site_id: :integer, scope_site: :integer, name: :string)
      |> then(fn schema ->
        if customer == :association, do: Map.put(schema, :tenant_field, :site_id), else: schema
      end)

    customer_association =
      %{queryable: :customer, field: :customer, owner_key: :customer_id, related_key: :id}
      |> then(fn association ->
        if customer == :scope_keys,
          do:
            Map.merge(association, %{source_scope_key: :site_id, target_scope_key: :scope_site}),
          else: association
      end)

    %{
      name: "Orders",
      source:
        relation("orders",
          id: :integer,
          site_id: :integer,
          code: :string,
          title: :string,
          customer_id: :integer,
          country_id: :integer,
          parent_id: :integer,
          region_id: :integer,
          status_id: :string,
          batch_id: :integer
        )
        |> Map.put(:tenant_field, :site_id)
        |> Map.put(:associations, %{
          customer: customer_association,
          country: %{
            queryable: :country,
            field: :country,
            owner_key: :country_id,
            related_key: :id
          },
          parent: %{queryable: :parent, field: :parent, owner_key: :parent_id, related_key: :id},
          profile: %{queryable: :profile, field: :profile, owner_key: :id, related_key: :order_id},
          region: %{
            queryable: :region,
            field: :region,
            owner_key: :region_id,
            related_key: :id,
            through: [:customer, :region]
          },
          status: %{queryable: :status, field: :status, owner_key: :status_id, related_key: :id},
          batches: %{
            queryable: :batch,
            field: :batches,
            owner_key: :batch_id,
            related_key: :order_id,
            cardinality: :many
          }
        }),
      schemas: %{
        customer: customer_schema,
        country: relation("countries", id: :integer, name: :string),
        parent:
          relation("orders", id: :integer, site_id: :integer, code: :string)
          |> Map.put(:tenant_field, :site_id),
        profile: relation("order_profiles", id: :integer, order_id: :integer, site_id: :integer),
        region: relation("regions", id: :integer, name: :string),
        status:
          relation(nil, id: :string, name: :string)
          |> Map.delete(:source_table)
          |> Map.put(:values, [%{id: "open", name: "Open"}, %{id: "closed", name: "Closed"}]),
        batch: relation("batches", id: :integer, order_id: :integer, site_id: :integer)
      },
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:site_id, :code]]}
        },
        fields:
          Map.new(
            [
              :id,
              :code,
              :title,
              :customer_id,
              :country_id,
              :parent_id,
              :region_id,
              :status_id,
              :batch_id,
              :site_id
            ],
            &{&1, %{insertable: true, updatable: true}}
          ),
        scope: %{tenant: %{required: true, field: :site_id, satisfied_by: [:trusted_context]}},
        constraints: %{
          foreign_keys: %{
            country_id: %{
              source: :input,
              references: %{relation: "countries", field: :id, tenant_field: false}
            }
          }
        },
        relationships: %{
          notes: %{
            writable: true,
            cardinality: :many,
            ownership: :owned,
            allowed_ops: [:insert],
            domain: put_in(notes_domain(), [:schemas, :customer], customer_schema),
            child_key: :order_id,
            parent_key: :id
          }
        }
      }
    }
  end

  defp notes_domain do
    %{
      name: "Notes",
      source:
        relation("notes",
          id: :integer,
          site_id: :integer,
          order_id: :integer,
          customer_id: :integer,
          body: :string
        )
        |> Map.put(:tenant_field, :site_id)
        |> Map.put(:associations, %{
          customer: %{
            queryable: :customer,
            field: :customer,
            owner_key: :customer_id,
            related_key: :id
          },
          order: %{queryable: :order, field: :order, owner_key: :order_id, related_key: :id}
        }),
      schemas: %{
        customer:
          relation("customers", id: :integer, site_id: :integer, name: :string)
          |> Map.put(:tenant_field, :site_id),
        order:
          relation("orders", id: :integer, site_id: :integer) |> Map.put(:tenant_field, :site_id)
      },
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}},
        fields: Map.new([:id, :body, :customer_id], &{&1, %{insertable: true}}),
        scope: %{tenant: %{required: true, field: :site_id, satisfied_by: [:trusted_context]}}
      }
    }
  end

  defp relation(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Keyword.keys(columns),
      columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
      associations: %{}
    }
  end
end
