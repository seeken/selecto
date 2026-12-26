defmodule Selecto.RelatedRowFilterTest do
  use ExUnit.Case, async: true
  alias Selecto.Expr, as: E
  alias Selecto.Runtime.Context

  defmodule Dialect do
    def render_computed_value(
          %Selecto.Dialect.ComputedValue{
            operation: :cast,
            expression: expression,
            type: "integer"
          },
          _
        ),
        do: {:ok, ["CAST(", expression, " AS INTEGER)"]}
  end

  defmodule Adapter do
    def dialect, do: Dialect
    defdelegate name(), to: SelectoDBSQLite.Adapter
    defdelegate placeholder(index), to: SelectoDBSQLite.Adapter
    defdelegate quote_identifier(name), to: SelectoDBSQLite.Adapter
    defdelegate supports?(feature), to: SelectoDBSQLite.Adapter

    def execute(connection, sql, params, opts),
      do:
        SelectoDBSQLite.Adapter.execute(
          connection,
          sql,
          Enum.map(params, fn
            true -> 1
            false -> 0
            value -> value
          end),
          opts
        )
  end

  defmodule ExactMySQL do
    defdelegate name(), to: SelectoDBMySQL.Adapter
    defdelegate dialect(), to: SelectoDBMySQL.Adapter
    defdelegate placeholder(index), to: SelectoDBMySQL.Adapter
    defdelegate quote_identifier(name), to: SelectoDBMySQL.Adapter
    def supports?(:exact_tenant_compare), do: true
    def supports?(feature), do: SelectoDBMySQL.Adapter.supports?(feature)
  end

  defp relation(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: Map.new(columns, fn {k, v} -> {k, %{type: v}} end),
      associations: associations,
      redact_fields: []
    }
  end

  defp edge(target, owner, related),
    do: %{queryable: target, owner_key: owner, related_key: related, cardinality: :many}

  defp domain do
    people =
      relation("rr_people", %{id: :integer, name: :string, tenant_id: :integer}, %{
        orders: edge(:order, :id, :person_id)
      })

    orders =
      relation(
        "rr_orders",
        %{
          id: :integer,
          person_id: :integer,
          total: :integer,
          state: :string,
          tenant_id: :integer
        },
        %{person: edge(:person, :person_id, :id), self: edge(:order, :id, :id)}
      )

    %{
      name: "Related rows",
      source: people,
      schemas: %{person: people, order: orders},
      joins: %{orders: %{type: :left, joins: %{person: %{type: :left}}}}
    }
  end

  setup do
    {:ok, conn} = SelectoDBSQLite.Adapter.connect(database: ":memory:")
    on_exit(fn -> SelectoDBSQLite.Adapter.disconnect(conn) end)

    for sql <- [
          "CREATE TABLE rr_people (id INTEGER,name TEXT,tenant_id INTEGER)",
          "INSERT INTO rr_people VALUES(1,'Ada',1),(2,'Grace',2),(3,'Empty',1)",
          "CREATE TABLE rr_orders (id INTEGER,person_id INTEGER,total INTEGER,state TEXT,tenant_id INTEGER)",
          "INSERT INTO rr_orders VALUES(101,1,12,'open',1),(102,1,7,'closed',1),(103,2,20,'open',2),(104,1,100,'closed',1),(105,NULL,50,'open',1)"
        ],
        do: assert({:ok, _} = SelectoDBSQLite.Adapter.execute(conn, sql, [], []))

    %{conn: conn}
  end

  defp query(conn, domain \\ domain()),
    do: Selecto.configure!(domain, Context.new(Adapter, conn), adapter: Adapter)

  defp refused(conn, domain) do
    SelectoTest.RefusedDomains.refused!(domain, Context.new(Adapter, conn), adapter: Adapter)
  end

  defp rows(q, fields \\ ["id"]) do
    assert {:ok, {rows, _, _}} =
             q
             |> Selecto.select(fields)
             |> Selecto.order_by(["id"])
             |> Selecto.execute(analyze_complexity: false)

    rows
  end

  test "a CTE join on a joined field is refused as unsupported", %{conn: c} do
    base = query(c)

    result =
      base
      |> Selecto.with_cte("big", fn -> Selecto.select(base, ["id"]) end,
        columns: ["order_id"],
        join: [owner_key: "orders.id", related_key: "order_id"]
      )
      |> Selecto.select(["id", "big.order_id"])
      |> Selecto.execute()

    assert {:error, %Selecto.Error{details: %{unsupported_feature: :joined_owner_key}}} = result
  end

  test "equal queries have equal SQL, and nested relations names of their own", %{conn: c} do
    nested = ["exists", "orders", ["exists", "person.orders", ["gt", "total", 50]]]

    sql = fn ->
      query(c)
      |> Selecto.select(["id"])
      |> Selecto.filter(["and", [nested, ["not", ["exists", "orders"]]]])
      |> Selecto.to_sql()
      |> elem(0)
    end

    assert sql.() == sql.()
    names = Regex.scan(~r/(?:from|join) \S+ (selecto_rr_\d+)/i, sql.()) |> Enum.map(&List.last/1)
    assert Enum.sort(names) == for(n <- 1..4, do: "selecto_rr_#{n}")
  end

  test "portable, native, nested, dotted and negated predicates preserve grain", %{conn: c} do
    assert rows(Selecto.filter(query(c), ["exists", "orders", ["gt", "total", 5]])) == [[1], [2]]
    assert rows(Selecto.filter(query(c), E.related_exists("orders"))) == [[1], [2]]
    assert rows(Selecto.filter(query(c), ["not", ["exists", "orders"]])) == [[3]]

    assert rows(
             Selecto.filter(query(c), [
               "exists",
               "orders",
               ["exists", "person.orders", ["gt", "total", 50]]
             ])
           ) == [[1]]

    assert rows(Selecto.filter(query(c), ["exists", "orders", ["eq", "person.name", "Ada"]])) == [
             [1]
           ]

    assert rows(Selecto.filter(query(c), ["and", [["exists", "orders"], ["eq", "id", 2]]])) == [
             [2]
           ]

    q =
      query(c)
      |> Selecto.filter(E.related_exists("orders"))
      |> Selecto.select([{:count, "*"}, {:sum, "id"}])

    assert {:ok, {[[2, 3]], _, _}} = Selecto.execute(q, analyze_complexity: false)
  end

  test "declared outer join kinds cannot invent witnesses or bypass path policy", %{conn: c} do
    for kind <- [:left, :inner, :right, :full] do
      d = put_in(domain(), [:joins, :orders, :joins, :person, :type], kind)

      assert rows(
               Selecto.filter(query(c, d), ["exists", "orders", ["eq", "person.name", "Empty"]])
             ) == []

      assert rows(Selecto.filter(query(c, d), ["exists", "orders", ["eq", "person.name", "Ada"]])) ==
               [[1]]

      d = put_in(d, [:source, :associations, :orders, :where], %{state: "NEVER"})

      assert rows(
               Selecto.filter(query(c, d), ["exists", "orders", ["eq", "person.name", "Grace"]])
             ) == []
    end
  end

  test "computed CASE selection and filter own their correlation", %{conn: c} do
    expression = [
      "case",
      [["exists", "orders", ["gt", "total", 5]], ["literal", 1]],
      ["else", ["literal", 0]]
    ]

    d =
      domain()
      |> update_in([:source, :fields], &(&1 ++ [:has_order]))
      |> put_in([:source, :columns, :has_order], %{
        type: :integer,
        computed: %{kind: :expression, expression: expression}
      })

    assert rows(query(c, d), ["id", "has_order"]) == [[1, 1], [2, 1], [3, 0]]
    q = query(c, d) |> Selecto.filter({"has_order", 1}) |> Selecto.select([{:count, "*"}])
    assert {:ok, {[[2]], _, _}} = Selecto.execute(q, analyze_complexity: false)
  end

  test "association aggregate EXISTS is child relative and validates conditionless paths", %{
    conn: c
  } do
    spec = %{
      kind: :association_aggregate,
      association: "orders",
      function: "count",
      field: "id",
      where: ["exists", "self", ["gt", "total", 10]]
    }

    d =
      domain()
      |> update_in([:source, :fields], &(&1 ++ [:targeted]))
      |> put_in([:source, :columns, :targeted], %{type: :integer, computed: spec})

    assert rows(query(c, d), ["id", "targeted"]) == [[1, 2], [2, 1], [3, nil]]
    d = put_in(d, [:source, :columns, :targeted, :computed, :where], ["exists", "missing"])
    assert {:error, _} = Selecto.Domain.validate(d)
  end

  test "computed predicates and retarget filters retain independent bases", %{conn: c} do
    d =
      domain()
      |> update_in([:schemas, :order, :fields], &(&1 ++ [:has_large_sibling]))
      |> put_in([:schemas, :order, :columns, :has_large_sibling], %{
        type: :boolean,
        computed: %{
          kind: :predicate,
          expression: ["exists", "person.orders", ["gt", "total", 50]]
        }
      })

    assert rows(
             Selecto.filter(query(c, d), ["exists", "orders", ["eq", "has_large_sibling", true]])
           ) == [[1]]

    assert rows(
             query(c)
             |> Selecto.filter(["exists", "orders", ["eq", "state", "closed"]])
             |> Selecto.retarget("orders")
           ) == [[101], [102], [104]]

    assert rows(
             query(c)
             |> Selecto.retarget("orders")
             |> Selecto.filter(["exists", "person", ["eq", "name", "Grace"]])
           ) == [[103]]
  end

  test "rerooted output filters rebase only the EXISTS path", %{conn: c} do
    q =
      query(c)
      |> Selecto.select([
        {:field, {:count, "orders.id", E.related_exists("orders.person", {"name", "Ada"})}, "n"}
      ])
      |> Selecto.Retarget.reroot_query("orders")

    assert {:ok, {[[3]], _, _}} = Selecto.execute(q, analyze_complexity: false)
  end

  test "joined computed predicates correlate to their own owner", %{conn: c} do
    d =
      domain()
      |> update_in([:schemas, :order, :fields], &(&1 ++ [:is_large]))
      |> put_in([:schemas, :order, :columns, :is_large], %{
        type: :boolean,
        computed: %{kind: :predicate, expression: ["exists", "self", ["gt", "total", 50]]}
      })

    q =
      query(c, d)
      |> Selecto.select(["orders.id", "orders.is_large"])
      |> Selecto.filter({"id", 1})
      |> Selecto.order_by(["orders.id"])

    assert {:ok, {[[101, 0], [102, 0], [104, 1]], _, _}} =
             Selecto.execute(q, analyze_complexity: false)
  end

  test "duplicate root keys are neither rescanned nor deduplicated", %{conn: c} do
    assert {:ok, _} =
             SelectoDBSQLite.Adapter.execute(
               c,
               "INSERT INTO rr_people VALUES(1,'Another',1)",
               [],
               []
             )

    assert rows(Selecto.filter(query(c), E.related_exists("orders"))) == [[1], [1], [2]]
  end

  test "engine tenant bounds a scoped target reached from a shared root", %{conn: c} do
    d = put_in(domain(), [:schemas, :order, :tenant_field], :tenant_id)

    q =
      refused(c, d)
      |> Selecto.Tenant.with_tenant(%{tenant_id: 1, required: false})
      |> Selecto.filter(["exists", "orders", ["gt", "total", 19]])

    assert rows(q) == [[1]]
  end

  test "malformed nodes and inline native expressions refuse", %{conn: c} do
    for ast <- [
          ["exists"],
          ["exists", ""],
          ["exists", "missing"],
          ["exists", "id"],
          ["exists", "orders", nil],
          ["exists", "orders", ["wat", "id", 1]],
          ["exists", "orders", ["eq", "missing", 1]],
          ["exists", "orders", ["eq", "id", 1], 0]
        ] do
      assert_raise Selecto.Error, fn -> Selecto.filter(query(c), ast) |> Selecto.to_sql() end
    end

    assert_raise Selecto.Error, fn ->
      Selecto.filter(query(c), E.related_exists("orders", {"total", {:add, 1, 2}}))
    end
  end

  test "malformed library and CASE declarations refuse before execution", %{conn: c} do
    d =
      Map.put(domain(), :query_library, %{
        segments: %{bad: %{filters: [["exists", "orders", nil]]}}
      })

    assert {:error, errors} = Selecto.DomainValidator.validate_domain(d)
    assert Enum.any?(errors, &match?(%{code: :invalid_query_library}, &1))

    d =
      domain()
      |> update_in([:source, :fields], &(&1 ++ [:bad]))
      |> put_in([:source, :columns, :bad], %{
        type: :integer,
        computed: %{
          kind: :expression,
          expression: ["case", [["exists", "missing"], ["literal", 1]], ["else", ["literal", 0]]]
        }
      })

    assert {:error, _} = Selecto.Domain.validate(d)
    assert_raise Selecto.Error, fn -> query(c, d) end
  end

  test "filter normalization leaves ordinary selector lists intact" do
    assert Selecto.Expr.normalize(["eq", "exists", "id"]) == ["eq", "exists", "id"]
    assert Selecto.Expr.normalize_filter(["exists", "orders"]) == {:related_exists, "orders"}
  end

  test "field and association references include every enclosing path" do
    f =
      Selecto.Domain.Contract.ComputedPredicates.to_filter([
        "exists",
        "orders",
        ["and", ["eq", "total", ["field", "id"]], ["exists", "person.orders", ["gt", "total", 1]]]
      ])

    assert Selecto.RelatedRowFilter.field_references(f) == [
             "orders.total",
             "orders.id",
             "orders.person.orders.total"
           ]

    assert Selecto.RelatedRowFilter.association_references(f) == [
             "orders",
             "orders.person.orders"
           ]
  end

  defp shared_domain do
    d = domain()

    links =
      relation("rr_links", %{id: :integer, person_id: :integer}, %{
        orders: edge(:order, :id, :person_id)
      })

    d
    |> put_in([:source, :tenant_field], :tenant_id)
    |> put_in([:schemas, :person, :tenant_field], :tenant_id)
    |> put_in(
      [:source, :associations, :links],
      Map.put(edge(:link, :id, :person_id), :ownership, :owned)
    )
    |> put_in([:schemas, :link], links)
    |> put_in([:schemas, :order, :tenant_field], :tenant_id)
    |> put_in([:joins, :links], %{type: :left})
  end

  defp shared_fixture(c) do
    for sql <- [
          "CREATE TABLE rr_links(id INTEGER,person_id INTEGER)",
          "INSERT INTO rr_links VALUES(1,1),(2,2)",
          "UPDATE rr_orders SET tenant_id=2"
        ] do
      assert {:ok, _} = SelectoDBSQLite.Adapter.execute(c, sql, [], [])
    end
  end

  test "review 1: engine tenant follows dotted conditions through shared relations", %{conn: c} do
    shared_fixture(c)

    for {configure, d} <- [
          {&query/2, shared_domain()},
          {&refused/2, update_in(shared_domain(), [:source], &Map.delete(&1, :tenant_field))}
        ] do
      q = configure.(c, d) |> Selecto.Tenant.with_tenant(%{tenant_id: 1, required: false})
      assert rows(Selecto.filter(q, ["exists", "links", ["gt", "orders.total", 5]])) == []
      # A matching tenant is retained, rather than refusing all dotted reads.
      q = configure.(c, d) |> Selecto.Tenant.with_tenant(%{tenant_id: 2, required: false})

      assert rows(Selecto.filter(q, ["exists", "links", ["gt", "orders.total", 5]])) ==
               if(d.source[:tenant_field], do: [[2]], else: [[1], [2]])
    end
  end

  test "review 2: host and required tenant scope survive shared and retargeted paths", %{conn: c} do
    shared_fixture(c)
    d = shared_domain()

    for q <- [
          query(c, d) |> Selecto.filter({"tenant_id", 1}),
          query(c, Map.put(d, :required_filters, [{"tenant_id", 1}]))
        ] do
      for ast <- [
            ["exists", "links.orders"],
            ["exists", "links", ["gt", "orders.total", 5]],
            ["exists", "links", ["exists", "orders"]]
          ] do
        assert rows(Selecto.filter(q, ast)) == []
      end

      assert rows(q |> Selecto.retarget("links") |> Selecto.filter(["exists", "orders"])) == []
    end
  end

  test "review 3: aggregate WHERE retains engine tenant on a shared child", %{conn: c} do
    shared_fixture(c)

    d =
      shared_domain()
      |> update_in([:source, :fields], &(&1 ++ [:scoped_links]))
      |> put_in([:source, :columns, :scoped_links], %{
        type: :integer,
        computed: %{
          kind: :association_aggregate,
          association: :links,
          function: :count,
          field: :id,
          default: 0,
          where: ["exists", "orders"]
        }
      })

    for {tenant, expected} <- [{1, [[1, 0], [3, 0]]}, {2, [[2, 1]]}] do
      q = query(c, d) |> Selecto.Tenant.with_tenant(%{tenant_id: tenant})
      assert rows(q, ["id", "scoped_links"]) == expected
    end
  end

  test "review 5: portable required EXISTS validates and refuses all writes unchanged", %{conn: c} do
    for filter <- [
          ["exists", "orders"],
          ["not", ["exists", "orders", ["gt", "total", 5]]],
          ["and", ["eq", "id", 1], ["exists", "orders"]]
        ] do
      d =
        domain()
        |> Map.put(:required_filters, [filter])
        |> Map.put(:writes, %{
          operations: %{
            insert: %{enabled: true},
            update: %{enabled: true},
            delete: %{enabled: true}
          },
          fields: %{id: %{insertable: true}, name: %{insertable: true, updatable: true}}
        })

      q = query(c, d)

      for op <- [
            SelectoUpdato.new(d) |> SelectoUpdato.insert(%{"id" => 99, "name" => "Z"}),
            SelectoUpdato.new(d)
            |> SelectoUpdato.filters([{"id", 1}])
            |> SelectoUpdato.update(%{"name" => "Z"}),
            SelectoUpdato.new(d) |> SelectoUpdato.filters([{"id", 1}]) |> SelectoUpdato.delete()
          ] do
        assert {:error, %Selecto.Error{code: :query_rule_unsupported_field}} =
                 SelectoUpdato.execute(op, q)
      end
    end

    assert rows(query(c), ["id", "name"]) == [[1, "Ada"], [2, "Grace"], [3, "Empty"]]
  end

  test "review 7: host walkers qualify related fields and preserve exact SQL", %{conn: c} do
    alias Selecto.Builder.ExactCompare

    filter =
      {:related_exists, "orders",
       {:and, [{"state", {:eq, "open"}}, {:related_exists, "person", {"name", "Ada"}}]}}

    q = query(c, Map.put(domain(), :required_filters, [filter]))
    assert "orders.state" in ExactCompare.host_scope_fields(q)
    assert "orders.person.name" in ExactCompare.host_scope_fields(q)
    assert "related_exists" not in ExactCompare.host_scope_fields(q)
    assert Enum.sort(ExactCompare.host_names(q)) == ["orders.person.name", "orders.state"]
    assert ExactCompare.comparison_fields({:related_exists, "orders"}) == []
    assert rows(q) == [[1]]

    mysql = %{
      q
      | adapter: ExactMySQL,
        runtime: Context.new(ExactMySQL, nil)
    }

    {sql, _} = Selecto.to_sql(mysql)
    assert sql =~ "AS BINARY"
    # Caller comparisons retain the adapter's ordinary semantics.
    caller = query(c) |> Selecto.filter(filter)

    {caller_sql, _} =
      Selecto.to_sql(%{
        caller
        | adapter: ExactMySQL,
          runtime: Context.new(ExactMySQL, nil)
      })

    refute caller_sql =~ "AS BINARY"
  end

  test "review 8: joined predicates inherit trusted redaction and tenant columns", %{conn: c} do
    d =
      domain()
      |> update_in([:schemas, :order, :fields], &(&1 ++ [:closed_self]))
      |> put_in([:schemas, :order, :columns, :closed_self], %{
        type: :boolean,
        computed: %{kind: :predicate, expression: ["exists", "self", ["eq", "state", "closed"]]}
      })
      |> put_in([:schemas, :order, :columns, :state, :redacted], true)
      |> put_in([:source, :redact_fields], [:name])
      |> Map.put(:tenant_columns, [:tenant_id])
      |> Map.put(:query_library, %{
        segments: %{fixed: %{filters: [{:and, [{"name", "Ada"}, {"orders.closed_self", true}]}]}}
      })

    q = Selecto.QueryLibrary.apply_segment(query(c, d), :fixed)
    assert rows(q) == [[1], [1]]
  end

  for shadow_tenant <- [false, true] do
    @tag shadow_tenant: shadow_tenant
    test "re-review 1: joined aggregate retains enclosing tenant, owner tenant column #{shadow_tenant}",
         %{conn: c, shadow_tenant: shadow_tenant} do
      shared_fixture(c)

      d =
        if shadow_tenant do
          assert {:ok, _} =
                   SelectoDBSQLite.Adapter.execute(
                     c,
                     "ALTER TABLE rr_links ADD COLUMN tenant_id INTEGER DEFAULT 2",
                     [],
                     []
                   )

          shared_domain()
          |> update_in([:schemas, :link, :fields], &(&1 ++ [:tenant_id]))
          |> put_in([:schemas, :link, :columns, :tenant_id], %{type: :integer})
        else
          shared_domain()
        end

      for function <- [:count, :sum, :min, :max] do
        spec = %{
          kind: :association_aggregate,
          association: :orders,
          function: function,
          field: :id,
          default: 0
        }

        d =
          d
          |> update_in([:schemas, :link, :fields], &(&1 ++ [:order_value]))
          |> put_in([:schemas, :link, :columns, :order_value], %{type: :integer, computed: spec})

        q = query(c, d) |> Selecto.filter({"tenant_id", 1})
        assert rows(q, ["id", "links.order_value"]) == [[1, 0], [3, 0]]

        matching = if function == :count, do: 1, else: 103
        q = query(c, d) |> Selecto.filter({"tenant_id", 2})
        assert rows(q, ["id", "links.order_value"]) == [[2, matching]]

        # The aggregate also compiles inside an EXISTS with an inherited scope.
        q = query(c, d) |> Selecto.filter({"tenant_id", 1})
        assert rows(Selecto.filter(q, ["exists", "links", ["gt", "order_value", 0]])) == []
        q = query(c, d) |> Selecto.filter({"tenant_id", 2})
        assert rows(Selecto.filter(q, ["exists", "links", ["gt", "order_value", 0]])) == [[2]]
      end
    end
  end

  defp promptly(fun) do
    task = Task.async(fun)
    assert {:ok, result} = Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill)
    result
  end

  test "re-review 2: malformed required lists terminate validation and refuse writes", %{conn: c} do
    for filter <- [[{"name", "Ada"}], [123], [], [["eq", "name", "Ada"]]] do
      d =
        domain()
        |> Map.put(:required_filters, [filter])
        |> Map.put(:writes, %{
          operations: %{
            insert: %{enabled: true},
            update: %{enabled: true},
            delete: %{enabled: true}
          },
          fields: %{id: %{insertable: true}, name: %{insertable: true, updatable: true}}
        })

      assert {:error, errors} = promptly(fn -> Selecto.DomainValidator.validate_domain(d) end)
      assert Enum.any?(errors, &match?(%{code: :invalid_domain}, &1))

      q = Selecto.configure!(d, Context.new(Adapter, c), adapter: Adapter, validate: false)

      for op <- [
            SelectoUpdato.new(d) |> SelectoUpdato.insert(%{"id" => 99, "name" => "Z"}),
            SelectoUpdato.new(d)
            |> SelectoUpdato.filters([{"id", 1}])
            |> SelectoUpdato.update(%{"name" => "Z"}),
            SelectoUpdato.new(d) |> SelectoUpdato.filters([{"id", 1}]) |> SelectoUpdato.delete()
          ] do
        assert {:error, %Selecto.Error{code: :query_rule_unsupported_predicate}} =
                 promptly(fn -> SelectoUpdato.execute(op, q) end)
      end
    end

    assert rows(query(c), ["id", "name"]) == [[1, "Ada"], [2, "Grace"], [3, "Empty"]]
  end

  test "re-review 2: exact comparison walkers terminate on non-portable lists", %{conn: c} do
    alias Selecto.Builder.ExactCompare

    for filter <- [[{"name", "Ada"}], [123], [], [["eq", "name", "Ada"]]] do
      assert promptly(fn -> ExactCompare.comparison_fields(filter) end) == []
      q = query(c)
      q = put_in(q.set[:host_filtered], [filter])
      assert promptly(fn -> ExactCompare.host_scope_fields(q) end) == []
      assert promptly(fn -> ExactCompare.host_names(q) end) == []

      # Reach the referenced-fields walker through a computed body independently
      # of comparison_fields/1 and scope_fields/1 on the malformed node.
      q = put_in(q.set[:host_filtered], [{"test_predicate", {:eq, true}}])

      q =
        put_in(q.config.columns["test_predicate"], %{
          select: {:computed_predicate, {:and, [filter]}}
        })

      assert promptly(fn -> ExactCompare.host_names(q) end) == ["test_predicate"]
    end

    for filter <- [
          ["eq", "name", "Ada"],
          [:eq, "name", "Ada"],
          ["and", [["eq", "name", "Ada"], ["not", ["eq", "id", 2]]]]
        ] do
      assert "name" in promptly(fn -> ExactCompare.comparison_fields(filter) end)
      d = Map.put(domain(), :required_filters, [filter])
      assert :ok = promptly(fn -> Selecto.DomainValidator.validate_domain(d) end)
      assert rows(Selecto.filter(query(c), [filter])) == [[1]]
    end
  end

  test "review 9: public constructors have specs and compiler helpers are hidden" do
    {:ok, specs} = Code.Typespec.fetch_specs(Selecto.Expr)
    assert List.keymember?(specs, {:related_exists, 1}, 0)
    assert List.keymember?(specs, {:related_exists, 2}, 0)
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Selecto.RelatedRowFilter)

    for {name, arity} <- [
          path!: 1,
          target!: 2,
          hop!: 3,
          validate!: 2,
          validate_condition!: 2,
          field!: 2,
          compile: 2,
          invalid!: 1
        ] do
      assert {{:function, ^name, ^arity}, _, _, :hidden, _} =
               Enum.find(docs, fn {id, _, _, _, _} -> id == {:function, name, arity} end)
    end
  end
end
