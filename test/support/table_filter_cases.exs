Code.require_file("elixir_domain.exs", __DIR__)

defmodule SelectoTest.TableFilterCases do
  @moduledoc false
  # A table states filters of its own. The relation then reads its own copy of the table,
  # from which the other rows were deleted: each read must answer the same on tables that
  # really are such copies. The cases are in table_filter_cases.json, shared with the other
  # languages. The tests of an adapter load this file and give the database.
  #
  # Each case runs with a domain as Elixir code writes it, and once more with one of format 3
  # where that can say the same. "3 " before the name of a domain marks the second.

  import ExUnit.Assertions
  alias Selecto.Expr

  @path Path.join(__DIR__, "table_filter_cases.json")
  @format_3_path Path.join(__DIR__, "table_filter_cases_format_3.json")
  # A nested upsert is an insert, or an update of the row that it finds: here it is held to
  # the filter like these, and not refused as in other languages.
  @lines %{"tenant_id" => 7, "product_id" => 1, "qty" => 1}
  @nested_upserts [
                    {"nested upsert", 90, "ok", "stored", %{"state" => "ok", "qty" => 1}},
                    {"nested upsert of a shown row", 1, "late", "stored", %{"state" => "late"}},
                    {"nested upsert of a hidden row", 2, "ok", "refused", %{"qty" => 5}},
                    {"nested upsert that would hide the row", 1, "gone", "refused",
                     %{"state" => "ok"}},
                    {"nested upsert of a new row that would be hidden", 90, "gone", "refused",
                     nil}
                  ]
                  |> Enum.map(fn {id, line, state, expect, stored} ->
                    row = %{
                      "operation" => "upsert",
                      "set" => Map.merge(@lines, %{"id" => line, "state" => state})
                    }

                    %{
                      "id" => id,
                      "domain" => "writer",
                      "tenant" => 7,
                      "operation" => "update",
                      "key" => %{"id" => 1},
                      "set" => %{"total" => 12},
                      "children" => %{"relationship" => "lines", "rows" => [row]},
                      "expect" => expect,
                      "after" => %{"tf_lines" => %{to_string(line) => stored}}
                    }
                  end)

  # The domains whose root has no tenant.
  @shared ["catalogue", "catalogue_inner", "catalogue_right", "catalogue_full"]

  @callers [{"7", 7}, {"8", 8}, {"none", nil}]

  # `without`: what the database cannot do, in a read or a write.
  defmacro __using__(opts) do
    quote do
      for path <- SelectoTest.TableFilterCases.paths(), do: @external_resource(path)
      @without unquote(opts)[:without] || []
      alias SelectoTest.TableFilterCases, as: FilterCases

      for read <- FilterCases.all()["reads"],
          name <- FilterCases.domains(read),
          {caller, tenant} <- FilterCases.callers(read) do
        @read read
        @case_domain name
        @caller {caller, tenant}
        test "read: #{read["id"]}, #{name}, #{caller}", %{db: db} do
          FilterCases.same_as_copy(db, @read, @case_domain, @caller, @without)
        end
      end

      for write <- FilterCases.writes() do
        @write write
        test "write: #{write["id"]}", %{db: db} do
          FilterCases.written(db, @write, @without)
        after
          # The reads may share the tables.
          FilterCases.fill(db)
        end
      end

      for type <- ["left", "inner"],
          retarget? <- [false, true],
          caller <- ["7", "8", "a list of one", "a list of two"] do
        @past {type, retarget?, caller}
        test "past a shared table: #{type}#{if retarget?, do: ", retarget"}, #{caller}", %{db: db} do
          FilterCases.past_shared(db, @past)
        end
      end

      for form <- ["", "3 "], type <- ["left", "inner", "right", "full"] do
        @join_type type
        @form form
        test "#{form}an aggregate beside a #{type} join", %{db: db} do
          FilterCases.aggregate_beside(db, @form, @join_type)
        end
      end
    end
  end

  def paths, do: [@path, @format_3_path]

  # An Explorer publishes a document, and those are of format 3.
  def all do
    @path
    |> File.read!()
    |> Jason.decode!()
    |> Map.update!("explorer", fn cases ->
      for item <- cases, do: Map.update!(item, "domain", &("3 " <> &1))
    end)
  end

  def format_3, do: @format_3_path |> File.read!() |> Jason.decode!()

  @doc "The domains of a read, those of format 3 too."
  def domains(%{"domains" => names}) do
    absent = format_3()["absent"]
    names ++ for name <- names, not is_map_key(absent, name), do: "3 " <> name
  end

  def writes do
    writes = all()["writes"]
    %{"writes" => other, "more_writes" => more, "absent" => absent} = format_3()

    format_3 =
      for %{"id" => id, "domain" => domain} = write <- writes ++ more,
          not is_map_key(absent, id) and not is_map_key(absent, domain) do
        write = Map.merge(write, other[id] || %{})
        %{write | "id" => "3 " <> id, "domain" => "3 " <> write["domain"]}
      end

    Enum.reject(writes, &(&1["id"] == "nested upsert")) ++ @nested_upserts ++ format_3
  end

  def callers(%{"bound" => true}), do: Enum.take(@callers, 2)
  def callers(_read), do: @callers

  def sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end

  @doc "The tables of the cases, each with its copy that has only the rows of the filters."
  def fill(db) do
    %{"tables" => tables, "rows" => rows, "hidden" => hidden} = all()

    for {table, columns} <- tables do
      for name <- [table, table <> "_kept"] do
        sql(db, "DROP TABLE IF EXISTS #{name}")
        sql(db, "CREATE TABLE #{name} (#{columns})")
      end

      values =
        Enum.map_join(rows[table], ", ", &"(#{Enum.map_join(&1, ", ", fn v -> literal(v) end)})")

      sql(db, "INSERT INTO #{table} VALUES #{values}")
      ids = Enum.join([0 | hidden[table] || []], ", ")
      sql(db, "INSERT INTO #{table}_kept SELECT * FROM #{table} WHERE id NOT IN (#{ids})")
    end

    :ok
  end

  defp literal(nil), do: "NULL"
  defp literal(value) when is_binary(value), do: "'#{value}'"
  defp literal(value), do: to_string(value)

  def document("3 " <> name), do: document(format_3()["domains"], name)
  def document(name), do: document(all()["domains"], name)

  defp document(domains, name) do
    case domains[name] do
      %{"base" => base, "change" => change} -> domains |> document(base) |> changed(change)
      document -> document
    end
  end

  def changed(document, change),
    do:
      Enum.reduce(change, document, fn [path, value], document ->
        put_in(document, path, value)
      end)

  @doc "Every relation with filters reads the table that has only its rows."
  def copied(%{"schema_version" => 3, "source" => source, "schemas" => schemas} = document) do
    # Every association with a filter leads to the table that has only its rows.
    tables = Map.new(schemas, fn {name, schema} -> {name, led_to_kept(schema)} end)

    kept =
      Map.new(tables, fn {name, schema} ->
        {name <> "_kept", Map.update!(schema, "source_table", &(&1 <> "_kept"))}
      end)

    # A query filters what its joins give too, so the filter itself stays.
    source = led_to_kept(source)

    source =
      if document["required_filters"],
        do: Map.update!(source, "source_table", &(&1 <> "_kept")),
        else: source

    %{document | "source" => source, "schemas" => Map.merge(tables, kept)}
  end

  def copied(%{"source" => source, "schemas" => schemas} = document) do
    # A join table still needs its description.
    tables =
      Map.new(schemas, fn {name, schema} ->
        {name <> "_table",
         schema |> Map.put("associations", %{}) |> Map.delete("required_filters")}
      end)

    kept = Map.new(schemas, fn {name, schema} -> {name, kept(schema)} end)
    %{document | "source" => kept(source), "schemas" => Map.merge(kept, tables)}
  end

  defp kept(relation) do
    {filters, relation} = Map.pop(relation, "required_filters", [])
    if filters == [], do: relation, else: Map.update!(relation, "source_table", &(&1 <> "_kept"))
  end

  defp led_to_kept(table) do
    Map.update(table, "associations", %{}, fn associations ->
      Map.new(associations, fn
        {name, %{"where" => _filters, "to" => to} = association} ->
          {name, association |> Map.delete("where") |> Map.put("to", to <> "_kept")}

        other ->
          other
      end)
    end)
  end

  def load(%{"schema_version" => 3} = document),
    do: document |> Jason.encode!() |> Selecto.Domain.load_json()

  def load(document), do: SelectoTest.ElixirDomain.load(document)

  def engine(db, document, tenant) do
    {:ok, domain} = load(document)
    engine = Selecto.configure!(domain, db.connection, adapter: db.adapter)
    if tenant, do: Selecto.with_tenant(engine, tenant), else: engine
  end

  # Format 3 answers nobody who does not say for which tenant they ask.
  def same_as_copy(db, read, "3 " <> name, {"none", nil}, _without) when name not in @shared do
    for copy? <- [false, true] do
      assert {:error, error} = rows(fn -> query(db, read, nil, "3 " <> name, copy?) end)
      # A condition that cannot follow to the new root is refused before that.
      retargeted? = error.code == :retarget and read["retarget"] != nil
      assert error.code == :missing_tenant_scope or retargeted?
    end
  end

  # What the engine refuses of format 3, for every caller.
  def same_as_copy(db, read, "3 computed" = name, {_caller, tenant}, _without) do
    assert {:error, error} = rows(fn -> query(db, read, tenant, name, false) end)
    assert error.code == :unsupported_feature
  end

  def same_as_copy(db, read, name, {caller, tenant}, without) do
    [got, want] =
      for copy? <- [false, true],
          do: rows(fn -> query(db, read, tenant, name, copy?) end)

    case {got, want} do
      {{:error, error}, {:error, on_copy}} ->
        # What the database cannot do, it cannot do on the copy either.
        assert {error.code, error} == {on_copy.code, error}

        assert unable?(read, name, without) or (error.code == :retarget and is_nil(tenant)),
               inspect(error)

      _answers ->
        assert got == want
        assert got == plain(expected(read, name)[caller])
    end
  end

  defp expected(read, "3 " <> name),
    do: format_3()["reads"][read["id"]][name] || read["rows"][name]

  defp expected(read, name), do: read["rows"][name]

  defp unable?(read, name, without) do
    Enum.any?(without, fn
      {:join, type} -> String.ends_with?(name, "_#{type}")
      {:read, id} -> read["id"] == id
      _write -> false
    end)
  end

  def rows(query) do
    query = query.()

    case Selecto.execute(query) do
      {:ok, {rows, _columns, _aliases}} -> plain(rows)
      {:error, error} -> {:error, error}
    end
  rescue
    error in Selecto.Builder.ScopeRefusal -> {:error, Selecto.Error.from_reason(error)}
    error in Selecto.Error -> {:error, error}
    # Without a tenant, some conditions cannot follow a query to its new root.
    error in Selecto.Retarget.Error -> {:error, %{code: :retarget, error: error}}
  end

  defp query(db, asked, tenant, name, copy?) do
    form = if copy?, do: &copied/1, else: & &1
    format = if String.starts_with?(name, "3 "), do: "3 ", else: ""
    engine = engine(db, form.(document(name)), tenant)
    built = asked(engine, asked, &engine(db, form.(document(format <> &1)), tenant))

    case asked["union"] do
      nil -> built
      union -> Selecto.union(built, asked(engine, union, nil))
    end
  end

  defp asked(engine, asked, other) do
    query = Enum.reduce(asked["where"] || [], engine, &Selecto.filter(&2, filter(&1)))
    query = if target = asked["retarget"], do: Selecto.retarget(query, target), else: query
    {below, fields} = Enum.split_with(asked["select"], &below?/1)
    query = Selecto.select(query, Enum.map(fields, &selected/1))

    query =
      if below == [],
        do: query,
        else: Selecto.subselect(query, Enum.map(below, &below(engine, &1)))

    query = if group = asked["group"], do: Selecto.group_by(query, group), else: query
    member(query, asked["member"], other)
  end

  defp below?([kind, _association, _fields]) when kind in ["rows", "count", "sum"], do: true
  defp below?(_item), do: false

  defp selected(["count_all"]), do: Expr.count("*")
  defp selected(["count", field]), do: {:count, field}
  defp selected(["total", field]), do: {:sum, field}
  defp selected(field) when is_binary(field), do: field

  defp below(engine, [kind, association, fields]) do
    target = engine.domain.source.associations[association].queryable
    format = %{"rows" => :json_agg, "count" => :count, "sum" => :sum}[kind]

    %{
      fields: List.wrap(fields),
      target_schema: target,
      join_path: [association],
      format: format,
      alias: "#{kind}_#{association}"
    }
  end

  defp filter(filter), do: Selecto.Domain.Contract.ComputedPredicates.to_filter(filter)

  defp member(query, nil, _other), do: query

  defp member(query, member, other) do
    selected = Selecto.select(other.(member["domain"]), member["select"])

    Selecto.with_cte(query, member["name"], fn -> selected end,
      columns: member["select"],
      join: [owner_key: member["owner_key"], related_key: member["related_key"], type: :inner]
    )
    |> Selecto.filter({member["name"] <> "." <> member["related_key"], :not_null})
  end

  # Rows and collections in one form for all databases, in one order.
  def plain(rows), do: rows |> Enum.map(fn row -> row |> Enum.map(&value/1) end) |> Enum.sort()

  # Some databases answer an empty collection with NULL.
  defp value(empty) when empty in [nil, []], do: nil
  defp value(true), do: 1
  defp value(false), do: 0
  defp value(%Decimal{} = value), do: value |> Decimal.to_float() |> value()
  defp value(value) when is_float(value) and trunc(value) == value, do: trunc(value)

  defp value(<<first, _::binary>> = text) when first in ~c"[{",
    do: text |> Jason.decode!() |> value()

  defp value(text) when is_binary(text) do
    case Integer.parse(text) do
      {number, ""} -> number
      _text -> text
    end
  end

  # A collection of one field lists its values.
  defp value(%{} = row) when map_size(row) == 1, do: row |> Map.values() |> hd() |> value()
  defp value(%{} = row), do: Map.new(row, fn {key, item} -> {key, value(item)} end)
  defp value(list) when is_list(list), do: list |> Enum.map(&value/1) |> Enum.sort()
  defp value(value), do: value

  # -- beside the case file --------------------------------------------------------

  @joined %{
    7 => [[1, 1], [2, 1], [3, nil], [4, 4], [4, 7], [7, nil]],
    8 => [[5, 5], [6, nil]]
  }
  @reached %{
    7 => [[1, 1], [2, nil], [3, 4], [3, 7], [4, nil]],
    8 => [[1, 5], [2, nil]]
  }

  # A shared table is not to lead to a tenant's: such a domain does not load. A builder that
  # is given one all the same holds both limits: the rows are of the order's tenant and
  # within the filter.
  def past_shared(db, {type, retarget?, caller}) do
    fill(db)

    lines = %{
      "queryable" => "lines",
      "owner_key" => "id",
      "related_key" => "product_id",
      "cardinality" => "many"
    }

    document =
      changed(document("shop"), [
        [["schemas", "products", "required_filters"], []],
        [["schemas", "products", "associations", "sold"], lines],
        [
          ["joins"],
          %{"product" => %{"type" => "left", "joins" => %{"sold" => %{"type" => type}}}}
        ]
      ])

    {tenant, limit, tenants} =
      case caller do
        "7" -> {7, nil, [7]}
        "8" -> {8, nil, [8]}
        "a list of one" -> {nil, [8], [8]}
        "a list of two" -> {nil, [7, 8], [7, 8]}
      end

    want =
      for tenant <- tenants,
          row <- if(retarget?, do: @reached, else: @joined)[tenant],
          type == "left" or List.last(row) != nil,
          do: row

    # A new root has each of its rows once.
    want = if retarget?, do: Enum.uniq(want), else: want

    for form <- [& &1, &copied/1] do
      got =
        rows(fn ->
          query = part(db, form.(document), tenant)

          query =
            if limit,
              do: Selecto.Tenant.host_filter(query, {"tenant_id", {:in, limit}}),
              else: query

          if retarget?,
            do: query |> Selecto.retarget("product") |> Selecto.select(["id", "sold.id"]),
            else: Selecto.select(query, ["id", "product.sold.id"])
        end)

      case got do
        {:error, error} ->
          assert error.code in [:missing_tenant_scope, :unsupported_feature],
                 inspect(error)

        rows ->
          assert Enum.sort(rows) == Enum.sort(want)
      end
    end
  end

  defp part(db, document, tenant) do
    assert {:error, %Selecto.Error{code: :shared_to_tenant}} = load(document)
    domain = SelectoTest.ElixirDomain.unchecked(document)
    engine = Selecto.configure_part!(domain, db.connection, adapter: db.adapter)
    if tenant, do: Selecto.with_tenant(engine, tenant), else: engine
  end

  # Line 3, of order 2, has a pen too, but is hidden.
  def aggregate_beside(db, form, type) do
    fill(db)
    document = pens_beside(form, type)

    for copy <- [& &1, &copied/1] do
      case rows(fn -> db |> engine(copy.(document), 7) |> Selecto.select(["id", "pens"]) end) do
        {:error, error} -> assert error.code == :unsupported_feature
        rows -> assert rows == [[1, 3], [2, nil], [3, nil], [4, nil], [7, nil]]
      end
    end
  end

  defp pens_beside("3 ", type) do
    pens = %{
      "kind" => "association_aggregate",
      "association" => "lines",
      "function" => "sum",
      "field" => "qty",
      "where" => [["eq", "product.name", "pen"]]
    }

    integer = %{"type" => "integer"}
    shop = document("3 shop")

    changed(shop, [
      [["source", "field_order"], ["id", "tenant_id", "pens"]],
      [
        ["source", "columns"],
        %{"id" => integer, "tenant_id" => integer, "pens" => Map.put(integer, "computed", pens)}
      ],
      [["source", "associations"], Map.take(shop["source"]["associations"], ["lines"])],
      [["schemas", "lines", "associations", "product", "join"], type],
      [["retarget"], %{"targets" => %{"lines" => %{}}}]
    ])
  end

  defp pens_beside("", type) do
    pens = %{
      "kind" => "association_aggregate",
      "association" => "lines",
      "function" => "sum",
      "field" => "qty"
    }

    pens = Map.put(pens, "where", ["eq", "product.name", "pen"])
    integer = %{"type" => "integer"}

    changed(document("shop"), [
      [["source", "fields"], ["id", "tenant_id", "pens"]],
      [
        ["source", "columns"],
        %{"id" => integer, "tenant_id" => integer, "pens" => Map.put(integer, "computed", pens)}
      ],
      [
        ["source", "associations"],
        Map.take(document("shop")["source"]["associations"], ["lines"])
      ],
      [
        ["joins"],
        %{"lines" => %{"type" => "left", "joins" => %{"product" => %{"type" => type}}}}
      ],
      [["retarget"], %{}]
    ])
  end

  # -- writes ----------------------------------------------------------------------

  def written(db, write, without) do
    fill(db)
    before = contents(db)
    {document, operation} = write(write)
    {:ok, domain} = load(document)
    engine = Selecto.configure!(domain, db.connection, adapter: db.adapter)
    engine = if tenant = write["tenant"], do: Selecto.with_tenant(engine, tenant), else: engine
    result = SelectoUpdato.execute(operation.(domain), engine)
    now = contents(db)

    case result do
      {:ok, _written} -> assert write["expect"] == "stored"
      {:error, _refused} -> assert now == before
    end

    with {:error, error} <- result, false <- unable_write?(write, without) do
      case write["expect"] do
        "refused" -> :ok
        code -> assert {to_string(error.type), error} == {code, error}
      end
    end

    if match?({:ok, _}, result) or not unable_write?(write, without) do
      for {table, rows} <- write["after"] || %{}, {id, want} <- rows do
        row = now[table][String.to_integer(id)]

        if is_nil(want),
          do: assert(is_nil(row)),
          else: assert(Map.take(row || %{}, Map.keys(want)) == want)
      end
    end
  end

  defp unable_write?(write, without) do
    (write["operation"] == "upsert" and :upserts in without) or
      (write["children"] != nil and :nested in without)
  end

  def contents(db) do
    for {table, columns} <- all()["tables"], into: %{} do
      names =
        for column <- String.split(columns, ", "),
            not String.starts_with?(column, "UNIQUE"),
            not String.ends_with?(column, "id)"),
            do: column |> String.split(" ") |> hd()

      rows = sql(db, "SELECT #{Enum.join(names, ", ")} FROM #{table}")
      {table, Map.new(rows, fn row -> {hd(row), names |> Enum.zip(row) |> Map.new()} end)}
    end
  end

  defp write(%{"domain" => "3 " <> _name = name} = write) do
    document = document(name)
    children = write["children"]

    # Selecto writes the tenant and the key of the row above.
    ours = &Map.update(&1, "set", nil, fn set -> set && Map.delete(set, "tenant_id") end)
    children = children && Map.update!(children, "rows", fn rows -> Enum.map(rows, ours) end)

    document =
      if children["sync"],
        do: put_in(document, ["source", "associations", "lines", "left_out"], "delete"),
        else: document

    {document, fn domain -> operation(domain, ours.(write), children) end}
  end

  defp write(%{"domain" => name} = write) do
    document = document(name)
    children = write["children"]

    document = document |> given_keys() |> given_below()

    document =
      if children,
        do:
          update_in(
            document,
            ["writes", "relationships", children["relationship"]],
            &way(&1, children["sync"])
          ),
        else: document

    {document, fn domain -> operation(domain, write, children) end}
  end

  defp given_below(document) do
    relationships =
      Map.new(document["writes"]["relationships"] || %{}, fn {name, relationship} ->
        {name, update_in(relationship["domain"], &given_keys/1)}
      end)

    if relationships == %{},
      do: document,
      else: put_in(document, ["writes", "relationships"], relationships)
  end

  # A declared foreign key says here that the caller gives it.
  defp given_keys(%{"writes" => %{"constraints" => %{"foreign_keys" => keys}}} = document) do
    keys = Map.new(keys, fn {field, key} -> {field, Map.put(key, "source", "input")} end)
    put_in(document, ["writes", "constraints", "foreign_keys"], keys)
  end

  defp given_keys(document), do: document

  # A graph that lists only the rows it writes, or all rows that are to stay.
  defp way(relationship, sync?) do
    relationship
    |> Map.put("write", %{"modes" => [if(sync?, do: "full_set", else: "delta")]})
    |> Map.put("delete_missing", sync? == true)
    |> Map.delete("strategy")
    |> put_in(["domain", "writes", "scope"], %{"tenant" => %{"field" => "tenant_id"}})
  end

  defp operation(domain, write, children) do
    set = write["set"] || %{}
    set = if children, do: Map.put(set, children["relationship"], below_rows(children)), else: set
    new = SelectoUpdato.new(domain)

    case write["operation"] do
      "insert" ->
        SelectoUpdato.insert(new, set)

      "update" ->
        new |> keyed(write["key"]) |> SelectoUpdato.update(set)

      "delete" ->
        new |> keyed(write["key"]) |> SelectoUpdato.delete()

      "upsert" ->
        new
        |> SelectoUpdato.upsert(set)
        |> SelectoUpdato.conflict_target(write["conflict"])
        |> Map.put(:upsert_update_fields, write["update"])
    end
  end

  defp keyed(operation, key), do: Enum.reduce(key, operation, &SelectoUpdato.filter(&2, &1))

  defp below_rows(%{"rows" => rows, "sync" => true}),
    do: Enum.map(rows, &Map.merge(&1["key"] || %{}, &1["set"] || %{}))

  defp below_rows(%{"rows" => rows}) do
    Enum.group_by(
      rows,
      &if(&1["operation"] == "insert", do: "create", else: &1["operation"]),
      &Map.merge(&1["key"] || %{}, &1["set"] || %{})
    )
  end
end
