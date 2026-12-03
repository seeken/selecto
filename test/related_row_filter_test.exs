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

  defp rows(q, fields \\ ["id"]) do
    assert {:ok, {rows, _, _}} =
             q
             |> Selecto.select(fields)
             |> Selecto.order_by(["id"])
             |> Selecto.execute(analyze_complexity: false)

    rows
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
      query(c, d)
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
end
