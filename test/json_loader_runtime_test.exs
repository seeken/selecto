defmodule Selecto.JsonLoaderRuntimeTest do
  use ExUnit.Case, async: false
  alias Selecto.Domain
  alias Selecto.Domain.SchemaV2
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

  test "the required filters of nested domains are filters, at any depth" do
    source = fn table ->
      columns = %{"id" => %{"type" => "integer"}, "region" => %{"type" => "string"}}

      %{
        "source_table" => table,
        "primary_key" => "id",
        "fields" => ["id", "region"],
        "columns" => columns,
        "associations" => %{}
      }
    end

    nest = fn name, writes ->
      domain = %{
        "schema_version" => 1,
        "name" => name,
        "source" => source.(name),
        "schemas" => %{},
        "required_filters" => [["region", name]],
        "writes" => writes
      }

      %{"relationships" => %{name => %{"domain" => domain}}}
    end

    version_1 = %{
      "schema_version" => 1,
      "name" => "Orders",
      "source" => source.("orders"),
      "schemas" => %{},
      "writes" => nest.("lines", nest.("parts", %{}))
    }

    assert {:ok, %{document: version_2}} = SchemaV2.migrate(version_1)
    assert {:ok, loaded} = Domain.load_json(Jason.encode!(version_1))

    for domain <- [loaded, SchemaV2.to_runtime(version_2)] do
      lines = nested(domain, :lines)
      assert map_value(lines, :required_filters) == [{"region", "lines"}]
      assert map_value(nested(lines, :parts), :required_filters) == [{"region", "parts"}]
    end
  end

  defp nested(domain, name) do
    [:writes, :relationships, name, :domain] |> Enum.reduce(domain, &map_value(&2, &1))
  end

  defp map_value(map, key), do: Selecto.Domain.Contract.Shared.Core.map_value(map, key)

  test "schema1 JSON configures real joined reads without losing tenant or required filters", %{
    db: db
  } do
    document = document()
    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.tenant_required
    assert loaded.source.fields == document["source"]["fields"]
    assert Map.has_key?(loaded.source.columns, "type")
    assert Map.has_key?(loaded.schemas, "source")
    assert Map.has_key?(loaded.source.associations, "tenant")
    assert loaded.schemas["source"].redact_fields == []
    assert loaded.domain_data == document["domain_data"]
    assert loaded.source.columns["source"].default == %{"type" => "integer", "source" => "tenant"}
    assert loaded.source.columns["secret"].internal
    assert loaded.source.columns["type"].detail_selectable == false
    assert loaded.source.columns["type"].query_filterable == false
    assert loaded.source.columns["type"].aggregatable == false
    assert {:ok, contract} = Domain.WriteContract.compile(loaded)
    assert Domain.WriteContract.operation_enabled?(contract, :insert)
    assert contract.fields["type"].insertable
    assert contract.scope.tenant.required
    assert {:ok, projected, _} = Domain.query_contract(loaded)
    type = Enum.find(projected.fields, &(&1.id == "type"))
    refute type.detail_selectable
    refute type.filterable
    refute type.aggregatable
    joined = Enum.find(projected.fields, &(&1.id == "tenant.type"))
    assert joined.filterable
    assert :contains in joined.comparators
    refute Enum.find(projected.fields, &(&1.id == "tenant.secret")).filterable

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

  test "top-level column overrides retain string aliases and presentation", %{db: db} do
    document =
      Map.put(document(), "columns", %{
        "source" => %{
          "id" => "payload_value",
          "label" => "Payload",
          "format" => "plain",
          "icon" => "document",
          "presentation" => %{
            "semantic_type" => "measurement",
            "quantity" => "length",
            "canonical_unit" => "meter"
          }
        }
      })

    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.columns["source"].id == "payload_value"
    assert loaded.columns["source"].presentation == document["columns"]["source"]["presentation"]
    engine = Selecto.configure!(loaded, db, adapter: Adapter)
    column = engine.config.columns["payload_value"]
    assert column.field == "source"
    assert column.label == "Payload"
    assert column.format == "plain"
    assert column.icon == "document"
    assert column.presentation.semantic_type == :measurement
    assert column.presentation.canonical_unit == :meter

    assert {:ok, {[["payload"]], _, _}} =
             engine
             |> Selecto.with_tenant(1)
             |> Selecto.select(["payload_value"])
             |> Selecto.execute()
  end

  test "schema2 keeps its fingerprint, string identities, pins and write scope", %{db: db} do
    document =
      document()
      |> Map.put("schema_version", 2)
      |> Map.put("tenant", %{"field" => "tenant_id", "pins" => [["active", 1]]})
      |> Map.delete("required_filters")
      |> update_in(["writes"], &Map.delete(&1, "scope"))
      |> update_in(
        ["source"],
        &(&1
          |> Map.delete("tenant_field")
          |> Map.put("field_order", &1["fields"])
          |> Map.delete("fields"))
      )
      |> update_in(
        ["schemas", "source"],
        &(&1 |> Map.put("field_order", &1["fields"]) |> Map.delete("fields"))
      )

    assert SchemaV2.validate(document) == []
    assert {:ok, loaded} = Domain.load_json(Jason.encode!(document))
    assert loaded.domain_fingerprint == SchemaV2.fingerprint(document)
    assert loaded.required_filters == [{"active", 1}]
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
      |> SchemaV2.to_runtime()
      |> Selecto.configure!(db, adapter: Adapter)
      |> Selecto.with_tenant(1)
      |> Selecto.select(["id", "source", "tenant.type"])

    assert Selecto.to_sql(query) == Selecto.to_sql(direct)
    assert Domain.contract_json(loaded) == Domain.contract_json(SchemaV2.to_runtime(document))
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
        "schema_version" => 1,
        "name" => "Fresh identifiers",
        "source" => %{
          "source_table" => "root_items",
          "primary_key" => "id",
          "fields" => ["id", "foreign_id", field],
          "columns" => %{
            "id" => %{"type" => "integer"},
            "foreign_id" => %{"type" => "integer"},
            field => %{"type" => "string"}
          },
          "associations" => %{
            association => %{
              "queryable" => relation,
              "owner_key" => "foreign_id",
              "related_key" => "id",
              "cardinality" => "one"
            }
          }
        },
        "schemas" => %{
          relation => %{
            "source_table" => "related_items",
            "primary_key" => "id",
            "fields" => ["id", "value"],
            "columns" => %{"id" => %{"type" => "integer"}, "value" => %{"type" => "string"}},
            "associations" => %{}
          }
        },
        "joins" => %{association => %{"type" => "left"}}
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
      "schema_version" => 1,
      "name" => "Safe JSON runtime",
      "tenant_required" => true,
      "domain_data" => %{"type" => "integer", "source" => %{"tenant" => "literal"}},
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "tenant_field" => "tenant_id",
        "fields" => ["id", "tenant_id", "active", "customer_id", "type", "source", "secret"],
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "active" => %{"type" => "integer"},
          "customer_id" => %{"type" => "integer"},
          "type" => %{
            "type" => "string",
            "detail_selectable" => false,
            "query_filterable" => false,
            "aggregatable" => false
          },
          "source" => %{
            "type" => "string",
            "default" => %{"type" => "integer", "source" => "tenant"}
          },
          "secret" => %{"type" => "string", "internal" => true, "redacted" => true}
        },
        "associations" => %{
          "tenant" => %{
            "queryable" => "source",
            "owner_key" => "customer_id",
            "related_key" => "id",
            "cardinality" => "one"
          }
        }
      },
      "schemas" => %{
        "source" => %{
          "source_table" => "customers",
          "primary_key" => "id",
          "tenant_field" => "tenant_id",
          "fields" => ["id", "tenant_id", "type", "secret"],
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "type" => %{"type" => "string"},
            "secret" => %{"type" => "string", "redacted" => true}
          },
          "associations" => %{}
        }
      },
      "joins" => %{"tenant" => %{"type" => "left", "name" => "Customer"}},
      "required_filters" => [["active", 1]],
      "required_order_by" => ["id"],
      "writes" => %{
        "operations" => %{"insert" => %{"enabled" => true}},
        "fields" => %{"type" => %{"insertable" => true}},
        "scope" => %{"tenant" => %{"field" => "tenant_id", "required" => true}}
      }
    }
  end

  defp sql!(db, sql), do: assert({:ok, _} = Adapter.execute(db, sql, [], []))
end
