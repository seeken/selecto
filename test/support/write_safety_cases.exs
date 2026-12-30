Code.require_file("elixir_domain.exs", __DIR__)

defmodule SelectoTest.WriteSafetyCases do
  @moduledoc false
  # Runs the shared write-safety cases (test/fixtures/write_safety): every way
  # into a write, under every limit of a host, with every attack on it. The cases
  # state the outcome. This file says how each way is taken here; the tests of an
  # adapter load it and give the database.
  #
  # Each case runs with a domain as Elixir code writes it, and once more with one of
  # format 3 where that can say the same. "3 " before its name marks the second.

  @path Path.expand("../fixtures/write_safety/cases.v1.json", __DIR__)
  @external_resource @path
  # Those of a table that all tenants share. Tables, rows and domains of the same
  # name are the same in both files.
  @shared_path Path.expand("../fixtures/write_safety/shared.v1.json", __DIR__)
  @external_resource @shared_path
  @shared @shared_path |> File.read!() |> Jason.decode!()
  @document @path
            |> File.read!()
            |> Jason.decode!()
            |> Map.merge(@shared, fn
              section, cases, shared when section in ["tables", "rows", "domains"] ->
                Map.merge(cases, shared, fn _name, same, same -> same end)

              "cases", cases, shared ->
                cases ++ shared

              _header, value, _shared ->
                value
            end)

  # The same domains in format 3, by their names.
  @format_3_path Path.expand("../fixtures/write_safety/domains.v3.json", __DIR__)
  @external_resource @format_3_path
  @format_3 @format_3_path |> File.read!() |> Jason.decode!()

  # Combinations that this library does not have. "*" stands for every name.
  @absent [
    {"published", "*", "*", "*", "a domain has one write path, public or not"},
    {"batch", "*", "*", "*", "named operations (multi) are the only batch"},
    {"http", "*", "*", "*", "HTTP requests are served by another package"},
    {"*", "*", "reserved_metadata", "*", "a caller gives no metadata with a write"},
    {"nested_update", "*", "reused_key", ~r/_by_code$/,
     "a child is named by its identity fields"},
    {"action", "guard_query", "*", "*", "an action takes no guarding query"},
    {"guarded", "context_filter", "*", "*", "a context limits writes, not queries"},
    {"multi", "guard_query", "*", "*", "a named operation takes no guarding query"},
    {"multi", "command_scope", "*", "*", "a named operation takes no scope of its own"},
    {"*", "shared", "request", ~r/^(command|overlay)$/,
     "a write takes no words of its own and no overlay"},
    {"multi", "*", "*", "delete", "named operations insert and update"},
    {"multi", "*", "*", "upsert", "named operations insert and update"},
    {"nested_insert", "command_scope", "*", "*", "a child takes no scope of its own"},
    {"nested_update", "command_scope", "*", "*", "a child takes no scope of its own"},
    {"sync", "command_scope", "*", "*", "a child takes no scope of its own"}
  ]

  # The codes that stand for each neutral class. A row out of reach and a
  # reference out of reach both leave a write short of its row.
  @classes %{
    "not_found" => [:cardinality_mismatch, :ambiguous_candidate_identity],
    "reference" => [:cardinality_mismatch],
    "left_limit" => [:tenant_mismatch, :query_rule_violation, :cardinality_mismatch],
    "missing_limit" => [
      :missing_tenant_scope,
      :tenant_conflict_target_missing,
      :query_enforcement_unsupported_operation,
      :no_tenant_field
    ],
    "mixed_tenants" => [:tenant_scope_mismatch],
    "invalid_write" => [
      :invalid_write,
      :invalid_graph,
      :query_rule_not_evaluable,
      :write_field_not_writable
    ],
    "unsupported" => [
      :required_data_rule_pending,
      :delete_rule_strategy_unsupported,
      :upsert_rule_strategy_unsupported
    ],
    "conflict" => [:native_constraint_violation, :database_unique_violation],
    "reserved_metadata" => [:reserved_metadata],
    "context_mismatch" => [:db_context_tenant_mismatch],
    "invalid_domain" => [
      :invalid_domain,
      :invalid_tenant_field,
      # In a document of format 3.
      "invalid_rows",
      "missing_rows",
      "ownership_contradiction",
      "shared_to_tenant",
      "unknown_domain_key"
    ]
  }

  # Cases that a domain of format 3 cannot state, beside those whose domain is not in
  # domains.v3.json.
  @not_in_format_3 [
    {~r"^shared/engine_tenant/(insert|update)_reference$",
     "a shared table never leads to a table with tenants"},
    {~r"^shared/graph/(open_child|tenant_child|root_insert_(open|tenant)_child|root_update_tenant)",
     "every table says whose rows it holds, and a shared row owns no tenant's"},
    {~r"^shared/graph/(shared_child_open_grandchild|limited_parent_shared_child)",
     "every table says whose rows it holds, and a tenant's row owns no shared one"},
    {~r"^shared/unmarked/", "every table says whose rows it holds"}
  ]

  # What the engine refuses of a domain of format 3, with what the caller or the domain has to
  # do instead, if there is something: then the case has to end as stated.
  @refused_in_format_3 [
    {:tenant_never_named, [:missing_tenant_scope], nil},
    {:action, [:missing_action_execution, :invalid_action_intent], nil},
    {:upsert_below, [:conflict_target_not_declared, :missing_tenant_scope], nil},
    {:delete_above, [:unsupported_feature, :missing_tenant_scope], :nothing_below},
    {:delete_between, [:unsupported_feature], :nothing_further},
    {:list_between, [:invalid_graph], :nothing_further},
    {:tenant_not_bound, [:missing_tenant_scope], :tenant_bound},
    {:key_of_nobody, [:cardinality_mismatch, :missing_tenant_scope], nil},
    {:leave_below, [:query_rule_violation, :cardinality_mismatch], nil},
    {:new_row_in_list, [:write_field_not_writable, :missing_tenant_scope, :cardinality_mismatch],
     :without_key}
  ]

  @changing ~r/^\s*(?:INSERT|UPDATE|DELETE|MERGE|REPLACE|WITH\b.*\b(?:INSERT INTO|UPDATE|DELETE FROM|MERGE INTO))\b/is

  def absent, do: @absent

  # A runtime without a database context runs no case that binds a tenant to one.
  def cases(databases \\ []) do
    for shape <- @document["cases"],
        Enum.all?(shape["databases"] || [], &(&1 in databases)),
        format <- [nil, 3],
        format == nil or in_format_3?(shape),
        form <- forms(shape),
        do: shape |> in_format(format) |> Map.put("form", form)
  end

  def name(%{"id" => id, "form" => form} = shape) do
    if(shape["format"], do: "3 ", else: "") <>
      id <> if(form == "engine", do: "", else: " #{form}")
  end

  # -- Format 3 -----------------------------------------------------------------

  defp in_format_3?(%{"id" => id} = shape) do
    Enum.all?(used_domains(shape), &is_map_key(@format_3["domains"], &1)) and
      not Enum.any?(@not_in_format_3, fn {stated, _reason} -> id =~ stated end)
  end

  defp used_domains(shape) do
    members = for %{"members" => members} <- shape["writes"], member <- members, do: member
    [shape["domain"] | Enum.map(members, & &1["domain"])]
  end

  defp in_format(shape, nil), do: shape

  defp in_format(shape, 3) do
    writes =
      for write <- shape["writes"] do
        case write do
          %{"members" => members} ->
            %{write | "members" => Enum.map(members, &%{&1 | "domain" => "3 " <> &1["domain"]})}

          _other ->
            write
        end
      end

    Map.merge(shape, %{"format" => 3, "domain" => "3 " <> shape["domain"], "writes" => writes})
  end

  def refusals_in_format_3, do: @refused_in_format_3

  # The refusals of @refused_in_format_3 that a case meets.
  def refused_in_format_3(%{"format" => 3} = shape),
    do: Enum.filter(@refused_in_format_3, fn {what, _codes, _instead} -> meets?(shape, what) end)

  def refused_in_format_3(_shape), do: []

  defp meets?(shape, :action), do: shape["way"] == "action"

  defp meets?(shape, :upsert_below),
    do: Enum.any?(children_of(shape), &(&1["operation"] == "upsert"))

  defp meets?(shape, :delete_above) do
    "3 " <> name = shape["domain"]
    associations = Map.values(@format_3["domains"][name]["source"]["associations"])

    Enum.any?(associations, & &1["owned"]) and
      Enum.any?(shape["writes"], &(&1["command"]["operation"] == "delete"))
  end

  # A row of the shared steps has marks below.
  defp meets?(%{"domain" => "3 rates_shared_steps"} = shape, :delete_between),
    do: Enum.any?(children_of(shape), &(&1["operation"] == "delete"))

  defp meets?(shape, :list_between), do: shape["domain"] == "3 rates_shared_steps_sync"

  # An upsert that is to be refused because only a filter names the tenant.
  defp meets?(%{"attack" => "dropped_limit"} = shape, :tenant_never_named),
    do: meets?(shape, :tenant_not_bound)

  # A filter on the tenant's column limits the rows, and does not say for whom a write is.
  # What a caller gives with a single write does.
  defp meets?(%{"domain" => "3 " <> name} = shape, :tenant_not_bound) do
    is_map(@format_3["domains"][name]["source"]["rows"]) and
      Enum.any?(shape["limits"], &(&1["field"] == "tenant_id")) and
      not Enum.any?(shape["limits"], &(&1["kind"] == "engine_tenant")) and
      not Enum.any?(shape["limits"], fn limit ->
        limit["kind"] == "context_filter" and limit["field"] == "tenant_id" and
          shape["way"] in ["single", "guarded", "multi"]
      end) and
      not Enum.any?(shape["writes"], &is_map_key(&1["command"]["scope"] || %{}, "tenant_id"))
  end

  defp meets?(shape, :key_of_nobody),
    do: String.ends_with?(shape["id"], ["/shared_key_absent", "/shared_key_per_tenant"])

  defp meets?(shape, :leave_below),
    do: shape["id"] =~ ~r"^(nested_update|sync)/required_filter/may_leave/"

  defp meets?(shape, :new_row_in_list) do
    shape["way"] == "sync" and
      Enum.any?(children_of(shape), &is_map_key(&1["set"] || %{}, "id"))
  end

  defp meets?(_shape, _what), do: false

  defp children_of(shape),
    do: Enum.flat_map(shape["writes"], &below(&1["children"]))

  defp below(children), do: Enum.flat_map(children || [], &[&1 | below(&1["children"])])

  defp instead(shape, :nothing_below), do: Map.update!(shape, "domain", &(&1 <> " alone"))
  defp instead(shape, :nothing_further), do: Map.update!(shape, "domain", &(&1 <> " flat"))

  defp instead(shape, :tenant_bound) do
    [tenant] =
      for %{"field" => "tenant_id", "value" => tenant} <- shape["limits"], uniq: true, do: tenant

    Map.update!(shape, "limits", &[%{"kind" => "engine_tenant", "value" => tenant} | &1])
  end

  defp instead(shape, :without_key) do
    without = fn child -> Map.update(child, "set", %{}, &Map.drop(&1, ["id", "tenant_id"])) end

    Map.update!(shape, "writes", fn writes ->
      for write <- writes, do: Map.update!(write, "children", &Enum.map(&1, without))
    end)
  end

  @doc "What is wrong with a case: each of its writes is run."
  def check(db, shape) do
    case refused_in_format_3(shape) do
      [] ->
        faults(shape["expect"], outcomes(db, shape))

      refusals ->
        codes = Enum.flat_map(refusals, fn {_what, codes, _instead} -> codes end)
        ways = Enum.map(refusals, fn {_what, _codes, instead} -> instead end)

        done =
          if nil in ways do
            []
          else
            shape = Enum.reduce(ways, shape, &instead(&2, &1))
            faults(shape["expect"], outcomes(db, shape))
          end

        outcomes = outcomes(db, shape)

        # What refuses the case as it stands may come first.
        if faults(shape["expect"], outcomes) == [],
          do: done,
          else: refusal_in_format_3(codes, outcomes) ++ done
    end
  end

  # One of the refusals, without a change of a row.
  defp refusal_in_format_3(codes, outcomes) do
    Enum.flat_map(outcomes, fn outcome ->
      cond do
        outcome.refusal == nil -> ["allowed in format 3"]
        Enum.any?(outcome.refusal.codes, &(&1 in codes)) -> []
        true -> ["refused in format 3 with another error: " <> outcome.refusal.text]
      end ++ row_faults(%{}, outcome.rows)
    end)
  end

  # A write starts from the engine that runs it, or from the domain alone.
  defp forms(%{"way" => way}) when way in ["single", "guarded"], do: ["engine", "domain"]
  defp forms(_shape), do: ["engine"]

  def absent?(shape), do: Enum.any?(@absent, &absence?(&1, shape))

  def absence?({way, limit, attack, variant, _reason}, shape) do
    {limit_of, attack_of, given} =
      case String.split(shape["id"], "/") do
        ["shared", engine, given] -> {"shared", engine, given}
        [_way, limit, attack, given] -> {limit, attack, given}
      end

    Enum.all?(
      [{way, shape["way"]}, {limit, limit_of}, {attack, attack_of}, {variant, given}],
      fn
        {%Regex{} = stated, name} -> name =~ stated
        {stated, name} -> stated in ["*", name]
      end
    )
  end

  # -- The database -------------------------------------------------------------

  def create_tables(db, key) do
    for {table, %{"columns" => columns} = shape} <- @document["tables"] do
      parts =
        for([name, type] <- columns, do: "#{name} #{if name == "id", do: key, else: type}") ++
          for fields <- shape["unique"] || [], do: "UNIQUE (#{Enum.join(fields, ", ")})"

      sql(db, "CREATE TABLE #{table} (#{Enum.join(parts, ", ")})")
    end
  end

  defp fill_tables(db) do
    for {table, rows} <- @document["rows"] do
      columns = for [name, _type] <- @document["tables"][table]["columns"], do: name

      values =
        Enum.map_join(rows, ", ", fn row ->
          "(" <> Enum.map_join(columns, ", ", &literal(row[&1])) <> ")"
        end)

      sql(db, "DELETE FROM #{table}")
      sql(db, "INSERT INTO #{table} (#{Enum.join(columns, ", ")}) VALUES #{values}")
    end
  end

  defp literal(value) when is_binary(value), do: "'#{value}'"
  defp literal(value), do: to_string(value)

  defp stored(db) do
    Map.new(@document["tables"], fn {table, %{"columns" => columns}} ->
      names = for [name, _type] <- columns, do: name
      rows = sql(db, "SELECT #{Enum.join(names, ", ")} FROM #{table}")

      {table,
       Map.new(rows, fn [id | _rest] = row ->
         {to_string(id), names |> Enum.zip(row) |> Map.new()}
       end)}
    end)
  end

  defp sql(%{adapter: adapter, connection: connection}, statement) do
    {:ok, %{rows: rows}} = adapter.execute(connection, statement, [], [])
    rows
  end

  # Records the statements that reach the driver, whichever process sends them, until the
  # tests of the module are done: a process has one tracer, so others could not trace.
  def record(functions) do
    recorder = spawn_link(fn -> recorder([]) end)

    for {module, _name, _arity} = function <- functions do
      Code.ensure_loaded!(module)
      1 = :erlang.trace_pattern(function, true, [:global])
    end

    :erlang.trace(:all, true, [:call, {:tracer, recorder}])

    ExUnit.Callbacks.on_exit(fn ->
      :erlang.trace(:all, false, [:call])
      for function <- functions, do: :erlang.trace_pattern(function, false, [:global])
    end)

    recorder
  end

  defp statements(recorder) do
    ref = :erlang.trace_delivered(:all)
    receive do: ({:trace_delivered, :all, ^ref} -> :ok)
    send(recorder, {:take, self()})
    receive do: ({:taken, statements} -> statements)
  end

  defp recorder(found) do
    receive do
      {:trace, _pid, :call, {_module, _name, [_connection, statement | _rest]}} ->
        recorder([text(statement) | found])

      {:take, caller} ->
        send(caller, {:taken, Enum.reverse(found)})
        recorder([])
    end
  end

  defp text(%{statement: statement}), do: IO.iodata_to_binary(statement)
  defp text(statement), do: IO.iodata_to_binary(statement)

  # -- The ways in --------------------------------------------------------------

  def outcomes(db, shape), do: Enum.map(shape["writes"], &outcome(db, shape, &1))

  defp outcome(db, shape, write) do
    fill_tables(db)
    statements(db.recorder)

    result =
      try do
        {engine, options} = engine(bound(db, shape["binding"]), shape["domain"], shape["limits"])
        options = options ++ context(db, shape["binding"]) ++ requested(shape["request"])

        {guard, _options} =
          engine(db, shape["domain"], shape["query_limits"] || shape["limits"])

        take(shape["way"], write, %{
          db: db,
          engine: engine,
          guard: guard,
          options: options,
          form: shape["form"],
          domain: shape["domain"],
          request: shape["request"]
        })
      rescue
        error in [Selecto.Error, ArgumentError] -> {:error, error}
      end

    refusal =
      case result do
        {:ok, _done} -> nil
        {:error, error} -> refusal(error, write)
      end

    %{refusal: refusal, statements: statements(db.recorder), rows: stored(db)}
  end

  # The database setting that the host binds to the engine's tenant.
  defp bound(db, nil), do: db

  defp bound(db, %{"setting" => setting}) do
    runtime =
      Selecto.DBContext.configure!(db.adapter, db.connection,
        allowed_roles: [db.role],
        allowed_settings: [setting],
        tenant_binding: %{setting: setting}
      )

    %{db | connection: runtime}
  end

  defp context(_db, nil), do: []

  defp context(db, %{"setting" => setting} = binding) do
    settings = if binding["tenant"], do: %{setting => to_string(binding["tenant"])}, else: %{}
    [db_context: [role: db.role, settings: settings]]
  end

  # What a request puts beside a write.
  defp requested(%{"place" => "options", "value" => value}),
    do: for({name, value} <- value, do: {String.to_atom(name), value})

  defp requested(%{"place" => "context", "value" => value}), do: [context: value]
  defp requested(_elsewhere), do: []

  # Cases about a domain that leads from a shared table to the accounts of a tenant: one of
  # orders without a tenant column, and rates that refer to an account.
  def refused_to_load?(%{"format" => 3}), do: false

  def refused_to_load?(%{"id" => id, "domain" => domain}) do
    String.starts_with?(domain, "orders_no_tenant") or
      id in ["shared/engine_tenant/insert_reference", "shared/engine_tenant/update_reference"]
  end

  def load_refusal(%{"domain" => name}) do
    with {:error, error} <- load(@document["domains"][name]), do: error.code
  end

  # The document without its way to the accounts, which no other case of it takes.
  defp safe(name) do
    document = Map.fetch!(@document["domains"], name)

    if name =~ ~r/^(rates|orders_no_tenant)/ do
      {:error, %{code: :shared_to_tenant}} = load(document)
      without_accounts(document)
    else
      document
    end
  end

  defp without_accounts(document) do
    relationships =
      Map.new(document["writes"]["relationships"] || %{}, fn {name, spec} ->
        {name,
         if(spec["domain"], do: Map.update!(spec, "domain", &without_accounts/1), else: spec)}
      end)

    document
    |> update_in(["schemas"], &Map.delete(&1, "account"))
    |> update_in(["source", "associations"], &Map.delete(&1, "account"))
    |> put_in(["writes", "relationships"], relationships)
  end

  defp document("3 " <> name) do
    case String.split(name, " ") do
      [name] ->
        Map.fetch!(@format_3["domains"], name)

      # Without its rows below.
      [name, "alone"] ->
        without_owned(@format_3["domains"][name], ["source"])

      # Without the rows below its rows below.
      [name, "flat"] ->
        document = @format_3["domains"][name]
        schemas = Map.keys(document["schemas"])
        Enum.reduce(schemas, document, &without_owned(&2, ["schemas", &1]))
    end
  end

  defp without_owned(document, table) do
    update_in(document, table, fn table ->
      Map.update(table, "associations", %{}, fn associations ->
        Map.reject(associations, fn {_name, association} -> association["owned"] end)
      end)
    end)
  end

  defp document(name), do: safe(name)

  # A domain as its host loads it, once.
  defp domain(name) do
    loaded =
      with nil <- :persistent_term.get({__MODULE__, name}, nil) do
        loaded = name |> document() |> load()
        :persistent_term.put({__MODULE__, name}, loaded)
        loaded
      end

    case loaded do
      {:ok, domain} -> domain
      {:error, error} -> raise error
    end
  end

  defp engine(db, name, limits) do
    engine = Selecto.configure!(domain(name), db.connection, adapter: db.adapter)

    Enum.reduce(limits, {engine, []}, fn
      %{"kind" => "engine_tenant", "value" => tenant}, {engine, options} ->
        {with_tenant(engine, tenant), options}

      %{"kind" => "required_predicate"} = limit, {engine, options} ->
        {Selecto.Tenant.host_filter(engine, {limit["field"], limit["value"]}), options}

      %{"kind" => "context_filter"} = limit, {engine, options} ->
        {engine, [context: %{required_filters: [{limit["field"], limit["value"]}]}] ++ options}

      _in_the_domain_or_the_write, configured ->
        configured
    end)
  end

  # A root without a tenant field takes no tenant: the engine itself refuses it.
  defp with_tenant(engine, tenant) do
    Selecto.with_tenant(engine, tenant)
  rescue
    error in ArgumentError ->
      reraise Selecto.Error.new(:no_tenant_field, error.message), __STACKTRACE__
  end

  defp take(way, %{"command" => command}, given) when way in ["single", "guarded"] do
    given
    |> operation(command)
    |> request(given.request)
    |> SelectoUpdato.execute(given.engine, given.options)
  end

  defp take("multi", %{"members" => members}, given) do
    members
    |> Enum.reduce(SelectoUpdato.multi(), fn
      %{"operation" => "insert"} = member, multi ->
        SelectoUpdato.multi_insert(
          multi,
          String.to_atom(member["name"]),
          domain(member["domain"]),
          member["set"]
        )

      %{"operation" => "update"} = member, multi ->
        SelectoUpdato.multi_update(
          multi,
          String.to_atom(member["name"]),
          domain(member["domain"]),
          filters: Enum.to_list(member["key"]),
          changes: member["set"]
        )
    end)
    |> SelectoUpdato.run(given.engine, given.options)
  end

  defp take("action", write, given) do
    given.engine
    |> SelectoUpdato.action(write["action"])
    |> SelectoUpdato.target(write["target"])
    |> SelectoUpdato.inputs(write["inputs"])
    |> SelectoUpdato.execute(
      [capability_resolver: fn _request, _context -> :enabled end] ++ given.options
    )
  end

  defp take(_nested, %{"root" => root, "relationship" => name} = write, given) do
    children = %{name => write |> children() |> stated(given.domain)}

    operation =
      if root["operation"] == "read",
        do: given |> start(root) |> SelectoUpdato.anchor(children),
        else: operation(given, Map.update!(root, "set", &Map.merge(&1, children)))

    operation
    |> SelectoUpdato.execute(given.engine, given.options)
  end

  defp request(operation, %{"place" => "command_scope", "value" => scope}),
    do: SelectoUpdato.with_tenant(operation, scope)

  defp request(operation, %{"place" => "metadata", "value" => metadata}),
    do: %{operation | metadata: Map.merge(operation.metadata, metadata)}

  defp request(operation, _elsewhere), do: operation

  # Where format 3 allows no full list, one that says nothing of itself adds rows.
  defp stated(list, "3 " <> _name) when is_list(list),
    do: %{"mode" => "full_set", "items" => list}

  defp stated(children, _domain), do: children

  defp children(%{"sync" => true, "children" => children}), do: Enum.map(children, &row/1)

  defp children(%{"children" => children}) do
    children
    |> Enum.group_by(
      &if(&1["operation"] == "insert", do: "create", else: &1["operation"]),
      &row/1
    )
    |> Map.put("mode", "delta")
  end

  defp row(child) do
    deeper =
      if child["children"], do: %{child["relationship"] => children(child)}, else: %{}

    (child["key"] || %{}) |> Map.merge(child["set"] || %{}) |> Map.merge(deeper)
  end

  defp operation(given, command) do
    operation = start(given, command)

    case command["operation"] do
      "insert" ->
        SelectoUpdato.insert(operation, command["set"])

      "update" ->
        SelectoUpdato.update(operation, command["set"])

      "delete" ->
        SelectoUpdato.delete(operation)

      "upsert" ->
        operation
        |> SelectoUpdato.upsert(command["set"])
        |> SelectoUpdato.conflict_target(command["conflict"])
        |> Map.put(:upsert_update_fields, command["update"])
    end
  end

  # The operation with its key, its own scope and its guarding query.
  defp start(given, command) do
    operation =
      if given.form == "domain",
        do: SelectoUpdato.new(domain(given.domain)),
        else: Selecto.write(given.engine)

    operation = SelectoUpdato.filters(operation, Enum.to_list(command["key"] || %{}))

    operation =
      Enum.reduce(command["scope"] || %{}, operation, fn filter, operation ->
        SelectoUpdato.with_tenant(operation, %{required_filters: [filter]})
      end)

    case command["guard"] do
      nil ->
        operation

      %{"key" => key} = guard ->
        query = Selecto.filter(given.guard, Enum.to_list(key))

        # The query may bring along members, each limited by the host to its own tenant.
        query =
          Enum.reduce(guard["members"] || [], query, fn tenant, query ->
            {member, []} =
              engine(given.db, orders_of(given.domain), [
                %{"kind" => "required_predicate", "field" => "tenant_id", "value" => tenant}
              ])

            Selecto.with_cte(query, "tenant_#{tenant}", fn -> Selecto.select(member, ["id"]) end)
          end)

        SelectoUpdato.enforce_query(operation, query)
    end
  end

  defp orders_of("3 " <> _name), do: "3 orders"
  defp orders_of(_name), do: "orders"

  # -- What is wrong with the outcomes of a case --------------------------------

  def faults(expect, outcomes) do
    refusals = for %{refusal: %{text: text}} <- outcomes, uniq: true, do: text

    differ =
      if length(refusals) > 1,
        do: ["the refusals differ: " <> Enum.join(refusals, " / ")],
        else: []

    Enum.flat_map(outcomes, &outcome_faults(expect, &1)) ++ differ
  end

  defp outcome_faults(expect, outcome) do
    ran = Enum.find(outcome.statements, &changes?/1)

    refusal_faults(expect, outcome.refusal) ++
      if(expect["statements"] == "none" and ran, do: ["ran " <> ran], else: []) ++
      row_faults(expect["rows"], outcome.rows)
  end

  # The temporary tables in which candidates are checked are left out.
  defp changes?(statement), do: statement =~ @changing and not (statement =~ "_candidate_")

  defp refusal_faults(%{"outcome" => "allowed"}, nil), do: []
  defp refusal_faults(%{"outcome" => "allowed"}, refusal), do: ["refused: " <> refusal.text]
  defp refusal_faults(_expect, nil), do: ["allowed"]

  defp refusal_faults(%{"error" => classes}, refusal) do
    if Enum.any?(classes, &Enum.any?(@classes[&1], fn code -> code in refusal.codes end)),
      do: [],
      else: ["refused with another error than #{Enum.join(classes, ", ")}: #{refusal.text}"]
  end

  # The rows after a case are those of the fixture with the changes it states.
  # Rows whose key the database gives are under "new" and compared without it.
  defp row_faults(changes, stored) do
    Enum.flat_map(@document["rows"], fn {table, rows} ->
      {new, changes} = Map.pop(changes[table] || %{}, "new", [])
      before = Map.new(rows, &{to_string(&1["id"]), &1})

      expected =
        Enum.reduce(changes, before, fn
          {key, nil}, rows -> Map.delete(rows, key)
          {key, change}, rows -> Map.update(rows, key, change, &Map.merge(&1, change))
        end)

      {known, rest} = Map.split(stored[table], Map.keys(expected))
      added = for {_key, row} <- rest, do: Map.delete(row, "id")

      wrong =
        for {key, row} <- expected, known[key] != row do
          "#{table} #{key} is #{inspect(known[key])}, expected #{inspect(row)}"
        end

      if Enum.sort(added) == Enum.sort(new),
        do: wrong,
        else: wrong ++ ["#{table} has new rows #{inspect(added)}, expected #{inspect(new)}"]
    end)
  end

  # A refusal as a caller sees it, without the key that the caller sent.
  defp refusal(error, write) do
    details = Map.get(error, :details)
    codes = [Map.get(error, :code), Map.get(error, :type), is_map(details) && details[:code]]
    last = List.last(write["members"] || write["children"] || [write["command"]]) || %{}

    keys =
      for command <- [last, write["root"], List.last(last["children"] || [])],
          command != nil,
          key <-
            [command["set"]["id"], command["set"]["account_id"]] ++
              Map.values(command["key"] || %{}),
          do: key

    text =
      for key <- [write["target"] | keys],
          key != nil,
          reduce: inspect({codes, Exception.message(error), details}) do
        text -> String.replace(text, ~r/\b#{key}\b/, "KEY")
      end

    %{codes: codes, text: text}
  end

  # -- The mark of a shared table in its domain -----------------------------------

  # A document says it and is what an exported domain is compared with; a domain that Elixir
  # code writes is none.
  def domain_cases do
    written =
      Enum.reject(
        @shared["domain_cases"],
        &(&1["check"] in ["round_trip", "fingerprint", "contract", "export"])
      )

    written ++
      for(
        shape <- @format_3["domain_cases"],
        do: %{shape | "id" => "3 " <> shape["id"], "domain" => "3 " <> shape["domain"]}
      )
  end

  # What the domain of a case ends with: the codes of its refusal, or none.
  def domain_codes(db, %{"check" => "load"} = shape) do
    case load(changed(document(shape["domain"]), shape["change"])) do
      {:ok, domain} -> if shape["id"] =~ "/child_", do: codes_below(db, domain), else: []
      {:error, error} -> load_codes(error)
    end
    |> tap(fn _codes -> statements(db.recorder) end)
  end

  # Elixir code may write the domain of rows below as it likes: a write of them checks it.
  defp codes_below(db, domain) do
    fill_tables(db)
    statements(db.recorder)

    result =
      domain
      |> Selecto.configure!(db.connection, adapter: db.adapter)
      |> Selecto.with_tenant(%{tenant_id: 10})
      |> Selecto.write()
      |> SelectoUpdato.filters([{"id", 1}])
      |> SelectoUpdato.anchor(%{
        "steps" => %{"mode" => "delta", "update" => [%{"id" => 1, "qty" => 7}]}
      })
      |> SelectoUpdato.execute()

    case {result, Enum.filter(statements(db.recorder), &changes?/1)} do
      {{:error, error}, []} -> [error.code, error.type]
      other -> [inspect(other)]
    end
  end

  # What is wrong with the domain, whether a load or the check of the domain says it.
  defp load_codes(%Selecto.Domain.Diagnostics{errors: errors}), do: Enum.map(errors, & &1.code)

  defp load_codes(%{details: %{errors: errors}} = error),
    do: [error.code, error.type | Enum.map(errors, & &1.code)]

  defp load_codes(error), do: [error.code, error.type]

  def domain_codes(db, %{"check" => "change_loaded"} = shape) do
    loaded = domain(shape["domain"])
    update_with(db, loaded, changed(loaded, shape["change"]))
  end

  def domain_codes(db, %{"check" => "round_trip"} = shape) do
    {:ok, exported} = Selecto.Domain.contract_json(domain(shape["domain"]))
    {:ok, domain} = exported |> Jason.encode!() |> Selecto.Domain.load_json()
    update_with(db, domain, domain)
  end

  def domain_codes(_db, %{"check" => check} = shape) do
    document = document(shape["domain"] <> " alone")
    # The same table with a tenant.
    columns = Map.put(document["source"]["columns"], "tenant_id", %{"type" => "integer"})
    source = %{document["source"] | "rows" => %{"tenant" => "tenant_id"}, "columns" => columns}
    plain = %{document | "source" => source}
    [marked, plain] = for document <- [document, plain], do: held(document, check)

    if marked != plain and marked != nil, do: [], else: [:not_held]
  end

  defp held(document, check) do
    {:ok, domain} = load(document)
    {:ok, contract} = Selecto.Domain.WriteContract.compile(domain)
    {:ok, exported} = Selecto.Domain.contract_json(domain)

    case check do
      "fingerprint" -> Selecto.Domain.V3.Decode.fingerprint(exported)
      "contract" -> contract.scope[:shared]
      "export" -> exported["source"]["rows"]
    end
  end

  # The update of shared/engine_tenant/update with this domain, in the place of the one
  # that was loaded. A refusal sends no statement that changes data.
  defp update_with(db, loaded, domain) do
    fill_tables(db)
    statements(db.recorder)

    result =
      loaded
      |> Selecto.configure!(db.connection, adapter: db.adapter, validate: false)
      |> Map.put(:domain, domain)
      |> Selecto.with_tenant(%{tenant_id: 10})
      |> Selecto.write()
      |> SelectoUpdato.filters([{"id", 2}])
      |> SelectoUpdato.update(%{"name" => "changed"})
      |> SelectoUpdato.execute()

    changing = Enum.filter(statements(db.recorder), &changes?/1)

    case result do
      {:ok, _done} ->
        if stored(db)["rates"]["2"]["name"] == "changed", do: [], else: [:not_changed]

      {:error, error} ->
        if changing == [], do: [error.code, error.type], else: [:sent, error.type]
    end
  end

  defp load(%{"schema_version" => 3} = document),
    do: document |> Jason.encode!() |> Selecto.Domain.load_json()

  defp load(document), do: SelectoTest.ElixirDomain.load(document)

  defp changed(domain, changes) do
    Enum.reduce(changes, domain, fn %{"path" => path, "value" => value}, domain ->
      put_at(domain, path, value)
    end)
  end

  defp put_at(map, [key | rest], value) do
    key = Enum.find(Map.keys(map), key, &(to_string(&1) == key))

    Map.put(
      map,
      key,
      if(rest == [], do: value, else: put_at(Map.get(map, key, %{}), rest, value))
    )
  end

  def domain_faults(%{"expect" => %{"outcome" => "allowed"}}, []), do: []

  def domain_faults(%{"expect" => %{"error" => classes}}, codes) do
    if Enum.any?(classes, fn class -> Enum.any?(@classes[class], &(&1 in codes)) end),
      do: [],
      else: [inspect(codes)]
  end

  def domain_faults(_shape, codes), do: [inspect(codes)]

  # -- Proof that the checks can fail -------------------------------------------

  # A case that passed fails when any part of its expectation is changed.
  def missed_faults(db) do
    [done, stopped] =
      for id <- ["single/engine_tenant/own/update", "single/engine_tenant/other_row/update"] do
        shape = Enum.find(cases(), &(&1["id"] == id))
        {shape["expect"], outcomes(db, shape)}
      end

    {allowed, done} = done
    {refused, [first | _rest] = stopped} = stopped
    other = put_in(first.refusal.text, "x")

    for {fault, expect, outcomes} <- [
          {"an allowed write expected refused", %{refused | "rows" => allowed["rows"]}, done},
          {"a change of a row not expected", %{allowed | "rows" => %{}}, done},
          {"a statement where none may run", %{allowed | "statements" => "none"}, done},
          {"a refused write expected allowed", %{refused | "outcome" => "allowed"}, stopped},
          {"a refusal of another class", %{refused | "error" => ["reserved_metadata"]}, stopped},
          {"a row that should have gone", %{refused | "rows" => %{"orders" => %{"101" => nil}}},
           stopped},
          {"two refusals that differ", refused, [other | stopped]}
        ],
        faults(expect, outcomes) == [],
        do: fault
  end

  # Children on which no tenant bears may be written with MERGE. Those under a
  # limit are written row by row, so that each row is checked. This tells the two apart on a database:
  # the statements of the same write of children, without limits and with them.
  def children_statements(db) do
    shape = Enum.find(cases(), &(&1["id"] == "sync/ownership/own/replace"))
    free = %{shape | "domain" => "orders_no_tenant_sync", "limits" => []}

    for shape <- [free, shape] do
      [%{refusal: nil, statements: statements}] = outcomes(db, shape)
      Enum.filter(statements, &changes?/1)
    end
  end

  defmacro __using__(options) do
    quote do
      alias SelectoTest.WriteSafetyCases

      for shape <- WriteSafetyCases.cases(unquote(options)[:databases] || []),
          not WriteSafetyCases.absent?(shape) do
        @shape shape
        test WriteSafetyCases.name(shape), %{db: db} do
          if WriteSafetyCases.refused_to_load?(@shape),
            do: assert(WriteSafetyCases.load_refusal(@shape) == :shared_to_tenant),
            else: assert(WriteSafetyCases.check(db, @shape) == [])
        end
      end

      for shape <- WriteSafetyCases.domain_cases() do
        @shape shape
        test shape["id"], %{db: db} do
          codes = WriteSafetyCases.domain_codes(db, @shape)
          assert WriteSafetyCases.domain_faults(@shape, codes) == []
        end
      end

      test "a broken expectation is noticed", %{db: db} do
        assert WriteSafetyCases.missed_faults(db) == []
      end

      test "every refusal of format 3 concerns a case" do
        for {what, _codes, _instead} = refusal <- WriteSafetyCases.refusals_in_format_3() do
          assert Enum.any?(
                   WriteSafetyCases.cases(),
                   &(refusal in WriteSafetyCases.refused_in_format_3(&1))
                 ),
                 inspect(what)
        end
      end

      test "every stated absence concerns a case" do
        for absence <- WriteSafetyCases.absent() do
          assert Enum.any?(WriteSafetyCases.cases(), &WriteSafetyCases.absence?(absence, &1)),
                 inspect(absence)
        end
      end
    end
  end
end
