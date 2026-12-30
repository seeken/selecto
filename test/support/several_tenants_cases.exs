Code.require_file("tenant_spellings.exs", __DIR__)

defmodule SelectoTest.SeveralTenantsCases do
  @moduledoc false
  # A host that limits a write to several tenants, or not at all, and gives its engine
  # none. A row may refer only to rows of its own tenant. The writes and their outcomes
  # are in several_tenants_cases.json. The tests of an adapter load this file and give
  # the database.

  alias SelectoTest.TenantSpellings

  @path Path.join(__DIR__, "several_tenants_cases.json")
  @external_resource @path
  @cases @path |> File.read!() |> Jason.decode!()

  # `without`: what the database's adapter does not write (`:graphs`). `holds: true` is
  # for a database whose writes lock the rows that they refer to; `db.other` is then a
  # second connection.
  defmacro __using__(opts) do
    quote do
      alias SelectoTest.{SeveralTenantsCases, TenantSpellings}
      @without unquote(opts)[:without] || []

      for spelling <- TenantSpellings.names() do
        @spelling spelling
        @tag timeout: 1_200_000
        test "tenants named by #{spelling}", %{db: db} do
          cases = SeveralTenantsCases.cases(@spelling, @without)
          TenantSpellings.create_tables(db, cases, @spelling)
          run = &SeveralTenantsCases.run(db, &1)
          assert TenantSpellings.wrong(db, cases, @spelling, run) == []
        end
      end

      if unquote(opts)[:holds] do
        test "a write holds the rows that it refers to", %{db: db} do
          assert SeveralTenantsCases.not_held(db, @without) == []
        end
      end
    end
  end

  @doc "The cases of `spelling`, each with its domain."
  def cases(spelling, without) do
    cases = TenantSpellings.cases(@cases, spelling)
    domains = cases["domains"]

    Map.update!(cases, "cases", fn list ->
      for tenant_case <- list,
          :graphs not in without or not Map.has_key?(tenant_case["write"], "graph"),
          do: Map.update!(tenant_case, "domain", &domains[&1])
    end)
  end

  @doc """
  The writes that do not wait for a transaction which moves the row that they refer to, or
  are not stored after it. One that waits holds that row until its own commit.
  """
  def not_held(db, without) do
    cases = cases(:integer, without)
    TenantSpellings.create_tables(db, cases, :integer)
    TenantSpellings.sql(db, "SET SESSION innodb_lock_wait_timeout = 1")

    for %{"id" => id} = tenant_case <- cases["cases"], held = cases["held"][id], reduce: [] do
      wrong ->
        [table, row] = held
        TenantSpellings.fill(db, cases)

        {:error, waited} =
          DBConnection.transaction(db.other, fn other ->
            move = "UPDATE #{table} SET tenant_id = 8 WHERE id = #{row}"
            TenantSpellings.sql(%{db | connection: other}, move)
            DBConnection.rollback(other, run(db, tenant_case))
          end)

        case {waited, run(db, tenant_case)} do
          {{:error, _reason}, {:ok, _result}} -> wrong
          ends -> [{id, ends} | wrong]
        end
    end
  end

  def run(db, %{"write" => write} = tenant_case) do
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
    operation =
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(set)
      |> SelectoUpdato.filter({"id", :in, ids})

    if write["rows"] == "any",
      do: operation,
      else: SelectoUpdato.expected_cardinality(operation, {:exactly, length(ids)})
  end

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

  defp domain(%{"domain" => domain, "write" => write, "limit" => limit}) do
    domain
    |> spelled()
    |> put_way(write["sync"] == true)
    |> keep(write)
    |> Map.put(:required_filters, limits(limit))
  end

  # The conditions of the host.
  defp limits(%{"or" => columns}),
    do: for({column, ids} <- columns, do: {:or, Enum.map(ids, &{column, &1})})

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

      # Its columns and values stay as the document gives them.
      {"required_filters" = key, filters} ->
        {String.to_atom(key), filters}

      {key, value} ->
        {String.to_atom(key), spelled(value)}
    end)
  end

  defp spelled(list) when is_list(list), do: Enum.map(list, &spelled/1)
  defp spelled(value) when is_binary(value), do: String.to_atom(value)
  defp spelled(value), do: value
end
