defmodule Selecto.TenantRuleTest do
  @moduledoc """
  The tenant rule as a table: a query inside, or combined with, a limited one
  needs a limit of its own on each tenant column the other limits and its table
  has, with the same or fewer values. The rows it reads are in
  `selecto_db_postgresql`.
  """
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Expr
  alias Selecto.Tenant

  # Table kinds. `two` has a write-scope column besides its tenant field, and
  # `swapped` declares the same two the other way around. `written` names its
  # tenant for writes as well, and `undeclared` has one that its domain does not
  # declare. The domain of `plain` declares no tenant anywhere, and `sited` and
  # `parent` take the other column of `two` for their tenant field. `named` has a
  # field called like that column, and does not declare it. A row of `org` is a
  # tenant, so its tenant field is its primary key, which every table calls `id`;
  # `org_again` is the same table, undeclared, and `org_uid` has another key. The
  # tenant is one part of the key of `keyed` and of `key_part`, which does not
  # declare it. `carried` belongs to an `org_id`; its `tenant_id` is a carrier.
  @columns [
    one: [:id, :tenant_id],
    renamed: [:id, :org_id],
    two: [:id, :tenant_id, :parent_id],
    swapped: [:id, :tenant_id, :parent_id],
    written: [:id, :tenant_id],
    plain: [:id, :parent_id],
    sited: [:id, :tenant_id, :parent_id],
    parent: [:id, :parent_id],
    shared: [:id],
    undeclared: [:id, :tenant_id],
    named: [:id, :org_id, :parent_id],
    org: [:id],
    org_again: [:id],
    org_uid: [:uid, :id],
    carried: [:id, :org_id, :tenant_id],
    keyed: [:id, :tenant_id],
    key_part: [:id, :tenant_id]
  ]
  @tenant_fields [
    one: :tenant_id,
    renamed: :org_id,
    two: :tenant_id,
    written: :tenant_id,
    swapped: :parent_id,
    sited: :parent_id,
    parent: :parent_id,
    named: :org_id,
    org: :id,
    org_uid: :id,
    carried: :org_id,
    keyed: :tenant_id
  ]
  @write_scopes [two: "parent_id", swapped: "tenant_id", written: "tenant_id"]

  defp source(kind, associations \\ %{}) do
    source = %{
      source_table: if(kind == :org_again, do: "public.org_rows", else: "#{kind}_rows"),
      primary_key: primary_key(kind),
      fields: @columns[kind],
      redact_fields: [],
      columns: Map.new(@columns[kind], &{&1, %{type: :integer}}),
      associations: associations
    }

    case @tenant_fields[kind] do
      nil -> source
      field -> Map.put(source, :tenant_field, field)
    end
  end

  defp primary_key(kind) when kind in [:keyed, :key_part], do: [:tenant_id, :id]
  defp primary_key(:org_uid), do: :uid
  defp primary_key(_kind), do: :id

  defp link(queryable, extra \\ %{}) do
    Map.merge(%{queryable: queryable, field: queryable, owner_key: :id, related_key: :id}, extra)
  end

  defp join(:renamed), do: %{type: :left, name: "joined", joins: %{offices: join(:offices)}}
  defp join(:onward), do: %{type: :left, name: "onward", joins: %{parent: join(:parent)}}
  defp join(_relation), do: %{type: :left, name: "joined"}

  defp schemas(:plain), do: %{offices: source(:shared)}

  defp schemas(_kind) do
    %{
      renamed: source(:renamed, %{offices: link(:offices)}),
      offices: source(:shared),
      undeclared: source(:undeclared),
      carried: source(:carried),
      one: source(:one),
      two: source(:two),
      sited: source(:sited),
      parent: source(:parent),
      onward: source(:two, %{parent: link(:parent)})
    }
  end

  defp table(kind, opts \\ []) do
    associations = Map.new(opts[:reads] || [], &{&1, link(&1)})

    through = %{table: "renamed_rows", owner_key: :id, related_key: :id}

    bridged =
      if opts[:bridged], do: %{bridged: link(:offices, %{field: :bridged, through: through})}

    domain = %{
      name: opts[:name] || to_string(kind),
      source: source(kind, Map.merge(associations, bridged || %{})),
      schemas: schemas(kind),
      joins: Map.new(opts[:reads] || [], &{&1, join(&1)})
    }

    member = %{
      source: if(is_binary(opts[:member]), do: opts[:member], else: "renamed"),
      query: %{"select" => ["id"]},
      join: %{owner_key: "id", related_key: "id", type: "inner"}
    }

    domain =
      if opts[:member],
        do: Map.put(domain, :query_members, %{ctes: %{member: member}}),
        else: domain

    domain =
      if field = @write_scopes[kind],
        do: Map.put(domain, :writes, %{scope: %{tenant: %{field: field}}}),
        else: domain

    reaches_tenant? =
      opts[:bridged] || opts[:member] == true ||
        Enum.any?(opts[:reads] || [], &@tenant_fields[&1])

    # A shared table that leads to a tenant's does not load. The rule holds without that too.
    configure =
      if @tenant_fields[kind] == nil and reaches_tenant?,
        do: &SelectoTest.RefusedDomains.refused!/3,
        else: &Selecto.configure!/3

    domain
    |> configure.(:compile_only, adapter: SelectoDBPostgreSQL.Adapter)
    |> Selecto.select(["id"])
  end

  # Limit forms. An id is attached by the host; a list holds required filters.
  defp limit(query, nil), do: query
  defp limit(query, {:filter, filter}), do: Selecto.filter(query, filter)

  defp limit(query, {:explicit, id, field}),
    do: Selecto.with_tenant(query, %{tenant_id: id, tenant_field: field})

  defp limit(query, {:engine, id, field}),
    do: Selecto.apply_tenant_scope(query, tenant_id: id, tenant_field: field)

  # What an API engine does with the filters its host gives it.
  defp limit(query, {:api, filter}) do
    {:ok, query} = query |> Selecto.filter(filter) |> Tenant.require_read_boundary()
    query
  end

  defp limit(query, {:host_filter, filter}), do: Tenant.host_filter(query, filter)
  defp limit(query, steps) when is_list(steps), do: Enum.reduce(steps, query, &step/2)
  defp limit(query, id), do: Selecto.with_tenant(query, id)

  defp step({_field, _value} = filter, query), do: Tenant.require_tenant_filter(query, filter)
  defp step(id, query), do: Selecto.with_tenant(query, id)

  defp kinds do
    [
      in: &Selecto.filter(&1, Expr.subquery_in("id", &2)),
      negated: &Selecto.filter(&1, Expr.not(Expr.subquery_in("id", &2))),
      in_or: &Selecto.filter(&1, {:or, [{"id", 1}, Expr.subquery_in("id", &2)]}),
      any: &Selecto.filter(&1, Expr.compare_any(:eq, "id", &2)),
      exists: &Selecto.filter(&1, {:exists, &2}),
      cte: fn outer, nested -> Selecto.with_cte(outer, "n", fn -> nested end) end,
      join: &Selecto.join_subquery(&1, :n, &2, on: [%{left: "id", right: "id"}]),
      lateral: fn outer, nested ->
        Selecto.lateral_join(outer, :cross, fn _outer -> nested end, "n")
      end,
      deeper: fn outer, nested ->
        Selecto.filter(
          outer,
          Expr.subquery_in("id", Selecto.filter(table(:shared), Expr.subquery_in("id", nested)))
        )
      end
    ]
  end

  # :ok, or the code of the refusal.
  defp answer(build) do
    build.() |> Selecto.to_sql()
    :ok
  rescue
    refusal in ScopeRefusal -> refusal.reason
    violation in Selecto.PolicyViolation -> violation.type
  end

  defp nested(outer, inner),
    do: kinds() |> Enum.map(fn {_kind, nest} -> answer(fn -> nest.(outer, inner) end) end)

  # Set operands are siblings, so neither the order nor the operation matters.
  defp combined(left, right) do
    for operation <- [:union, :intersect, :except], {a, b} <- [{left, right}, {right, left}] do
      answer(fn -> apply(Selecto, operation, [a, b]) end)
    end
  end

  # Also when the limited one is the second or the third operand of a chain.
  defp chained(left, right) do
    for operands <- [[left, left, right], [right, left, left], [left, right, left]] do
      answer(fn -> Enum.reduce(operands, &Selecto.union(&2, &1)) end)
    end
  end

  @missing :missing_tenant_scope
  @other :tenant_scope_mismatch

  @irreducible [
    {:gt, 0},
    {:lte, 1},
    {:between, 1, 1},
    {:!=, 2},
    :not_null
  ]

  # {outer table, its limit, inner table, its limit, nested, set operation}
  @rule [
    # One tenant column on each side, under the same or another name.
    {:one, 1, :one, nil, @missing, :mixed},
    {:one, 1, :one, 1, :ok, :ok},
    {:one, 1, :one, "1", :ok, :ok},
    {:one, 1, :one, 2, @other, :mixed},
    {:one, 1, :renamed, nil, @missing, :mixed},
    {:one, 1, :renamed, 1, :ok, :ok},
    {:one, 1, :renamed, 2, @other, :mixed},
    {:one, 1, :renamed, [{"org_id", 1}], :ok, :ok},
    {:one, 1, :renamed, [{"org_id", {:in, [1, 2]}}], @other, :mixed},
    {:one, 1, :renamed, [{"org_id", {:gt, 0}}], @missing, :mixed},
    # An ordinary filter narrows one query, so a sibling cannot rely on it.
    {:one, 1, :renamed, {:filter, {"org_id", 1}}, :ok, :mixed},
    {:one, {:filter, {"tenant_id", 1}}, :renamed, nil, @missing, :ok},
    # Sets of tenants. Siblings must agree both ways.
    {:one, [{"tenant_id", {:in, [1, 2]}}], :renamed, 1, :ok, :mixed},
    {:one, [{"tenant_id", {:in, [1, 2]}}], :renamed, [{"org_id", {:in, [2, 1]}}], :ok, :ok},
    {:one, [{"tenant_id", {:in, [1, 2]}}], :renamed, 3, @other, :mixed},
    {:one, [1, {"tenant_id", {:in, [1, 2]}}], :renamed, 1, :ok, :ok},
    {:one, [1, {"tenant_id", {:in, [1, 2]}}], :renamed, 2, @other, :mixed},
    # Every host entry point limits alike.
    {:one, {:engine, 1, "tenant_id"}, :renamed, nil, @missing, :mixed},
    {:one, {:engine, 1, "tenant_id"}, :renamed, {:engine, 1, "org_id"}, :ok, :ok},
    {:one, {:engine, 1, "tenant_id"}, :renamed, {:engine, 2, "org_id"}, @other, :mixed},
    {:one, {:api, {"tenant_id", 1}}, :renamed, nil, @missing, :mixed},
    {:one, {:api, {"tenant_id", 1}}, :renamed, 1, :ok, :ok},
    {:one, {:host_filter, {"tenant_id", 1}}, :renamed, nil, @missing, :mixed},
    {:one, {:explicit, 1, "tenant_id"}, :renamed, nil, @missing, :mixed},
    {:one, {:explicit, 1, "tenant_id"}, :renamed, {:explicit, 1, "org_id"}, :ok, :ok},
    # A second tenant column counts where the other table has it too.
    {:two, 1, :two, 1, :ok, :ok},
    {:two, [1, {"parent_id", 10}], :two, 1, @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :two, [{"parent_id", 10}], @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :two, [1, {"parent_id", 10}], :ok, :ok},
    {:two, [1, {"parent_id", 10}], :two, [1, {"parent_id", 11}], @other, :mixed},
    {:two, [10, {"parent_id", 1}], :two, [1, {"parent_id", 10}], @other, :mixed},
    {:two, [1, {"parent_id", 10}], :renamed, 1, :ok, :ok},
    {:two, [1, {"parent_id", 10}], :renamed, 10, @other, :mixed},
    {:two, 1, :two, [1, {"parent_id", 10}], :ok, :mixed},
    {:one, 1, :two, [1, {"parent_id", 10}], :ok, :ok},
    {:one, 1, :two, [{"parent_id", 1}], @missing, :mixed},
    # Parent 10 says nothing about the tenants of a table without parents.
    {:two, [{"parent_id", 10}], :renamed, 10, @missing, :mixed},
    {:two, [{"parent_id", 10}], :two, [{"parent_id", 10}], :ok, :ok},
    # Shared tables need no limit.
    {:one, 1, :shared, nil, :ok, :ok},
    {:shared, nil, :one, 1, :ok, :ok},
    {:shared, nil, :one, nil, :ok, :ok},
    # A root that declares no tenant field, limited by its host.
    {:undeclared, [{"tenant_id", 1}], :shared, nil, :ok, :mixed},
    {:undeclared, [{"tenant_id", 1}], :renamed, nil, @missing, :mixed},
    {:undeclared, [{"tenant_id", 1}], :renamed, 1, @missing, :mixed},
    {:undeclared, {:api, {"tenant_id", 1}}, :renamed, nil, @missing, :mixed},
    {:undeclared, {:api, {"tenant_id", 1}}, :renamed, 1, @missing, :mixed},
    {:undeclared, {:api, {"tenant_id", 1}}, :shared, nil, :ok, :mixed},
    {:one, 1, :undeclared, [{"tenant_id", 1}], :ok, :mixed},
    {:one, 1, :undeclared, {:filter, {"tenant_id", 1}}, :ok, :mixed},
    {:one, 1, :undeclared, [{"tenant_id", 2}], @other, :mixed},
    {:undeclared, [{"tenant_id", 1}], :undeclared, [{"tenant_id", 1}], :ok, :ok},
    # A tenant that the write scope names too is the tenant of a query inside or
    # beside a limited one.
    {:one, 1, :written, nil, @missing, :mixed},
    {:one, 1, :written, [{"tenant_id", 1}], :ok, :ok},
    {:one, 1, :written, [{"tenant_id", 2}], @other, :mixed},
    {:written, [{"tenant_id", 1}], :renamed, nil, @missing, :mixed},
    {:written, [{"tenant_id", 1}], :renamed, 1, :ok, :ok},
    {:written, nil, :one, nil, :ok, :ok},
    # A table that declares its tenant is limited on that. Another field with the
    # name of a limited column says nothing, whatever it holds.
    {:two, [1, {"parent_id", 10}], :named, 1, :ok, :ok},
    {:two, [1, {"parent_id", 10}], :named, [1, {"parent_id", 10}], :ok, :ok},
    {:two, [1, {"parent_id", 10}], :named, [1, {"parent_id", 11}], :ok, :ok},
    {:two, [1, {"parent_id", 10}], :named, [1, {"parent_id", {:gt, 9}}], :ok, :ok},
    {:two, [1, {"parent_id", 10}], :named, nil, @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :named, [{"parent_id", 10}], @missing, :mixed},
    {:two, [{"parent_id", 10}], :named, [{"parent_id", 10}], :ok, :ok},
    {:two, 1, :named, 1, :ok, :ok},
    {:named, [1, {"parent_id", 10}], :two, 1, :ok, :ok},
    {:one, 1, :carried, 1, :ok, :ok},
    {:one, 1, :carried, nil, @missing, :mixed},
    {:one, 1, :carried, [{"tenant_id", 1}], @missing, :mixed},
    # Any table may call its primary key `id`, which says nothing, unless the two
    # are one table. A part of a key is a column like any other.
    {:org, 1, :renamed, 1, :ok, :ok},
    {:org, 1, :renamed, nil, @missing, :mixed},
    {:org, 1, :renamed, 2, @other, :mixed},
    {:org, 1, :two, [1, {"parent_id", 10}], :ok, :ok},
    {:org, 1, :written, nil, @missing, :mixed},
    {:org, 1, :shared, nil, :ok, :ok},
    {:org, 1, :undeclared, nil, :ok, :ok},
    {:renamed, 1, :org, 1, :ok, :ok},
    {:renamed, 1, :org, nil, @missing, :mixed},
    {:org, 1, :org, nil, @missing, :mixed},
    {:org, 1, :org_again, nil, @missing, :mixed},
    {:org, 1, :org_again, [{"id", 2}], @other, :mixed},
    {:org_uid, 1, :renamed, 1, :ok, :ok},
    {:org_uid, 1, :renamed, nil, @missing, :mixed},
    {:org_uid, 1, :shared, nil, :ok, :ok},
    {:keyed, 1, :key_part, nil, @missing, :mixed},
    # One name, two roles: undecided, whatever is limited.
    {:two, 1, :swapped, 1, @missing, :mixed},
    {:two, 1, :swapped, 2, @missing, :mixed},
    {:two, 1, :swapped, [{"tenant_id", 1}], @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :swapped, 1, @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :swapped, [1, {"tenant_id", 10}], @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :sited, 10, @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :sited, 1, @missing, :mixed},
    # A domain that declares no tenant anywhere is outside the rule, whatever it
    # is limited on, unless it has a field called like a limited column. A tenant
    # table beside its host filter is refused, for that may be a tenant all the same.
    {:two, [1, {"parent_id", 10}], :plain, nil, @missing, :mixed},
    {:two, [1, {"parent_id", 10}], :plain, [{"parent_id", 10}], :ok, :mixed},
    {:two, 1, :plain, nil, :ok, :ok},
    {:one, 1, :plain, [{"parent_id", 3}], :ok, :mixed},
    {:shared, nil, :plain, {:host_filter, {"parent_id", 3}}, :ok, :ok},
    {:plain, [{"parent_id", 3}], :plain, [{"parent_id", 3}], :ok, :ok},
    # Nothing is declared. The name of the limited column makes it undecided.
    {:one, 1, :undeclared, nil, @missing, :mixed},
    {:renamed, 1, :undeclared, nil, :ok, :ok},
    {:undeclared, {:filter, {"tenant_id", 1}}, :renamed, nil, :ok, :ok}
  ]

  # The limits agree, but neither holds the rows to a single tenant: they may not be
  # compared by `id`. EXISTS and a CTE that nothing joins compare no rows, nor does UNION.
  @unpaired [
    {:one, {:filter, {"tenant_id", 1}}, :renamed, nil},
    {:one, [{"tenant_id", {:in, [1, 2]}}], :renamed, 1},
    {:one, [{"tenant_id", {:in, [1, 2]}}], :renamed, [{"org_id", {:in, [2, 1]}}]},
    {:written, nil, :one, nil},
    {:two, [{"parent_id", 10}], :named, [{"parent_id", 10}]}
  ]

  for {{outer, outer_limit, inner, inner_limit, nested, combined}, line} <-
        Enum.with_index(@rule, 1) do
    test "rule #{line}: #{outer} #{inspect(outer_limit)} around #{inner} #{inspect(inner_limit)}" do
      outer = unquote(outer) |> table() |> limit(unquote(Macro.escape(outer_limit)))
      inner = unquote(inner) |> table() |> limit(unquote(Macro.escape(inner_limit)))

      expected = if unquote(combined) == :ok, do: :ok, else: :mixed_tenant_scopes
      unpaired? = unquote(Macro.escape({outer, outer_limit, inner, inner_limit})) in @unpaired

      refused = fn answer, form ->
        if unpaired? and answer == :ok and form not in [:exists, :cte, :union],
          do: @missing,
          else: answer
      end

      assert nested(outer, inner) ==
               for({kind, _nest} <- kinds(), do: refused.(unquote(nested), kind))

      assert combined(outer, inner) ==
               for(
                 operation <- [:union, :intersect, :except],
                 _order <- 1..2,
                 do: refused.(expected, operation)
               )

      assert Enum.uniq(chained(outer, inner)) == [expected]
    end
  end

  describe "a limit that names no set of tenants" do
    for value <- @irreducible do
      test "#{inspect(value)} cannot be compared, not even with itself" do
        value = unquote(Macro.escape(value))
        outer = limit(table(:one), [{"tenant_id", value}])

        for inner <- [table(:renamed), limit(table(:renamed), [{"org_id", value}])] do
          assert Enum.uniq(nested(outer, inner)) == [@missing]
        end

        for id <- [nil, 1, 2], do: refute(:ok in combined(outer, limit(table(:renamed), id)))

        assert Enum.uniq(nested(outer, outer)) == [@missing]
        refute :ok in combined(outer, outer)

        # Nor beside several ids, on either side.
        several = limit(table(:one), [{"tenant_id", {:in, [1, 2]}}])
        both = limit(several, [{"tenant_id", value}])
        assert Enum.uniq(nested(both, several) ++ nested(several, both)) == [@missing]
        refute :ok in combined(both, several)
      end
    end

    test "under NOT and OR" do
      for filter <- [
            {:not, {"tenant_id", 2}},
            {:or, [{"tenant_id", 1}, {"id", 4}]},
            {:and, [{:or, [{"tenant_id", 1}, {"tenant_id", 2}]}]}
          ] do
        outer = Tenant.require_tenant_filter(table(:one), filter)

        for id <- [nil, 1] do
          inner = limit(table(:renamed), id)
          refute :ok in nested(outer, inner)
          refute :ok in combined(outer, inner)
        end
      end
    end
  end

  describe "one tenant settles a column" do
    @others [
              {:not, {"tenant_id", 2}},
              {:not, {"tenant_id", 1}},
              {:or, [{"tenant_id", 1}, {"id", 4}]},
              {:or, [{"tenant_id", 2}, {"id", 4}]},
              {:and, [{:and, [{:or, [{"tenant_id", 1}, {"tenant_id", nil}]}]}]},
              {"tenant_id", {:in, [1, nil]}}
            ] ++ Enum.map(@irreducible, &{"tenant_id", &1})

    for other <- @others do
      test "beside #{inspect(other)}" do
        other = unquote(Macro.escape(other))

        for limit <- [[1, other], [other, 1], [{"tenant_id", {:in, [1, 2]}}, other, 1]] do
          settled = limit(table(:one), limit)
          one = limit(table(:renamed), 1)

          assert Enum.uniq(nested(settled, one) ++ nested(one, settled)) == [:ok]
          assert Enum.uniq(combined(settled, one)) == [:ok]

          assert Enum.uniq(nested(settled, table(:renamed))) == [@missing]
          refute :ok in combined(settled, table(:renamed))

          for inner <- [
                limit(table(:renamed), 2),
                limit(table(:renamed), [{"org_id", {:in, [1, 2]}}])
              ] do
            assert Enum.uniq(nested(settled, inner)) == [@other]
            refute :ok in combined(settled, inner)
          end
        end
      end
    end

    test "whatever source or form the ids have" do
      above = {"tenant_id", {:gt, 0}}

      for limit <- [
            [{:and, [{:and, [{"tenant_id", {:in, [1, "1", 1]}}, above]}]}],
            [{:and, [{"tenant_id", {:in, [1, 2]}}, above]}, 1]
          ] do
        settled = limit(table(:one), limit)
        assert Enum.uniq(nested(settled, limit(table(:renamed), 1))) == [:ok]
        assert Enum.uniq(nested(settled, limit(table(:renamed), 2))) == [@other]
      end

      for ids <- [1, [{"tenant_id", {:in, [1, 2]}}]],
          filter <- [{:and, [{"tenant_id", {:in, [3, 1]}}, above]}] do
        host = table(:one) |> limit(ids) |> limit({:host_filter, filter})
        assert Enum.uniq(nested(host, limit(table(:renamed), 1))) == [:ok]
        assert Enum.uniq(combined(host, limit(table(:renamed), 1))) == [:ok]
        refute :ok in combined(host, limit(table(:renamed), 2))
      end

      # A sibling cannot rely on an ordinary filter, so there it settles nothing.
      ordinary = table(:one) |> limit([above]) |> limit({:filter, {"tenant_id", 1}})
      assert Enum.uniq(nested(ordinary, limit(table(:renamed), 1))) == [:ok]
      refute :ok in combined(ordinary, limit(table(:renamed), 1))
    end

    test "ids under OR and NOT settle nothing" do
      for filter <- [
            {:or, [{"tenant_id", 1}, {"tenant_id", 1}]},
            {:not, {:not, {"tenant_id", 1}}},
            {:or, [{:and, [{"tenant_id", 1}]}, {"id", 4}]}
          ] do
        outer = limit(table(:one), [{:and, [filter]}])
        refute :ok in nested(outer, limit(table(:renamed), 1))
      end
    end

    test "no id left is refused" do
      for extra <- [[], [{"tenant_id", {:gt, 0}}]] do
        none = limit(table(:one), [{"tenant_id", {:in, [1, 2]}}, {"tenant_id", 3} | extra])
        one = limit(table(:renamed), 1)

        for {outer, inner} <- [{none, one}, {one, none}, {none, none}, {none, table(:renamed)}] do
          assert Enum.uniq(nested(outer, inner)) == [@missing]
          refute :ok in combined(outer, inner)
        end
      end
    end

    test "each of two columns on its own" do
      either = {:or, [{"tenant_id", 1}, {"parent_id", 10}]}
      two = &limit(table(:two), &1)

      # The other condition names the parent as well, and nothing settles that.
      tenant = two.([1, either])
      refute :ok in nested(tenant, two.([1, {"parent_id", 10}]))
      refute :ok in nested(two.([1, {"parent_id", 10}]), tenant)
      assert Enum.uniq(nested(tenant, limit(table(:named), 1))) == [:ok]
      assert Enum.uniq(nested(tenant, limit(table(:renamed), 1))) == [:ok]

      refute :ok in nested(two.([{"parent_id", 10}, either]), limit(table(:renamed), 1))

      several = two.([1, {"parent_id", {:in, [10, 11]}}, either])
      refute :ok in nested(several, two.([1, {"parent_id", 10}]))

      both = two.([1, {"parent_id", 10}, either])
      assert Enum.uniq(nested(both, two.([1, {"parent_id", 10}]))) == [:ok]
      assert Enum.uniq(nested(both, limit(table(:named), [1, {"parent_id", 10}]))) == [:ok]
      assert Enum.uniq(nested(both, two.([1, {"parent_id", 11}]))) == [@other]
      assert Enum.uniq(nested(both, two.([1]))) == [@missing]
      assert Enum.uniq(nested(both, limit(table(:swapped), [1, {"tenant_id", 10}]))) == [@missing]
    end

    test "not by the id of a joined relation" do
      outer =
        limit(table(:one, reads: [:renamed]), [
          {"renamed.org_id", 1},
          {"renamed.org_id", {:gt, 0}}
        ])

      refute :ok in nested(outer, limit(table(:renamed), 1))
    end
  end

  test "a host limit on the tenant column of a joined relation counts" do
    for filter <- [{"renamed.org_id", 1}, Expr.related_exists("renamed", {"org_id", 1})],
        outer = Tenant.require_tenant_filter(table(:one, reads: [:renamed]), filter),
        {id, allowed?} <- [{nil, false}, {2, false}, {1, is_binary(elem(filter, 0))}] do
      inner = limit(table(:renamed), id)

      # It says nothing about the rows of the table itself, which may be of any tenant.
      for {kind, answer} <- Enum.zip(Keyword.keys(kinds()), nested(outer, inner)) do
        assert {kind, answer == :ok} == {kind, allowed? and kind in [:exists, :cte]}
      end

      refute :ok in combined(table(:renamed), outer)
    end
  end

  test "a relation beside a limited query needs the limit of its own column" do
    read = &Selecto.select(table(:two, reads: [&1]), ["id", "#{&1}.id"])
    # The nested query is limited on both columns, so it may stand in each outer one.
    nested = limit(table(:two), [1, {"parent_id", 10}])

    for {relation, limits, allowed?} <- [
          {:one, [{"parent_id", 10}], false},
          {:one, [1, {"parent_id", 10}], true}
        ] do
      outer = limit(read.(relation), limits)
      assert {relation, limits, :ok in nested(outer, nested)} == {relation, limits, allowed?}
    end
  end

  # Where the tenant table stands in the inner query, and how it is limited.
  defp positions do
    shared = table(:shared, reads: [:renamed], bridged: true)
    origin = table(:renamed, reads: [:offices])

    to_offices = &(&1 |> Selecto.retarget("offices") |> Selecto.select(["id"]))
    through = &(&1 |> Selecto.retarget("renamed.offices") |> Selecto.select(["id"]))
    to_renamed = &(&1 |> Selecto.retarget("renamed") |> Selecto.select(["id"]))

    [
      {:root, table(:renamed), false},
      {:root, limit(table(:renamed), 1), true},
      {:origin, to_offices.(origin), false},
      {:origin, origin |> limit(1) |> to_offices.(), true},
      {:origin, origin |> limit(2) |> to_offices.(), false},
      {:path, through.(shared), false},
      {:target, to_renamed.(shared), false},
      {:target, shared |> to_renamed.() |> limit(1), true},
      {:target, shared |> to_renamed.() |> limit(2), false},
      {:join, Selecto.select(shared, ["renamed.id"]), false},
      {:related, Selecto.filter(shared, Expr.related_exists("renamed")), false},
      {:bridge, Selecto.filter(shared, Expr.related_exists("bridged")), false},
      {:member, :shared |> table(member: true) |> Selecto.with_cte(:member), false},
      {:member, :one |> table(member: true) |> limit(1) |> Selecto.with_cte(:member), true},
      {:nested, Selecto.filter(shared, Expr.subquery_in("id", table(:renamed))), false},
      {:nested, Selecto.filter(shared, Expr.subquery_in("id", limit(table(:renamed), 1))), true}
    ]
  end

  test "the tenant table counts wherever the inner query reads it" do
    for {{position, inner, allowed?}, row} <- Enum.with_index(positions()) do
      # One query reads what it likes.
      assert answer(fn -> inner end) == :ok
      outer = limit(table(:one), 1)

      answers = nested(outer, inner) ++ combined(outer, inner) ++ chained(outer, inner)

      if allowed?,
        do: assert(Enum.uniq(answers) == [:ok], "#{position}, row #{row}"),
        else: refute(:ok in answers, "#{position}, row #{row}: #{inspect(answers)}")
    end
  end

  test "a limited root keeps its limit after a retarget" do
    for limited <- [
          table(:renamed, reads: [:offices]) |> limit(1),
          table(:undeclared, reads: [:offices]) |> limit([{"tenant_id", 1}]),
          table(:undeclared, reads: [:offices]) |> limit({:api, {"tenant_id", 1}})
        ] do
      outer = limited |> Selecto.retarget("offices") |> Selecto.select(["id"])

      refute :ok in nested(outer, table(:one))
      refute :ok in combined(outer, table(:one))
    end
  end

  test "limits before and after a retarget intersect" do
    wide = fn limit ->
      table(:one, reads: [:renamed])
      |> limit(limit)
      |> Selecto.retarget("renamed")
      |> Selecto.select(["id"])
    end

    for before <- [[{"tenant_id", {:in, [1, 2]}}], {:filter, {"tenant_id", {:in, [1, 2]}}}],
        narrow <- [1, {:filter, {"org_id", 1}}] do
      query = before |> wide.() |> limit(narrow)
      assert {sql, params} = Selecto.to_sql(query)
      assert sql =~ "tenant_id"
      assert Enum.sort(params) == Enum.sort([1, [1, 2], [1, 2]]) or [1, 2] in params

      assert Enum.uniq(nested(query, limit(table(:one), 1))) == [:ok]
      refute :ok in nested(query, limit(table(:one), 2))
    end
  end

  describe "a relation that has both columns and declares the other one" do
    # `sited` reads as tenant 1 of `two` does, but is joined by parent only.
    defp sited(reader, limit), do: reader |> table(reads: [:sited]) |> limit(limit)

    defp readings do
      [
        join: &Selecto.select(&1, ["sited.id"]),
        exists: &Selecto.filter(&1, Expr.related_exists("sited")),
        retarget: &(&1 |> Selecto.retarget("sited") |> Selecto.select(["id"]))
      ]
    end

    test "is held to the tenant of its reader too" do
      for {how, read} <- readings(), limit <- [1, [1, {"parent_id", 10}]] do
        {sql, _params} = :two |> sited(limit) |> read.() |> Selecto.to_sql()

        assert {how, sql =~ ~r/\w+\."tenant_id" = \w+\."tenant_id"/} == {how, true}
        assert {how, sql =~ ~r/"?parent_id"? = \w+\."?parent_id"?/} == {how, true}

        nested = fn ->
          Selecto.with_cte(limit(table(:two), limit), "n", fn -> read.(sited(:two, limit)) end)
        end

        refute answer(nested) == :ok, "#{how}"
      end
    end
  end

  test "a relation that pairs its tenant field with the second column carries no tenant" do
    reader = limit(table(:two, reads: [:parent]), [1, {"parent_id", 10}])

    for read <- [
          &Selecto.filter(&1, {"parent.id", 1}),
          &Selecto.filter(&1, Expr.related_exists("parent")),
          &(&1 |> Selecto.retarget("parent") |> Selecto.select(["id"]))
        ] do
      assert answer(fn -> read.(reader) end) == :ok
      assert Enum.uniq(nested(limit(table(:one), 1), read.(reader))) == [@missing]
      refute :ok in combined(limit(table(:one), 1), read.(reader))
    end

    # The target of a retarget is known when the query is nested.
    target = reader |> Selecto.retarget("parent") |> Selecto.select(["id"])

    assert_raise ScopeRefusal, ~r/"parent_id" is the tenant_field of one domain/, fn ->
      Selecto.filter(limit(table(:one), 1), Expr.subquery_in("id", target))
    end
  end

  test "a relation does not pair its tenant field with the second column of another one" do
    reader = limit(table(:two, reads: [:onward]), [1, {"parent_id", 10}])
    assert answer(fn -> Selecto.filter(reader, {"onward.id", 1}) end) == :ok

    for read <- [
          &Selecto.filter(&1, {"onward.parent.id", 1}),
          &Selecto.filter(&1, Expr.related_exists("onward.parent")),
          &(&1 |> Selecto.retarget("onward.parent") |> Selecto.select(["id"]))
        ] do
      refute answer(fn -> read.(reader) end) == :ok
    end
  end

  test "a relation is limited by its tenant field alone, whatever else it has" do
    outer = limit(table(:two), [1, {"parent_id", 10}])
    one = limit(table(:one, reads: [:two]), 1)

    for read <- [
          &Selecto.filter(&1, {"two.id", 1}),
          &Selecto.filter(&1, Expr.related_exists("two"))
        ] do
      assert Enum.uniq(nested(outer, read.(one))) == [:ok]
      assert Enum.uniq(combined(outer, read.(one))) == [:ok]
    end

    # The target of a retarget is such a relation too.
    target = one |> Selecto.retarget("two") |> Selecto.select(["id"])
    assert Enum.uniq(nested(outer, target)) == [:ok]
    assert Enum.uniq(nested(outer, limit(target, [{"parent_id", 10}]))) == [:ok]
    refute :ok in nested(outer, limit(target, [{"tenant_id", 2}]))
  end

  test "a shared root that names its tenant's field may give its columns other names" do
    shared = table(:shared, reads: [:renamed])
    bound = Selecto.with_tenant(shared, %{tenant_id: 1, tenant_field: "org_id"})
    inner = Selecto.filter(bound, Expr.related_exists("renamed"))

    for selector <- ["id", Expr.as("id", "key")] do
      query = Selecto.replace_select(inner, [selector])
      assert Enum.uniq(nested(limit(table(:one), 1), query)) == [:ok]
      assert Enum.uniq(nested(limit(table(:one), 2), query)) == [@other]
    end
  end

  test "a relation whose tenant field is the outer query's second column is not compared" do
    inner = limit(table(:one, reads: [:parent]), 1)

    for read <- [
          &Selecto.filter(&1, {"parent.id", 1}),
          &Selecto.filter(&1, Expr.related_exists("parent"))
        ] do
      assert Enum.uniq(nested(limit(table(:one), 1), read.(inner))) == [:ok]
      assert Enum.uniq(nested(limit(table(:two), 1), read.(inner))) == [@missing]
    end
  end

  # Every way a query reaches the relation `name`.
  defp reading(query, name) do
    [
      join: Selecto.replace_select(query, ["#{name}.id"]),
      exists: Selecto.filter(query, Expr.related_exists(name)),
      rows: Selecto.replace_select(query, [Expr.as(Expr.related_rows(name, ["id"]), "rows")]),
      retarget: query |> Selecto.retarget(name) |> Selecto.select(["id"])
    ]
  end

  test "a relation that declares its tenant is read as in a plain join" do
    outer = limit(table(:one), 1)

    for {how, query} <- :one |> table(reads: [:carried]) |> limit(1) |> reading("carried") do
      {sql, _params} = Selecto.to_sql(query)
      refute sql =~ ~r/carried\W+tenant_id/, "#{how}: #{sql}"
      refute sql =~ ~r/target\W+tenant_id/, "#{how}: #{sql}"
      assert Enum.uniq(nested(outer, query)) == [:ok], "#{how}"
      assert Enum.uniq(combined(outer, query)) == [:ok], "#{how}"
    end
  end

  describe "a relation without a declared tenant, with a field called like the limited one" do
    test "is refused in a nested query, whatever reads it" do
      outer = limit(table(:one), 1)

      for {kind, id} <- [one: 1, renamed: 1, shared: nil],
          {how, query} <-
            kind |> table(reads: [:undeclared]) |> limit(id) |> reading("undeclared") do
        # Alone it is read as ever.
        assert answer(fn -> query end) == :ok
        assert Enum.uniq(nested(outer, query)) == [@missing], "#{kind} #{how}"
      end
    end

    test "is left alone where the limited column is another one" do
      outer = limit(table(:renamed), 1)

      for {how, query} <-
            :one |> table(reads: [:undeclared]) |> limit(1) |> reading("undeclared"),
          do: assert(Enum.uniq(nested(outer, query)) == [:ok], "#{how}")
    end

    test "is read beside a limited query as it is alone, with a tenant to pair it with" do
      outer = limit(table(:one), 1)

      join = fn kind, id ->
        kind
        |> table(reads: [:undeclared])
        |> limit(id)
        |> Selecto.replace_select([Expr.as("undeclared.id", "id")])
      end

      assert Enum.uniq(combined(outer, join.(:one, 1))) == [:ok]
      refute :ok in combined(outer, join.(:shared, nil))

      # But not inside one, beside another or not.
      union = Selecto.union(limit(table(:one), 1), join.(:one, 1))
      assert Enum.uniq(nested(outer, union)) == [@missing]
      assert Enum.uniq(nested(outer, Selecto.union(union, limit(table(:one), 1)))) == [@missing]
    end

    test "is a member that its own domain declares, in that query alone" do
      member = fn limit ->
        :one |> table(member: "undeclared") |> limit(limit) |> Selecto.with_cte(:member)
      end

      assert answer(fn -> member.(1) end) == :ok
      assert Enum.uniq(nested(limit(table(:one), 1), member.(1))) == [@missing]
      assert Enum.uniq(nested(limit(table(:renamed), 1), member.(1))) == [:ok]
    end
  end

  test "no limit on a primary key is put on the key of another table" do
    org = limit(table(:org), 7)
    shared = table(:shared, reads: [:renamed])

    for read <- [
          &Selecto.filter(&1, {"renamed.org_id", {:gt, 0}}),
          &Selecto.order_by(&1, ["renamed.id"]),
          &Selecto.filter(&1, Expr.related_exists("renamed")),
          &(&1 |> Selecto.retarget("renamed") |> Selecto.select(["id"]))
        ] do
      # Nothing is added to a query that has no tenant: it is refused.
      assert Enum.uniq(nested(org, read.(shared))) == [@missing]

      one = :one |> table(reads: [:renamed]) |> limit(7)
      assert Enum.uniq(nested(org, read.(one))) == [:ok]
      {alone, params} = one |> read.() |> Selecto.to_sql()
      {sql, all} = org |> Selecto.with_cte("n", fn -> read.(one) end) |> Selecto.to_sql()

      flat = fn sql ->
        sql
        |> String.replace(~r/\$\d+/, "?")
        |> String.replace(~r/(selecto_rr_)\d+/, "\\1n")
        |> String.replace("cte_n", "selecto_root")
        |> String.split()
        |> Enum.join(" ")
      end

      assert flat.(sql) =~ flat.(alone)
      assert length(all) == length(params) + 1
    end

    bound = limit(shared, {:explicit, 7, "org_id"})
    bound = Selecto.filter(bound, Expr.related_exists("renamed"))
    assert Enum.uniq(nested(org, bound)) == [:ok]
  end

  test "a refusal says what differs and how to bind it" do
    message = fn outer, inner ->
      assert_raise(ScopeRefusal, fn ->
        Selecto.filter(outer, Expr.subquery_in("id", inner))
      end).message
    end

    one = limit(table(:one), 1)

    assert message.(one, table(:renamed)) =~ ~s("org_id", but)
    assert message.(one, table(:renamed)) =~ "call Selecto.with_tenant/2 on it"

    assert message.(one, table(:written)) =~ "call Selecto.with_tenant/2 on it"

    # A limit would be on a column that holds something else there.
    swapped = message.(limit(table(:two), 1), limit(table(:swapped), 1))
    assert swapped =~ "declare it alike in both"
    refute swapped =~ ~r/with_tenant|require_tenant_filter/

    # A limit on a field that only has the name may hold something else as well.
    for named <- [
          message.(one, table(:undeclared)),
          message.(
            one,
            :shared |> table(reads: [:undeclared]) |> Selecto.select(["undeclared.id"])
          ),
          message.(
            one,
            table(:shared, reads: [:undeclared])
            |> Selecto.retarget("undeclared")
            |> Selecto.select(["id"])
          )
        ] do
      assert named =~ ~s(reads "undeclared_rows", which has a field "tenant_id" and no declared)
      assert named =~ ~s(declare the tenant_field of "undeclared_rows")
      assert named =~ "say so by declaring the column that is the tenant"
      refute named =~ ~r/with_tenant|require_tenant_filter/
    end

    # The limit belongs on the table that has the column.
    origin = table(:one, reads: [:offices]) |> Selecto.retarget("offices")
    unbound = message.(one, Selecto.select(origin, ["id"]))
    assert unbound =~ ~s(the column "tenant_id" of the table it was retargeted from)
    assert unbound =~ "call Selecto.with_tenant/2 on it before its retarget"

    for {left, right, named} <- [
          {one, limit(table(:one), 2), ~s(another tenant on its column "tenant_id")},
          {limit(table(:undeclared), [{"tenant_id", 1}]), table(:shared),
           ~s(only one operand requires {"tenant_id", 1})}
        ] do
      violation = assert_raise Selecto.PolicyViolation, fn -> Selecto.union(left, right) end
      assert violation.message =~ named
    end
  end

  test "two domains on one table are compared by column, not by name" do
    parent = [{"parent_id", 10}]
    outer = limit(table(:two), parent)

    assert Enum.uniq(nested(outer, limit(table(:two, name: "Other"), parent))) == [:ok]
    refute :ok in nested(outer, table(:two, name: "Other"))
  end

  test "host code that a limit does not reach is left alone" do
    limited = limit(table(:one), 1)

    builder = fn ->
      assert {_sql, []} = Selecto.to_sql(table(:renamed))
      limit(table(:renamed), 1)
    end

    assert answer(fn -> Selecto.with_cte(limited, "n", builder) end) == :ok
  end

  test "a long chain of set operations is built and compiled in little time" do
    for limit <- [nil, 1] do
      chain =
        Enum.reduce(1..60, limit(table(:one), limit), fn _, query ->
          Selecto.union(query, limit(table(:renamed), limit))
        end)

      {sql, params} = Selecto.to_sql(chain)
      assert length(String.split(sql, "UNION")) == 61
      assert length(params) == if(limit, do: 61, else: 0)
      refute :ok in combined(chain, limit(table(:one), 2)) and limit == 1
    end
  end
end
