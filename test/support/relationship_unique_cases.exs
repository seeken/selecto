defmodule SelectoTest.RelationshipUniqueCases do
  @moduledoc false
  # `unique_by` on a relationship: what the collection of a parent would hold after
  # the write decides, stored rows that the write does not name included. The
  # tests of an adapter load this file and give the database.

  @columns [name: :string, amount: :integer, price: :decimal, on_day: :date]
  @columns @columns ++ [at: :utc_datetime, open: :boolean, kind: :string, key: :uuid]

  # `pending`: the names of cases that the adapter cannot decide, and refuses.
  defmacro __using__(opts) do
    quote do
      @pending Keyword.get(unquote(opts), :pending, [])
      alias SelectoTest.RelationshipUniqueCases, as: Cases

      for {label, unique, write, expected} <- Cases.cases() do
        @case {unique, write, if(label in @pending, do: :pending, else: expected)}
        test label, %{db: db} do
          {unique, write, expected} = @case
          Cases.fill(db)
          before = Cases.stored(db)
          result = Cases.run(db, unique, write)

          case expected do
            :ok ->
              assert {:ok, _result} = result
              refute Cases.stored(db) == before

            {:ok, names} ->
              assert {:ok, _result} = result
              assert Cases.names(db) == names

            :refused ->
              assert {:error, %{type: :invalid_graph, message: message}} = result
              assert message == "Final collection violates unique_by"
              assert Cases.stored(db) == before

            :pending ->
              assert {:error, %{code: :required_data_rule_pending}} = result
              assert Cases.stored(db) == before
          end
        end
      end
    end
  end

  # {name, groups, {operation, spelling of the collection}, outcome}
  def cases do
    name = [[:name]]
    pair = [[:kind, :amount]]

    [
      {"an insert of different names", name, {:insert, [%{name: "a"}, %{name: "b"}]}, :ok},
      {"an insert of one name twice", name, {:insert, [%{name: "a"}, %{name: "a"}]}, :refused},
      {"an insert with a name of another parent", name, {:insert, [%{name: "a"}]}, :ok},
      {"new names below a parent whose key the database gives", [[:order_id, :name]],
       {:generated, [%{name: "a"}, %{name: "b"}]}, :ok},
      {"one name twice below a parent whose key the database gives", [[:order_id, :name]],
       {:generated, [%{name: "a"}, %{name: "a"}]}, :refused},
      {"an insert of an upsert twice", name, {:upsert_new, [%{name: "a"}, %{name: "a"}]},
       :refused},
      {"an added row with a stored name", name, {:update, %{create: [%{name: "c"}]}}, :refused},
      {"an added row with a new name", name, {:update, %{create: [%{name: "d"}]}},
       {:ok, ~w(a b c d)}},
      {"an appended row with a stored name", name, {:append, [%{name: "c"}]}, :refused},
      {"an appended row with a new name", name, {:append, [%{name: "d"}]}, {:ok, ~w(a b c d)}},
      {"a rename to a stored name", name, {:update, %{update: [%{id: 1, name: "c"}]}}, :refused},
      {"a rename to a new name", name, {:update, %{update: [%{id: 1, name: "d"}]}},
       {:ok, ~w(d b c)}},
      {"a swap of two names", name,
       {:update, %{update: [%{id: 1, name: "b"}, %{id: 2, name: "a"}]}}, {:ok, ~w(b a c)}},
      {"half a swap", name, {:update, %{update: [%{id: 1, name: "b"}]}}, :refused},
      {"a name that a deleted row gives up", name,
       {:update, %{delete: [%{id: 3}], update: [%{id: 1, name: "c"}]}}, {:ok, ~w(c b)}},
      {"a new row with the name of a deleted one", name,
       {:update, %{delete: [%{id: 3}], create: [%{name: "c"}]}}, :ok},
      {"a new row with the name that another gives up", name,
       {:update, %{update: [%{id: 1, name: "d"}], create: [%{name: "a"}]}}, {:ok, ~w(d b c a)}},
      {"a changed row that keeps its name", name, {:update, %{update: [%{id: 1, amount: 9}]}},
       :ok},
      {"a nested upsert to a stored name", name, {:update, %{upsert: [%{id: 1, name: "c"}]}},
       :refused},
      {"a nested upsert of a new row with a stored name", name,
       {:update, %{upsert: [%{id: 50, name: "c"}]}}, :refused},
      {"a set that swaps two names", name,
       {:sync, [%{id: 1, name: "b"}, %{id: 2, name: "a"}, %{id: 3, name: "c"}]},
       {:ok, ~w(b a c)}},
      {"a set with one name twice", name, {:sync, [%{id: 1, name: "b"}, %{id: 2, name: "b"}]},
       :refused},
      {"a set that takes the name of a row it drops", name, {:sync, [%{id: 1, name: "c"}]},
       {:ok, ~w(c)}},
      {"a set of a new row with the name of a dropped one", name, {:sync, [%{name: "c"}]}, :ok},
      {"a set of a stored row and a new one with the name of a dropped one", name,
       {:sync, [%{id: 1, amount: 4}, %{name: "c"}]}, :ok},
      {"a set of a stored and a new row of one name", name,
       {:sync, [%{id: 1, amount: 4}, %{name: "a"}]}, :refused},
      {"a set of new rows of one name", name, {:sync, [%{name: "x"}, %{name: "x"}]}, :refused},
      {"a set of upserts of one name", name,
       {:sync,
        [
          %{"$operation" => "upsert", "values" => %{"id" => 1, "name" => "z"}},
          %{"$operation" => "upsert", "values" => %{"id" => 60, "name" => "z"}}
        ]}, :refused},
      {"a set that keeps the others, with one of their names", name,
       {:keep, [%{id: 1, name: "c"}]}, :refused},
      {"a set that keeps the others, with a new row of their name", name, {:keep, [%{name: "c"}]},
       :refused},
      {"a set that keeps the others", name, {:keep, [%{id: 1, name: "d"}]}, {:ok, ~w(d b c)}},
      {"an upsert of the stored parent with a stored name", name,
       {:upsert, %{create: [%{name: "c"}]}}, :refused},
      {"an upsert of the stored parent with a new name", name,
       {:upsert, %{create: [%{name: "d"}]}}, {:ok, ~w(a b c d)}},
      {"both fields of a pair", pair, {:update, %{create: [%{name: "x", kind: "k", amount: 2}]}},
       :refused},
      {"one field of a pair", pair, {:update, %{create: [%{name: "x", kind: "k", amount: 8}]}},
       :ok},
      {"a changed field completes a pair", pair, {:update, %{update: [%{id: 1, amount: 2}]}},
       :refused},
      {"two groups, the second broken", [[:name], [:kind, :amount]],
       {:update, %{create: [%{name: "x", kind: "k", amount: 2}]}}, :refused},
      {"a stored boolean", [[:open]], {:update, %{update: [%{id: 1, open: false}]}}, :refused},
      {"two empty values", [[:open]], {:update, %{update: [%{id: 1, open: nil}]}}, :refused},
      {"a stored name in a line's part", name, {:parts, %{create: [%{name: "p"}]}}, :refused},
      {"a new name in a line's part", name, {:parts, %{create: [%{name: "q"}]}}, :ok},
      {"a swap in a line's parts", name,
       {:parts, %{update: [%{id: 1, name: "o"}, %{id: 2, name: "p"}]}}, :ok}
    ] ++ typed()
  end

  # A stored value and the same one as a caller gives it.
  defp typed do
    for {field, same, other} <- [
          {:amount, 2, 8},
          {:price, Decimal.new("2.50"), Decimal.new("2.51")},
          {:price, "2.5", "2.51"},
          {:price, 2.5, 2.75},
          {:on_day, ~D[2026-01-02], ~D[2026-01-08]},
          {:on_day, "2026-01-02", "2026-01-08"},
          {:at, ~U[2026-01-02 12:00:00Z], ~U[2026-01-02 12:00:01Z]},
          {:at, "2026-01-02T12:00:00Z", "2026-01-02T12:00:01Z"},
          {:at, "2026-01-02T13:00:00+01:00", "2026-01-02T12:00:00+01:00"},
          {:key, "0B0EB0B4-5C27-4B3C-8B4C-2C0C9A6F0002", "0b0eb0b4-5c27-4b3c-8b4c-2c0c9a6f0009"}
        ],
        {way, write} <- [
          added: &{:update, %{create: [Map.put(%{name: "x"}, &1, &2)]}},
          changed: &{:update, %{update: [Map.put(%{id: 1}, &1, &2)]}},
          kept: &{:keep, [Map.put(%{id: 1}, &1, &2)]}
        ],
        {word, value, outcome} <- [{"stored", same, :refused}, {"new", other, :ok}] do
      {"#{way}: a #{word} #{field}, given as #{inspect(value)}", [[field]], write.(field, value),
       outcome}
    end
  end

  def create_tables(db, key) do
    sql(db, "CREATE TABLE orders (id #{key}, tenant_id INTEGER, note TEXT)")

    sql(
      db,
      "CREATE TABLE lines (id #{key}, order_id INTEGER REFERENCES orders(id), name TEXT, " <>
        "amount INTEGER, price NUMERIC(10,2), on_day DATE, at TIMESTAMPTZ, open BOOLEAN, kind TEXT, key UUID)"
    )

    sql(db, "CREATE TABLE parts (id #{key}, line_id INTEGER REFERENCES lines(id), name TEXT)")
  end

  # Line 2 has the values that the typed cases give again; `d` is only in order 2.
  def fill(db) do
    for table <- ~w(parts lines orders), do: sql(db, "DELETE FROM #{table}")
    sql(db, "INSERT INTO orders VALUES (1, 7, 'old'), (2, 7, 'old')")

    sql(db, """
    INSERT INTO lines VALUES
      (1, 1, 'a', 1, 1.5, '2026-01-01', '2026-01-01T12:00:00Z', TRUE, 'k', '0b0eb0b4-5c27-4b3c-8b4c-2c0c9a6f0001'),
      (2, 1, 'b', 2, 2.5, '2026-01-02', '2026-01-02T12:00:00Z', FALSE, 'k', '0b0eb0b4-5c27-4b3c-8b4c-2c0c9a6f0002'),
      (3, 1, 'c', 3, 3.5, '2026-01-03', '2026-01-03T12:00:00Z', NULL, 'l', '0b0eb0b4-5c27-4b3c-8b4c-2c0c9a6f0003'),
      (4, 2, 'd', 4, 4.5, '2026-01-04', '2026-01-04T12:00:00Z', TRUE, 'k', '0b0eb0b4-5c27-4b3c-8b4c-2c0c9a6f0004')
    """)

    sql(db, "INSERT INTO parts VALUES (1, 4, 'p'), (2, 4, 'o')")
    :ok
  end

  def stored(db),
    do: for(t <- ~w(orders lines parts), do: sql(db, "SELECT * FROM #{t} ORDER BY id"))

  def names(db),
    do: List.flatten(sql(db, "SELECT name FROM lines WHERE order_id = 1 ORDER BY id"))

  def run(db, unique, {way, collection}) do
    domain = orders(unique, way)
    collection = strings(collection)
    new = %{"id" => 5, "tenant_id" => 7, "note" => "new", "lines" => collection}
    changed = %{"note" => "new", "lines" => collection}
    start = SelectoUpdato.new(domain)

    write =
      case way do
        :insert ->
          SelectoUpdato.insert(start, new)

        :generated ->
          SelectoUpdato.insert(start, Map.delete(new, "id"))

        :upsert_new ->
          start |> SelectoUpdato.upsert(new) |> SelectoUpdato.conflict_target([:tenant_id, :id])

        :upsert ->
          start
          |> SelectoUpdato.upsert(%{new | "id" => 1})
          |> SelectoUpdato.conflict_target([:tenant_id, :id])

        :parts ->
          lines = %{"update" => [%{"id" => 4, "amount" => 9, "parts" => collection}]}

          start
          |> SelectoUpdato.update(%{changed | "lines" => lines})
          |> SelectoUpdato.filter({"id", 2})

        _update ->
          start |> SelectoUpdato.update(changed) |> first()
      end

    SelectoUpdato.execute(
      write,
      domain |> Selecto.configure!(db.connection, adapter: db.adapter) |> Selecto.with_tenant(7)
    )
  end

  defp first(write), do: SelectoUpdato.filter(write, {"id", 1})

  defp strings(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), strings(value)} end)

  defp strings(list) when is_list(list), do: Enum.map(list, &strings/1)
  defp strings(value), do: value

  defp orders(unique, way) do
    parts = domain("parts", line_id: :integer, name: :string)
    lines = domain("lines", [{:order_id, :integer} | @columns])

    {lines, unique} =
      if way == :parts,
        do: {related(lines, :parts, owned(parts, :line_id, unique, way)), nil},
        else: {lines, unique}

    "orders"
    |> domain(tenant_id: :integer, note: :string)
    |> put_in([:source, :tenant_field], :tenant_id)
    |> related(:lines, owned(lines, :order_id, unique, way))
  end

  defp related(domain, name, spec), do: put_in(domain, [:writes, :relationships], %{name => spec})

  defp owned(domain, key, unique, way) do
    modes =
      case way do
        :append -> [:append_only]
        way when way in [:insert, :generated, :upsert_new, :sync, :keep] -> [:full_set]
        _delta -> [:delta]
      end

    spec = %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete, :upsert],
      domain: domain,
      child_key: key,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: way == :sync,
      write: %{modes: modes}
    }

    if unique, do: Map.put(spec, :unique_by, unique), else: spec
  end

  defp domain(table, columns) do
    columns = [{:id, :integer} | columns]
    enabled = %{enabled: true}

    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: enabled,
          update: enabled,
          delete: enabled,
          upsert: %{enabled: true, conflict_targets: [[:tenant_id, :id], [:id]]}
        },
        fields:
          Map.new(columns, fn {name, _type} ->
            {name, %{insertable: true, updatable: name != :id}}
          end)
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = db.adapter.execute(db.connection, statement, [], [])
    rows
  end
end
