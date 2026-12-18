Code.require_file("support/physical_schema_fixtures.exs", __DIR__)

defmodule Selecto.PhysicalSchemaPlanTest do
  use ExUnit.Case, async: true

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Diff, Error, Manifest, Plan}
  alias Selecto.PhysicalSchema.Renderer.{Ecto, Postgresql, Sqlite}

  @id %{name: "id", type: "integer", nullable: false, identity: :by_default}
  @status %{name: "status", type: "string", max_length: 20, default: "'draft'", nullable: false}

  defp schema(columns, attrs \\ %{}, dialect \\ :postgresql) do
    table = %{id: "orders", table: "orders", columns: [@id | columns], primary_key: ["id"]}
    PhysicalSchema.new(dialect: dialect, tables: [Map.merge(table, attrs)])
  end

  defp empty(dialect \\ :postgresql), do: PhysicalSchema.new(dialect: dialect)

  defp operations(desired, actual) do
    assert {:ok, diff} = Diff.diff(desired, actual)
    Enum.map(diff.operations, &{&1.key, &1.classification})
  end

  defp plan!(desired, actual) do
    assert {:ok, plan} = Plan.plan(desired, actual)
    plan
  end

  defp index(attrs \\ %{}),
    do: Map.merge(%{name: "orders_status_index", columns: ["status"]}, attrs)

  describe "diff" do
    test "classifies column changes" do
      note = %{name: "note", type: "string"}

      for {from, to, key, class} <- [
            {[], [note], "add_column:public.orders.note", :compatible},
            {[], [@status], "add_column:public.orders.status", :review_required},
            {[], [%{@status | default: nil}], "add_column:public.orders.status", :breaking},
            {[note], [], "drop_column:public.orders.note", :breaking},
            {[@status], [%{@status | max_length: 40}], "alter_column_type:public.orders.status",
             :compatible},
            {[@status], [%{@status | max_length: 10}], "alter_column_type:public.orders.status",
             :review_required},
            {[@status], [%{@status | type: "integer"}], "alter_column_type:public.orders.status",
             :breaking},
            {[@status], [%{@status | nullable: true}],
             "alter_column_nullability:public.orders.status", :compatible},
            {[%{@status | nullable: true}], [@status],
             "alter_column_nullability:public.orders.status", :review_required},
            {[@status], [%{@status | default: "'open'"}],
             "alter_column_default:public.orders.status", :compatible},
            {[@status], [%{@status | default: nil}], "alter_column_default:public.orders.status",
             :review_required}
          ] do
        found = operations(schema(to), schema(from))
        assert {key, class} in found
      end
    end

    test "classifies index changes" do
      plain = schema([@status])
      indexed = schema([@status], %{indexes: [index()]})
      unique = schema([@status], %{indexes: [index(%{unique: true})]})
      name = "public.orders.orders_status_index"

      assert operations(indexed, plain) == [{"add_index:#{name}", :compatible}]
      assert operations(unique, plain) == [{"add_index:#{name}", :review_required}]
      assert operations(plain, indexed) == [{"drop_index:#{name}", :review_required}]
      assert operations(plain, unique) == [{"drop_index:#{name}", :breaking}]
    end

    test "renames only by stable id or renamed_from" do
      old = %{name: "old", type: "string"}
      new = %{name: "new", type: "string"}
      rename = [{"rename_column:public.orders.old->new", :review_required}]

      assert operations(schema([Map.put(new, :renamed_from, "old")]), schema([old])) == rename

      assert operations(schema([Map.put(new, :id, "f1")]), schema([Map.put(old, :id, "f1")])) ==
               rename

      assert operations(schema([new]), schema([old])) == [
               {"add_column:public.orders.new", :compatible},
               {"drop_column:public.orders.old", :breaking}
             ]
    end

    test "a renamed table keeps its columns" do
      desired = schema([@status], %{table: "sales", renamed_from: "orders"})

      assert operations(desired, schema([@status])) == [
               {"rename_table:public.sales.orders->sales", :review_required}
             ]
    end

    test "refuses to drop or rename a column a domain reads" do
      bindings = [
        %{schema: "public", table: "orders", column: "status", member: "orders.schemas.o.status"}
      ]

      desired = %{schema([]) | bindings: bindings}

      assert {:error, %Error{code: :bound_column_drop, details: details}} =
               Diff.diff(desired, schema([@status]))

      assert details == %{
               columns: ["public.orders.status"],
               members: ["orders.schemas.o.status"]
             }

      renamed = %{@status | name: "state"} |> Map.put(:renamed_from, "status")

      assert {:error, %Error{code: :bound_column_rename}} =
               Diff.diff(%{schema([renamed]) | bindings: bindings}, schema([@status]))
    end

    test "refuses to drop a column that only a joined schema reads" do
      domains = Selecto.PhysicalSchemaFixtures.star_domains()
      {:ok, manifest} = Manifest.synthesize(domains)
      {:ok, current} = Manifest.compile(manifest, domains)
      current = %{current | dialect: :postgresql, bindings: []}

      without_name = fn schema ->
        tables =
          Enum.map(schema.tables, fn table ->
            if table.table == "items",
              do: %{table | columns: Enum.reject(table.columns, &(&1.name == "name"))},
              else: table
          end)

        %{schema | tables: tables}
      end

      # The items domain no longer reads the name, but orders still joins to it.
      items = domains["items"]
      items = update_in(items, [:source, :fields], &(&1 -- [:name]))
      domains = %{domains | "items" => items}
      {:ok, manifest} = Manifest.synthesize(domains)
      {:ok, desired} = Manifest.compile(manifest, domains)

      assert {:error, %Error{code: :bound_column_drop, details: details}} =
               Diff.diff(without_name.(desired), current)

      assert details == %{columns: ["public.items.name"], members: ["orders.item.name"]}
    end

    test "external and host tables are findings, never operations" do
      for ownership <- [:external, :host] do
        desired = schema([@status], %{ownership: ownership})
        assert {:ok, diff} = Diff.diff(desired, schema([]))
        assert diff.operations == []
        assert [%{kind: :missing_column, name: "status"}] = diff.external_findings
      end
    end

    test "drops only tables known to be managed" do
      desired = PhysicalSchema.new(dialect: :postgresql)
      assert operations(desired, schema([])) == [{"drop_table:public.orders", :breaking}]
      assert operations(desired, schema([], %{ownership: :external})) == []
    end

    test "creates a table after the tables it references" do
      key = %{
        name: "a_fkey",
        columns: ["id"],
        references: %{schema: "public", table: "z", columns: ["id"]}
      }

      tables = [
        %{table: "a", columns: [@id], primary_key: ["id"], constraints: %{foreign_keys: [key]}},
        %{table: "z", columns: [@id], primary_key: ["id"]}
      ]

      assert operations(PhysicalSchema.new(tables: tables), empty()) == [
               {"create_table:public.z", :compatible},
               {"create_table:public.a", :compatible}
             ]
    end
  end

  describe "plan" do
    test "is deterministic and survives its JSON" do
      desired = schema([@status], %{indexes: [index()]})
      plan = plan!(desired, empty())

      assert plan == plan!(desired, empty())
      assert %{schema_version: 1, dialect: :postgresql, classification: :compatible} = plan
      assert plan.transactional
      assert plan.desired_fingerprint == PhysicalSchema.canonical_fingerprint(desired)
      assert plan.actual_fingerprint == PhysicalSchema.canonical_fingerprint(empty())
      assert Plan.from_json(Plan.to_json(plan)) == {:ok, plan}
    end

    test "survives its JSON with every kind of change and finding" do
      current = schema([@status, %{name: "old", type: "string"}], %{indexes: [index()]})
      changed = %{@status | max_length: 10, default: nil, nullable: true}
      plan = plan!(schema([changed], %{indexes: [index(%{unique: true})]}), current)
      assert plan.classification == :breaking
      assert Plan.from_json(Plan.to_json(plan)) == {:ok, plan}

      external = plan!(schema([changed], %{ownership: :external}), current)
      assert external.classification == :noop
      assert external.external_findings != []
      assert Plan.from_json(Plan.to_json(external)) == {:ok, external}
    end

    test "refuses an edited plan" do
      plan = plan!(schema([]), schema([@status]))
      edited = plan |> Plan.to_json() |> String.replace("\"breaking\"", "\"compatible\"")
      assert {:error, %Error{code: :plan_hash_mismatch}} = Plan.from_json(edited)

      unknown = plan |> Plan.to_json() |> String.replace("\"reason\"", "\"surprise\"")
      assert {:error, %Error{code: :invalid_plan}} = Plan.from_json(unknown)
      assert {:error, %Error{code: :invalid_plan}} = Plan.from_json("[]")
    end

    test "a concurrent index on an existing table leaves the transaction" do
      desired = schema([@status], %{indexes: [index(%{concurrently: true})]})
      refute plan!(desired, schema([@status])).transactional
      assert plan!(desired, empty()).transactional
      assert plan!(desired, schema([@status], %{}, :sqlite)).transactional
    end

    test "refuses another dialect" do
      assert {:error, %Error{code: :unsupported_dialect}} =
               Plan.plan(schema([]), empty(nil), dialect: :mysql)

      assert {:error, %Error{code: :dialect_mismatch}} =
               Plan.plan(schema([]), empty(), dialect: :sqlite)
    end
  end

  describe "PostgreSQL" do
    test "creates tables and indexes" do
      constraints = %{check: [%{name: "orders_check", expression: "status <> ''"}]}
      partial = index(%{predicate: "status <> 'closed'"})
      desired = schema([@status], %{constraints: constraints, indexes: [partial]})

      assert {:ok, [table, index]} = Postgresql.render(plan!(desired, empty()))

      assert table == """
             CREATE TABLE "public"."orders" (
               "id" integer GENERATED BY DEFAULT AS IDENTITY NOT NULL,
               "status" character varying(20) DEFAULT 'draft' NOT NULL,
               PRIMARY KEY ("id"),
               CONSTRAINT "orders_check" CHECK (status <> '')
             )\
             """

      assert index ==
               ~s|CREATE INDEX "orders_status_index" ON "public"."orders" | <>
                 ~s|USING "btree" ("status") WHERE status <> 'closed'|
    end

    test "alters columns" do
      changed = %{@status | max_length: 40, default: nil, nullable: true}
      alter = ~s|ALTER TABLE "public"."orders" |

      assert {:ok, statements} = Postgresql.render(plan!(schema([changed]), schema([@status])))

      assert statements == [
               alter <>
                 ~s|ALTER COLUMN "status" TYPE character varying(40) | <>
                 ~s|USING CAST("status" AS character varying(40))|,
               alter <> ~s|ALTER COLUMN "status" DROP NOT NULL|,
               alter <> ~s|ALTER COLUMN "status" DROP DEFAULT|
             ]
    end

    test "builds an index concurrently only when the plan says so" do
      desired = schema([@status], %{indexes: [index(%{concurrently: true})]})
      assert {:ok, [statement]} = Postgresql.render(plan!(desired, schema([@status])))
      assert statement =~ ~s|CREATE INDEX CONCURRENTLY "orders_status_index"|
    end
  end

  describe "SQLite" do
    test "creates a table with its storage types" do
      paid = %{name: "paid", type: "boolean", default: "false"}

      assert {:ok, [statement]} = Sqlite.render(plan!(schema([@status, paid]), empty(:sqlite)))

      assert statement == """
             CREATE TABLE "orders" (
               "id" INTEGER PRIMARY KEY AUTOINCREMENT,
               "status" TEXT DEFAULT 'draft' NOT NULL,
               "paid" INTEGER DEFAULT 0
             )\
             """
    end

    test "adds a nullable column, and refuses anything that rebuilds a table" do
      note = %{name: "note", type: "string"}
      current = schema([@status], %{}, :sqlite)

      assert Sqlite.render(plan!(schema([@status, note]), current)) ==
               {:ok, [~s|ALTER TABLE "orders" ADD COLUMN "note" TEXT|]}

      for columns <- [[], [%{@status | nullable: true}], [%{@status | type: "integer"}]] do
        assert {:error, %Error{code: :resnapshot_required, details: %{key: key}}} =
                 Sqlite.render(plan!(schema(columns), current))

        assert key =~ "public.orders.status"
      end
    end
  end

  describe "Ecto" do
    test "writes a migration that parses and can be reversed" do
      plan = plan!(schema([@status], %{indexes: [index()]}), empty())
      assert {:ok, source} = Ecto.render(plan, module: Shop.Migrations.Orders)

      assert {:defmodule, _meta, _args} = Code.string_to_quoted!(source)
      assert source =~ "defmodule Shop.Migrations.Orders do"
      assert source =~ plan.plan_hash
      assert source =~ ~s|CREATE TABLE "public"."orders"|
      refute source =~ "@disable_ddl_transaction"

      [_up, down] = String.split(source, "def down do")
      assert [{index, _}] = Regex.run(~r/DROP INDEX/, down, return: :index)
      assert [{table, _}] = Regex.run(~r/DROP TABLE/, down, return: :index)
      assert index < table
    end

    test "a lossy plan cannot be reversed" do
      assert {:ok, source} = Ecto.render(plan!(schema([]), schema([@status])))
      [_up, down] = String.split(source, "def down do")
      assert down =~ "cannot be reversed"
    end

    test "a concurrent build disables the migration's transaction" do
      desired = schema([@status], %{indexes: [index(%{concurrently: true})]})
      assert {:ok, source} = Ecto.render(plan!(desired, schema([@status])))
      assert source =~ "@disable_ddl_transaction true"
      assert source =~ "@disable_migration_lock true"
    end
  end
end
