defmodule SelectoTest.OrOnTopCases do
  @moduledoc false
  # Whatever is added to a query or a write may only narrow it. Each condition here has
  # an OR on top whose second half also fits rows of tenant 8 or of another owner: put
  # beside the owner, the tenant or a guard without brackets, it would lift them. The
  # tests of an adapter load this file and give the database.

  alias Selecto.{Expr, Tenant}

  # Orders 1 and 2 are tenant 7's, 3 is tenant 8's. Line 4 of tenant 8 names an order of
  # tenant 7, and so does its link.
  @tables [
    {"or_orders", "id INTEGER PRIMARY KEY, tenant_id INTEGER, state VARCHAR(20)",
     ["1, 7, 'new'", "2, 7, 'open'", "3, 8, 'open'"]},
    {"or_lines",
     "id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id INTEGER, qty INTEGER, kind VARCHAR(20)",
     ["1, 1, 7, 1, 'a'", "2, 2, 7, 10, 'b'", "3, 3, 8, 100, 'b'", "4, 1, 8, 1000, 'b'"]},
    {"or_picks", "id INTEGER PRIMARY KEY, order_id INTEGER, line_id INTEGER, tenant_id INTEGER",
     ["1, 1, 1, 7", "2, 2, 2, 7", "3, 3, 3, 8", "4, 1, 4, 8"]}
  ]

  @any_line {:or, [{"qty", 10}, {"qty", 100}, {"qty", 1000}]}
  @any_order {:or, [{"id", 2}, {"id", 3}]}

  # `without` names what the adapter does not have: `:graphs`, `:aggregates` of associations.
  defmacro __using__(opts) do
    quote do
      @without unquote(opts)[:without] || []
      alias SelectoTest.OrOnTopCases, as: OrCases

      for {name, needs, _read, _limited, _host} <- OrCases.reads(), needs not in @without do
        @name name
        test "a read keeps its limits: #{name}", %{db: db} do
          OrCases.fill(db)
          {_name, _needs, read, limited, host} = List.keyfind(OrCases.reads(), @name, 0)
          engine = OrCases.engine(db)

          assert {7, limited} ==
                   {7, engine |> Selecto.with_tenant(7) |> read.() |> OrCases.rows()}

          if host, do: assert({:host, host} == {:host, engine |> read.() |> OrCases.rows()})
        end
      end

      for {name, needs, _write, _changed} <- OrCases.writes(), needs not in @without do
        @name name
        test "a write keeps its limits: #{name}", %{db: db} do
          {_name, _needs, write, changed} = List.keyfind(OrCases.writes(), @name, 0)
          OrCases.fill(db)
          before = OrCases.contents(db)
          result = db |> OrCases.engine() |> Selecto.with_tenant(7) |> write.()
          now = OrCases.contents(db)

          if changed == [],
            do: assert({:error, _error} = result),
            else: assert({:ok, _done} = result)

          assert {result, Enum.sort(changed)} ==
                   {result, Enum.sort((before -- now) ++ (now -- before))}
        end
      end
    end
  end

  # Each read, the rows of tenant 7, and those of host code without a tenant.
  def reads do
    [
      {"the `where` of an aggregate", :aggregates, &Selecto.select(&1, ["id", "direct"]),
       [[1, 1], [2, 10]], [[1, 1], [2, 10], [3, 100]]},
      {"the `where` of an aggregate through a join table", :aggregates,
       &Selecto.select(&1, ["id", "through"]), [[1, 1], [2, 10]], [[1, 1], [2, 10], [3, 100]]},
      {"a filter on aggregates", :aggregates, &ids(&1, {:or, [{"direct", 10}, {"direct", 100}]}),
       [[2]], [[2], [3]]},
      {"a filter", :rows, &ids(&1, @any_order), [[2]], [[2], [3]]},
      {"the negation of a filter", :rows, &ids(&1, {:not, {:or, [{"id", 1}, {"id", 9}]}}), [[2]],
       [[2], [3]]},
      {"a filter on joined rows", :rows,
       &ids(&1, {:or, [{"lines.qty", 10}, {"lines.qty", 100}, {"lines.qty", 1000}]}), [[2]],
       [[2], [3]]},
      {"a filter on related rows", :rows, &ids(&1, Expr.related_exists("lines", @any_line)),
       [[2]], [[2], [3]]},
      {"a filter on related rows through a join table", :rows,
       &ids(&1, Expr.related_exists("picked", @any_line)), [[2]], [[2], [3]]},
      {"SQL text of the host's", :rows,
       &ids(&1, {:raw_sql_filter, "selecto_root.id = 2 OR 1 = 1"}), [[1], [2]], [[1], [2], [3]]},
      {"a limit of the host's", :rows,
       &(&1 |> Tenant.host_filter(@any_order) |> Selecto.select(["id"])), [[2]], [[2], [3]]},
      {"a segment", :rows, &(&1 |> Selecto.apply_segment(:either) |> Selecto.select(["id"])),
       [[2]], [[2], [3]]},
      {"a filter of the domain's", :rows, &(&1 |> required(@any_order) |> Selecto.select(["id"])),
       [[2]], [[2], [3]]},
      {"a filter after a change of the start", :rows,
       &(&1 |> Selecto.retarget(:lines) |> Selecto.filter(@any_line) |> Selecto.select(["qty"])),
       [[10]], [[10], [100]]},
      {"a filter before a change of the start", :rows,
       &(&1 |> Selecto.filter(@any_order) |> Selecto.retarget(:lines) |> Selecto.select(["qty"])),
       [[10]], nil}
    ]
  end

  # Each write of tenant 7, and the rows that differ after it, before and after.
  def writes do
    held = [["or_orders", 2, 7, "open"], ["or_orders", 2, 7, "held"]]

    [
      {"an update by a filter", :rows, &update(&1, [@any_order]), held},
      {"a delete by a filter", :rows,
       &(&1
         |> Selecto.write()
         |> SelectoUpdato.filters([@any_order])
         |> SelectoUpdato.delete()
         |> run(&1)), [["or_orders", 2, 7, "open"]]},
      {"an update that finds only another tenant's row", :rows,
       &update(&1, [{:or, [{"id", 3}, {"id", 9}]}]), []},
      {"a guarding query", :rows,
       fn engine ->
         engine
         |> Selecto.write()
         |> SelectoUpdato.filters([{"id", 2}])
         |> SelectoUpdato.update(%{"state" => "held"})
         |> SelectoUpdato.enforce_query(Selecto.filter(engine, @any_order))
         |> run(engine)
       end, held},
      {"a guarding query, for another tenant's row", :rows,
       fn engine ->
         engine
         |> Selecto.write()
         |> SelectoUpdato.filters([{"id", 3}])
         |> SelectoUpdato.update(%{"state" => "held"})
         |> SelectoUpdato.enforce_query(Selecto.filter(engine, @any_order))
         |> run(engine)
       end, []},
      {"a limit of the host's", :rows,
       &(&1 |> Tenant.host_filter(@any_order) |> update([{"id", 2}])), held},
      {"a limit of the host's, for another tenant's row", :rows,
       &(&1 |> Tenant.host_filter(@any_order) |> update([{"id", 3}])), []},
      {"a limit of the host's, for a row outside it", :rows,
       &(&1 |> Tenant.host_filter(@any_order) |> update([{"id", 1}])), []},
      {"a filter of the domain's", :rows, &(&1 |> required(@any_order) |> update([{"id", 2}])),
       held},
      {"a filter of the domain's, for another tenant's row", :rows,
       &(&1 |> required(@any_order) |> update([{"id", 3}])), []},
      # The lines that the order does not name again go, but not tenant 8's.
      {"a list of all children", :graphs, &children(&1, 2, [{"id", 2}]),
       [["or_lines", 2, 2, 7, 10, "b"], ["or_lines", 2, 2, 7, 11, "b"]]},
      {"a list of all children by a filter", :graphs, &children(&1, 2, [@any_order]),
       [["or_lines", 2, 2, 7, 10, "b"], ["or_lines", 2, 2, 7, 11, "b"]]},
      {"another tenant's child of an own parent", :graphs, &children(&1, 4, [{"id", 1}]), []}
    ]
  end

  defp ids(engine, filter), do: engine |> Selecto.filter(filter) |> Selecto.select(["id"])

  defp required(engine, filter) do
    engine.domain
    |> Map.put(:required_filters, [filter])
    |> Selecto.configure!(engine.connection, adapter: engine.adapter)
    |> then(&if(engine.tenant, do: Selecto.with_tenant(&1, engine.tenant), else: &1))
  end

  defp update(engine, filters) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.filters(filters)
    |> SelectoUpdato.update(%{"state" => "held"})
    |> run(engine)
  end

  defp children(engine, line, filters) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.filters(filters)
    |> SelectoUpdato.anchor(%{"lines" => [%{"id" => line, "qty" => 11}]})
    |> run(engine)
  end

  defp run(operation, engine) do
    SelectoUpdato.execute(operation, engine)
  rescue
    error in [Selecto.Error, ArgumentError] -> {:error, error}
  end

  def fill(db) do
    for {table, columns, rows} <- @tables do
      sql(db, "DROP TABLE IF EXISTS #{table}")
      sql(db, "CREATE TABLE #{table} (#{columns})")
      sql(db, "INSERT INTO #{table} VALUES #{Enum.map_join(rows, ", ", &"(#{&1})")}")
    end
  end

  def contents(db) do
    for {table, _columns, _rows} <- @tables,
        row <- sql(db, "SELECT * FROM #{table} ORDER BY id"),
        do: [table | Enum.to_list(row)]
  end

  def rows(query) do
    {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)

    rows
    |> Enum.map(fn row -> Enum.map(row, &number/1) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The sum of integers is a decimal on some databases.
  defp number(%Decimal{} = value), do: Decimal.to_integer(value)
  defp number(value), do: value

  def engine(db), do: Selecto.configure!(domain(), db.connection, adapter: db.adapter)

  defp sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end

  defp domain do
    lines = %{
      queryable: :line,
      field: :lines,
      owner_key: :id,
      related_key: :order_id,
      cardinality: :many
    }

    through = %{table: "or_picks", owner_key: :order_id, related_key: :line_id}
    picked = Map.merge(lines, %{field: :picked, related_key: :id, through: through})
    line = relation("or_lines", order_id: :integer, qty: :integer, kind: :string)
    order = relation("or_orders", state: :string)
    computed = [direct: aggregate(:lines), through: aggregate(:picked)]

    order = %{
      order
      | fields: order.fields ++ Keyword.keys(computed),
        columns: Map.merge(order.columns, Map.new(computed)),
        associations: %{lines: lines, picked: picked}
    }

    child = %{
      name: "Lines",
      source: line,
      schemas: %{},
      joins: %{},
      writes: grants(line, %{})
    }

    %{
      name: "Orders",
      source: order,
      schemas: %{
        line: line,
        pick: relation("or_picks", order_id: :integer, line_id: :integer)
      },
      joins: %{lines: %{type: :left, name: "lines"}, picked: %{type: :left, name: "picked"}},
      query_library: %{segments: %{either: %{filters: [@any_order]}}},
      writes:
        grants(relation("or_orders", state: :string), %{
          lines: %{
            enabled: true,
            writable: true,
            cardinality: :many,
            ownership: :owned,
            strategy: :sync,
            delete_missing: true,
            allowed_ops: [:insert, :update, :delete],
            identity_fields: [:id],
            parent_key: :id,
            child_key: :order_id,
            domain: child
          }
        })
    }
  end

  defp grants(relation, relationships) do
    %{
      fields: Map.new(relation.fields, &{&1, %{insertable: true, updatable: true}}),
      operations: Map.new([:insert, :update, :delete], &{&1, %{enabled: true}}),
      relationships: relationships,
      scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}}
    }
  end

  defp aggregate(association) do
    computed = %{
      kind: :association_aggregate,
      association: association,
      function: :sum,
      field: :qty,
      where: ["or", [["eq", "kind", "a"], ["eq", "kind", "b"]]]
    }

    %{type: :integer, nullable: true, computed: computed}
  end

  defp relation(table, columns) do
    columns = [id: :integer, tenant_id: :integer] ++ columns

    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: %{}
    }
  end
end
