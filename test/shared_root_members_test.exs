defmodule Selecto.SharedRootMembersTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias SelectoDBSQLite.Adapter

  @int %{type: :integer}

  # SQLite has no laterals.
  defmodule Laterals do
    def name, do: :postgresql
    def dialect, do: Selecto.TestDialect.PostgreSQL
    def connect(_config), do: {:ok, :connected}

    # The time zone of the session is asked first. Nothing else may be sent.
    def execute(_connection, "SELECT current_setting('TimeZone')" <> _rest, _params, _opts),
      do: {:ok, %{rows: [["UTC", ~D[2026-01-01]]], columns: ["zone", "day"]}}

    def placeholder(index), do: "$#{index}"
    def quote_identifier(name), do: ~s("#{name}")
    def supports?(_feature), do: true
  end

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")

    for sql <- [
          "CREATE TABLE places (id INTEGER, item_id INTEGER, tenant_id INTEGER)",
          "INSERT INTO places VALUES (1, 5, 8), (2, 6, 7)",
          "CREATE TABLE items (id INTEGER, tenant_id INTEGER, n INTEGER)",
          "INSERT INTO items VALUES (5, 8, 99), (6, 7, 66)",
          "CREATE TABLE kinds (id INTEGER, item_id INTEGER, n INTEGER)",
          "INSERT INTO kinds VALUES (5, 5, 1), (6, 6, 2)"
        ],
        do: {:ok, _} = Adapter.execute(db, sql, [], [])

    %{db: db}
  end

  for kind <- [:cte, :built_cte, :recursive_cte, :subquery, :lateral] do
    test "a #{kind} in Elixir that leads from a shared table to a tenant's is refused", %{db: db} do
      db = if unquote(kind) == :lateral, do: Laterals, else: db

      for body <- [
            &items/1,
            &bound_items/1,
            &kinds_with_items/1,
            &kinds_of_items/1,
            &retargeted/1,
            &union/1
          ] do
        refused(query(db, unquote(kind), places(), fn -> body.(db) end))
      end
    end

    test "a #{kind} in Elixir reads shared tables, and a tenant's root reads its own", %{db: db} do
      db = if unquote(kind) == :lateral, do: Laterals, else: db
      shared = query(db, unquote(kind), places(), fn -> kinds(db) end)
      assert {sql, _params} = Selecto.to_sql(shared)
      assert sql =~ "kinds"

      own =
        db
        |> query(unquote(kind), places(:tenant_id), fn -> bound_items(db) end)
        |> Selecto.with_tenant(7)

      assert {sql, _params} = Selecto.to_sql(own)
      assert sql =~ "items"

      if unquote(kind) != :lateral do
        assert rows_of(shared) == [[1, 1], [2, 2]]
        assert rows_of(own) == [[2, 66]]
      end
    end
  end

  test "a tenant of the query does not allow it", %{db: db} do
    scope = %{tenant_id: 7, tenant_field: "tenant_id"}

    assert %{code: :missing_tenant_scope} =
             (try do
                db
                |> query(:cte, places(), fn -> bound_items(db) end)
                |> Selecto.with_tenant(scope)
                |> Selecto.execute()
                |> elem(1)
              rescue
                refusal in ScopeRefusal -> refusal.error.details
              end)
  end

  test "a query that the host gives in place is not one of the domain", %{db: db} do
    domain = Map.put(places(), :query_members, members(:cte, fn -> items(db) end))
    join = [owner_key: :item_id, related_key: :id]
    columns = ["id", "n"]
    root = configure(domain, db)

    for query <- [
          Selecto.with_cte(root, "m", fn -> items(db) end, columns: columns, join: join),
          Selecto.with_cte(root, :m, query: fn -> items(db) end)
        ] do
      assert query |> Selecto.select(["id", "m.n"]) |> rows_of() == [[1, 99], [2, 66]]
    end
  end

  # Both steps of the recursive query give the same rows.
  defp rows_of(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    Enum.uniq(rows)
  end

  defp refused(query) do
    assert {:error, %Selecto.Error{} = error} = Selecto.execute(query)
    assert error.details.code == :missing_tenant_scope
    assert error.message =~ ~s(query member "m")
    assert error.message =~ "start the domain on the tenant's table"

    refusal = assert_raise ScopeRefusal, fn -> Selecto.to_sql(query) end
    assert refusal.reason == :missing_tenant_scope
  end

  defp query(db, kind, root, body) do
    query =
      root
      |> Map.put(:query_members, members(kind, body))
      |> configure(db)

    case kind do
      :subquery -> query |> Selecto.with_subquery(:m) |> Selecto.select(["id", "m.n"])
      :lateral -> query |> Selecto.with_lateral(:m) |> Selecto.select(["id"])
      _cte -> query |> Selecto.with_cte(:m) |> Selecto.select(["id", "m.n"])
    end
    |> Selecto.order_by("id")
  end

  @join [owner_key: :item_id, related_key: :id, type: :inner]

  defp members(:cte, body), do: ctes(%{query: body})
  defp members(:built_cte, body), do: ctes(%{query_builder: fn _root -> body.() end})

  defp members(:recursive_cte, body) do
    ctes(%{type: :recursive, base_query: body, recursive_query: fn _cte -> body.() end})
  end

  defp members(:subquery, body),
    do: %{subqueries: %{m: %{query: body, on: [%{left: "item_id", right: "id"}]}}}

  defp members(:lateral, body),
    do: %{laterals: %{m: %{query: fn _root -> body.() end, join_type: :left}}}

  defp ctes(spec), do: %{ctes: %{m: Map.merge(spec, %{columns: ["id", "n"], join: @join})}}

  defp places(tenant \\ nil), do: domain("places", [:id, :item_id, :tenant_id], tenant)

  defp items(db), do: rows(domain("items", [:id, :tenant_id, :n], :tenant_id), db)
  defp bound_items(db), do: db |> items() |> Selecto.with_tenant(7)
  defp kinds(db), do: rows(domain("kinds", [:id, :item_id, :n], nil), db)

  defp kinds_with_items(db) do
    ids = "items" |> domain([:id, :tenant_id, :n], :tenant_id) |> configure(db)
    db |> kinds() |> Selecto.filter({"id", {:subquery, :in, Selecto.select(ids, ["id"])}})
  end

  # From the tenant's table to the shared one.
  defp kinds_of_items(db),
    do: db |> items_with_kinds() |> Selecto.select(["kind.id", "kind.n"])

  defp retargeted(db) do
    db
    |> items_with_kinds()
    |> Selecto.filter({"n", 66})
    |> Selecto.retarget("kind")
    |> Selecto.select(["id", "n"])
  end

  defp items_with_kinds(db) do
    item = domain("items", [:id, :tenant_id, :n], :tenant_id)

    item
    |> put_in([:source, :associations], %{
      kind: %{queryable: :kind, field: :kind, owner_key: :id, related_key: :item_id}
    })
    |> Map.put(:schemas, %{kind: domain("kinds", [:id, :item_id, :n], nil).source})
    |> Map.put(:joins, %{kind: %{name: "Kind", type: :left}})
    |> configure(db)
    |> Selecto.with_tenant(7)
  end

  defp union(db), do: Selecto.union(kinds(db), items(db), all: true)

  defp rows(domain, db), do: domain |> configure(db) |> Selecto.select(["id", "n"])

  defp configure(domain, adapter) when is_atom(adapter),
    do: Selecto.configure!(domain, :connected, adapter: adapter)

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp domain(table, fields, tenant) do
    source = %{
      source_table: table,
      primary_key: :id,
      fields: fields,
      columns: Map.new(fields, &{&1, @int}),
      associations: %{}
    }

    source = if tenant, do: Map.put(source, :tenant_field, tenant), else: source
    %{name: table, source: source, schemas: %{}, joins: %{}}
  end
end
