defmodule Selecto.RetargetPathTest do
  use ExUnit.Case, async: false

  alias Selecto.Retarget
  alias SelectoDBSQLite.Adapter

  # Task 1 of tenant 7 is managed by Ann and assigned to Ann; Ann reports to
  # Bob, and Bob, who reviews the task, to Cy.
  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE rp_people(id INTEGER PRIMARY KEY,tenant_id INTEGER,name TEXT,manager_id INTEGER)",
          "CREATE TABLE rp_tasks(id INTEGER PRIMARY KEY,tenant_id INTEGER,assignee_id INTEGER,reviewer_id INTEGER,manager_id INTEGER)",
          "INSERT INTO rp_people VALUES(1,7,'Ann',2),(2,7,'Bob',3),(3,7,'Cy',NULL)",
          "INSERT INTO rp_tasks VALUES(1,7,1,2,1)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  @nested %{type: :left, joins: %{manager: %{type: :left}}}

  test "a path reaches the join it names when a root join has its last name", %{db: db} do
    query = configure(db, %{assignee: @nested, manager: %{type: :left}})

    assert names(query, "assignee.manager") == ["Bob"]
    assert names(query, "manager") == ["Ann"]
    assert Retarget.get_retarget_config(Selecto.retarget(query, "manager")).path == "manager"
  end

  test "a path reaches its join when two nested joins share a name", %{db: db} do
    query = configure(db, %{assignee: @nested, reviewer: @nested})

    assert names(query, "assignee.manager") == ["Bob"]
    assert names(query, "reviewer.manager") == ["Cy"]

    error = assert_raise Retarget.Error, fn -> Selecto.retarget(query, "manager") end
    assert error.code == :unknown_association

    assert error.message ==
             "join manager is nested: use its path, assignee.manager or reviewer.manager"
  end

  test "the id of the only nested join of that name is refused too", %{db: db} do
    query = configure(db, %{assignee: @nested})
    error = assert_raise Retarget.Error, fn -> Selecto.retarget(query, :manager) end
    assert error.code == :unknown_association
    assert error.message == "join manager is nested: use its path, assignee.manager"
    assert names(query, "assignee.manager") == ["Bob"]
  end

  test "only the target's own join is bound by the tenant of the retarget", %{db: db} do
    context =
      db
      |> configure(%{assignee: @nested, manager: %{type: :left}})
      |> Selecto.with_tenant(%{tenant_id: 7, tenant_field: "tenant_id"})
      |> Selecto.require_tenant_filter("tenant_id", 7)
      |> Selecto.retarget("assignee.manager")
      |> Retarget.context()

    [nested] = Map.keys(context.config.joins) -- [:assignee, :manager]

    assert Retarget.bound_target?(context, nested)
    refute Retarget.bound_target?(context, "manager")
  end

  defp names(query, target) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.retarget(target) |> Selecto.select(["name"]) |> Selecto.execute()

    List.flatten(rows)
  end

  defp configure(db, joins) do
    ids = Map.new([:id, :tenant_id, :manager_id], &{&1, %{type: :integer}})

    Selecto.configure!(
      %{
        name: "tasks",
        source: %{
          source_table: "rp_tasks",
          primary_key: :id,
          tenant_field: :tenant_id,
          fields: [:id, :tenant_id, :assignee_id, :reviewer_id, :manager_id],
          columns:
            Map.merge(ids, %{assignee_id: %{type: :integer}, reviewer_id: %{type: :integer}}),
          associations: Map.new([:assignee, :reviewer, :manager], &{&1, person(&1)})
        },
        schemas: %{
          people: %{
            source_table: "rp_people",
            primary_key: :id,
            tenant_field: :tenant_id,
            fields: [:id, :tenant_id, :name, :manager_id],
            columns: Map.put(ids, :name, %{type: :string}),
            associations: %{manager: person(:manager)}
          }
        },
        joins: joins
      },
      db,
      adapter: Adapter
    )
  end

  defp person(name) do
    %{
      queryable: :people,
      field: name,
      owner_key: :"#{name}_id",
      related_key: :id,
      cardinality: :one
    }
  end
end
