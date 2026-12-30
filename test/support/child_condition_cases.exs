unless Code.ensure_loaded?(SelectoTest.ParentTypeCases),
  do: Code.require_file("parent_type_cases.exs", __DIR__)

defmodule SelectoTest.ChildConditionCases do
  @moduledoc false
  # Lines below an order, through an association that takes only some of them, by its
  # `where` or its `conditions`. The writes and their outcomes are in
  # child_condition_cases.json. The tests of an adapter load this file and give the
  # database.

  alias SelectoTest.ParentTypeCases

  @path Path.join(__DIR__, "child_condition_cases.json")
  @tables ~w(orders lines parts)

  # `counts: false`: the database does not count the stored children of a parent, so the
  # collections have no `max_items`. `without: [:nested_upserts]`: it refuses these.
  defmacro __using__(opts) do
    quote do
      @counts unquote(opts)[:counts] != false
      @without unquote(opts)[:without] || []
      @external_resource SelectoTest.ChildConditionCases.path()
      alias SelectoTest.ChildConditionCases, as: ChildCases

      for %{"id" => id} = child_case <- ChildCases.all()["cases"],
          way <- ChildCases.ways(child_case),
          counted <- Enum.uniq([false, @counts]) do
        @child_case child_case
        @way way
        @counted counted
        test "#{id} (#{way}#{if counted, do: ", counted"})", %{db: db} do
          ChildCases.fill(db, @child_case)
          before = ChildCases.contents(db)
          result = ChildCases.run(db, @child_case, @way, @counted)

          expected = if ChildCases.needs(@child_case) in [:where_list | @without], do: "refused"

          case expected || ChildCases.expected(@child_case) do
            "stored" ->
              assert {:ok, _result} = result
              assert ChildCases.contents(db) != before

              for {table, ids} <- @child_case["after"] || %{},
                  do: assert(ChildCases.known_ids(db, table) == ChildCases.known(ids))

            "refused" ->
              assert {:error, _error} = result
              assert ChildCases.contents(db) == before

            code ->
              assert {:error, %{type: type} = error} = result
              # Where the stored children are counted, one that is not among them, as of
              # another order, is refused before the write.
              absent? = @counted and error.code == :ambiguous_candidate_identity
              code = if absent?, do: "validation", else: code
              assert {to_string(type), error} == {code, error}
              assert ChildCases.contents(db) == before
          end
        end
      end

      test "a line outside the association is refused like one of another order", %{db: db} do
        writes =
          for(way <- ["graph", "sync"], op <- ["update"], do: {way, op}) ++
            for(
              op <- ["delete", "upsert"],
              op == "delete" or :nested_upserts not in @without,
              do: {"graph", op}
            )

        # Line 11 is closed, 20 is of another order, 28 of another tenant, 99 is not there.
        for {way, op} <- writes do
          ids = if op == "upsert", do: [11, 20], else: [11, 20, 28, 99]

          answers =
            for id <- ids do
              write = ChildCases.write([%{"op" => op, "id" => id, "set" => %{"body" => "x"}}])
              ChildCases.fill(db, %{})
              assert {:error, error} = ChildCases.run(db, write, way, @counts)
              error |> inspect() |> String.replace(~r/\b#{id}\b/, "id")
            end

          assert [_one] = Enum.uniq(answers), inspect({way, op, answers})
        end
      end

      test "a parent and its children in one table", %{db: db} do
        # Folder 1 has the folders 2 (of its kind) and 3 (of another one).
        for {set, below, outcome} <- [
              {%{}, %{"create" => [%{"id" => 9, "kind" => "a"}]}, :stored},
              {%{}, %{"create" => [%{"id" => 9, "kind" => "b"}]}, :cardinality_mismatch},
              {%{}, %{"update" => [%{"id" => 2, "name" => "x"}]}, :stored},
              {%{}, %{"update" => [%{"id" => 3, "name" => "x"}]}, :cardinality_mismatch},
              {%{}, %{"update" => [%{"id" => 2, "kind" => "b"}]}, :cardinality_mismatch},
              {%{}, %{"delete" => [%{"id" => 3}]}, :cardinality_mismatch},
              {%{"kind" => "b"}, %{"create" => [%{"id" => 9, "kind" => "b"}]}, :stored},
              {%{"kind" => "b"}, %{"update" => [%{"id" => 3, "name" => "x"}]}, :stored},
              {%{"kind" => "b"}, %{"update" => [%{"id" => 2, "name" => "x"}]},
               :cardinality_mismatch}
            ] do
          before = ChildCases.fill_folders(db)
          result = ChildCases.write_folders(db, Map.put(set, "folders", below))
          now = ChildCases.sql(db, "SELECT * FROM folders ORDER BY id")

          if outcome == :stored do
            assert {:ok, _result} = result
            assert now != before
          else
            assert {:error, %{type: ^outcome}} = result
            assert now == before
          end
        end
      end
    end
  end

  defdelegate sql(db, statement), to: ParentTypeCases

  def path, do: @path
  def all, do: @path |> File.read!() |> Jason.decode!()

  # An upsert that finds no line of the association is an insert, whose key is taken. So
  # it is for a line of another order.
  def expected(%{"id" => id}) when id in ["upsert-11-body", "upsert-11-to-open"], do: "refused"
  def expected(%{"expect" => expected}), do: expected

  # What a case needs beside the check. A `where` takes no list here.
  def needs(%{"needs" => "where_list"}), do: :where_list

  def needs(%{"write" => %{"children" => children}}),
    do: if(Enum.any?(children, &(&1["op"] == "upsert")), do: :nested_upserts)

  # A nested insert or update is a graph here.
  def ways(%{"write" => %{"ways" => ways}}), do: Enum.filter(~w(graph sync), &(&1 in ways))

  @doc "A write of these lines below order 1."
  def write(children, domain \\ "open_lines", relationship \\ "open_lines", set \\ nil) do
    parent = %{"op" => "update", "id" => 1, "set" => set || %{"name" => "changed"}}

    %{
      "domain" => domain,
      "write" => %{"parent" => parent, "relationship" => relationship, "children" => children}
    }
  end

  # New tables for each write, with the defaults of the case. `db.id` is the column of a
  # line's id, which the database makes, `db.text` its type for text, and `db.keys`
  # the keys of the lines where the primary key of the cases will not do.
  def fill(db, child_case) do
    %{"tables" => tables, "rows" => rows} = all()

    for table <- Enum.reverse(@tables), do: sql(db, "DROP TABLE IF EXISTS #{table}")
    for table <- @tables, do: sql(db, create_table(db, table, child_case["defaults"][table]))

    for table <- @tables, row <- rows[table] do
      values = Enum.map_join(tables[table], ", ", &ParentTypeCases.literal(row[&1]))
      sql(db, "INSERT INTO #{table} VALUES (#{values})")
    end
  end

  defp create_table(db, table, defaults) do
    %{"tables" => tables, "column_types" => types} = all()

    columns =
      Enum.map_join(tables[table], ", ", fn
        "id" ->
          "id " <> if table == "lines", do: db.id, else: "INTEGER PRIMARY KEY"

        column ->
          type = if types[table][column] == "integer", do: "INTEGER", else: db[:text] || "TEXT"
          default = defaults[column]
          "#{column} #{type}" <> if(default, do: " DEFAULT '#{default}'", else: "")
      end)

    key = if table == "lines", do: ", #{db[:keys] || "PRIMARY KEY (tenant_id, id)"}", else: ""
    "CREATE TABLE #{table} (#{columns}#{key})"
  end

  def contents(db),
    do: Map.new(@tables, &{&1, sql(db, "SELECT * FROM #{&1} ORDER BY id")})

  @doc "The ids of a table, `:new` for one that the database made."
  def known_ids(db, table),
    do: db |> sql("SELECT id FROM #{table}") |> List.flatten() |> known()

  def known(ids), do: ids |> Enum.map(&if(&1 in 1..99, do: &1, else: :new)) |> Enum.sort()

  def run(db, %{"domain" => name, "write" => write}, way, counts? \\ true) do
    domain = domain(name, way, counts?)
    ParentTypeCases.execute(db, operation(domain, write, way), domain)
  end

  def domain(name, way, counts? \\ true) do
    all()["domains"][name]["orders"]
    |> spelled()
    |> ParentTypeCases.put_way(way, counts?)
    |> one_row()
  end

  # A child that an update names has to be there, as without a word on it.
  defp one_row(domain) do
    update_in(domain.writes, fn writes ->
      {_many, writes} = pop_in(writes, [:operations, :update, :expected_cardinality])
      below = fn {name, child} -> {name, Map.update!(child, :domain, &one_row/1)} end
      Map.update(writes, :relationships, %{}, &Map.new(&1, below))
    end)
  end

  # The document in the spelling of an Elixir domain. A `where` holds values of the rows.
  # Such a domain names no version of the document format.
  defp spelled(%{} = map) do
    map
    |> Map.delete("schema_version")
    |> Map.new(fn
      {key, value} when key in ["source_table", "name"] and is_binary(value) ->
        {String.to_atom(key), value}

      {"where", where} ->
        {:where, Map.new(where, fn {field, value} -> {String.to_atom(field), value} end)}

      {key, value} ->
        {String.to_atom(key), spelled(value)}
    end)
  end

  defp spelled(list) when is_list(list), do: Enum.map(list, &spelled/1)
  defp spelled(value) when is_binary(value), do: String.to_atom(value)
  defp spelled(value), do: value

  def operation(domain, %{"parent" => parent} = write, way) do
    values =
      Map.put(
        parent["set"],
        write["relationship"],
        collection(domain, write["relationship"], write["children"], way)
      )

    case parent do
      %{"op" => "insert"} ->
        SelectoUpdato.insert(SelectoUpdato.new(domain), Map.put(values, "tenant_id", 7))

      %{"op" => "update", "id" => id} ->
        operation = domain |> SelectoUpdato.new() |> SelectoUpdato.filter({"id", id})

        # Of the parent itself nothing may be written.
        if parent["set"] == %{},
          do: SelectoUpdato.anchor(operation, values),
          else: SelectoUpdato.update(operation, values)
    end
  end

  defp collection(domain, name, children, way) do
    relationship = domain.writes.relationships[String.to_existing_atom(name)]

    entries =
      for child <- children do
        set = child["set"] || %{}
        set = if child["id"], do: Map.put(set, "id", child["id"]), else: set

        case child["children"] do
          nil ->
            {child["op"], set}

          below ->
            below = collection(relationship.domain, child["relationship_below"], below, way)
            {child["op"], Map.put(set, child["relationship_below"], below)}
        end
      end

    # An owned set names stored rows by id; the database makes the id of a new one.
    if way == "sync",
      do: for({op, set} <- entries, do: if(op == "insert", do: Map.delete(set, "id"), else: set)),
      else:
        Enum.group_by(
          entries,
          fn {op, _set} -> if op == "insert", do: "create", else: op end,
          &elem(&1, 1)
        )
  end

  def fill_folders(db) do
    text = db[:text] || "TEXT"
    sql(db, "DROP TABLE IF EXISTS folders")

    sql(db, """
    CREATE TABLE folders (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER,
      kind #{text}, name #{text})
    """)

    for row <- ["1, 7, NULL, 'a', 'n'", "2, 7, 1, 'a', 'n'", "3, 7, 1, 'b', 'n'"],
        do: sql(db, "INSERT INTO folders VALUES (#{row})")

    sql(db, "SELECT * FROM folders ORDER BY id")
  end

  def write_folders(db, values) do
    folder = folder(%{})

    domain =
      folder(%{
        folders: %{
          writable: true,
          cardinality: :many,
          ownership: :composition,
          domain: folder,
          parent_key: :id,
          child_key: :parent_id,
          identity_fields: [:id],
          allowed_ops: [:insert, :update, :delete],
          write: %{modes: [:delta]}
        }
      })

    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.update(Map.put(values, "name", "changed"))
    |> then(&ParentTypeCases.execute(db, &1, domain))
  end

  defp folder(relationships) do
    columns = [id: :integer, tenant_id: :integer, parent_id: :integer, kind: :string]
    columns = columns ++ [name: :string]

    source = %{
      source_table: "folders",
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
      associations: %{}
    }

    association = %{
      queryable: :folders,
      field: :folders,
      owner_key: :id,
      related_key: :parent_id,
      cardinality: :many,
      conditions: [%{left: :kind, op: :eq, right: :kind}]
    }

    enabled = %{enabled: true, returning: :none}

    %{
      name: "Folders",
      source: %{source | associations: %{folders: association}},
      schemas: %{folders: source},
      joins: %{folders: %{type: :left, name: "folders"}},
      writes: %{
        operations: %{insert: enabled, update: enabled, delete: enabled},
        fields: %{
          id: %{insertable: true},
          tenant_id: %{insertable: true},
          parent_id: %{insertable: true},
          kind: %{insertable: true, updatable: true},
          name: %{insertable: true, updatable: true}
        },
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}},
        relationships: relationships
      }
    }
  end
end
