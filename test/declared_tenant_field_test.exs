defmodule Selecto.DeclaredTenantFieldTest do
  @moduledoc """
  Reads are limited by the `tenant_field` of a table's definition. Where the write
  settings name a tenant column that a definition does not, the domain does not load.
  """
  use ExUnit.Case, async: true

  defmodule Extension do
    @moduledoc false
    def merge_domain(domain, _options),
      do: Map.put(domain, :writes, %{scope: %{tenant: %{field: :tenant_id}}})
  end

  alias Selecto.Domain
  alias Selecto.Expr
  alias SelectoDBSQLite.Adapter

  @tenant %{scope: %{tenant: %{field: :tenant_id}}}

  # What names the column, and the definition that has to declare it.
  @places [
    {"the write scope", [:writes, :scope, :tenant, :field], [:source]},
    {"a relationship", [:writes, :relationships, :notes, :tenant_field], [:schemas, :note]},
    {"the child's source", [:writes, :relationships, :notes, :domain, :source, :tenant_field],
     [:schemas, :note]},
    {"the child's write scope",
     [:writes, :relationships, :notes, :domain, :writes, :scope, :tenant, :field],
     [:schemas, :note]},
    {"a relationship below a child",
     [:writes, :relationships, :notes, :domain, :writes, :relationships, :marks, :tenant_field],
     [:schemas, :mark]},
    {"`write` on an association", [:source, :associations, :notes, :write, :tenant_field],
     [:schemas, :note]},
    {"`write` on a schema's association",
     [:schemas, :note, :associations, :marks, :write, :tenant_field], [:schemas, :mark]}
  ]

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE people (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER)",
          "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, person_id INTEGER)",
          "CREATE TABLE marks (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, note_id INTEGER)",
          "INSERT INTO people VALUES (1, 7, 1), (2, 8, 1)",
          "INSERT INTO notes VALUES (10, 7, 1, 1), (11, 8, 1, 1)",
          "INSERT INTO marks VALUES (20, 7, 1, 10), (21, 8, 1, 10)"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    %{connection: connection}
  end

  for {name, named, defined} <- @places do
    @named named
    @defined defined

    test "#{name} names a column that the table has to declare", %{connection: connection} do
      domain = name_in(@named)
      assert {:ok, _engine} = configure(domain, connection)

      for {change, words} <- [
            {&Map.delete(&1, :tenant_field), ~s(add "tenant_field": "tenant_id")},
            {&Map.put(&1, :tenant_field, false), ~s(add "tenant_field": "tenant_id")},
            {&Map.put(&1, :tenant_field, if(@defined != [:source], do: :site_id)),
             ~s(add "tenant_field": "tenant_id")},
            {fn table -> %{table | fields: table.fields -- [:tenant_id]} end,
             ~s(add the column "tenant_id")},
            {fn table -> %{table | columns: Map.delete(table.columns, :tenant_id)} end,
             ~s(add the column "tenant_id")}
          ] do
        wrong = update_in(domain, @defined, change)

        for options <- [[], [validate: false]] do
          assert {:error, %Selecto.Error{code: :invalid_tenant_field} = error} =
                   configure(wrong, connection, options)

          if options != [], do: assert(error.message =~ words)

          assert Enum.any?(error.details.errors, &(&1.code == :invalid_tenant_field)),
                 inspect(error)
        end

        assert {:error, _errors} = Domain.validate(wrong)
        assert {:error, _error} = Domain.WriteContract.compile(wrong)
      end
    end
  end

  test "a source may limit its own writes on a second column that it lists",
       %{connection: connection} do
    second = [:writes, :scope, :tenant, :field]
    child = [:writes, :relationships, :notes, :domain]

    # The root, and a child that an association reads through a schema.
    for {path, table} <- [{[], "people"}, {child, "notes"}] do
      domain = (path ++ second) |> name_in() |> put_in(path ++ second, :site_id)
      assert {:ok, engine} = configure(domain, connection)
      query = engine |> Selecto.with_tenant(7) |> Selecto.select(["notes.id"])
      assert values(query) == [10]

      # The second column does not stand in for the tenant, and has to be listed.
      for {change, words} <- [
            {&Map.delete(&1, :tenant_field), ~s(add "tenant_field": )},
            {fn table -> %{table | fields: table.fields -- [:site_id]} end,
             ~s(add the column "site_id")}
          ] do
        assert {:error, error} =
                 domain
                 |> update_in(path ++ [:source], change)
                 |> configure(connection, validate: false)

        assert error.message =~ words
      end

      # Another definition of the table has the tenant, and need not list the second.
      copy = if path == [], do: relation(table, nil), else: domain.schemas.note

      only = %{
        copy
        | fields: copy.fields -- [:site_id],
          columns: Map.delete(copy.columns, :site_id)
      }

      id = if path == [], do: :boss, else: :note
      assert {:ok, _engine} = domain |> put_in([:schemas, id], only) |> configure(connection)

      for wrong <- [Map.delete(copy, :tenant_field), %{copy | tenant_field: :site_id}] do
        wrong = put_in(domain, [:schemas, id], wrong)
        assert {:error, error} = configure(wrong, connection, validate: false)
        assert error.message =~ ~s("tenant_id", which schema "#{id}" does not declare)
      end
    end

    # The relationship names the tenant of the child, not its second column.
    domain = (child ++ second) |> name_in() |> put_in(child ++ second, :site_id)
    relationship = [:writes, :relationships, :notes, :tenant_field]
    assert {:ok, _engine} = domain |> put_in(relationship, :tenant_id) |> configure(connection)
    wrong = put_in(domain, relationship, :site_id)
    assert {:error, _error} = configure(wrong, connection, validate: false)
  end

  test "a table is one with and without its database schema", %{connection: connection} do
    named = [:writes, :relationships, :notes, :tenant_field]

    for {name, other} <- [{"notes", "main.notes"}, {"main.notes", "notes"}] do
      domain =
        named
        |> name_in()
        |> update_in([:writes, :relationships, :notes], &Map.delete(&1, :domain))
        |> put_in([:schemas, :note, :source_table], name)

      copy = %{domain.schemas.note | source_table: other}
      assert {:ok, _engine} = domain |> put_in([:schemas, :paper], copy) |> configure(connection)
      wrong = put_in(domain, [:schemas, :paper], Map.delete(copy, :tenant_field))
      assert {:error, error} = configure(wrong, connection, validate: false)
      assert error.message =~ ~s(schema "paper")
    end

    # Neither is a table of that name in another schema.
    apart =
      for {id, schema} <- [note: "sales", paper: "archive"], reduce: name_in(named) do
        domain ->
          note = Map.put(domain().schemas.note, :source_schema, schema)
          note = if id == :paper, do: Map.delete(note, :tenant_field), else: note

          domain
          |> update_in([:writes, :relationships, :notes], &Map.delete(&1, :domain))
          |> put_in([:schemas, id], note)
      end

    assert {:ok, _engine} = configure(apart, connection)
  end

  test "JSON, an overlay, an extension and a retarget are held to the same",
       %{connection: connection} do
    domain = name_in([:writes, :scope, :tenant, :field])

    v3_doc = %{
      "schema_version" => 3,
      "name" => "people",
      "source" => %{
        "source_table" => "people",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "site_id" => %{"type" => "integer"}
        },
        "associations" => %{
          "notes" => %{
            "to" => "note",
            "on" => %{"id" => "person_id"},
            "cardinality" => "many",
            "join" => "left",
            "owned" => true,
            "write" => ["insert"]
          }
        }
      },
      "schemas" => %{
        "note" => %{
          "source_table" => "notes",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "site_id" => %{"type" => "integer"},
            "person_id" => %{"type" => "integer"}
          }
        }
      },
      "writes" => %{"insert" => %{}}
    }

    assert {:ok, ^v3_doc} = Domain.contract_json(v3_doc)
    assert {:ok, _domain} = v3_doc |> Jason.encode!() |> Domain.load_json()

    {_rows, undeclared} = pop_in(v3_doc, ["source", "rows"])
    assert {:error, _error} = undeclared |> Jason.encode!() |> Domain.load_json()
    assert %{"errors" => errors} = Domain.check(undeclared)
    assert "rows_undeclared" in Enum.map(errors, & &1["code"])

    # A shared source leading to a tenant table is refused with shared_to_tenant.
    shared_root = put_in(v3_doc, ["source", "rows"], "shared")
    assert {:error, error} = shared_root |> Jason.encode!() |> Domain.load_json()
    assert Enum.any?(error.details.errors, &(&1.code == "shared_to_tenant"))
    assert %{"errors" => shared_errors} = Domain.check(shared_root)
    assert "shared_to_tenant" in Enum.map(shared_errors, & &1["code"])

    plain = domain |> Map.delete(:writes) |> update_in([:source], &Map.delete(&1, :tenant_field))
    merged = Selecto.Config.Overlay.merge(plain, %{writes: @tenant})
    assert {:error, error} = configure(merged, connection, validate: false)
    assert error.message =~ ~s(add "tenant_field": "tenant_id" to source)

    # Beside the notes of a tenant the domain would not load before its extension either.
    alone = plain |> put_in([:source, :associations], %{}) |> Map.put(:joins, %{})
    extended = Map.put(alone, :extensions, [Extension])
    assert {:error, error} = configure(extended, connection, validate: false)
    assert error.message =~ ~s(add "tenant_field": "tenant_id" to source)

    {:ok, engine} = configure(domain, connection)
    retargeted = engine |> Selecto.with_tenant(7) |> Selecto.retarget("notes")
    assert retargeted |> Selecto.select(["id"]) |> values() == [10]
  end

  test "the message says which line is missing", %{connection: connection} do
    domain = name_in([:writes, :relationships, :notes, :tenant_field])
    wrong = update_in(domain, [:schemas, :note], &Map.delete(&1, :tenant_field))

    assert {:error, error} = configure(wrong, connection, validate: false)

    assert error.message =~
             ~s(writes.relationships.notes.tenant_field names the tenant column "tenant_id")

    assert error.message =~ ~s(add "tenant_field": "tenant_id" to schema "note")
  end

  test "a relationship names no tenant column of a table that nothing describes",
       %{connection: connection} do
    for table <- [%{}, %{table: "notes_of_others"}] do
      lost = :note_id |> relationship(nil) |> Map.merge(table)
      domain = put_in(domain(), [:writes, :relationships, :lost], lost)
      wrong = put_in(domain, [:writes, :relationships, :lost, :tenant_field], :tenant_id)

      for options <- [[], [validate: false]] do
        assert {:error, %Selecto.Error{} = error} = configure(wrong, connection, options)
        assert Enum.any?(error.details.errors, &(&1.code == :invalid_tenant_field))
      end

      assert {:error, error} = configure(wrong, connection, validate: false)
      assert error.message =~ "writes.relationships.lost.tenant_field names the tenant column"
      assert error.message =~ "that nothing in the domain describes"
    end
  end

  test "every definition of the table declares it", %{connection: connection} do
    domain = name_in([:writes, :relationships, :notes, :tenant_field])
    papers = Map.delete(domain.schemas.note, :tenant_field)
    second = put_in(domain, [:schemas, :paper], papers)
    assert {:error, error} = configure(second, connection, validate: false)
    assert error.message =~ ~s(schema "paper")

    # A table that no write setting names a tenant for may leave it out.
    other = put_in(domain, [:schemas, :paper], %{papers | source_table: "papers"})
    assert {:ok, _engine} = configure(other, connection)
  end

  test "a right domain keeps the rows of other tenants out", %{connection: connection} do
    for {_name, named, _defined} <- @places do
      {:ok, engine} = named |> name_in() |> configure(connection)
      query = Selecto.with_tenant(engine, 7)

      assert query |> Selecto.select(["notes.id"]) |> values() == [10]
      foreign = Selecto.filter(query, Expr.related_exists("notes", {"id", 11}))
      assert foreign |> Selecto.select(["id"]) |> values() == []
    end
  end

  defp values(query) do
    {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    List.flatten(rows)
  end

  defp configure(domain, connection, options \\ []),
    do: Selecto.configure(domain, connection, [adapter: Adapter] ++ options)

  # The domain with the tenant column named at one place of its write settings.
  defp name_in([:source, :associations | _rest] = path) do
    write = domain().writes.relationships.notes |> Map.delete(:domain)
    domain() |> put_in(Enum.drop(path, -1), write) |> put_in(path, :tenant_id)
  end

  defp name_in([:schemas | _rest] = path) do
    write = relationship(:note_id, nil)
    domain() |> put_in(Enum.drop(path, -1), write) |> put_in(path, :tenant_id)
  end

  defp name_in([:writes, :scope | _rest]),
    do: Map.update!(domain(), :writes, &Map.merge(&1, @tenant))

  defp name_in(path) do
    if Enum.take(path, -4) == [:writes, :scope, :tenant, :field] do
      update_in(domain(), Enum.drop(path, -3), &Map.merge(&1, @tenant))
    else
      put_in(domain(), path, :tenant_id)
    end
  end

  defp domain do
    note = relation("notes", :person_id)
    mark = relation("marks", :note_id)

    notes = %{
      source: %{note | associations: %{marks: many(:mark, :note_id)}},
      schemas: %{mark: mark},
      joins: %{},
      name: "Notes",
      writes: %{relationships: %{marks: relationship(:note_id, nil)}}
    }

    %{
      name: "People",
      source: %{relation("people", nil) | associations: %{notes: many(:note, :person_id)}},
      schemas: %{note: %{note | associations: %{marks: many(:mark, :note_id)}}, mark: mark},
      joins: %{notes: %{type: :left, name: "notes"}},
      writes: %{relationships: %{notes: relationship(:person_id, notes)}}
    }
  end

  defp relationship(key, domain) do
    relationship = %{
      enabled: true,
      writable: true,
      cardinality: :many,
      ownership: :composition,
      allowed_ops: [:insert],
      identity_fields: [:id],
      parent_key: :id,
      child_key: key
    }

    if domain, do: Map.put(relationship, :domain, domain), else: relationship
  end

  defp many(queryable, key),
    do: %{
      queryable: queryable,
      field: queryable,
      owner_key: :id,
      related_key: key,
      cardinality: :many
    }

  defp relation(table, key) do
    fields = [:id, :tenant_id, :site_id] ++ List.wrap(key)

    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: fields,
      redact_fields: [],
      columns: Map.new(fields, &{&1, %{type: :integer}}),
      associations: %{}
    }
  end
end
