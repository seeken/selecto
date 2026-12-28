defmodule Selecto.DomainCatalogDriftTest do
  use ExUnit.Case, async: false

  alias Selecto.Domain.CatalogDrift
  alias Mix.Tasks.Selecto.Domain.Drift, as: Task

  defp relation(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: Map.new(columns, fn {key, type} -> {key, %{type: type}} end),
      associations: %{}
    }
  end

  defp domain do
    %{
      name: "Catalog orders",
      source: relation("orders", %{id: :integer, total: :decimal, created_at: :utc_datetime}),
      schemas: %{items: relation("items", %{id: :bigint, quantity: :integer})},
      joins: %{}
    }
  end

  defp catalog do
    %{
      "orders" => %{
        "id" => "bigint",
        "total" => "numeric",
        "created_at" => "timestamp with time zone"
      },
      "items" => %{"id" => "bigint", "quantity" => "integer"}
    }
  end

  test "clean source and every schema produce an empty structured report" do
    assert {:ok, %{tables_checked: 2, columns_checked: 5, drift: []}} =
             CatalogDrift.check(domain(), catalog())
  end

  test "extra database tables and columns are harmless" do
    catalog = catalog() |> put_in(["items", "extra"], "text") |> Map.put("extra", %{})
    assert {:ok, %{drift: []}} = CatalogDrift.check(domain(), catalog)
  end

  test "schema aliases of one physical table cannot hide conflicting declarations" do
    domain = put_in(domain(), [:schemas, :order_alias], relation("orders", %{total: :text}))

    assert {:error, %{tables_checked: 2, columns_checked: 5, drift: [entry]}} =
             CatalogDrift.check(domain, catalog())

    assert entry == %{
             kind: :incompatible_type,
             table: "orders",
             column: "total",
             domain_type: :text,
             catalog_type: "numeric"
           }
  end

  test "missing source and schema tables have a single entry per missing table" do
    assert {:error, %{drift: entries}} = CatalogDrift.check(domain(), %{})

    expected =
      for table <- ["items", "orders"] do
        %{kind: :missing_table, table: table, column: nil, domain_type: nil, catalog_type: nil}
      end

    assert entries == expected
  end

  test "missing columns and incompatible types include exact context and stable ordering" do
    catalog =
      catalog()
      |> update_in(["items"], &Map.delete(&1, "quantity"))
      |> put_in(["orders", "total"], "text")

    assert {:error, %{drift: entries}} = CatalogDrift.check(domain(), catalog)

    assert entries == [
             %{
               kind: :missing_column,
               table: "items",
               column: "quantity",
               domain_type: :integer,
               catalog_type: nil
             },
             %{
               kind: :incompatible_type,
               table: "orders",
               column: "total",
               domain_type: :decimal,
               catalog_type: "text"
             }
           ]
  end

  test "all column declarations are checked even without a fields list" do
    domain = update_in(domain(), [:source], &Map.delete(&1, :fields))

    assert {:error, %{drift: [%{column: "total", kind: :missing_column}]}} =
             CatalogDrift.check(
               domain,
               update_in(catalog(), ["orders"], &Map.delete(&1, "total"))
             )
  end

  test "fields without type metadata still require physical columns" do
    domain = put_in(domain(), [:source, :fields], [:id, :total, :created_at, :legacy])

    assert {:error, %{drift: [%{column: "legacy", domain_type: nil}]}} =
             CatalogDrift.check(domain, catalog())

    assert {:ok, _} = CatalogDrift.check(domain, put_in(catalog(), ["orders", "legacy"], "money"))
  end

  test "empty catalogs differ from existing empty tables" do
    domain = %{source: relation("empty", %{}), schemas: %{}}

    assert {:ok, %{tables_checked: 1, columns_checked: 0}} =
             CatalogDrift.check(domain, %{"empty" => %{}})

    assert {:error, %{drift: [%{kind: :missing_table}]}} = CatalogDrift.check(domain, %{})
  end

  test "atom catalog keys and string domain keys are accepted without interning" do
    domain = %{
      "source" => %{
        "source_table" => "orders",
        "fields" => ["id"],
        "columns" => %{"id" => %{"type" => "integer"}}
      },
      "schemas" => %{}
    }

    assert {:ok, _} = CatalogDrift.check(domain, %{orders: %{id: "INTEGER"}})
  end

  defp v3_domain do
    %{
      "schema_version" => 3,
      "name" => "catalog_orders",
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "total" => %{"type" => "decimal"},
          "created_at" => %{"type" => "utc_datetime"}
        }
      },
      "schemas" => %{
        "items" => %{
          "source_table" => "items",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "bigint"},
            "quantity" => %{"type" => "integer"}
          }
        }
      }
    }
  end

  test "JSON-loaded domains use the same comparison" do
    json = v3_domain() |> Jason.encode!()
    assert {:ok, domain} = Selecto.Domain.load_json(json)
    assert {:ok, %{drift: []}} = CatalogDrift.check(domain, catalog())
  end

  test "PostgreSQL aliases standard SQL names and SQLite storage families are compatible" do
    examples = [
      {:integer, "INT4"},
      {:bigint, "int8"},
      {:decimal, "NUMERIC(12, 2)"},
      {:float, "DOUBLE PRECISION"},
      {:float, "REAL"},
      {:string, "character varying(255)"},
      {:text, "TEXT"},
      {:boolean, "bool"},
      {:boolean, "INTEGER"},
      {:date, "date"},
      {:utc_datetime, "timestamp with time zone"},
      {:utc_datetime_usec, "timestamp(6) with time zone"},
      {:naive_datetime, "timestamp without time zone"},
      {:naive_datetime_usec, "DATETIME"},
      {:uuid, "uuid"},
      {:jsonb, "jsonb"},
      {:json, "json"},
      {:array, "ARRAY"},
      {:array, "integer[]"},
      {:array, "_int4"},
      {{:array, :integer}, "int4[]"},
      {{:array, :string}, "ARRAY"},
      {:binary, "bytea"},
      {:binary_id, "uuid"},
      {:binary_id, "TEXT"},
      {:binary_id, "varchar"},
      {:binary_id, "character varying(36)"},
      {:binary_id, "BLOB"},
      {:bigint, "bigint"},
      {:bigint, "BIGINT"},
      {:map, "jsonb"},
      {:time_usec, "time(6) without time zone"},
      {:date, "TEXT"},
      {:utc_datetime, "TEXT"},
      {:uuid, "TEXT"},
      {:json, "TEXT"},
      {:binary, "BLOB"}
    ]

    for {domain_type, db_type} <- examples do
      domain = %{source: relation("example", %{value: domain_type}), schemas: %{}}

      assert {:ok, _} = CatalogDrift.check(domain, %{"example" => %{"value" => db_type}}),
             "expected #{inspect(domain_type)} compatible with #{db_type}"
    end
  end

  test "incompatible families and unknown types fail closed" do
    for {domain_type, db_type} <- [
          {:integer, "text"},
          {:decimal, "boolean"},
          {:uuid, "integer"},
          {:date, "integer"},
          {:array, "text"},
          {{:array, :integer}, "text[]"},
          {:naive_datetime, "timestamp with time zone"},
          {:mystery, "text"},
          # A 64-bit declaration is not satisfied by 32-bit storage.
          {:bigint, "int4"},
          {:bigint, "integer"},
          {:bigint, "INT"},
          {:binary_id, "integer"}
        ] do
      assert {:error, %{drift: [%{kind: :incompatible_type}]}} =
               CatalogDrift.check(%{source: relation("x", %{v: domain_type})}, %{
                 "x" => %{"v" => db_type}
               })
    end

    assert {:ok, _} =
             CatalogDrift.check(%{source: relation("x", %{v: :custom_enum})}, %{
               "x" => %{"v" => "custom_enum"}
             })
  end

  test "computed columns are not physical columns and are skipped" do
    computed = %{kind: :value, expression: ["subtract", ["field", "total"], ["field", "cost"]]}

    domain =
      domain()
      |> update_in([:source, :fields], &[:margin, :is_large | &1])
      |> put_in([:source, :columns, :margin], %{type: :decimal, computed: computed})
      |> put_in([:source, :columns, :is_large], %{"type" => "boolean", "computed" => computed})

    assert {:ok, %{tables_checked: 2, columns_checked: 5, drift: []}} =
             CatalogDrift.check(domain, catalog())

    # A stored column of the same relation is still required, and a column
    # whose :computed is nil is an ordinary stored column.
    stored = put_in(domain, [:source, :columns, :cost], %{type: :decimal, computed: nil})

    assert {:error, %{columns_checked: 6, drift: [entry]}} = CatalogDrift.check(stored, catalog())
    assert %{kind: :missing_column, table: "orders", column: "cost"} = entry
  end

  test "types that are not plain names fail closed and stay JSON-encodable" do
    parameterized = {:parameterized, {Ecto.Enum, %{on_load: %{"open" => :open}}}}

    domain = %{
      source:
        relation("x", %{
          status: parameterized,
          tags: {:array, :integer},
          nested: {:array, parameterized},
          shape: %{kind: :composite}
        })
    }

    catalog = %{
      "x" => %{"status" => "text", "tags" => "text[]", "nested" => "text[]", "shape" => "text"}
    }

    assert {:error, %{drift: entries} = report} = CatalogDrift.check(domain, catalog)
    assert Enum.map(entries, & &1.column) == ["nested", "shape", "status", "tags"]
    assert Enum.all?(entries, &(&1.kind == :incompatible_type))
    assert Enum.all?(entries, &is_binary(&1.domain_type))

    by_column = Map.new(entries, &{&1.column, &1})
    assert by_column["status"].domain_type == inspect(parameterized)
    assert by_column["status"].domain_type =~ "parameterized"
    assert by_column["tags"].domain_type == "{:array, :integer}"
    assert by_column["tags"].catalog_type == "text[]"

    # What `mix selecto.domain.drift --json` emits.
    decoded = report |> Map.put(:status, :error) |> Jason.encode!() |> Jason.decode!()
    assert %{"status" => "error", "drift" => [_, _, _, _]} = decoded
    assert Enum.all?(decoded["drift"], &(&1["kind"] == "incompatible_type"))

    # A missing column with such a type is reported the same way.
    assert {:error, %{drift: missing} = report} = CatalogDrift.check(domain, %{"x" => %{}})
    assert Enum.all?(missing, &(&1.kind == :missing_column and is_binary(&1.domain_type)))
    assert is_binary(Jason.encode!(report))

    # A catalog value that is not a type name cannot match anything.
    assert {:error, %{drift: [%{kind: :incompatible_type, catalog_type: catalog_type}]}} =
             CatalogDrift.check(%{source: relation("x", %{v: :integer})}, %{
               "x" => %{"v" => {:array, :integer}}
             })

    assert catalog_type == "{:array, :integer}"
  end

  describe "source_schema" do
    defp analytics_domain do
      %{source: Map.put(relation("orders", %{id: :bigint}), :source_schema, "analytics")}
    end

    test "the schema-qualified catalog key is checked before the bare table name" do
      catalog = %{"analytics.orders" => %{"id" => "bigint"}, "orders" => %{"id" => "text"}}
      domain = analytics_domain()
      assert {:ok, %{tables_checked: 1, drift: []}} = CatalogDrift.check(domain, catalog)

      catalog = %{"analytics.orders" => %{"id" => "text"}, "orders" => %{"id" => "bigint"}}
      assert {:error, %{drift: [entry]}} = CatalogDrift.check(domain, catalog)

      assert entry == %{
               kind: :incompatible_type,
               table: "analytics.orders",
               column: "id",
               domain_type: :bigint,
               catalog_type: "text"
             }
    end

    test "a single-schema snapshot with bare keys is the fallback" do
      domain = analytics_domain()
      assert {:ok, _} = CatalogDrift.check(domain, %{"orders" => %{"id" => "bigint"}})

      assert {:error, %{drift: [%{kind: :missing_column, table: "analytics.orders"}]}} =
               CatalogDrift.check(domain, %{"orders" => %{}})
    end

    test "a missing table is reported under its qualified name" do
      assert {:error, %{drift: [entry]}} =
               CatalogDrift.check(analytics_domain(), %{"public.orders" => %{"id" => "bigint"}})

      assert %{kind: :missing_table, table: "analytics.orders", column: nil} = entry
    end

    test "one table name in two schemas is two tables, and string keys are read" do
      domain = %{
        "source" => %{
          "source_table" => "orders",
          "source_schema" => "analytics",
          "columns" => %{"id" => %{"type" => "bigint"}}
        },
        "schemas" => %{
          "archive" => %{
            "source_table" => "orders",
            "source_schema" => "archive",
            "columns" => %{"id" => %{"type" => "uuid"}}
          },
          "plain" => relation("orders", %{id: :integer})
        }
      }

      catalog = %{
        "analytics.orders" => %{"id" => "bigint"},
        "archive.orders" => %{"id" => "bigint"},
        "orders" => %{"id" => "integer"}
      }

      assert {:error, %{tables_checked: 3, columns_checked: 3, drift: [entry]}} =
               CatalogDrift.check(domain, catalog)

      assert %{table: "archive.orders", column: "id", domain_type: "uuid"} = entry
    end
  end

  test "compatibility table is available for inspection" do
    assert "text" in CatalogDrift.type_compatibility()["binary_id"]
    assert "character varying" in CatalogDrift.type_compatibility()["binary_id"]
    refute "integer" in CatalogDrift.type_compatibility()["bigint"]
    refute "int4" in CatalogDrift.type_compatibility()["bigint"]
    assert "numeric" in CatalogDrift.type_compatibility()["decimal"]
    assert "array" in CatalogDrift.type_compatibility()["array"]
  end

  test "malformed relation without a table is rejected instead of reporting clean" do
    assert_raise ArgumentError, ~r/source_table/, fn ->
      CatalogDrift.check(%{source: %{}}, %{})
    end
  end

  test "catalog fetching uses one parameterized public-schema query and groups rows" do
    query = fn connection, sql, params ->
      assert connection == :connection
      # pg_catalog lists materialized views; information_schema.columns does not.
      refute sql =~ "information_schema"
      assert sql =~ "FROM pg_catalog.pg_attribute a"
      assert sql =~ "JOIN pg_catalog.pg_class c ON c.oid = a.attrelid"
      assert sql =~ "JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
      assert sql =~ "c.relkind IN ('r', 'v', 'm', 'p', 'f')"
      assert sql =~ "a.attnum > 0 AND NOT a.attisdropped"
      assert sql =~ "pg_catalog.format_type(a.atttypid, a.atttypmod)"
      assert sql =~ "n.nspname = $1"
      assert params == ["public"]
      send(self(), :catalog_query)

      {:ok,
       %{
         rows: [
           ["orders", "id", "bigint"],
           ["orders", "total", "numeric"],
           ["items", "id", "integer"]
         ]
       }}
    end

    assert {:ok,
            %{
              "orders" => %{"id" => "bigint", "total" => "numeric"},
              "items" => %{"id" => "integer"}
            }} =
             CatalogDrift.fetch_postgres_catalog(:connection, query: query)

    assert_received :catalog_query
    refute_received :catalog_query
  end

  test "catalog fetching binds a custom schema including SQL metacharacters" do
    schema = "tenant'; DROP TABLE orders; --"

    query = fn _, sql, params ->
      refute sql =~ schema
      assert params == [schema]
      {:ok, %{rows: []}}
    end

    assert {:ok, %{}} = CatalogDrift.fetch_postgres_catalog(nil, query: query, schema: schema)
  end

  test "catalog fetching preserves driver errors" do
    assert {:error, :connection_closed} =
             CatalogDrift.fetch_postgres_catalog(nil,
               query: fn _, _, _ -> {:error, :connection_closed} end
             )
  end

  describe "Mix task" do
    setup do
      previous_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      directory =
        Path.join(System.tmp_dir!(), "selecto-drift-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)

      on_exit(fn ->
        Mix.shell(previous_shell)
        File.rm_rf!(directory)
      end)

      domain_path = Path.join(directory, "domain.json")
      catalog_path = Path.join(directory, "catalog.json")
      File.write!(domain_path, Jason.encode!(v3_domain()))
      File.write!(catalog_path, Jason.encode!(catalog()))

      %{
        args: ["--domain", domain_path, "--catalog", catalog_path],
        domain_path: domain_path,
        catalog_path: catalog_path
      }
    end

    test "clean snapshot prints human summary", %{args: args} do
      Task.run(args)
      assert_received {:mix_shell, :info, ["Catalog drift: clean (2 tables, 5 columns)"]}
    end

    test "clean snapshot prints a parseable JSON summary", %{args: args} do
      Task.run(args ++ ["--json"])
      assert_received {:mix_shell, :info, [json]}
      assert %{"status" => "ok", "drift" => [], "tables_checked" => 2} = Jason.decode!(json)
    end

    test "human drift identifies columns and fails the task", %{args: args, catalog_path: path} do
      File.write!(path, Jason.encode!(put_in(catalog(), ["items", "quantity"], "text")))
      assert_raise Mix.Error, ~r/Catalog drift detected/, fn -> Task.run(args) end
      assert_received {:mix_shell, :info, ["Catalog drift: 1 issue(s) (2 tables, 5 columns)"]}
      assert_received {:mix_shell, :info, [detail]}
      assert detail =~ "incompatible_type: items.quantity"
    end

    test "JSON drift is emitted before nonzero failure", %{args: args, catalog_path: path} do
      File.write!(path, "{}")
      assert_raise Mix.Error, fn -> Task.run(args ++ ["--json"]) end
      assert_received {:mix_shell, :info, [json]}
      assert %{"status" => "error", "drift" => [_, _]} = Jason.decode!(json)
    end

    test "missing and invalid options fail usage validation" do
      for args <- [
            [],
            ["--domain", "x"],
            ["--domain", "x", "--catalog", "y", "--bogus"],
            ["unexpected"]
          ] do
        assert_raise Mix.Error, ~r/usage:/, fn -> Task.run(args) end
      end
    end

    test "missing files and invalid domain fail with input diagnostics", %{
      args: args,
      domain_path: path
    } do
      File.write!(path, "{}")
      assert_raise Mix.Error, ~r/Invalid domain/, fn -> Task.run(args) end
      File.rm!(path)
      assert_raise Mix.Error, ~r/Cannot read/, fn -> Task.run(args) end
    end

    test "malformed JSON and invalid catalog structures fail", %{args: args, catalog_path: path} do
      for content <- ["{", "[]", "null", "{\"orders\":[]}", "{\"orders\":{\"id\":1}}"] do
        File.write!(path, content)
        assert_raise Mix.Error, ~r/Catalog/, fn -> Task.run(args) end
      end
    end
  end
end
