defmodule Selecto.TenantStatementTest do
  @moduledoc """
  A statement that is limited to a tenant in one part holds no part that reads a
  tenant's relation without that limit, wherever the two are.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @refused :missing_tenant_scope
  @mismatch :tenant_scope_mismatch

  @item_columns %{
    id: %{type: :integer},
    tenant_id: %{type: :integer},
    label_id: %{type: :integer},
    name: %{type: :string}
  }
  @items %{
    source_table: "items",
    primary_key: :id,
    tenant_field: :tenant_id,
    fields: [:id, :tenant_id, :label_id, :name],
    redact_fields: [],
    columns: @item_columns,
    associations: %{
      label: %{queryable: :labels, field: :label, owner_key: :label_id, related_key: :id}
    }
  }
  @labels %{
    source_table: "labels",
    primary_key: :id,
    fields: [:id, :name],
    redact_fields: [],
    columns: %{id: %{type: :integer}, name: %{type: :string}},
    associations: %{
      items: %{
        queryable: :items,
        field: :items,
        owner_key: :id,
        related_key: :label_id,
        cardinality: :many
      }
    }
  }
  @schemas %{labels: @labels, items: %{@items | associations: %{}}}
  @item_domain %{
    name: "Items",
    source: @items,
    schemas: @schemas,
    joins: %{
      label: %{type: :left, name: "label", joins: %{items: %{type: :left, name: "items"}}}
    }
  }
  @label_domain %{
    name: "Labels",
    source: @labels,
    schemas: @schemas,
    joins: %{items: %{type: :left, name: "items"}}
  }

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE items (id INTEGER PRIMARY KEY, tenant_id INTEGER, label_id INTEGER, name TEXT)",
          "CREATE TABLE labels (id INTEGER PRIMARY KEY, name TEXT)",
          "INSERT INTO items VALUES (1, 10, 1, 'a'), (2, 10, 2, 'b'), (3, 20, 1, 'c'), (4, 20, 2, 'd')",
          "INSERT INTO labels VALUES (1, 'l1'), (2, 'l2'), (3, 'l3'), (4, 'l4')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    Process.put(:connection, connection)
    :ok
  end

  defp query(domain),
    do:
      domain
      |> SelectoTest.RefusedDomains.refused!(Process.get(:connection), adapter: Adapter)
      |> Selecto.select(["id", "name"])

  defp free, do: query(@item_domain)
  defp labels, do: query(@label_domain)
  defp bound(tenant), do: Selecto.with_tenant(free(), tenant)

  # Each way in which a host limits a query.
  defp limited do
    [
      context: bound(10),
      required: Selecto.Tenant.require_tenant_filter(free(), "tenant_id", 10),
      host: Selecto.Tenant.host_filter(free(), {"tenant_id", 10}),
      domain: query(Map.put(@item_domain, :required_filters, [{"tenant_id", 10}]))
    ]
  end

  # Nests the queries in `outer`, beside each other. The answer has a row for each
  # row of `outer`.
  defp kinds do
    [
      cte: fn outer, bodies ->
        for {body, name} <- Enum.zip(bodies, ["one", "two"]), reduce: outer do
          outer ->
            Selecto.with_cte(outer, name, fn -> body end,
              columns: ["id", "name"],
              join: [type: :left, owner_key: :id, related_key: :id, fields: :infer]
            )
        end
      end,
      join_subquery: fn outer, bodies ->
        for {body, name} <- Enum.zip(bodies, [:one, :two]), reduce: outer do
          outer ->
            Selecto.join_subquery(outer, name, body,
              type: :left,
              on: [%{left: "id", right: "id"}]
            )
        end
      end,
      in: fn outer, bodies -> any_of(outer, bodies, &Expr.subquery_in("id", &1)) end,
      exists: fn outer, bodies ->
        any_of(outer, bodies, &{:exists, &1})
      end
    ]
  end

  defp any_of(outer, bodies, condition) do
    conditions =
      for body <- bodies, do: body |> Selecto.select([]) |> only_id() |> then(condition)

    Selecto.filter(outer, {:or, [{"id", {:gt, 0}} | conditions]})
  end

  # EXISTS compares nothing here. The other ways pair the rows by `id`, whosever they are.
  defp beside(:exists, rows), do: rows
  defp beside(_kind, _rows), do: @refused

  defp only_id(query), do: put_in(query.set.selected, ["id"])

  defp answer(build) do
    case Selecto.execute(build.()) do
      {:ok, {rows, _columns, _aliases}} -> rows |> Enum.map(&hd/1) |> Enum.sort()
      {:error, %Selecto.Error{details: details}} -> details[:code]
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> refusal.reason
    violation in Selecto.PolicyViolation -> violation.type
  end

  defp code(build) do
    build.() |> Selecto.to_sql()
    :accepted
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> refusal.reason
    violation in Selecto.PolicyViolation -> violation.type
  end

  describe "bodies beside each other" do
    test "one limited and one free are refused, in both orders, however the host limits" do
      for {kind, nest} <- kinds(), {way, body} <- limited(), outer <- [free(), labels()] do
        name = {kind, way, outer.domain.name}
        assert {name, code(fn -> nest.(outer, [body, free()]) end)} == {name, @refused}
        assert {name, code(fn -> nest.(outer, [free(), body]) end)} == {name, @refused}
      end
    end

    test "of two tenants are refused" do
      for {kind, nest} <- kinds(), outer <- [free(), labels()] do
        assert {kind, code(fn -> nest.(outer, [bound(10), bound(20)]) end)} == {kind, @mismatch}
      end
    end

    test "execution answers the refusal before any SQL" do
      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(free(), [bound(10), free()]) end)} == {kind, @refused}
      end
    end

    # SQLite has neither, so these are compiled only.
    test "a lateral body and a quantified comparison count as well" do
      postgres = &%{&1 | adapter: SelectoDBPostgreSQL.Adapter}

      lateral = fn outer, bodies ->
        for {body, name} <- Enum.zip(bodies, ["one", "two"]), reduce: outer do
          outer -> Selecto.lateral_join(outer, :cross, fn _outer -> body end, name)
        end
      end

      any = fn outer, bodies ->
        any_of(outer, bodies, &Expr.compare_any(:eq, "id", &1))
      end

      for nest <- [lateral, any], outer <- [free(), labels()] do
        code = fn bodies ->
          code(fn -> nest.(postgres.(outer), Enum.map(bodies, postgres)) end)
        end

        assert code.([bound(10), free()]) == @refused
        assert code.([free(), bound(10)]) == @refused
        assert code.([bound(10), bound(20)]) == @mismatch

        # A tenant's rows stand beside those of one tenant only.
        accepted = if outer.domain.name == "Labels", do: :accepted, else: @refused
        assert code.([bound(10), bound(10)]) == accepted
        assert code.([bound(10)]) == accepted
        assert code.([free()]) == accepted
        assert code.([free(), Selecto.filter(free(), {"id", {:gt, 0}})]) == @refused
      end
    end

    test "of different kinds hold each other" do
      kinds = kinds()

      for {one, nest} <- kinds, {two, other} <- kinds, one != two do
        build = fn -> free() |> nest.([bound(10)]) |> other.([free()]) end
        assert {one, two, code(build)} == {one, two, @refused}
      end
    end
  end

  describe "deeper bodies" do
    test "limit the siblings of the body they are in" do
      for {kind, nest} <- kinds(), outer <- [free(), labels()] do
        inner = nest.(labels(), [bound(10)])
        assert {kind, code(fn -> nest.(outer, [inner, free()]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(outer, [free(), inner]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(outer, [inner, bound(20)]) end)} == {kind, @mismatch}
        accepted = if outer.domain.name == "Labels", do: :accepted, else: beside(kind, :accepted)
        assert {kind, code(fn -> nest.(outer, [inner, bound(10)]) end)} == {kind, accepted}
      end
    end

    test "limit the free body they are in, alone or beside another" do
      for {kind, nest} <- kinds() do
        inner = nest.(free(), [bound(10)])
        assert {kind, code(fn -> nest.(labels(), [inner]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [inner, free()]) end)} == {kind, @refused}
      end
    end

    test "are held to a limited sibling" do
      for {kind, nest} <- kinds() do
        inner = nest.(labels(), [free()])
        assert {kind, code(fn -> nest.(labels(), [bound(10), inner]) end)} == {kind, @refused}
      end
    end
  end

  describe "set operations" do
    test "a free operand beside one that nests a limited body is refused" do
      for {kind, nest} <- kinds(), combine <- [&Selecto.union/2, &Selecto.except/2] do
        operand = nest.(labels(), [bound(10)])
        assert {kind, code(fn -> combine.(operand, free()) end)} == {kind, @refused}
        assert {kind, code(fn -> combine.(free(), operand) end)} == {kind, @refused}
        assert {kind, code(fn -> combine.(operand, bound(20)) end)} == {kind, @mismatch}

        other = nest.(labels(), [free()])
        assert {kind, code(fn -> combine.(operand, other) end)} == {kind, @refused}
        assert {kind, code(fn -> combine.(other, operand) end)} == {kind, @refused}

        chain = fn -> labels() |> combine.(free()) |> combine.(operand) end
        assert {kind, code(chain)} == {kind, @refused}
      end
    end

    test "an operand may nest a limited body in a free root of its own" do
      for {kind, nest} <- kinds() do
        operand = nest.(free(), [bound(10)])

        assert {kind, answer(fn -> Selecto.union(operand, labels(), all: true) end)} ==
                 {kind, beside(kind, [1, 1, 2, 2, 3, 3, 4, 4])}

        assert {kind, code(fn -> Selecto.union(operand, bound(10), all: true) end)} ==
                 {kind, :mixed_tenant_scopes}
      end
    end

    test "both nest one tenant" do
      for {kind, nest} <- kinds() do
        operand = nest.(labels(), [bound(10)])

        assert {kind, answer(fn -> Selecto.union(operand, operand, all: true) end)} ==
                 {kind, [1, 1, 2, 2, 3, 3, 4, 4]}
      end
    end

    test "plain operands are held to each other, as before" do
      for {one, two} <- [{bound(10), free()}, {free(), bound(10)}, {bound(10), bound(20)}] do
        assert code(fn -> Selecto.union(one, two) end) == :mixed_tenant_scopes
      end
    end

    test "a combined query as a body" do
      for {kind, nest} <- Keyword.take(kinds(), [:cte, :join_subquery]) do
        free = Selecto.union(free(), labels())
        bound = Selecto.union(bound(10), labels())
        assert {kind, code(fn -> nest.(labels(), [bound, free()]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [bound(10), free]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [bound(10), bound]) end)} == {kind, :accepted}
      end
    end
  end

  describe "joined relations" do
    test "of an outer query without a tenant are held to what it nests" do
      for {kind, nest} <- kinds() do
        joins = labels() |> Selecto.filter({"items.name", "c"})
        assert {kind, code(fn -> nest.(joins, [bound(10)]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(joins, [free()]) end)} == {kind, :accepted}

        exists = labels() |> Selecto.filter(Expr.related_exists("items", {"name", "c"}))
        assert {kind, code(fn -> nest.(exists, [bound(10)]) end)} == {kind, @refused}
      end
    end

    test "of a body are held to its limited sibling" do
      for {kind, nest} <- kinds() do
        joins = labels() |> Selecto.filter({"items.name", "c"})
        assert {kind, code(fn -> nest.(labels(), [bound(10), joins]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [joins, bound(10)]) end)} == {kind, @refused}
      end
    end

    test "of a free operand are held to what another nests" do
      for {kind, nest} <- kinds() do
        joins = labels() |> Selecto.filter({"items.name", "c"})
        operand = nest.(labels(), [bound(10)])
        assert {kind, code(fn -> Selecto.union(joins, operand) end)} == {kind, @refused}
      end
    end
  end

  describe "a shared table whose domain limits a relation it joins" do
    setup do
      domain = Map.put(@label_domain, :required_filters, [{"items.tenant_id", 10}])
      %{joined: domain |> query() |> Selecto.select(["items.name"]), alone: query(domain)}
    end

    test "limits what is nested in it and beside it", %{joined: joined, alone: alone} do
      for {kind, nest} <- kinds() do
        assert {kind, code(fn -> nest.(joined, [free()]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [alone, free()]) end)} == {kind, @refused}
        assert {kind, code(fn -> nest.(labels(), [alone, bound(20)]) end)} == {kind, @refused}
      end

      # A map orders atoms by when they were made, so the names are made here.
      for _round <- 1..3 do
        names =
          for part <- ["a", "b"], do: :"#{part}_#{System.unique_integer([:positive])}"

        for [first, second] <- [names, Enum.reverse(names)] do
          joined = fn query, name, body ->
            Selecto.join_subquery(query, name, body, on: [%{left: "id", right: "id"}])
          end

          nested = fn one, two -> labels() |> joined.(first, one) |> joined.(second, two) end
          assert code(fn -> nested.(alone, bound(20)) end) == @refused
          assert code(fn -> nested.(bound(20), alone) end) == @mismatch
        end
      end

      assert code(fn -> Selecto.union(alone, free()) end) == :mixed_tenant_scopes
      assert code(fn -> Selecto.union(free(), alone) end) == :mixed_tenant_scopes
    end

    test "is bound to that tenant in the join", %{joined: joined, alone: alone} do
      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(joined, [bound(10)]) end)} == {kind, [1, 2]}

        assert {kind, answer(fn -> nest.(labels(), [alone, bound(10)]) end)} ==
                 {kind, [1, 2, 3, 4]}

        assert {kind, code(fn -> nest.(joined, [bound(20)]) end)} == {kind, @mismatch}
      end

      assert answer(fn -> Selecto.union(alone, labels(), all: true) end) == [1, 1, 2, 2, 3, 4]
    end

    test "is bound to it in another read of the relation", %{alone: alone} do
      for {kind, nest} <- kinds(),
          {read, rows} <- [
            {Selecto.select(alone, [Expr.as(Expr.related_rows("items", ["name"]), "rows")]),
             [1, 2]},
            {Selecto.filter(alone, Expr.related_exists("items", {"name", "a"})), [1]}
          ] do
        assert {kind, answer(fn -> nest.(read, [bound(10)]) end)} == {kind, rows}
        assert {kind, code(fn -> nest.(read, [bound(20)]) end)} == {kind, @mismatch}
        assert {kind, code(fn -> nest.(read, [free()]) end)} == {kind, @refused}
      end
    end
  end

  test "a query member that the domain declares takes the root's tenant only" do
    member = %{
      source: "items",
      query: %{"select" => ["id"]},
      join: %{owner_key: "id", related_key: "id", type: "left"}
    }

    root =
      @item_domain
      |> Map.put(:query_members, %{ctes: %{member: member}})
      |> query()
      |> Selecto.with_cte(:member)

    for {kind, nest} <- kinds() do
      assert {kind, code(fn -> root end)} == {kind, @refused}
      assert {kind, code(fn -> nest.(root, [bound(10)]) end)} == {kind, @refused}

      assert {kind, answer(fn -> root |> Selecto.with_tenant(10) |> nest.([bound(10)]) end)} ==
               {kind, [1, 2]}
    end
  end

  test "both halves of a recursive query count" do
    tree = fn anchor, step ->
      Selecto.with_recursive_cte(labels(), "tree",
        base_query: fn -> Selecto.select(anchor, ["id"]) end,
        recursive_query: fn _tree ->
          step |> Selecto.select(["id"]) |> Selecto.filter({"id", -1})
        end
      )
    end

    for {kind, nest} <- kinds() do
      assert {kind, code(fn -> bound(10) |> tree.(bound(10)) |> nest.([free()]) end)} ==
               {kind, @refused}

      assert {kind, code(fn -> free() |> tree.(free()) |> nest.([bound(10)]) end)} ==
               {kind, @refused}

      assert {kind, code(fn -> bound(10) |> tree.(bound(10)) |> nest.([bound(10)]) end)} ==
               {kind, :accepted}
    end

    assert code(fn -> tree.(bound(10), free()) end) == @mismatch
  end

  test "a body is held on the table that it was retargeted from" do
    retargeted = &(&1 |> Selecto.retarget("label") |> Selecto.select(["id", "name"]))

    for {kind, nest} <- kinds() do
      assert {kind, code(fn -> nest.(labels(), [retargeted.(free()), bound(10)]) end)} ==
               {kind, @refused}

      assert {kind, answer(fn -> nest.(labels(), [retargeted.(bound(10)), bound(10)]) end)} ==
               {kind, [1, 2, 3, 4]}
    end
  end

  describe "accepted" do
    test "one limited body beside a table without a tenant" do
      for {kind, nest} <- kinds(), {way, body} <- limited() do
        assert {kind, way, answer(fn -> nest.(labels(), [body]) end)} == {kind, way, [1, 2, 3, 4]}

        # Not beside rows of every tenant.
        assert {kind, way, answer(fn -> nest.(free(), [body]) end)} ==
                 {kind, way, beside(kind, [1, 2, 3, 4])}
      end
    end

    test "every part has the tenant, bound in any way" do
      for {kind, nest} <- kinds(), {way, body} <- limited() do
        assert {kind, way, answer(fn -> nest.(bound(10), [body, bound(10)]) end)} ==
                 {kind, way, [1, 2]}

        assert {kind, way, answer(fn -> nest.(labels(), [body, bound(10)]) end)} ==
                 {kind, way, [1, 2, 3, 4]}
      end
    end

    test "nothing is limited, and no rows are paired" do
      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(free(), [free(), free()]) end)} ==
                 {kind, beside(kind, [1, 2, 3, 4])}

        assert {kind, answer(fn -> nest.(free(), [labels(), labels()]) end)} ==
                 {kind, [1, 2, 3, 4]}
      end
    end

    test "a relation without a tenant beside a limited body" do
      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(labels(), [bound(10), labels()]) end)} ==
                 {kind, [1, 2, 3, 4]}

        assert {kind, answer(fn -> nest.(bound(10), [bound(10), labels()]) end)} ==
                 {kind, [1, 2]}
      end
    end

    test "a host's filter on a relation without a tenant is no limit" do
      named = Selecto.Tenant.host_filter(labels(), {"name", "l1"})

      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(labels(), [named, free()]) end)} == {kind, [1, 2, 3, 4]}

        assert {kind, answer(fn -> nest.(labels(), [named, bound(10)]) end)} ==
                 {kind, [1, 2, 3, 4]}
      end
    end

    test "an ordinary filter on the tenant column does not limit its siblings" do
      filtered = Selecto.filter(free(), {"tenant_id", 10})

      for {kind, nest} <- kinds() do
        assert {kind, answer(fn -> nest.(labels(), [filtered]) end)} == {kind, [1, 2, 3, 4]}

        # They are not refused for the filter: rows of two tenants would be paired.
        assert {kind, answer(fn -> nest.(labels(), [filtered, free()]) end)} ==
                 {kind, beside(kind, [1, 2, 3, 4])}
      end
    end

    test "a query that a builder runs for itself is a statement of its own" do
      build = fn ->
        free()
        |> Selecto.with_cte("one", fn ->
          {:ok, _} = Selecto.execute(bound(10))
          free()
        end)
      end

      assert answer(build) == [1, 2, 3, 4]
    end
  end
end
