defmodule Selecto.StrictFanoutAggregateTest do
  use ExUnit.Case, async: true

  alias Selecto.Advanced.CaseExpression.Spec, as: CaseSpec

  defp relation(table, columns, associations \\ %{}) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
      redact_fields: [],
      associations: associations
    }
  end

  defp edge(target, owner, related, extra) do
    Map.merge(%{queryable: target, field: target, owner_key: owner, related_key: related}, extra)
  end

  defp domain do
    %{
      name: "Fanout orders",
      source:
        relation("orders", %{id: :integer, total: :decimal, team_id: :integer}, %{
          items: edge(:items, :id, :order_id, %{cardinality: :many}),
          team: edge(:team, :team_id, :id, %{cardinality: :one, type: :belongs_to}),
          tags:
            edge(:tags, :id, :id, %{
              join_through: "order_tags",
              join_keys: [order_id: :id, tag_id: :id]
            })
        }),
      schemas: %{
        items: relation("items", %{id: :integer, order_id: :integer, quantity: :integer}),
        team:
          relation("teams", %{id: :integer, total: :decimal, name: :string}, %{
            members: edge(:members, :id, :team_id, %{cardinality: :many})
          }),
        members: relation("members", %{id: :integer, team_id: :integer, name: :string}),
        tags: relation("tags", %{id: :integer, name: :string})
      },
      joins: %{
        items: %{type: :left},
        team: %{type: :star_dimension, display_field: :name, joins: %{members: %{type: :left}}},
        tags: %{type: :left}
      }
    }
  end

  defp query(mode \\ :strict, domain \\ domain()),
    do: Selecto.configure!(domain, :mock_connection, mode: mode)

  defp refused(query, aggregate, join) do
    error = assert_raise Selecto.Error, fn -> Selecto.to_sql(query) end
    assert error.type == :validation_error
    assert error.code == :fanout_aggregate_refused
    assert error.details.aggregate == aggregate
    assert error.details.join == join
    assert error.message =~ String.upcase(to_string(aggregate))
    assert error.message =~ to_string(join)
    assert error.message =~ "Selecto.Expr.related_exists/2"
    assert error.message =~ "Selecto.subselect/2"
    assert error.message =~ "query_members CTE"
    error
  end

  test "SUM of root with a child filter refuses in strict mode and preserves permissive SQL" do
    build = fn mode ->
      query(mode) |> Selecto.select({:sum, "total"}) |> Selecto.filter({"items.quantity", 2})
    end

    assert refused(build.(:strict), :sum, :items).details.field == "total"
    {sql, params} = Selecto.to_sql(build.(:permissive))
    assert sql =~ ~r/sum\(selecto_root\.total\)/i
    assert sql =~ "join items"
    assert params == [2]
  end

  test "AVG of root refuses a join_through even without explicit cardinality" do
    query() |> Selecto.join(:tags) |> Selecto.select({:avg, "total"}) |> refused(:avg, :tags)
  end

  test "AVG of root refuses a direct many join" do
    query() |> Selecto.join(:items) |> Selecto.select({:avg, "total"}) |> refused(:avg, :items)
  end

  test "merely declaring a many join does not activate it" do
    {sql, []} = query() |> Selecto.select({:sum, "total"}) |> Selecto.to_sql()
    refute sql =~ "join items"
  end

  test "related_exists filters are semi-joins and preserve root aggregation" do
    {sql, [2]} =
      query()
      |> Selecto.select({:sum, "total"})
      |> Selecto.filter(Selecto.Expr.related_exists("items", {"quantity", {:gt, 2}}))
      |> Selecto.to_sql()

    assert sql =~ ~r/exists\s*\(/i
    refute sql =~ "join items"
    assert sql =~ ~r/sum\(/i
  end

  test "correlated subselects do not count as flat joins" do
    {sql, []} =
      query()
      |> Selecto.select({:sum, "total"})
      |> Selecto.subselect(["items.quantity"])
      |> Selecto.to_sql()

    assert sql =~ "sub_items"
    refute sql =~ "join items"
  end

  test "aggregates on a many child's own fields remain allowed" do
    for aggregate <- [:sum, :avg] do
      {sql, []} = query() |> Selecto.select({aggregate, "items.quantity"}) |> Selecto.to_sql()
      assert sql =~ "join items"
      assert sql =~ ~r/#{aggregate}\(/i
    end
  end

  test "MIN MAX and COUNT DISTINCT on root remain allowed with fanout" do
    for selector <- [
          {:min, "total"},
          {:max, "total"},
          {:count, {:distinct, "id"}},
          {:func, :count, ["DISTINCT", "id"]}
        ] do
      {sql, []} = query() |> Selecto.join(:items) |> Selecto.select(selector) |> Selecto.to_sql()
      assert sql =~ "join items"
    end
  end

  test "a belongs_to star dimension does not cause fanout" do
    {sql, []} =
      query() |> Selecto.join(:team) |> Selecto.select({:sum, "total"}) |> Selecto.to_sql()

    assert sql =~ "join teams"
    refute sql =~ "join members"
  end

  test "an aggregate on a to-one ancestor above a many join is refused" do
    query()
    |> Selecto.select([{:sum, "team.total"}, "team.members.name"])
    |> refused(:sum, :members)
  end

  test "nested many joins also duplicate root rows" do
    query()
    |> Selecto.select({:sum, "total"})
    |> Selecto.order_by("team.members.name")
    |> refused(:sum, :members)
  end

  test "grouping by root does not repair fanout" do
    query()
    |> Selecto.select(["id", {:sum, "total"}])
    |> Selecto.group_by("id")
    |> Selecto.join(:items)
    |> refused(:sum, :items)
  end

  test "has_many type alone identifies fanout" do
    domain =
      update_in(domain(), [:source, :associations, :items], fn edge ->
        edge |> Map.delete(:cardinality) |> Map.put(:type, :has_many)
      end)

    query(:strict, domain)
    |> Selecto.join(:items)
    |> Selecto.select({:sum, "total"})
    |> refused(:sum, :items)
  end

  test "tagging type alone identifies fanout" do
    domain =
      domain()
      |> update_in([:source, :associations, :items], &Map.delete(&1, :cardinality))
      |> put_in([:joins, :items], %{type: :tagging, tag_field: :quantity})

    query(:strict, domain)
    |> Selecto.join(:items)
    |> Selecto.select({:sum, "total"})
    |> refused(:sum, :items)
  end

  test "aliases filtered aggregates and generic function selectors cannot bypass the guard" do
    for selector <- [
          {:field, {:sum, "total"}, "sum_total"},
          {:sum, "total", [{"items.quantity", {:gt, 0}}]},
          {:func, "SUM", ["total"]},
          {:func, :avg, ["total"], [as: "average", filter: [{"id", {:gt, 0}}]]}
        ] do
      aggregate = if match?({:func, :avg, _, _}, selector), do: :avg, else: :sum
      query() |> Selecto.join(:items) |> Selecto.select(selector) |> refused(aggregate, :items)
    end
  end

  test "root aggregates in ORDER BY are also checked" do
    query()
    |> Selecto.select("items.quantity")
    |> Selecto.order_by({{:sum, "total"}, :desc})
    |> refused(:sum, :items)
  end

  test "expression tags and literal values are not mistaken for root field references" do
    domain =
      domain()
      |> update_in([:source, :fields], &[:coalesce | &1])
      |> put_in([:source, :columns, :coalesce], %{type: :integer})

    {sql, []} =
      query(:strict, domain)
      |> Selecto.select({:sum, {:coalesce, ["items.quantity", {:literal, 0}]}})
      |> Selecto.to_sql()

    assert sql =~ "join items"
  end

  test "a computed expression reading root fields is refused" do
    query()
    |> Selecto.join(:items)
    |> Selecto.select({:sum, {:computed_value, ["field", "total"]}})
    |> refused(:sum, :items)
  end

  test "JSON-loaded many cardinality is retained at the compiler boundary" do
    document =
      %{
        "schema_version" => 3,
        "name" => "fanout_orders",
        "source" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "total" => %{"type" => "decimal"},
            "team_id" => %{"type" => "integer"}
          },
          "associations" => %{
            "items" => %{
              "to" => "items",
              "on" => %{"id" => "order_id"},
              "cardinality" => "many",
              "join" => "left"
            },
            "team" => %{
              "to" => "team",
              "on" => %{"team_id" => "id"},
              "cardinality" => "one",
              "join" => "left"
            }
          }
        },
        "schemas" => %{
          "items" => %{
            "source_table" => "items",
            "primary_key" => "id",
            "rows" => "shared",
            "columns" => %{
              "id" => %{"type" => "integer"},
              "order_id" => %{"type" => "integer"},
              "quantity" => %{"type" => "integer"}
            }
          },
          "team" => %{
            "source_table" => "teams",
            "primary_key" => "id",
            "rows" => "shared",
            "columns" => %{
              "id" => %{"type" => "integer"},
              "total" => %{"type" => "decimal"},
              "name" => %{"type" => "string"}
            }
          }
        }
      }
      |> Jason.encode!()

    assert {:ok, domain} = Selecto.Domain.load_json(document)

    error =
      assert_raise Selecto.Error, fn ->
        query(:strict, domain)
        |> Selecto.join("items")
        |> Selecto.select({:sum, "total"})
        |> Selecto.to_sql()
      end

    assert error.code == :fanout_aggregate_refused
    assert error.details.join == "items"
  end

  # A second to-many fact beside items, and a JSON column on the root.
  defp chasm_domain do
    domain()
    |> update_in([:source, :fields], &[:meta | &1])
    |> put_in([:source, :columns, :meta], %{type: :json})
    |> put_in(
      [:source, :associations, :payments],
      edge(:payments, :id, :order_id, %{cardinality: :many})
    )
    |> put_in(
      [:schemas, :payments],
      relation("payments", %{id: :integer, order_id: :integer, cents: :integer})
    )
    |> put_in([:joins, :payments], %{type: :left})
  end

  # The guard itself, given the query state and the flat joins the builder
  # resolved. Shapes the public query API would refuse earlier, or that only
  # a host-built selector can carry, are checked here.
  defp guard(query, set, joins \\ [:items]) do
    Selecto.Policy.FanoutAggregate.validate!(%{query | set: Map.merge(query.set, set)}, joins)
  end

  defp guard_refused(query, set, aggregate, join, joins \\ [:items]) do
    error = assert_raise Selecto.Error, fn -> guard(query, set, joins) end
    assert error.type == :validation_error
    assert error.code == :fanout_aggregate_refused
    assert error.details.aggregate == aggregate
    assert error.details.join == join
    error
  end

  describe "cardinality inferred for generated domains" do
    test "an association without cardinality or type that lands off the primary key is many" do
      domain =
        update_in(domain(), [:source, :associations, :items], fn edge ->
          Map.delete(edge, :cardinality)
        end)

      query(:strict, domain)
      |> Selecto.join(:items)
      |> Selecto.select({:sum, "total"})
      |> refused(:sum, :items)

      # The child's own measure is still its own grain.
      {sql, []} =
        query(:strict, domain) |> Selecto.select({:sum, "items.quantity"}) |> Selecto.to_sql()

      assert sql =~ "join items"
    end

    test "an association without cardinality or type that lands on the primary key is not" do
      domain =
        update_in(domain(), [:source, :associations, :team], fn edge ->
          edge |> Map.delete(:cardinality) |> Map.delete(:type)
        end)

      {sql, []} =
        query(:strict, domain)
        |> Selecto.join(:team)
        |> Selecto.select({:sum, "total"})
        |> Selecto.to_sql()

      assert sql =~ "join teams"
    end

    test "ratio operands read an association the same way" do
      domain = %{
        source: %{
          columns: %{cost: %{type: :decimal}},
          associations: %{
            lines: %{queryable: :lines, owner_key: :id, related_key: :order_id},
            team: %{queryable: :team, owner_key: :team_id, related_key: :id}
          }
        },
        schemas: %{
          lines: %{primary_key: :id, columns: %{cost: %{type: :decimal}}},
          team: %{primary_key: :id, columns: %{budget: %{type: :decimal}}}
        },
        ratio_measures: %{
          share: %{
            label: "Share",
            numerator: %{field: "cost", function: :sum},
            denominator: %{field: "team.budget", function: :sum}
          }
        }
      }

      assert Selecto.RatioMeasures.errors(domain) == []

      for association <- [
            %{queryable: :lines, owner_key: :id, related_key: :order_id},
            %{queryable: :lines, owner_key: :id, related_key: :id, type: :has_many},
            %{queryable: :lines, owner_key: :id, related_key: :id, join_through: "order_lines"}
          ] do
        invalid =
          domain
          |> put_in([:source, :associations, :lines], association)
          |> put_in([:ratio_measures, :share, :numerator, :field], "lines.cost")

        refute Selecto.RatioMeasures.errors(invalid) == []
      end

      to_one =
        domain
        |> put_in([:source, :associations, :lines, :type], :has_one)
        |> put_in([:ratio_measures, :share, :numerator, :field], "lines.cost")

      assert Selecto.RatioMeasures.errors(to_one) == []
    end
  end

  describe "aggregates off the fan-out's own path" do
    test "a to-one sibling's measure repeats with an unrelated many join" do
      error =
        query()
        |> Selecto.join(:items)
        |> Selecto.select({:sum, "team.total"})
        |> refused(:sum, :items)

      assert error.details.field == "team.total"
    end

    test "a sibling fact is refused in both directions and allowed alone" do
      build = fn selector, filter ->
        query(:strict, chasm_domain()) |> Selecto.select(selector) |> Selecto.filter(filter)
      end

      build.({:sum, "items.quantity"}, {"payments.cents", 5}) |> refused(:sum, :payments)
      build.({:avg, "payments.cents"}, {"items.quantity", 2}) |> refused(:avg, :items)

      {sql, [2]} = Selecto.to_sql(build.({:sum, "items.quantity"}, {"items.quantity", 2}))
      assert sql =~ "join items"
      refute sql =~ "join payments"
    end

    test "a nested many join is on its own children's path only" do
      # members hangs below team: its rows repeat team and root, not itself.
      assert :ok = guard(query(), %{selected: [{:sum, "team.members.id"}]}, [:team, :members])

      guard_refused(query(), %{selected: [{:sum, "team.total"}]}, :sum, :members, [
        :team,
        :members
      ])

      guard_refused(
        query(:strict, chasm_domain()),
        %{selected: [{:sum, "items.quantity"}]},
        :sum,
        :payments,
        [:items, :payments]
      )
    end
  end

  describe "selector shapes that reach the same aggregate" do
    test "atom case does not hide SUM or AVG" do
      for {selector, aggregate} <- [
            {{:SUM, "total"}, :sum},
            {{:Avg, "total"}, :avg},
            {{:SUM, "total", [{"id", {:gt, 0}}]}, :sum},
            {{:field, {:AVG, "total"}, "average"}, :avg}
          ] do
        error = guard_refused(query(), %{selected: [selector]}, aggregate, :items)
        assert error.details.field == "total"
      end

      assert :ok = guard(query(), %{selected: [{:SUM, "items.quantity"}, {:MAX, "total"}]})
    end

    test "a custom column defined as an aggregate is followed" do
      base = query()

      custom = %{
        "total_sum" => %{name: "Total sum", select: {:sum, "total"}},
        "item_quantity" => %{name: "Items", select: {:sum, "items.quantity"}},
        "loop_a" => %{name: "A", select: {:coalesce, ["loop_b"]}},
        "loop_b" => %{name: "B", select: {:coalesce, ["loop_a"]}}
      }

      query = %{base | domain: Map.put(base.domain, :custom_columns, custom)}

      for selected <- [["total_sum"], [:total_sum], [{:field, "total_sum", "t"}]] do
        error = guard_refused(query, %{selected: selected}, :sum, :items)
        assert error.details.field == "total"
      end

      guard_refused(query, %{selected: ["id"], order_by: [{"total_sum", :desc}]}, :sum, :items)

      assert :ok = guard(query, %{selected: ["item_quantity"]})
      # Definitions that name each other end instead of recursing forever.
      assert :ok = guard(query, %{selected: ["loop_a", {:max, "loop_b"}]})
      guard_refused(query, %{selected: [{:sum, "loop_a"}]}, :sum, :items)
    end

    test "a CASE specification inside an aggregate is inspected" do
      searched = fn field ->
        %CaseSpec{
          type: :searched,
          when_clauses: [{[{field, {:>, 100}}], 1}],
          else_clause: 0,
          validated: true
        }
      end

      simple = %CaseSpec{
        type: :simple,
        column: "team.name",
        when_clauses: [{"Core", 1}],
        else_clause: 0,
        validated: true
      }

      for {selector, field} <- [
            {{:sum, {:case, searched.("total")}}, "total"},
            {{:avg, {:case_when, searched.("total")}}, "total"},
            {{:sum, {:case, simple}}, "team.name"},
            {{:sum, {:case, [{{"total", {:gt, 100}}, {:literal, 1}}], {:literal, 0}}}, "total"}
          ] do
        aggregate = elem(selector, 0)
        error = guard_refused(query(), %{selected: [selector]}, aggregate, :items)
        assert error.details.field == field
      end

      assert :ok = guard(query(), %{selected: [{:sum, {:case, searched.("items.quantity")}}]})
    end

    test "a JSON path is owned by the column it starts from" do
      query = query(:strict, chasm_domain())

      error = guard_refused(query, %{selected: [{:sum, "meta.amount"}]}, :sum, :items)
      assert error.details.field == "meta.amount"
      assert error.message =~ "SUM(meta.amount)"

      # Without an active fan-out there is nothing to refuse.
      assert :ok = guard(query, %{selected: [{:sum, "meta.amount"}]}, [:team])
    end

    test "an operand with no known owner fails closed" do
      for operand <- ["mystery.amount", :"mystery.amount", {:raw_sql, "o.total * 2"}] do
        error = guard_refused(query(), %{selected: [{:sum, operand}]}, :sum, :items)
        assert error.details.field == operand
        assert error.message =~ "no known owner"
        assert error.message =~ "Selecto.subselect/2"
      end

      # Keywords, literals and expression tags are not operands.
      assert :ok =
               guard(query(), %{
                 selected: [
                   {:func, :sum, ["DISTINCT", "items.quantity"]},
                   {:sum, {:coalesce, ["items.quantity", {:literal, 0}]}},
                   {:sum, {:literal, 1}}
                 ]
               })
    end

    test "window functions read the same repeated rows" do
      window = fn function, arguments ->
        %Selecto.Window.Spec{function: function, arguments: arguments, alias: "w"}
      end

      for {function, aggregate} <- [{:sum, :sum}, {:avg, :avg}, {:SUM, :sum}] do
        error =
          guard_refused(
            query(),
            %{selected: ["items.quantity"], window_functions: [window.(function, ["total"])]},
            aggregate,
            :items
          )

        assert error.details.field == "total"
      end

      guard_refused(
        query(),
        %{selected: [{:window, "SUM", ["team.total"], []}]},
        :sum,
        :items
      )

      assert :ok =
               guard(query(), %{
                 selected: ["items.quantity"],
                 window_functions: [
                   window.(:sum, ["items.quantity"]),
                   window.(:row_number, []),
                   window.(:max, ["total"])
                 ]
               })

      # No fan-out join, no refusal.
      assert :ok = guard(query(), %{window_functions: [window.(:sum, ["total"])]}, [:team])
    end
  end

  test "the refusal code has a registered atom identity" do
    assert :fanout_aggregate_refused in Selecto.Error.known_codes()
    assert Selecto.Error.normalize_code("fanout_aggregate_refused") == :fanout_aggregate_refused
  end
end
