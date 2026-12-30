defmodule SelectoTest.ParentTypeCases do
  @moduledoc false
  # Notes on a customer or on a vendor: `parent_id` names the row and the conditions of
  # the associations say of which table. The writes and their outcomes are in
  # parent_type_cases.json. The tests of an adapter load this file and give the database.

  @path Path.join(__DIR__, "parent_type_cases.json")
  @tables ~w(customers vendors ledgers tickets notes)

  # `ways`: those that the database can run. `counts: false`: it does not count the stored
  # children of a parent, so the collections have no `max_items`. `without`: what it
  # refuses (upserts of a tenant, nested upserts, expressions,
  # RETURNING).
  defmacro __using__(opts) do
    quote do
      @ways unquote(opts)[:ways] || ["graph", "sync", "alone"]
      @counts unquote(opts)[:counts] != false
      @without unquote(opts)[:without] || []
      @external_resource SelectoTest.ParentTypeCases.path()
      alias SelectoTest.ParentTypeCases, as: Cases

      for name <- Cases.refused() do
        @domain name
        test "the domain #{name} does not load", %{db: db} do
          assert {:error, %Selecto.Error{code: :invalid_tenant_field}} =
                   @domain
                   |> Cases.notes()
                   |> Selecto.configure(db.connection, adapter: db.adapter)
        end
      end

      for %{"id" => id, "domain" => domain} = parent_case <- Cases.all()["cases"],
          domain not in Cases.refused(),
          way <- Cases.ways(parent_case),
          way in @ways do
        @parent_case parent_case
        @way way
        test "#{id} (#{way})", %{db: db} do
          Cases.fill(db, @parent_case)
          before = Cases.contents(db)
          result = Cases.run(db, @parent_case, @way, @counts)

          expected = if Cases.needs(@parent_case) in @without, do: "refused"

          case expected || @parent_case["expect"] do
            "stored" ->
              assert {:ok, _result} = result

              for {id, values} <- Cases.written(@parent_case, @way),
                  do: assert(Map.take(Cases.note(db, id), Map.keys(values)) == values)

            "refused" ->
              assert {:error, _error} = result
              assert Cases.contents(db) == before

            code ->
              assert {:error, %{type: type}} = result
              assert to_string(type) == code
              assert Cases.contents(db) == before
          end
        end
      end

      if :returning not in @without do
        test "a statement returns only what was asked for", %{db: db} do
          Cases.fill(db, %{})
          domain = Cases.notes("choice")

          for {fields, row} <- [
                {["body"], %{"body" => "n"}},
                {["id", "parent_type"], %{"id" => 13, "parent_type" => "vendor"}}
              ] do
            assert {:ok, %{rows: [^row]}} =
                     domain
                     |> SelectoUpdato.new()
                     |> SelectoUpdato.update(%{"parent_type" => "vendor"})
                     |> SelectoUpdato.filter({"id", 13})
                     |> SelectoUpdato.returning(fields)
                     |> then(&Cases.execute(db, &1, domain))
          end
        end
      end
    end
  end

  # What a write needs from the database beside the check.
  def needs(%{"write" => %{"set" => set} = write}) do
    cond do
      write["op"] == "upsert" -> :upserts
      Enum.any?(set, fn {_field, value} -> is_map(value) end) -> :expressions
      true -> nil
    end
  end

  def needs(%{"write" => %{"kind" => "below"} = write}), do: nested_upsert(write["children"])
  def needs(_write), do: nil

  defp nested_upsert(children),
    do: if(Enum.any?(children, &(&1["op"] == "upsert")), do: :nested_upserts)

  def outcome({:ok, _result}), do: :stored
  def outcome({:error, %{type: type}}), do: type

  # Their foreign key names a tenant column that the table's own definition does not declare.
  def refused, do: ~w(fk_says_tenant fk_vendor_only fk_vendor_plain fk_vendor_where)

  def notes(name), do: domain(all()["domains"][name]["notes"], "alone")

  def path, do: @path
  def all, do: @path |> File.read!() |> Jason.decode!()

  # A write has no expression for the current time.
  def ways(%{"id" => "u-type-now"}), do: []

  # A nested insert or update is a graph here. An owned set needs an identity beside
  # the key of the parent, which a shared primary key has not.
  def ways(%{"domain" => "shared_key", "write" => %{"kind" => "below"}}), do: ["graph"]

  def ways(%{"write" => %{"kind" => "below", "ways" => ways}}),
    do: ways -- (ways -- ~w(graph sync))

  def ways(_case), do: ["alone"]

  # `id`: the column of a note's id, which the database makes. An upsert finds a note
  # by it and the tenant. `key: "id"`: it is the primary key alone. `text`: the text type.
  def create_tables(db, id, opts \\ []) do
    text = opts[:text] || "TEXT"

    %{"tables" => tables, "column_types" => types} = all()

    for table <- @tables do
      columns =
        Enum.map_join(tables[table], ", ", fn
          "id" when table == "notes" ->
            "id #{id}"

          "id" ->
            "id INTEGER PRIMARY KEY"

          column ->
            "#{column} #{if types[table][column] == "integer", do: "INTEGER", else: text}"
        end)

      key =
        cond do
          table != "notes" -> ""
          opts[:key] == "id" -> ", PRIMARY KEY (id), UNIQUE (tenant_id, id)"
          true -> ", PRIMARY KEY (tenant_id, id)"
        end

      sql(db, "CREATE TABLE #{table} (#{columns}#{key})")
    end
  end

  def fill(db, parent_case) do
    %{"tables" => tables, "rows" => rows} = all()
    rows = Map.merge(rows, parent_case["rows"] || %{})

    for table <- @tables do
      sql(db, "DELETE FROM #{table}")

      for row <- rows[table] do
        values = Enum.map_join(tables[table], ", ", &literal(row[&1]))
        sql(db, "INSERT INTO #{table} VALUES (#{values})")
      end
    end
  end

  def contents(db), do: Map.new(@tables, &{&1, sql(db, "SELECT * FROM #{&1} ORDER BY id")})

  @doc "The notes that a write stores, by id (nil: the last one). An expression is left out."
  def written(%{"note" => note}, way),
    do: [{if(way != "sync", do: note["id"]), Map.delete(note, "id")}]

  def written(%{"domain" => domain, "write" => write}, way) do
    for {id, values} <- written(write) do
      cond do
        length(write["children"] || []) > 1 and way == "sync" -> {nil, %{}}
        domain == "shared_key" and write["kind"] == "below" -> {20, Map.delete(values, "id")}
        way == "sync" and not stored?(write, id) -> {nil, Map.delete(values, "id")}
        true -> {id, values}
      end
    end
  end

  defp stored?(%{"children" => children}, id), do: Enum.any?(children, &(&1["id"] == id))

  defp written(%{"kind" => "alone", "op" => op, "set" => set}) when op in ~w(insert upsert),
    do: [{set["id"], set}]

  defp written(%{"kind" => "alone", "set" => set, "ids" => ids}) do
    values = Map.reject(set, fn {_field, value} -> is_map(value) end)
    for id <- ids, id in Enum.map(all()["rows"]["notes"], & &1["id"]), do: {id, values}
  end

  defp written(%{"kind" => "below", "children" => children}), do: below(children)

  defp below(children) do
    Enum.flat_map(children, fn
      %{"children" => children} -> below(children)
      child -> [{child["id"] || child["set"]["id"], child["set"]}]
    end)
  end

  def note(db, id) do
    id = id || "(SELECT MAX(id) FROM notes)"
    [row] = sql(db, "SELECT * FROM notes WHERE id = #{id}")
    Map.new(Enum.zip(all()["tables"]["notes"], row))
  end

  def run(db, %{"domain" => name, "write" => write}, way, counts? \\ true) do
    root = if write["kind"] == "below", do: write["parent"]["table"], else: write["table"]
    domain = all()["domains"][name][root] |> keep(write) |> domain(way, counts?)
    execute(db, operation(domain, write, way), domain)
  end

  # An upsert here updates each field that it is given and that may be updated. One that
  # is not in the list of the case may not.
  defp keep(document, %{"kind" => "below", "children" => children}) do
    case document["writes"]["relationships"] do
      %{} = relationships ->
        kept =
          Map.new(relationships, fn {name, relationship} ->
            {name,
             Map.update!(relationship, "domain", fn domain ->
               Enum.reduce(children, domain, &keep(&2, &1))
             end)}
          end)

        put_in(document, ["writes", "relationships"], kept)

      _none ->
        document
    end
  end

  defp keep(document, %{"op" => "upsert", "set" => set, "update_fields" => updated}) do
    Enum.reduce(Map.keys(set) -- ["id" | updated], document, fn field, document ->
      update_in(document, ["writes", "fields"], fn fields ->
        Map.update(
          fields || %{},
          field,
          %{"updatable" => false},
          &Map.put(&1, "updatable", false)
        )
      end)
    end)
  end

  defp keep(document, _write), do: document

  def execute(db, operation, domain) do
    engine =
      domain
      |> Selecto.configure!(db.connection, adapter: db.adapter)
      |> Selecto.with_tenant(7)

    SelectoUpdato.execute(operation, engine)
  end

  # The document in the spelling of an Elixir domain.
  def domain(document, way, counts? \\ true),
    do: document |> spelled() |> put_way(way, counts?)

  def put_way(domain, way, counts? \\ true) do
    writes =
      domain.writes
      |> put_in([:scope, :tenant, :required], true)
      |> put_in([:operations, :update, :expected_cardinality], :many)
      |> put_source()

    relationships =
      Map.new(Map.get(writes, :relationships, %{}), fn {name, relationship} ->
        relationship =
          if counts?, do: relationship, else: Map.delete(relationship, :max_items)

        {name,
         Map.merge(relationship, %{
           domain: put_way(relationship.domain, :graph, counts?),
           delete_missing: way == "sync",
           write: %{modes: [if(way == "sync", do: :full_set, else: :delta)]}
         })}
      end)

    %{domain | writes: Map.put(writes, :relationships, relationships)}
  end

  defp put_source(%{constraints: %{foreign_keys: keys}} = writes) do
    keys = Map.new(keys, fn {field, key} -> {field, Map.put(key, :source, :input)} end)
    %{writes | constraints: %{foreign_keys: keys}}
  end

  defp put_source(writes), do: writes

  # Such a domain names no version of the document format.
  defp spelled(%{} = map) do
    map
    |> Map.delete("schema_version")
    |> Map.new(fn
      {key, value}
      when key in ["source_table", "relation", "name", "default"] and is_binary(value) ->
        {String.to_atom(key), value}

      {key, value} ->
        {String.to_atom(key), spelled(value)}
    end)
  end

  defp spelled(list) when is_list(list), do: Enum.map(list, &spelled/1)
  defp spelled(value) when is_binary(value), do: String.to_atom(value)
  defp spelled(value), do: value

  defp operation(domain, %{"kind" => "below", "parent" => parent, "children" => children}, way) do
    [{relationship, _}] = Enum.to_list(domain.writes.relationships)
    values = Map.put(parent["set"], to_string(relationship), collection(domain, children, way))

    case parent do
      %{"op" => "insert"} ->
        SelectoUpdato.insert(SelectoUpdato.new(domain), Map.put(values, "tenant_id", 7))

      %{"op" => "update", "id" => id} ->
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(values)
        |> SelectoUpdato.filter({"id", id})
    end
  end

  defp operation(domain, %{"op" => "update", "set" => set, "ids" => ids} = write, _way) do
    set = Map.new(set, fn {field, value} -> {field, expression(value)} end)

    operation =
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(set)
      |> SelectoUpdato.filter({"id", :in, ids})

    if write["expected_rows"] == "any",
      do: operation,
      else: SelectoUpdato.expected_cardinality(operation, {:exactly, write["expected_rows"]})
  end

  defp operation(domain, %{"kind" => "alone", "op" => "insert", "set" => set}, _way) do
    set = Map.new(set, fn {field, value} -> {field, expression(value)} end)
    SelectoUpdato.insert(SelectoUpdato.new(domain), Map.put(set, "tenant_id", 7))
  end

  defp operation(domain, %{"op" => "upsert", "set" => set}, _way) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(Map.put(set, "tenant_id", 7))
    |> SelectoUpdato.conflict_target([:tenant_id, :id])
  end

  defp collection(domain, children, way) do
    [{_name, relationship}] = Enum.to_list(domain.writes.relationships)

    entries =
      Enum.map(children, fn child ->
        set = if child["id"], do: Map.put(child["set"], "id", child["id"]), else: child["set"]
        set = Map.new(set, fn {field, value} -> {field, expression(value)} end)
        set = if to_string(relationship.child_key) == "id", do: Map.delete(set, "id"), else: set

        case child["children"] do
          nil ->
            {child["op"], set}

          below ->
            [{name, _}] = Enum.to_list(relationship.domain.writes.relationships)

            {child["op"],
             Map.put(set, to_string(name), collection(relationship.domain, below, way))}
        end
      end)

    # An owned set names stored rows by id; the database makes the id of a new one.
    if way == "sync",
      do:
        Enum.zip_with(entries, children, fn {_op, set}, child ->
          if child["id"], do: set, else: Map.delete(set, "id")
        end),
      else:
        Enum.group_by(
          entries,
          &if(elem(&1, 0) == "insert", do: "create", else: elem(&1, 0)),
          &elem(&1, 1)
        )
  end

  defp expression(%{"expression" => kind, "args" => args}) do
    case {kind, Enum.map(args, &operand/1)} do
      {"field", [field]} -> field
      {"add", [left, right]} -> SelectoUpdato.Mutation.add(left, right)
      {"coalesce", values} -> SelectoUpdato.Mutation.coalesce(values)
    end
  end

  defp expression(value), do: value

  defp operand(%{"field" => field}), do: SelectoUpdato.Mutation.field(field)
  defp operand(value), do: value

  def literal(nil), do: "NULL"
  def literal(value) when is_binary(value), do: "'#{value}'"
  def literal(value), do: to_string(value)

  def sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end
end
