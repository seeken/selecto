defmodule Selecto.FieldPathTest do
  use ExUnit.Case, async: false

  alias Selecto.FieldResolver
  alias SelectoDBSQLite.Adapter

  # Task 1 is assigned to Ann and reviewed by Bob; Ann reports to Bob, and Bob
  # to Cy.
  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE fp_people(id INTEGER PRIMARY KEY,name TEXT,manager_id INTEGER)",
          "CREATE TABLE fp_tasks(id INTEGER PRIMARY KEY,title TEXT,assignee_id INTEGER,reviewer_id INTEGER,manager_id INTEGER)",
          "INSERT INTO fp_people VALUES(1,'Ann',2),(2,'Bob',3),(3,'Cy',NULL)",
          "INSERT INTO fp_tasks VALUES(1,'T',1,2,1)"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  @manager %{manager: %{type: :left}}

  describe "a path with a step no join declares" do
    @undeclared [
      "assignee.manager.manager.name",
      "assignee.manager.manager.manager.name",
      "assignee.assignee.name",
      "manager.manager.name",
      "manager.manager.manager.name"
    ]

    test "is refused wherever a query takes a field", %{db: db} do
      query = configure(db, %{assignee: %{type: :left, joins: @manager}})
      rows = Selecto.select(query, ["id"])

      for path <- @undeclared,
          {place, build} <- [
            select: fn -> Selecto.select(query, [path]) end,
            filter: fn -> Selecto.filter(rows, {path, "Bob"}) end,
            nested_filter: fn -> Selecto.filter(rows, {:not, {:or, [{path, "Bob"}]}}) end,
            compared: fn -> Selecto.filter(rows, {"title", {:ref, path}}) end,
            order: fn -> Selecto.order_by(rows, {path, :desc}) end,
            group: fn -> query |> Selecto.select([{:count}]) |> Selecto.group_by([path]) end,
            aggregate: fn -> Selecto.select(query, [{:field, {:max, path}, "n"}]) end,
            text: fn -> Selecto.select(query, [{:field, {:upper, path}, "n"}]) end,
            concat: fn -> Selecto.select(query, [{:field, {:concat, [path, "title"]}, "n"}]) end,
            case: fn ->
              Selecto.select(query, [
                {:field, {:case, [{{path, "Bob"}, {:literal, "y"}}], {:literal, "n"}}, "n"}
              ])
            end,
            window: fn ->
              Selecto.window_function(rows, :row_number, [],
                over: [partition_by: [path], order_by: ["id"]],
                as: "n"
              )
            end,
            array: fn -> Selecto.array_select(rows, {:array_agg, path, as: "n"}) end,
            subselect: fn -> Selecto.subselect(rows, [path]) end,
            retarget: fn -> Selecto.retarget(query, String.replace_suffix(path, ".name", "")) end
          ] do
        assert {:refused, message} = attempt(build), "#{place} took #{path}"
        assert message =~ ~r/not found|unknown join|Invalid field format/, "#{place}: #{message}"
      end
    end

    test "is refused in the domain's own lists", %{db: db} do
      for path <- @undeclared,
          key <- [:required_selected, :required_filters] do
        value = if key == :required_selected, do: [path], else: [{path, "Bob"}]

        assert {:refused, message} =
                 attempt(fn ->
                   %{assignee: %{type: :left, joins: @manager}}
                   |> domain()
                   |> Map.put(key, value)
                   |> Selecto.configure!(db, adapter: Adapter)
                   |> Selecto.select(["id"])
                 end)

        assert message =~ "'#{path}' not found"
      end
    end

    test "is no available field and has the usual error", %{db: db} do
      query = configure(db, %{assignee: %{type: :left, joins: @manager}})

      assert names(query) == ["assignee.manager.name", "assignee.name"]

      assert {:error, %Selecto.Error{type: :field_resolution_error} = error} =
               FieldResolver.resolve_field(query, "assignee.manager.manager.name")

      assert error.message == "Field 'manager.manager.name' not found in join 'assignee'"
    end
  end

  test "a declared third step reads its own row", %{db: db} do
    query = configure(db, %{assignee: %{type: :left, joins: nested(@manager)}})

    assert rows(query, ["assignee.name", "assignee.manager.name", "assignee.manager.manager.name"]) ==
             [["Ann", "Bob", "Cy"]]

    assert names(query) ==
             ["assignee.manager.manager.name", "assignee.manager.name", "assignee.name"]

    assert {:refused, _message} =
             attempt(fn -> Selecto.select(query, ["assignee.manager.manager.manager.name"]) end)
  end

  test "joins that share their last step are named by their paths only", %{db: db} do
    query =
      configure(db, %{
        assignee: %{type: :left, joins: @manager},
        reviewer: %{type: :left, joins: @manager}
      })

    assert rows(query, ["assignee.manager.name", "reviewer.manager.name"]) == [["Bob", "Cy"]]

    assert names(query) ==
             ["assignee.manager.name", "assignee.name", "reviewer.manager.name", "reviewer.name"]

    assert {:ok, %{qualified_name: "reviewer.manager.name", field: "name"}} =
             FieldResolver.resolve_field(query, "reviewer.manager.name")

    # The generated SQL aliases of the two are no names of a query.
    for id <- Map.keys(query.config.joins),
        id not in [:assignee, :reviewer],
        name <- ["manager.name", "name"] do
      for path <- ["#{id}.#{name}", "assignee.#{id}.#{name}"] do
        assert {:refused, _message} = attempt(fn -> Selecto.select(query, [path]) end), path
      end
    end
  end

  test "a root join keeps its name beside a nested one, whose id names nothing",
       %{db: db} do
    beside =
      configure(db, %{assignee: %{type: :left, joins: @manager}, manager: %{type: :left}})

    assert rows(beside, ["manager.name", "assignee.manager.name"]) == [["Ann", "Bob"]]

    alone = configure(db, %{assignee: %{type: :left, joins: @manager}})

    for build <- [
          &Selecto.select(&1, "manager.name"),
          &Selecto.filter(&1, {"manager.name", "Bob"}),
          &Selecto.filter(&1, {"id", {:ref, "manager.id"}}),
          &Selecto.order_by(&1, "manager.name"),
          &Selecto.group_by(&1, "manager.name"),
          &Selecto.retarget(&1, "manager")
        ] do
      assert {:refused, _message} = attempt(fn -> build.(alone) end)
    end

    assert Selecto.field(alone, "manager.name") == nil
  end

  defp nested(joins), do: put_in(joins, [:manager, :joins], @manager)

  defp names(query) do
    query
    |> FieldResolver.get_available_fields()
    |> Map.keys()
    |> Enum.filter(&String.ends_with?(&1, ".name"))
    |> Enum.sort()
  end

  defp rows(query, fields) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(fields) |> Selecto.execute()

    rows
  end

  defp attempt(build) do
    {:built, build.() |> Selecto.to_sql()}
  rescue
    error -> {:refused, Exception.message(error)}
  end

  defp configure(db, joins), do: joins |> domain() |> Selecto.configure!(db, adapter: Adapter)

  defp domain(joins) do
    people = [:assignee, :reviewer, :manager]

    %{
      name: "tasks",
      source: %{
        source_table: "fp_tasks",
        primary_key: :id,
        fields: [:id, :title, :assignee_id, :reviewer_id, :manager_id],
        columns: %{
          id: %{type: :integer},
          title: %{type: :string},
          assignee_id: %{type: :integer},
          reviewer_id: %{type: :integer},
          manager_id: %{type: :integer}
        },
        associations: Map.new(people, &{&1, person(&1)})
      },
      schemas: %{
        people: %{
          source_table: "fp_people",
          primary_key: :id,
          fields: [:id, :name, :manager_id],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            manager_id: %{type: :integer}
          },
          associations: %{manager: person(:manager)}
        }
      },
      joins: joins
    }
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
