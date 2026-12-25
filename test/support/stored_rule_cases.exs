defmodule SelectoTest.StoredRuleCases do
  @moduledoc false
  # A data rule holds for the row as it is stored, also when it reads a field that the
  # write does not give. Here `quantity > 0` holds while `note` is "open", which is the
  # default of the database. The tests of an adapter load this file and give the database.

  @columns "tenant_id INTEGER, quantity INTEGER DEFAULT 5, note VARCHAR(20) DEFAULT 'open'"
  @tenant [tenant: %{tenant_id: 7, tenant_field: :tenant_id}]

  # `reads: true` is for an adapter that reads the stored row in the transaction of the
  # write. `without: [:graphs]` is for one that writes no graphs.
  defmacro __using__(opts) do
    quote do
      @reads Keyword.fetch!(unquote(opts), :reads)
      @without unquote(opts)[:without] || []
      alias SelectoTest.StoredRuleCases, as: RuleCases

      for {name, needs, _rule, _write, _answer, _stored} <- RuleCases.cases(@reads),
          needs not in @without do
        @name name
        test "a rule reads the stored row: #{name}", %{db: db} do
          {_, _, rule, write, answer, stored} = List.keyfind(RuleCases.cases(@reads), @name, 0)
          RuleCases.fill(db)
          result = RuleCases.run(db, rule, write)
          assert {answer, Enum.sort(stored)} == {RuleCases.answer(result), RuleCases.contents(db)}
        end
      end

      for {name, _rule, _write, _answer, _stored} <- RuleCases.reach_cases(@reads) do
        @name name
        test "a rule stops only what can change a value that it reads: #{name}", %{db: db} do
          {_, rule, write, answer, stored} =
            List.keyfind(RuleCases.reach_cases(@reads), @name, 0)

          RuleCases.fill(db)
          RuleCases.refer(db)
          result = RuleCases.run(db, rule, write)
          assert {answer, Enum.sort(stored)} == {RuleCases.answer(result), RuleCases.contents(db)}
          assert RuleCases.seen(db, write) == (answer == :ok)
        end
      end
    end
  end

  # A computed column is no part of the stored row. Beside a rule it changes nothing, and
  # a required rule that reads it cannot be judged.
  @computed %{
    count: %{
      type: :integer,
      computed: %{
        kind: :association_aggregate,
        association: :lines,
        function: :count,
        field: :id
      }
    },
    expression: %{
      type: :integer,
      computed: %{kind: "expression", expression: ["field", "quantity"]}
    },
    condition: %{
      type: :boolean,
      computed: %{kind: "predicate", expression: ["eq", "quantity", 5]}
    }
  }

  # The rows as "table id quantity note".
  @order "o 1 5 open"
  @line "l 10 5 open"
  @other "l 20 -5 open"
  @before [@order, @line, @other]

  # {name, what it needs, the rule, the write, the answer, the rows after it}
  def cases(reads) do
    judged = if reads, do: :data_rule_failed, else: :required_data_rule_pending
    pending = :required_data_rule_pending
    {kept, after_kept} = kept(reads)

    [
      {"an insert that leaves out the condition's field", nil, {:orders, :insert},
       insert(%{quantity: -1}), pending, @before},
      {"an insert that leaves out the rule's field", nil, {:orders, :insert},
       insert(%{note: "open"}), pending, @before},
      {"an insert that breaks the rule", nil, {:orders, :insert},
       insert(%{quantity: -1, note: "open"}), :data_rule_failed, @before},
      {"an insert outside the condition", nil, {:orders, :insert},
       insert(%{quantity: -1, note: "closed"}), :ok, ["o 2 -1 closed" | @before]},
      {"an insert that gives null", nil, {:orders, :insert}, insert(%{quantity: -1, note: nil}),
       :ok, ["o 2 -1 " | @before]},
      {"an insert under a rule for updates", nil, {:orders, :update}, insert(%{quantity: -1}),
       :ok, ["o 2 -1 open" | @before]},
      {"an update that leaves out the condition's field", nil, {:orders, :update},
       update(%{quantity: -1}), judged, @before},
      {"an update that breaks the rule", nil, {:orders, :update},
       update(%{quantity: -1, note: "open"}), judged, @before},
      {"an update that keeps the rule", nil, {:orders, :update},
       update(%{quantity: 6, note: "open"}), kept, after_kept},
      {"a nested insert that leaves out the condition's field", :graphs, {:lines, :insert},
       lines(%{create: [%{id: 11, quantity: -1}]}), pending, @before},
      {"a nested insert that breaks the rule", :graphs, {:lines, :insert},
       lines(%{create: [%{id: 11, quantity: -1, note: "open"}]}), :data_rule_failed, @before},
      {"a nested insert that keeps the rule", :graphs, {:lines, :insert},
       lines(%{create: [%{id: 11, quantity: 1, note: "open"}]}), :ok, ["l 11 1 open" | @before]},
      {"a nested update that leaves out the condition's field", :graphs, {:lines, :update},
       lines(%{update: [%{id: 10, quantity: -1}]}), judged, @before},
      {"a nested update that breaks the rule", :graphs, {:lines, :update},
       lines(%{update: [%{id: 10, quantity: -1, note: "open"}]}), :data_rule_failed, @before},
      {"a nested update that keeps the rule", :graphs, {:lines, :update},
       lines(%{update: [%{id: 10, quantity: 1, note: "open"}]}), :ok,
       [@order, "l 10 1 open", @other]},
      {"a nested update under a rule for inserts", :graphs, {:lines, :insert},
       lines(%{update: [%{id: 10, quantity: -1}]}), :ok, [@order, "l 10 -1 open", @other]},
      {"a sync that deletes under a rule for deletes", :graphs, {:lines, :delete}, {:sync, []},
       pending, @before},
      {"a sync that deletes under an advisory rule for deletes", :graphs,
       {:lines, :delete, :advisory}, {:sync, []}, :ok, [@order, @other]},
      {"a sync that deletes under a rule for updates", :graphs, {:lines, :update}, {:sync, []},
       :ok, [@order, @other]}
    ] ++
      Enum.flat_map(Map.keys(@computed), &computed_cases(&1, judged, reads)) ++
      if(reads,
        do: [],
        else: [
          {"an insert under an advisory rule", nil, {:orders, :insert, :advisory},
           insert(%{quantity: -1}), :ok, ["o 2 -1 open" | @before]},
          {"a nested update under an advisory rule", :graphs, {:lines, :update, :advisory},
           lines(%{update: [%{id: 10, quantity: -1}]}), :ok, [@order, "l 10 -1 open", @other]}
        ]
      )
  end

  # A write that sets a timestamp beside the rule's column, in a table that foreign keys
  # with ON DELETE CASCADE and ON UPDATE CASCADE reference.
  def reach_cases(reads) do
    judged = if reads, do: :data_rule_failed, else: :required_data_rule_pending
    {kept, after_kept} = kept(reads)
    at = ~U[2026-12-25 10:11:12Z]
    insert = {:orders, :insert, :required, :seen}
    update = {:orders, :update, :required, :seen}

    [
      {"an insert that keeps the rule", insert, insert(%{quantity: 6, note: "open", seen_at: at}),
       :ok, ["o 2 6 open" | @before]},
      {"an insert that breaks the rule", insert,
       insert(%{quantity: -1, note: "open", seen_at: at}), :data_rule_failed, @before},
      {"an update that keeps the rule", update, update(%{quantity: 6, note: "open", seen_at: at}),
       kept, after_kept},
      {"an update that breaks the rule", update, update(%{quantity: -1, seen_at: at}), judged,
       @before}
    ]
  end

  # DuckDB has no such foreign keys.
  def refer(db) do
    if db.adapter.name() != :duckdb do
      sql(db, """
      CREATE TABLE sr_notes (id INTEGER PRIMARY KEY, order_id INTEGER,
        FOREIGN KEY (order_id) REFERENCES sr_orders(id) ON DELETE CASCADE ON UPDATE CASCADE)
      """)

      sql(db, "INSERT INTO sr_notes VALUES (30, 1)")
    end
  end

  def seen(db, {operation, _values}) do
    id = if operation == :insert, do: 2, else: 1
    sql(db, "SELECT id FROM sr_orders WHERE id = #{id} AND seen_at IS NOT NULL") != []
  end

  # An adapter that does not read the stored row refuses each update under a rule.
  defp kept(true), do: {:ok, ["o 1 6 open", @line, @other]}
  defp kept(false), do: {:required_data_rule_pending, @before}

  defp computed_cases(kind, judged, reads) do
    pending = :required_data_rule_pending
    update = {:orders, :update, :required, kind}
    insert = {:orders, :insert, :required, kind}
    broken = %{quantity: -1, note: "open"}
    keeps = %{quantity: 6, note: "open"}
    {kept, after_kept} = kept(reads)

    [
      {"an update that breaks the rule beside a computed #{kind}", nil, update, update(broken),
       judged, @before},
      {"an update that keeps the rule beside a computed #{kind}", nil, update, update(keeps),
       kept, after_kept},
      {"an update that leaves out the condition's field beside a computed #{kind}", nil, update,
       update(%{quantity: -1}), judged, @before},
      {"an insert that breaks the rule beside a computed #{kind}", nil, insert, insert(broken),
       :data_rule_failed, @before},
      {"an insert that keeps the rule beside a computed #{kind}", nil, insert, insert(keeps), :ok,
       ["o 2 6 open" | @before]},
      {"an update under a rule that reads a computed #{kind}", nil, reads(update), update(keeps),
       pending, @before},
      {"an insert under a rule that reads a computed #{kind}", nil, reads(insert), insert(keeps),
       pending, @before}
    ] ++ if(reads, do: computed_graph_cases(kind), else: [])
  end

  # The lines have the computed column too, but for the count, which counts them.
  defp computed_graph_cases(kind) do
    rule = {:lines, :update, :required, kind}

    [
      {"a nested update that keeps the rule beside a computed #{kind}", :graphs, rule,
       lines(%{update: [%{id: 10, quantity: 1}]}), :ok, [@order, "l 10 1 open", @other]},
      {"a nested update that breaks the rule beside a computed #{kind}", :graphs, rule,
       lines(%{update: [%{id: 10, quantity: -1}]}), :data_rule_failed, @before}
    ] ++
      if(kind == :count,
        do: [],
        else: [
          {"a nested update under a rule that reads a computed #{kind}", :graphs, reads(rule),
           lines(%{update: [%{id: 10, quantity: 1}]}), :required_data_rule_pending, @before}
        ]
      )
  end

  defp reads(rule), do: Tuple.insert_at(rule, tuple_size(rule), :reads)

  defp insert(values), do: {:insert, Map.merge(%{id: 2, tenant_id: 7}, values)}
  defp update(values), do: {:update, values}
  defp lines(changes), do: {:lines, changes}

  def fill(db) do
    sql(db, "DROP TABLE IF EXISTS sr_notes")

    for {table, columns, rows} <- [
          {"sr_orders", "id INTEGER PRIMARY KEY, #{@columns}, seen_at #{instant(db)}",
           ["1, 7, 5, 'open', NULL"]},
          {"sr_lines", "id INTEGER PRIMARY KEY, order_id INTEGER, #{@columns}",
           ["10, 1, 7, 5, 'open'", "20, 1, 8, -5, 'open'"]}
        ] do
      sql(db, "DROP TABLE IF EXISTS #{table}")
      sql(db, "CREATE TABLE #{table} (#{columns})")
      for row <- rows, do: sql(db, "INSERT INTO #{table} VALUES (#{row})")
    end
  end

  defp instant(db) do
    case db.adapter.name() do
      :sqlite -> "TEXT"
      name when name in [:mysql, :mariadb] -> "DATETIME NULL"
      _ -> "TIMESTAMP WITH TIME ZONE"
    end
  end

  def contents(db) do
    for {table, short} <- [{"sr_orders", "o"}, {"sr_lines", "l"}],
        [id, quantity, note] <- sql(db, "SELECT id, quantity, note FROM #{table}") do
      "#{short} #{id} #{quantity} #{note}"
    end
    |> Enum.sort()
  end

  def answer({:ok, _}), do: :ok
  def answer({:error, %{details: %{code: code}}}), do: code
  def answer(other), do: other

  def run(db, rule, write) do
    domain = domain(rule, match?({:sync, _}, write))

    engine =
      domain
      |> Selecto.configure!(db.connection, adapter: db.adapter)
      |> Selecto.Tenant.with_tenant(@tenant[:tenant])

    domain |> SelectoUpdato.new(@tenant) |> operation(write) |> SelectoUpdato.execute(engine)
  end

  defp operation(new, {:insert, values}), do: SelectoUpdato.insert(new, values)

  defp operation(new, {:update, values}),
    do: new |> SelectoUpdato.filter({:id, 1}) |> SelectoUpdato.update(values)

  defp operation(new, {kind, lines}) when kind in [:lines, :sync],
    do: operation(new, {:update, %{note: "open", lines: lines}})

  defp domain(rule, sync?) do
    lines =
      table(
        "sr_lines",
        Map.put(line_computed(rule), :order_id, %{type: :integer}),
        rule(:lines, rule),
        %{}
      )

    table("sr_orders", computed(rule), rule(:orders, rule), %{
      lines: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update, :delete],
        domain: lines,
        child_key: :order_id,
        parent_key: :id,
        identity_fields: [:id],
        strategy: :sync,
        delete_missing: sync?
      }
    })
    |> with_lines(lines)
  end

  defp computed(rule) when tuple_size(rule) < 4, do: %{}
  defp computed({_, _, _, :seen}), do: %{seen_at: %{type: :utc_datetime}}

  defp computed(rule) do
    kind = elem(rule, 3)
    %{if(kind == :expression, do: "calc", else: :calc) => @computed[kind]}
  end

  defp line_computed(rule) do
    if elem(rule, 0) == :lines and tuple_size(rule) > 3 and elem(rule, 3) != :count,
      do: computed(rule),
      else: %{}
  end

  defp with_lines(domain, lines) do
    association = %{
      field: :lines,
      queryable: :lines,
      owner_key: :id,
      related_key: :order_id,
      cardinality: :many
    }

    domain
    |> put_in([:source, :associations], %{lines: association})
    |> Map.put(:schemas, %{lines: lines.source})
    |> Map.put(:joins, %{lines: %{type: :left, name: "lines"}})
  end

  defp rule(table, {table, operation}), do: rule(table, {table, operation, :required})

  defp rule(table, {table, operation, enforcement, _computed}),
    do: rule(table, {table, operation, enforcement})

  defp rule(table, {table, operation, enforcement, computed, :reads}) do
    value = if computed == :condition, do: true, else: 1

    put_in(
      rule(table, {table, operation, enforcement}),
      [:bindings, :positive, :condition],
      %{op: "path.test", path: ["calc"], test: %{op: "value.eq", value: value}}
    )
  end

  defp rule(table, {table, operation, enforcement}) do
    %{
      schema: "selecto.data_rules.v1",
      definitions: %{positive: %{version: 1, test: %{op: "number.gt", bound: "0"}}},
      normalizers: %{},
      bindings: %{
        positive: %{
          subject: %{scope: "candidate", path: ["quantity"]},
          operations: [operation],
          enforcement: enforcement,
          rule: %{id: "positive", version: 1},
          condition: %{op: "path.test", path: ["note"], test: %{op: "value.eq", value: "open"}}
        }
      }
    }
  end

  defp rule(_table, _rule), do: nil

  defp table(name, extra, rules, relationships) do
    columns =
      Map.merge(extra, %{
        id: %{type: :integer},
        tenant_id: %{type: :integer},
        quantity: %{type: :integer},
        note: %{type: :string}
      })

    domain = %{
      name: name,
      schemas: %{},
      joins: %{},
      source: %{
        source_table: name,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      writes: %{
        operations: Map.new([:insert, :update, :delete], &{&1, %{enabled: true}}),
        scope: %{tenant: %{field: :tenant_id, required: true}},
        fields:
          for {field, _} <- columns, field not in [:calc, "calc"], into: %{} do
            {field, %{insertable: true, updatable: field not in [:id, :tenant_id]}}
          end,
        relationships: relationships
      }
    }

    if rules, do: Map.put(domain, :rules, rules), else: domain
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = db.adapter.execute(db.connection, statement, [], [])
    rows
  end
end
