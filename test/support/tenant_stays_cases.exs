Code.require_file("tenant_spellings.exs", __DIR__)

defmodule SelectoTest.TenantStaysCases do
  @moduledoc false
  # Writes that give a stored row its tenant. A row keeps the
  # tenant that it has. The writes and their outcomes are in tenant_stays_cases.json. The
  # tests of an adapter load this file and give the database.

  alias SelectoTest.TenantSpellings

  @path Path.join(__DIR__, "tenant_stays_cases.json")
  @external_resource @path
  @cases @path |> File.read!() |> Jason.decode!()

  # `without`: what the database's adapter does not write (`:graphs`).
  defmacro __using__(opts) do
    quote do
      alias SelectoTest.{TenantStaysCases, TenantSpellings}
      @without unquote(opts)[:without] || []

      for spelling <- TenantSpellings.names() do
        @spelling spelling
        @tag timeout: 1_200_000
        test "tenants named by #{spelling}", %{db: db} do
          cases = TenantStaysCases.cases(@spelling, @without)
          TenantSpellings.create_tables(db, cases, @spelling)
          run = &TenantStaysCases.run(db, &1)
          assert TenantSpellings.wrong(db, cases, @spelling, run) == []

          if @spelling == :uuid,
            do: assert(TenantStaysCases.capitals(db, cases) == TenantSpellings.native_uuid?(db))
        end
      end

      test "an upsert keeps the tenant of a column whose type is not known", %{db: db} do
        assert Enum.uniq(TenantSpellings.untyped_upserts(db)) == [{true, [[1]]}]
      end
    end
  end

  @doc "The cases of `spelling`, each with its domain."
  def cases(spelling, without) do
    cases = TenantSpellings.cases(@cases, spelling)
    domains = cases["domains"]

    Map.update!(cases, "cases", fn list ->
      # Also with the join table in the spelling that only this runtime has.
      through =
        for %{"id" => id, "domain" => "linked_colour"} = tenant_case <- list,
            do: %{tenant_case | "id" => id <> "-join-through"}

      for tenant_case <- list ++ through,
          :graphs not in without or not Map.has_key?(tenant_case["write"], "graph"),
          not Map.has_key?(tenant_case["write"], "api") or
            Code.ensure_loaded?(SelectoApi.EngineWriteHandler),
          do: Map.update!(tenant_case, "domain", &domains[&1])
    end)
  end

  @doc "Whether a row takes the uuid of its own tenant in capitals."
  def capitals(db, cases) do
    TenantSpellings.fill(db, cases)
    same = Enum.find(cases["cases"], &(&1["id"] == "free-none-same-update"))

    case run(db, update_in(same, ["write", "set", "tenant_id"], &String.upcase/1)) do
      {:ok, _result} -> true
      {:error, %{type: :cardinality_mismatch}} -> false
    end
  end

  # A write that found no row with the tenant that it gives says how the host moves one.
  def run(db, tenant_case) do
    result = execute(db, tenant_case)

    case {result, tenant_case} do
      {{:error, %{type: :cardinality_mismatch, message: message}},
       %{"write" => %{"op" => _single}}} ->
        if message =~ "its own SQL, or with a domain that does not declare the tenant",
          do: result,
          else: {:error, :no_way_out_named}

      _other ->
        result
    end
  end

  defp execute(db, %{"write" => write} = tenant_case) do
    domain = domain(tenant_case)
    engine = engine(db, domain, tenant_case)

    case write do
      %{"batch" => writes} ->
        operations = Enum.with_index(writes, &{&2, operation(domain, &1)})
        SelectoUpdato.run(%SelectoUpdato.Multi{operations: operations}, engine)

      %{"action" => name, "target" => target, "inputs" => inputs} ->
        engine
        |> SelectoUpdato.action(name)
        |> SelectoUpdato.target(target)
        |> SelectoUpdato.inputs(inputs)
        |> SelectoUpdato.execute(capability_resolver: fn _request, _context -> :enabled end)

      %{"api" => request} ->
        apply(SelectoApi.EngineWriteHandler, :execute, [engine, request])

      write ->
        SelectoUpdato.execute(operation(domain, write), engine)
    end
  end

  # The engine has a tenant only where the case gives one.
  defp engine(db, domain, tenant_case) do
    engine = Selecto.configure!(domain, db.connection, adapter: db.adapter)
    if id = tenant_case["engine"], do: Selecto.with_tenant(engine, id), else: engine
  end

  defp operation(domain, %{"graph" => graph} = write) do
    values = values(graph, write["sync"] == true)

    case graph do
      %{"op" => "insert", "id" => id} ->
        domain |> SelectoUpdato.new() |> SelectoUpdato.insert(Map.put(values, "id", id))

      %{"op" => "update", "id" => id} ->
        operation(domain, %{"op" => "update", "ids" => [id], "set" => values})
    end
  end

  defp operation(domain, %{"op" => "insert", "set" => set}),
    do: domain |> SelectoUpdato.new() |> SelectoUpdato.insert(set)

  defp operation(domain, %{"op" => "upsert", "set" => set, "conflict" => conflict}) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(set)
    |> SelectoUpdato.conflict_target(Enum.map(conflict, &String.to_atom/1))
  end

  defp operation(domain, %{"op" => "update", "set" => set, "ids" => ids} = write) do
    set =
      Map.new(set, fn
        {field, %{"field" => other}} -> {field, SelectoUpdato.Mutation.field(other)}
        assigned -> assigned
      end)

    operation =
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(set)
      |> SelectoUpdato.filter({"id", :in, ids})
      |> filter_by(write["where"] || %{})

    if write["rows"] == "any",
      do: operation,
      else: SelectoUpdato.expected_cardinality(operation, {:exactly, length(ids)})
  end

  defp filter_by(operation, where),
    do: Enum.reduce(where, operation, &SelectoUpdato.filter(&2, &1))

  # A row with those below it: the changes of a collection, or the whole of it. There the
  # database makes the id of a new row.
  defp values(row, sync?) do
    Map.new(Map.get(row, "nodes", %{}), fn {name, rows} ->
      changes = Enum.map(rows, &{change(&1["op"]), Map.put(values(&1, sync?), "id", &1["id"])})

      if sync?,
        do:
          {name,
           Enum.map(changes, fn {change, set} ->
             if change == "create", do: Map.delete(set, "id"), else: set
           end)},
        else: {name, Enum.group_by(changes, &elem(&1, 0), &elem(&1, 1))}
    end)
    |> Map.merge(row["set"])
  end

  defp change("insert"), do: "create"
  defp change(operation), do: operation

  defp domain(%{"id" => id, "domain" => domain, "write" => write, "limit" => limit}) do
    domain
    |> spelled()
    |> join_through(String.ends_with?(id, "-join-through"))
    |> put_way(write["sync"] == true)
    |> keep(write)
    |> Map.put(:required_filters, limits(limit))
  end

  defp join_through(domain, false), do: domain

  defp join_through(domain, true) do
    update_in(domain, [:source, :associations, :colours], fn association ->
      association |> Map.delete(:through) |> Map.put(:join_through, "st_order_labels")
    end)
  end

  # The conditions of the host.
  defp limits(columns), do: for({column, ids} <- columns, do: {column, {:in, ids}})

  defp put_way(domain, sync?) do
    update_in(domain, [:writes], fn writes ->
      writes
      |> put_in([:operations, :update, :expected_cardinality], :many)
      |> put_source()
      |> put_scope()
      |> Map.update(:relationships, %{}, fn relationships ->
        Map.new(relationships, fn {name, relationship} ->
          {name,
           Map.merge(relationship, %{
             domain: put_way(relationship.domain, sync?),
             delete_missing: sync?,
             write: %{modes: [if(sync?, do: :full_set, else: :delta)]}
           })}
        end)
      end)
    end)
  end

  defp put_source(%{constraints: %{foreign_keys: keys}} = writes) do
    keys = Map.new(keys, fn {field, key} -> {field, Map.put(key, :source, :input)} end)
    %{writes | constraints: %{foreign_keys: keys}}
  end

  defp put_source(writes), do: writes

  defp put_scope(%{scope: %{tenant: _tenant}} = writes),
    do: put_in(writes, [:scope, :tenant, :required], true)

  defp put_scope(writes), do: writes

  # An upsert here updates each field that it is given and that may be updated.
  defp keep(domain, %{"op" => "upsert", "set" => set, "update" => updated} = write) do
    # MySQL and MariaDB take an upsert only if the domain declares one unique key.
    target = Enum.map(write["conflict"], &String.to_atom/1)

    domain =
      update_in(
        domain,
        [:writes, :operations, :upsert],
        &Map.put(&1, :conflict_targets, [target])
      )

    Enum.reduce(Map.keys(set) -- updated, domain, fn field, domain ->
      put_in(domain, [:writes, :fields, String.to_atom(field), :updatable], false)
    end)
  end

  defp keep(domain, _write), do: domain

  # The document in the spelling of an Elixir domain.
  # Such a domain names no version of the document format.
  defp spelled(%{} = map) do
    map
    |> Map.delete("schema_version")
    |> Map.new(fn
      {key, value}
      when key in ["source_table", "relation", "name", "tenant_field"] and is_binary(value) ->
        {String.to_atom(key), value}

      {key, value} ->
        {String.to_atom(key), spelled(value)}
    end)
  end

  defp spelled(list) when is_list(list), do: Enum.map(list, &spelled/1)
  defp spelled(value) when is_binary(value), do: String.to_atom(value)
  defp spelled(value), do: value
end
