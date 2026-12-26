defmodule SelectoTest.ParentTenantCases do
  import ExUnit.Assertions

  # Two tenants may use one id: line 18 of tenant 8 has the order id 1, and so has line 10
  # of tenant 7. The lines of order 1, which tenant 7 has, are those of tenant 7, for host
  # code without a tenant and under a list of tenants as well. The marks of a line are
  # those of the line's tenant.

  defmacro __using__(_opts) do
    quote do
      alias SelectoTest.ParentTenantCases, as: Cases

      for host <- Cases.hosts(), repeated <- [false, true], write <- Cases.writes(host) do
        @host host
        @repeated repeated
        @write write

        test "#{host.name}, #{if repeated, do: "one id twice, "}#{write.name}", %{db: db} do
          Cases.check(db, @host, @repeated, @write)
        end
      end
    end
  end

  # The engine's tenant and the filter that the host gives. The rows of `ours` and those
  # of `theirs` differ in the `column`. A site is a second tenant column of the domain.
  def hosts do
    tenants = %{column: "tenant_id", ours: 7, theirs: 8, tenant: nil, filter: nil}
    sites = %{column: "site_id", ours: 70, theirs: 71, tenant: 7}

    [
      Map.merge(tenants, %{name: "no limit"}),
      Map.merge(tenants, %{name: "two tenants", filter: {"tenant_id", {:in, [7, 8]}}}),
      Map.merge(tenants, %{name: "a tenant", tenant: 7}),
      Map.merge(sites, %{name: "two sites", filter: {"site_id", {:in, [70, 71]}}})
    ]
  end

  # A write on order 1 with its lines, and our lines and marks after it as
  # `{table, id, qty}`, or the refusal.
  def writes(%{column: column, ours: ours, theirs: theirs} = host) do
    line = &{"line", &1, &2}
    mark = {"mark", 100, 1}
    stored = [line.(10, 1), line.(11, 1), mark]
    # The engine's tenant fills in the column. Otherwise the table would store tenant 8.
    unnamed =
      cond do
        host.tenant && column == "tenant_id" -> Enum.sort([line.(12, 9) | stored])
        # The filter of the host may refuse the row first.
        host.filter -> :refused
        true -> :missing_tenant_scope
      end

    # Where the tenant of the line is not known before, its update looks for theirs.
    moved = if host.tenant, do: :tenant_mismatch, else: :not_found

    [
      {"a full set of none", :sync, [], [mark]},
      {"a full set of one", :sync, [%{"id" => 10, "qty" => 9}], [line.(10, 9), mark]},
      {"a full set with a line of the other", :sync, [%{"id" => 18, "qty" => 9}], :not_found},
      {"a change", :delta, %{"update" => [%{"id" => 10, "qty" => 9}]},
       [line.(10, 9), line.(11, 1), mark]},
      {"a change of the other's line", :delta, %{"update" => [%{"id" => 18, "qty" => 9}]},
       :not_found},
      {"a line given to the other", :delta,
       %{"update" => [%{"id" => 10, column => theirs, "qty" => 9}]}, moved},
      {"a delete", :delta, %{"delete" => [%{"id" => 11}]}, [line.(10, 1), mark]},
      {"a delete of the other's line", :delta, %{"delete" => [%{"id" => 18}]}, :not_found},
      # An order has three lines at most. The other's two do not count.
      {"a new line", :delta, %{"create" => [%{"id" => 12, column => ours, "qty" => 9}]},
       Enum.sort([line.(12, 9) | stored])},
      {"a new line for the other", :delta,
       %{"create" => [%{"id" => 12, column => theirs, "qty" => 9}]}, :tenant_mismatch},
      {"a new line without its tenant", :delta, %{"create" => [%{"id" => 12, "qty" => 9}]},
       unnamed},
      {"the marks of a line", :delta, %{"update" => [%{"id" => 10, "qty" => 9, "marks" => []}]},
       [line.(10, 9), line.(11, 1)]},
      {"a mark of the other", :delta,
       %{"update" => [%{"id" => 10, "qty" => 9, "marks" => [%{"id" => 180, "qty" => 9}]}]},
       :not_found},
      {"a new order", :insert, %{"create" => [%{"id" => 50, column => ours, "qty" => 9}]},
       Enum.sort([line.(50, 9) | stored])},
      {"a new order with a line for the other", :insert,
       %{"create" => [%{"id" => 50, column => theirs, "qty" => 9}]}, :tenant_mismatch},
      {"a new order with a line without its tenant", :insert,
       %{"create" => [%{"id" => 12, "qty" => 9}]}, unnamed}
    ]
    |> Enum.map(fn {name, way, lines, own} ->
      %{name: name, way: way, lines: lines, own: own}
    end)
  end

  def check(db, host, repeated, write) do
    create_tables(db, host, repeated)
    before = rows(db, host)
    result = write(db, host, write.way, write.lines)
    outcome = outcome(result)
    rows = rows(db, host)
    assert rows.theirs == before.theirs, inspect(result)

    cond do
      # SQLite cannot tell which of two orders is meant, and refuses.
      repeated and outcome != :stored and db[:repeated] == :refused -> assert rows == before
      write.own == :refused -> assert {outcome != :stored, rows} == {true, before}
      is_atom(write.own) -> assert {outcome, rows} == {write.own, before}, inspect(result)
      true -> assert {outcome, rows.ours} == {:stored, write.own}, inspect(result)
    end
  end

  defp create_tables(db, host, repeated) do
    key = if repeated, do: "tenant_id, site_id, id", else: "id"

    # The columns of our rows and of theirs.
    {ours, theirs, defaults} =
      if host.column == "tenant_id",
        do: {"7, 0", "8, 0", ["DEFAULT 8", "DEFAULT 0"]},
        else: {"7, 70", "7, 71", ["DEFAULT 7", "DEFAULT 71"]}

    [tenant, site] = defaults

    for {table, column, rows} <- [
          {"orders", "", [{1, ours, ""}, {2, theirs, ""}]},
          {"lines", ", order_id INTEGER",
           [{10, ours, ", 1"}, {11, ours, ", 1"}, {18, theirs, ", 1"}, {19, theirs, ", 1"}]},
          {"marks", ", line_id INTEGER", [{100, ours, ", 10"}, {180, theirs, ", 10"}]}
        ] do
      again = %{"orders" => [{1, theirs, ""}], "lines" => [{10, theirs, ", 1"}]}
      rows = if repeated, do: rows ++ Map.get(again, table, []), else: rows
      sql(db, "DROP TABLE IF EXISTS pc_#{table}")

      sql(
        db,
        "CREATE TABLE pc_#{table} (id INTEGER NOT NULL, tenant_id INTEGER #{tenant}, " <>
          "site_id INTEGER #{site}, qty INTEGER#{column}, PRIMARY KEY (#{key}))"
      )

      for {id, columns, parent} <- rows,
          do: sql(db, "INSERT INTO pc_#{table} VALUES (#{id}, #{columns}, 1#{parent})")
    end
  end

  defp rows(db, host) do
    rows =
      sql(
        db,
        "SELECT 'line', id, qty, #{host.column} FROM pc_lines UNION ALL " <>
          "SELECT 'mark', id, qty, #{host.column} FROM pc_marks ORDER BY 1, 2, 4"
      )

    {ours, theirs} = Enum.split_with(rows, &(List.last(&1) == host.ours))
    %{ours: Enum.map(ours, fn [kind, id, qty, _] -> {kind, id, qty} end), theirs: theirs}
  end

  defp write(db, host, way, lines) do
    domain = orders(way, host)
    selecto = Selecto.configure!(domain, db.connection, adapter: db.adapter)
    filters = List.wrap(host.filter)

    tenant =
      case host do
        %{tenant: nil} -> %{required_filters: filters}
        %{tenant: tenant} -> %{tenant_id: tenant, required_filters: filters}
      end

    domain
    |> SelectoUpdato.new()
    |> root(way, lines, host)
    |> SelectoUpdato.execute(Selecto.with_tenant(selecto, tenant))
  end

  defp root(updato, :insert, lines, host) do
    order = %{"id" => 5, host.column => host.ours, "qty" => 1, "lines" => lines}
    SelectoUpdato.insert(updato, order)
  end

  defp root(updato, _way, lines, host) do
    updato
    |> SelectoUpdato.update(%{"qty" => 9, "lines" => lines})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.filter({host.column, host.ours})
    |> SelectoUpdato.expected_cardinality({:exactly, 1})
  end

  defp outcome({:ok, _result}), do: :stored
  # A rule that reads the stored lines finds first that the named one is not there.
  defp outcome({:error, %{code: code}})
       when code in [:cardinality_mismatch, :ambiguous_candidate_identity],
       do: :not_found

  defp outcome({:error, %{code: code}}), do: code

  defp orders(way, host) do
    marks = domain("marks", ["line_id"], host, %{})
    lines = domain("lines", ["order_id"], host, %{"marks" => owned("line_id", marks, :sync)})
    lines = Map.put(owned("order_id", lines, way), :max_items, 3)
    domain("orders", [], host, %{"lines" => lines})
  end

  defp owned(key, domain, way) do
    write =
      if way == :sync,
        do: %{modes: [:full_set], omission: :delete_missing},
        else: %{modes: [:delta, :full_set], omission: :unchanged}

    %{
      writable: true,
      ownership: :owned,
      cardinality: :many,
      parent_key: "id",
      child_key: key,
      identity_fields: ["id"],
      delete_missing: way == :sync,
      allowed_ops: [:insert, :update, :delete],
      write: write,
      domain: domain
    }
  end

  defp domain(table, keys, host, relationships) do
    fields = Enum.uniq(["id", "tenant_id", host.column, "qty" | keys])

    scope =
      if host.tenant,
        do: %{scope: %{tenant: %{field: host.column, required: true}}},
        else: %{}

    enabled = %{enabled: true}

    %{
      name: table,
      source: %{
        source_table: "pc_#{table}",
        primary_key: "id",
        tenant_field: "tenant_id",
        fields: fields,
        columns: Map.new(fields, &{&1, %{type: :integer}}),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes:
        Map.merge(scope, %{
          operations: %{insert: enabled, update: enabled, delete: enabled},
          fields: Map.new(fields, &{&1, %{insertable: true, updatable: true}}),
          relationships: relationships
        })
    }
  end

  defp sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end
end
