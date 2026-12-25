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
    end
  end

  # The rows as "table id quantity note".
  @order "o 1 5 open"
  @line "l 10 5 open"
  @other "l 20 -5 open"
  @before [@order, @line, @other]

  # {name, what it needs, the rule, the write, the answer, the rows after it}
  def cases(reads) do
    judged = if reads, do: :data_rule_failed, else: :required_data_rule_pending
    pending = :required_data_rule_pending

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

  defp insert(values), do: {:insert, Map.merge(%{id: 2, tenant_id: 7}, values)}
  defp update(values), do: {:update, values}
  defp lines(changes), do: {:lines, changes}

  def fill(db) do
    for {table, columns, rows} <- [
          {"sr_orders", "id INTEGER PRIMARY KEY, #{@columns}", ["1, 7, 5, 'open'"]},
          {"sr_lines", "id INTEGER PRIMARY KEY, order_id INTEGER, #{@columns}",
           ["10, 1, 7, 5, 'open'", "20, 1, 8, -5, 'open'"]}
        ] do
      sql(db, "DROP TABLE IF EXISTS #{table}")
      sql(db, "CREATE TABLE #{table} (#{columns})")
      for row <- rows, do: sql(db, "INSERT INTO #{table} VALUES (#{row})")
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
    lines = table("sr_lines", %{order_id: %{type: :integer}}, rule(:lines, rule), %{})

    table("sr_orders", %{}, rule(:orders, rule), %{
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
  end

  defp rule(table, {table, operation}), do: rule(table, {table, operation, :required})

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
          Map.new(columns, fn {field, _} ->
            {field, %{insertable: true, updatable: field not in [:id, :tenant_id]}}
          end),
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
