defmodule Selecto.JsonLoaderRuntimeTest do
  use ExUnit.Case, async: false
  alias Selecto.Domain
  alias Selecto.Domain.V3.Decode
  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, db} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(db) end)

    sql!(
      db,
      "CREATE TABLE items(id INTEGER PRIMARY KEY, tenant_id INTEGER, active INTEGER, customer_id INTEGER, type TEXT, source TEXT, secret TEXT)"
    )

    sql!(
      db,
      "CREATE TABLE customers(id INTEGER PRIMARY KEY, tenant_id INTEGER, type TEXT, secret TEXT)"
    )

    sql!(db, "INSERT INTO customers VALUES(10,1,'customer','hidden'),(20,2,'other','hidden')")

    sql!(
      db,
      "INSERT INTO items VALUES(1,1,1,10,'root','payload','hidden'),(2,1,0,10,'inactive','payload','hidden'),(3,2,1,20,'other-root','payload','hidden')"
    )

    %{db: db}
  end

  test "nested owned associations preserve where filters at any depth" do
    doc = %{
      "schema_version" => 3,
      "name" => "orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "region" => %{"type" => "string"}},
        "associations" => %{
          "lines" => %{
            "to" => "lines",
            "on" => %{"id" => "order_id"},
            "cardinality" => "many",
            "join" => "left",
            "owned" => true,
            "where" => [["eq", "region", "lines"]]
          }
        }
      },
      "schemas" => %{
        "lines" => %{
          "source_table" => "lines",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "order_id" => %{"type" => "integer"},
            "region" => %{"type" => "string"}
          },
          "associations" => %{
            "parts" => %{
              "to" => "parts",
              "on" => %{"id" => "line_id"},
              "cardinality" => "many",
              "join" => "left",
              "owned" => true,
              "where" => [["eq", "region", "parts"]]
            }
          }
        },
        "parts" => %{
          "source_table" => "parts",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "line_id" => %{"type" => "integer"},
            "region" => %{"type" => "string"}
          }
        }
      }
    }

    assert {:ok, loaded} = Domain.load_json(Jason.encode!(doc))
    assert loaded.source.associations["lines"].v3_where == [["eq", "region", "lines"]]
    assert loaded.schemas["lines"].associations["parts"].v3_where == [["eq", "region", "parts"]]
  end

  test "Domain v3 JSON configures real joined reads without losing tenant or required filters", %{
    db: db
  } do
    document = document()
    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.tenant_required
    assert Map.has_key?(loaded.source.columns, "type")
    assert Map.has_key?(loaded.schemas, "customer_rel")
    assert Map.has_key?(loaded.source.associations, "tenant")
    assert loaded.schemas["customer_rel"].redact_fields == ["secret"]
    assert loaded.annotations == document["annotations"]
    assert loaded.source.columns["source"].default == "default_source"
    assert loaded.source.columns["secret"].hidden
    assert loaded.source.columns["type"].selectable == false
    assert loaded.source.columns["type"].filterable == false
    assert loaded.source.columns["type"].aggregatable == false
    assert {:ok, contract} = Domain.WriteContract.compile(loaded)
    assert Domain.WriteContract.operation_enabled?(contract, :insert)
    assert contract.fields["type"].insertable
    assert contract.scope.tenant.required

    engine = Selecto.configure!(loaded, db, adapter: Adapter)
    assert {:error, %Selecto.Error{code: :missing_tenant_scope}} = Selecto.execute(engine)

    query =
      engine
      |> Selecto.with_tenant(1)
      |> Selecto.clear_filter()
      |> Selecto.select(["id", "source", "tenant.type"])

    assert {:ok, {[[1, "payload", "customer"]], _, _}} = Selecto.execute(query)
    assert {:ok, {[], _, _}} = Selecto.execute(Selecto.filter(query, [{"tenant.type", "other"}]))
    refute Map.has_key?(engine.config.columns, "secret")
    refute Map.has_key?(engine.config.columns, "tenant.secret")
    assert_raise ArgumentError, fn -> Selecto.select(query, ["secret"]) end
    assert_raise ArgumentError, fn -> Selecto.select(query, ["tenant.secret"]) end
  end

  test "column label and format metadata survive Domain v3 load and configure", %{db: db} do
    document =
      update_in(document(), ["source", "columns", "source"], fn col ->
        Map.merge(col, %{"label" => "Payload", "format" => "plain"})
      end)

    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.source.columns["source"].label == "Payload"
    assert loaded.source.columns["source"].format == "plain"
    engine = Selecto.configure!(loaded, db, adapter: Adapter)
    column = engine.config.columns["source"]
    assert column.field == "source"
    assert engine.domain.source.columns["source"].label == "Payload"
    assert engine.domain.source.columns["source"].format == "plain"

    assert {:ok, {[["payload"]], _, _}} =
             engine
             |> Selecto.with_tenant(1)
             |> Selecto.select(["source"])
             |> Selecto.execute()
  end

  test "Domain v3 keeps its fingerprint, string identities, required filters and write scope", %{
    db: db
  } do
    document = document()
    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.domain_fingerprint == Decode.fingerprint(document)
    assert loaded.source.tenant_field == "tenant_id"
    assert {:ok, contract} = Domain.WriteContract.compile(loaded)
    assert contract.scope.tenant.required

    query =
      loaded
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.with_tenant(1)
      |> Selecto.select(["id", "source", "tenant.type"])

    assert {:ok, {[[1, "payload", "customer"]], _, _}} = Selecto.execute(query)

    direct =
      document
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.with_tenant(1)
      |> Selecto.select(["id", "source", "tenant.type"])

    assert Selecto.to_sql(query) == Selecto.to_sql(direct)
    assert Domain.contract_json(loaded) == Domain.contract_json(document)
  end

  test "unsupported JSON predicate arrays fail closed" do
    for filters <- [
          [["and", [["active", 1], ["tenant_id", 1]]]],
          [["active", "eq", 1]]
        ] do
      assert {:error, %Selecto.Error{code: :invalid_domain}} =
               document()
               |> Map.put("required_filters", filters)
               |> Jason.encode!()
               |> Domain.load_json()
    end
  end

  test "fresh identifier strings do not grow atoms through load, configure and joined query" do
    fixtures =
      for n <- 1..30 do
        suffix = "#{n}_#{System.unique_integer([:positive])}"
        {"field_#{suffix}", "relation_#{suffix}", "association_#{suffix}"}
      end

    exercise_identifiers({"warm_field", "warm_relation", "warm_association"})

    for identifiers <- fixtures,
        id <- Tuple.to_list(identifiers),
        do: assert_raise(ArgumentError, fn -> :erlang.binary_to_existing_atom(id, :utf8) end)

    before_count = :erlang.system_info(:atom_count)
    for identifiers <- fixtures, do: exercise_identifiers(identifiers)
    after_count = :erlang.system_info(:atom_count)

    for identifiers <- fixtures,
        id <- Tuple.to_list(identifiers),
        do: assert_raise(ArgumentError, fn -> :erlang.binary_to_existing_atom(id, :utf8) end)

    assert after_count == before_count
  end

  defp exercise_identifiers({field, relation, association}) do
    {:ok, db} = Adapter.connect(database: ":memory:")

    try do
      sql!(db, "CREATE TABLE root_items(id INTEGER, foreign_id INTEGER, \"#{field}\" TEXT)")
      sql!(db, "CREATE TABLE related_items(id INTEGER, value TEXT)")
      sql!(db, "INSERT INTO root_items VALUES(1,2,'root')")
      sql!(db, "INSERT INTO related_items VALUES(2,'related')")

      document = %{
        "schema_version" => 3,
        "name" => "fresh_identifiers",
        "source" => %{
          "source_table" => "root_items",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "foreign_id" => %{"type" => "integer"},
            field => %{"type" => "string"}
          },
          "associations" => %{
            association => %{
              "to" => relation,
              "on" => %{"foreign_id" => "id"},
              "cardinality" => "one",
              "join" => "left"
            }
          }
        },
        "schemas" => %{
          relation => %{
            "source_table" => "related_items",
            "primary_key" => "id",
            "rows" => "shared",
            "columns" => %{"id" => %{"type" => "integer"}, "value" => %{"type" => "string"}}
          }
        }
      }

      assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
      assert Map.has_key?(loaded.source.columns, field)

      query =
        loaded
        |> Selecto.configure!(db, adapter: Adapter)
        |> Selecto.select([field, "#{association}.value"])

      assert {:ok, {[["root", "related"]], _, _}} = Selecto.execute(query)
    after
      Adapter.disconnect(db)
    end
  end

  defp document do
    %{
      "schema_version" => 3,
      "name" => "safe_json_runtime",
      "annotations" => %{
        "domain_data" => %{"type" => "integer", "source" => %{"tenant" => "literal"}}
      },
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "rows" => %{"tenant" => "tenant_id"},
        "field_order" => ["id", "tenant_id", "active", "customer_id", "type", "source", "secret"],
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "active" => %{"type" => "integer"},
          "customer_id" => %{"type" => "integer"},
          "type" => %{
            "type" => "string",
            "write" => ["insert"],
            "selectable" => false,
            "filterable" => false,
            "aggregatable" => false
          },
          "source" => %{
            "type" => "string",
            "default" => "default_source"
          },
          "secret" => %{"type" => "string", "hidden" => true}
        },
        "associations" => %{
          "tenant" => %{
            "to" => "customer_rel",
            "on" => %{"customer_id" => "id"},
            "cardinality" => "one",
            "join" => "left"
          }
        }
      },
      "schemas" => %{
        "customer_rel" => %{
          "source_table" => "customers",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "field_order" => ["id", "tenant_id", "type", "secret"],
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "type" => %{"type" => "string"},
            "secret" => %{"type" => "string", "hidden" => true}
          }
        }
      },
      "required_filters" => [["eq", "active", 1]],
      "required_order_by" => [["id", "asc"]],
      "writes" => %{
        "insert" => %{}
      }
    }
  end

  defp sql!(db, sql), do: assert({:ok, _} = Adapter.execute(db, sql, [], []))
end
