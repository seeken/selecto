defmodule SelectoTest.OwnTableParents do
  # Notes whose parent is a document or another note, by the parent's `kind`. An update
  # that changes `kind` changes what its own check reads.

  defmacro __using__(_opts) do
    quote do
      alias SelectoTest.OwnTableParents

      test "an update of notes is checked against the notes as it leaves them", %{db: db} do
        # The parents before their children, and after them.
        for ids <- [[1, 2, 3], [3, 2, 1]] do
          for {updated, outcome} <- [
                {ids, :stored},
                {tl(ids), :cardinality_mismatch},
                {[hd(ids)], :stored},
                {Enum.reverse(tl(ids)), :cardinality_mismatch}
              ] do
            before = OwnTableParents.fill(db, ids)
            result = OwnTableParents.update(db, updated)

            assert OwnTableParents.outcome(result) == outcome, inspect({ids, updated, result})

            assert OwnTableParents.notes(db) ==
                     if(outcome == :stored,
                       do: OwnTableParents.changed(before, updated),
                       else: before
                     )
          end
        end
      end

      test "an update that keeps what its check reads is checked as well", %{db: db} do
        OwnTableParents.fill(db, [1, 2, 3])

        assert OwnTableParents.update(db, [2, 3], %{"parent_kind" => "a"})
               |> OwnTableParents.outcome() == :stored

        assert OwnTableParents.update(db, [2, 3], %{"parent_kind" => "b"})
               |> OwnTableParents.outcome() == :cardinality_mismatch
      end
    end
  end

  def create_tables(db, text \\ "TEXT") do
    sql(db, "CREATE TABLE own_docs (id INTEGER PRIMARY KEY, tenant_id INTEGER, kind #{text})")

    sql(db, """
    CREATE TABLE own_notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER,
      parent_kind #{text}, kind #{text})
    """)
  end

  # Each note hangs on the one before it, the first one on itself.
  def fill(db, ids) do
    sql(db, "DELETE FROM own_docs")
    sql(db, "DELETE FROM own_notes")

    for {id, parent} <- Enum.zip(ids, [hd(ids) | ids]),
        do: sql(db, "INSERT INTO own_notes VALUES (#{id}, 7, #{parent}, 'a', 'a')")

    notes(db)
  end

  def notes(db), do: sql(db, "SELECT * FROM own_notes ORDER BY id")

  def changed(notes, ids) do
    Enum.map(notes, fn [id | _] = note ->
      if id in ids, do: Enum.take(note, 3) ++ ["b", "b"], else: note
    end)
  end

  def update(db, ids, set \\ %{"parent_kind" => "b", "kind" => "b"}) do
    engine =
      domain()
      |> Selecto.configure!(db.connection, adapter: db.adapter)
      |> Selecto.with_tenant(7)

    domain()
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(set)
    |> SelectoUpdato.filter({"id", :in, ids})
    |> SelectoUpdato.expected_cardinality({:exactly, length(ids)})
    |> SelectoUpdato.execute(engine)
  end

  def outcome({:ok, _result}), do: :stored
  def outcome({:error, %{type: type}}), do: type

  def domain do
    %{
      name: "Notes",
      source:
        relation("own_notes", ~w(id tenant_id parent_id parent_kind kind)a, %{
          note: parent(:notes),
          doc: parent(:docs)
        }),
      schemas: %{
        docs: relation("own_docs", ~w(id tenant_id kind)a, %{}),
        notes: relation("own_notes", ~w(id tenant_id parent_id parent_kind kind)a, %{})
      },
      joins: %{note: %{type: :left, name: "note"}, doc: %{type: :left, name: "doc"}},
      writes: %{
        operations: %{update: %{enabled: true, returning: :none, expected_cardinality: :many}},
        fields: %{
          parent_id: %{updatable: true},
          parent_kind: %{updatable: true},
          kind: %{updatable: true}
        },
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}}
      }
    }
  end

  defp parent(target) do
    %{
      queryable: target,
      field: target,
      owner_key: :parent_id,
      related_key: :id,
      cardinality: :one,
      conditions: [%{left: :parent_kind, op: :eq, right: :kind}]
    }
  end

  defp relation(table, fields, associations) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: fields,
      redact_fields: [],
      columns:
        Map.new(fields, fn field ->
          {field, %{type: if(field in [:parent_kind, :kind], do: :string, else: :integer)}}
        end),
      associations: associations
    }
  end

  def sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end
end
