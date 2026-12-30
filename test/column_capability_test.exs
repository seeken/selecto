defmodule Selecto.ColumnCapabilityTest do
  @moduledoc """
  A column with a `capability` is there for callers who have it, whichever way they ask.
  """
  use ExUnit.Case, async: true

  alias Selecto.QueryLibrary
  alias SelectoDBSQLite.Adapter

  # The author filters, sorts and computes with the status, and answers for what that tells.
  @document %{
    "schema_version" => 3,
    "name" => "orders",
    "capabilities" => %{
      "orders.status" => %{"operations" => ["select"]},
      "customers.phone" => %{"operations" => ["select"]}
    },
    "default_selected" => ["id", "status"],
    "required_filters" => [["ne", "status", "draft"]],
    "required_order_by" => [["status", "desc"]],
    "query_library" => %{
      "projections" => %{
        "card" => %{"fields" => ["id", "status"]},
        "plain" => %{"fields" => ["id"]}
      },
      "segments" => %{"open" => %{"filters" => [["eq", "status", "open"]]}},
      "orderings" => %{
        "by_status" => %{"order_by" => [["status", "asc"]]},
        "by_id" => %{"order_by" => [["id", "asc"]]}
      }
    },
    "source" => %{
      "source_table" => "orders",
      "primary_key" => "id",
      "rows" => %{"tenant" => "tenant_id"},
      "columns" => %{
        "id" => %{"type" => "integer"},
        "tenant_id" => %{"type" => "integer"},
        "customer_id" => %{"type" => "integer"},
        "status" => %{"type" => "string", "capability" => "orders.status"},
        "done" => %{
          "type" => "boolean",
          "computed" => %{"kind" => "predicate", "expression" => ["eq", "status", "done"]}
        }
      },
      "associations" => %{
        "customer" => %{
          "to" => "customers",
          "on" => %{"customer_id" => "id"},
          "cardinality" => "one",
          "join" => "left"
        }
      }
    },
    "schemas" => %{
      "customers" => %{
        "source_table" => "customers",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "name" => %{"type" => "string"},
          "phone" => %{"type" => "string", "capability" => "customers.phone"},
          "reachable" => %{
            "type" => "boolean",
            "computed" => %{"kind" => "predicate", "expression" => ["not_null", "phone"]}
          }
        }
      }
    }
  }
  @both ["orders.status", "customers.phone"]

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)

    for statement <- [
          "CREATE TABLE customers(id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, phone TEXT)",
          "CREATE TABLE orders(id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, status TEXT)",
          "INSERT INTO customers VALUES (1,42,'Kim','555-1'),(2,7,'Zoe','555-3')",
          "INSERT INTO orders VALUES (1,42,1,'done'),(2,42,1,'open'),(3,42,1,'draft'),(4,7,2,'open')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(db, statement)

    %{db: db}
  end

  defp engine(db, opts, document \\ @document) do
    {:ok, selecto} = Selecto.configure(document, db, [adapter: Adapter] ++ opts)
    Selecto.with_tenant(selecto, 42)
  end

  # The rows of a query, or `:refused`. A refusal of the database would be a mistake here.
  defp ask(selecto, build) do
    case selecto |> build.() |> Selecto.execute() do
      {:ok, {rows, _columns, _aliases}} -> rows
      {:error, %{type: type} = error} -> refused(type, error)
    end
  rescue
    error in [Selecto.Error, ArgumentError, RuntimeError] ->
      refused(Map.get(error, :type), error)
  end

  defp refused(type, error) do
    if type in [:connection_error, :query_error], do: flunk(inspect(error)), else: :refused
  end

  defp requests do
    %{
      "selected" => &Selecto.select(&1, ["id", "status"]),
      "filtered" => &(&1 |> Selecto.select(["id"]) |> Selecto.filter({"status", "open"})),
      "filtered in an or" =>
        &(&1
          |> Selecto.select(["id"])
          |> Selecto.filter({:or, [{"id", 1}, {"status", "open"}]})),
      "sorted" => &(&1 |> Selecto.select(["id"]) |> Selecto.order_by(["status"])),
      "grouped" =>
        &(&1 |> Selecto.select(["status", {:count, "*"}]) |> Selecto.group_by(["status"])),
      "aggregated" => &Selecto.select(&1, [{:max, "status"}]),
      "in a function" => &Selecto.select(&1, [{:coalesce, ["status", {:literal, "-"}]}]),
      "joined" => &Selecto.select(&1, ["customer.phone"]),
      "filtered in a joined table" =>
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter({"customer.phone", "555-1"})),
      "by a projection" => &QueryLibrary.apply_projection(&1, "card"),
      "by a named ordering" =>
        &(&1 |> Selecto.select(["id"]) |> QueryLibrary.apply_ordering("by_status"))
    }
  end

  test "a query needs the capability of each column that it names", %{db: db} do
    for {name, build} <- requests() do
      assert [_ | _] = ask(engine(db, capabilities: @both), build), name

      for opts <- [[], [capabilities: []], [capabilities: ["customers.name"]]],
          do: assert(ask(engine(db, opts), build) == :refused, name)
    end
  end

  test "what the author wrote holds for everybody", %{db: db} do
    for opts <- [[], [capabilities: ["orders.status"]]] do
      selecto = engine(db, opts)
      ids = &Selecto.select(&1, ["id"])

      assert [[2], [1]] = ask(selecto, ids)
      assert [[2]] = ask(selecto, &(&1 |> ids.() |> QueryLibrary.apply_segment("open")))
      assert [[2], [1]] = ask(selecto, &(&1 |> ids.() |> QueryLibrary.apply_ordering("by_id")))
      assert [[2, open], [1, done]] = ask(selecto, &Selecto.select(&1, ["id", "done"]))
      assert open in [0, false] and done in [1, true]
      assert [[one], [one]] = ask(selecto, &Selecto.select(&1, ["customer.reachable"]))
      assert one in [1, true]
    end
  end

  test "the lists of the domain leave the column out", %{db: db} do
    document = Map.put(@document, "required_selected", ["status"])
    ids = &Selecto.select(&1, ["id"])

    assert [["open", 2], ["done", 1]] =
             ask(engine(db, [capabilities: ["orders.status"]], document), ids)

    selecto = engine(db, [], document)
    assert [[2], [1]] = ask(selecto, ids)
    assert Selecto.domain(selecto).default_selected == ["id"]
    refute Map.has_key?(Selecto.columns(selecto), "status")
  end

  test "a query with groups needs what the domain always shows or groups", %{db: db} do
    groups =
      &(&1 |> Selecto.select(["customer_id", {:count, "*"}]) |> Selecto.group_by(["customer_id"]))

    for section <- ["required_selected", "required_group_by"] do
      document = @document |> Map.delete("default_selected") |> Map.put(section, ["status"])
      assert ask(engine(db, [], document), groups) == :refused, section

      assert [_ | _] =
               ask(
                 engine(db, [capabilities: ["orders.status"]], document),
                 &(&1 |> Selecto.select([{:count, "*"}]) |> Selecto.group_by(["status"]))
               ),
             section
    end
  end

  test "a retargeted query is of the same caller", %{db: db} do
    document =
      @document
      |> Map.drop(["default_selected", "required_filters", "required_order_by"])
      |> Map.put("retarget", %{"targets" => %{"customer" => %{}}})

    phones = &(&1 |> Selecto.retarget("customer") |> Selecto.select(["phone"]))
    assert ask(engine(db, [], document), phones) == :refused

    assert [["555-1"]] =
             ask(engine(db, [capabilities: ["customers.phone"]], document), phones)
  end

  test "a write of an engine neither returns the column nor filters by it", %{db: db} do
    document =
      @document
      |> Map.drop(["required_filters", "required_order_by"])
      |> put_in(["source", "columns", "customer_id", "write"], ["update"])
      |> Map.put("writes", %{"update" => %{"returning" => "all"}})

    for {opts, refused?} <- [{[], true}, {[capabilities: ["orders.status"]], false}] do
      write =
        db
        |> engine(opts, document)
        |> SelectoUpdato.new()
        |> SelectoUpdato.update(%{"customer_id" => 1})
        |> SelectoUpdato.filter({"id", 1})

      for named <- [
            SelectoUpdato.returning(write, ["id", "status"]),
            SelectoUpdato.filter(write, {"status", "done"})
          ] do
        # This adapter has no portable writes. The refusal comes before that.
        assert {:error, %{code: code}} = SelectoUpdato.execute(named, engine(db, opts, document))
        assert code == :redacted_write_field == refused?
      end
    end
  end

  test "a named query that selects the column is there for who has the capability", %{db: db} do
    # Format 3 has no named queries of this kind, so this is the domain as Elixir reads it.
    domain =
      Map.put(engine(db, capabilities: @both).domain, :query_members, %{
        ctes: %{
          phones: %{
            source: "customers",
            query: %{"select" => ["id", "phone"], "filter" => ["eq", "tenant_id", 42]},
            join: %{owner_key: "customer_id", related_key: "id", type: "left"}
          }
        }
      })

    phones = &(&1 |> Selecto.with_cte(:phones) |> Selecto.select(["phones.phone"]))

    assert [["555-1"], ["555-1"]] = ask(engine(db, [capabilities: @both], domain), phones)
    assert ask(engine(db, [], domain), phones) == :refused
  end

  test "a published view shows the column if its readers need that capability", %{db: db} do
    domain =
      engine(db, capabilities: @both).domain
      |> Map.drop([:required_filters, :required_order_by])
      |> Map.update!(:source, &Map.delete(&1, :tenant_field))

    view = %{
      kind: :view,
      database_name: "order_states",
      adapter: SelectoDBPostgreSQL.Adapter,
      columns: %{id: %{type: :integer}, status: %{type: :string}},
      query: &Selecto.select(&1, ["id", "status"])
    }

    build = &Selecto.ViewPublisher.build_sql(domain, &1)
    assert {:ok, %{sql: sql}} = build.(Map.put(view, :capability, "orders.status"))
    assert sql =~ "status"

    for view <- [view, Map.put(view, :capability, "customers.phone")] do
      assert refused_view?(fn -> build.(view) end)
    end
  end

  defp refused_view?(build) do
    match?({:error, _}, build.())
  rescue
    error -> Exception.message(error) =~ "status"
  end

  test "an engine says which capabilities its caller has", %{db: db} do
    selecto = engine(db, capabilities: @both ++ @both)
    assert Selecto.capabilities(selecto) == @both
    assert Selecto.capabilities(engine(db, [])) == []

    again =
      Selecto.configure!(selecto.domain, db,
        adapter: selecto.adapter,
        capabilities: Selecto.capabilities(selecto)
      )

    assert Selecto.with_tenant(again, 42).domain == selecto.domain
    # A list that is longer brings nothing back that this caller lacked.
    narrow = engine(db, [])
    assert engine(db, [capabilities: @both], narrow.domain).domain == narrow.domain
  end

  test "the names of capabilities are a list of texts", %{db: db} do
    for wrong <- ["orders.status", [:status], nil] do
      assert_raise NimbleOptions.ValidationError, fn ->
        Selecto.configure(@document, db, adapter: Adapter, capabilities: wrong)
      end
    end
  end
end
