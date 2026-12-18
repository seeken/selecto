Code.require_file("support/physical_schema_fixtures.exs", __DIR__)

defmodule Selecto.PhysicalSchemaTest do
  use ExUnit.Case, async: true

  import Selecto.PhysicalSchemaFixtures

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Error, Expression, Introspection, Manifest, Type, Verify}

  defp actual(tables \\ postgresql_tables()) do
    PhysicalSchema.new(
      dialect: :postgresql,
      tables: Enum.map(Map.values(tables), &Introspection.from_adapter_table/1)
    )
  end

  defp refused(manifest) do
    assert {:error, %Error{} = error} = Manifest.compile(manifest, domains())
    error
  end

  describe "manifest" do
    test "compiles physical facts, with the types from the domains" do
      schema = desired()
      assert schema.store_id == "shop"
      assert Enum.map(schema.tables, & &1.table) == ["customers", "orders"]

      orders = PhysicalSchema.fetch_table(schema, "public", "orders")
      assert %{id: "orders", ownership: :managed, ownership_key: "tenant_id"} = orders
      assert orders.primary_key == ["id"]

      assert %{type: "integer", identity: :by_default, generated: false, nullable: false} =
               Enum.find(orders.columns, &(&1.name == "id"))

      assert %{type: "string", max_length: 20, default: "'draft'", nullable: false} =
               Enum.find(orders.columns, &(&1.name == "status"))

      assert [%{name: "orders_status_index", columns: ["status"], method: "btree"}] =
               orders.indexes
    end

    test "a foreign key between tenant tables includes the tenant on both sides" do
      schema = desired()
      orders = PhysicalSchema.fetch_table(schema, "public", "orders")
      customers = PhysicalSchema.fetch_table(schema, "public", "customers")

      assert [
               %{
                 name: "orders_tenant_id_customer_id_fkey",
                 columns: ["tenant_id", "customer_id"],
                 references: %{table: "customers", columns: ["tenant_id", "id"]},
                 on_delete: "restrict",
                 composite_tenant_fk: true
               }
             ] = orders.constraints.foreign_keys

      assert customers.constraints.unique == [
               %{name: "customers_tenant_id_id_key", columns: ["tenant_id", "id"]}
             ]
    end

    test "tenant_scoped: false keeps the declared foreign key" do
      reference = %{"entity" => "customers", "tenant_scoped" => false}
      schema = manifest() |> put_field("customer_id", %{"references" => reference}) |> desired()

      assert [%{columns: ["customer_id"], composite_tenant_fk: false}] =
               PhysicalSchema.fetch_table(schema, "public", "orders").constraints.foreign_keys

      assert PhysicalSchema.fetch_table(schema, "public", "customers").constraints.unique == []
    end

    test "a tenant foreign key may not clear its columns" do
      reference = %{"entity" => "customers", "on_delete" => "set_null"}
      manifest = put_field(manifest(), "customer_id", %{"references" => reference})
      assert refused(manifest).code == :unsafe_tenant_fk_action
    end

    test "accepts a domain store manifest and domains in a list" do
      manifest = %{manifest() | "format" => "selecto-domain-store/v1"}
      domains = [domains()["customers"], domains()["orders"]]
      assert {:ok, schema} = Manifest.compile(manifest, domains)

      assert PhysicalSchema.canonical_fingerprint(schema) ==
               PhysicalSchema.canonical_fingerprint(desired())
    end

    test "a composite primary key keeps its declared order" do
      schema =
        manifest()
        |> put_orders(%{"primary_key" => ["tenant_id", "id"]})
        |> put_field("id", %{"primary_key" => false})
        |> desired()

      assert PhysicalSchema.fetch_table(schema, "public", "orders").primary_key ==
               ["tenant_id", "id"]
    end

    test "a default is a literal unless it is an expression" do
      for {default, expected} <- [
            {"it's", "'it''s'"},
            {"now()", "'now()'"},
            {%{"expression" => "lower('A')"}, "lower('A')"}
          ] do
        schema = manifest() |> put_field("status", %{"default" => default}) |> desired()
        orders = PhysicalSchema.fetch_table(schema, "public", "orders")
        assert Enum.find(orders.columns, &(&1.name == "status")).default == expected
      end
    end

    test "fails closed with a stable code" do
      fields = get_in(manifest(), ["entities", Access.at(1), "fields"])

      cases = [
        unbound_domain_fields: put_orders(manifest(), %{"fields" => Enum.drop(fields, -1)}),
        duplicate_binding:
          put_field(manifest(), "status", %{"members" => ["orders.status", "orders.status"]}),
        duplicate_column: put_field(manifest(), "status", %{"column" => "tenant_id"}),
        duplicate_concept: put_field(manifest(), "status", %{"concept" => "id"}),
        duplicate_table: put_orders(manifest(), %{"table" => "customers"}),
        incompatible_field_types:
          put_field(manifest(), "status", %{"members" => ["orders.status", "orders.id"]}),
        unknown_domain_field: put_field(manifest(), "status", %{"members" => ["orders.nope"]}),
        invalid_primary_key: put_field(manifest(), "id", %{"nullable" => true}),
        invalid_ownership: put_orders(manifest(), %{"ownership" => "shared"}),
        reserved_table: put_orders(manifest(), %{"table" => "_selecto_orders"}),
        invalid_identifier: put_orders(manifest(), %{"table" => "orders; drop"}),
        unknown_column: put_orders(manifest(), %{"indexes" => [%{"columns" => ["nope"]}]}),
        unsafe_expression:
          put_orders(manifest(), %{
            "constraints" => %{"check" => [%{"expression" => "true); DROP TABLE orders; --"}]}
          }),
        invalid_manifest: Map.delete(manifest(), "store")
      ]

      for {code, manifest} <- cases do
        assert {code, refused(manifest).code} == {code, code}
      end
    end

    test "names the unbound fields" do
      fields = get_in(manifest(), ["entities", Access.at(1), "fields"])
      error = refused(put_orders(manifest(), %{"fields" => Enum.drop(fields, -1)}))
      assert error.details == %{entity: "orders", fields: ["orders.status"]}
    end

    @tag :tmp_dir
    test "loads a manifest with the domain files below it", %{tmp_dir: dir} do
      entries = for id <- ["customers", "orders"], do: %{"id" => id, "path" => "#{id}.json"}

      for {id, domain} <- domains(),
          do: File.write!(Path.join(dir, "#{id}.json"), Jason.encode!(domain))

      path = Path.join(dir, "schema.json")
      File.write!(path, Jason.encode!(%{manifest() | "domains" => entries}))
      assert Manifest.load(path) == {:ok, desired()}

      escape = [%{"id" => "customers", "path" => "../customers.json"}]
      File.write!(path, Jason.encode!(%{manifest() | "domains" => escape}))
      assert {:error, %Error{code: :invalid_domain_entry}} = Manifest.load(path)
    end
  end

  defp synthesize!(domains, opts \\ []) do
    assert {:ok, manifest} = PhysicalSchema.synthesize(domains, opts)
    assert {:ok, schema} = Manifest.compile(manifest, domains)
    {manifest, schema}
  end

  defp synthesis_error(domains) do
    assert {:error, %Error{} = error} = Manifest.synthesize(domains)
    error
  end

  defp entity(manifest, id), do: Enum.find(manifest["entities"], &(&1["id"] == id))
  defp field(entity, name), do: Enum.find(entity["fields"], &(&1["column"] == name))

  defp update_entity(manifest, id, fun) do
    update_in(manifest, ["entities", Access.filter(&(&1["id"] == id))], fun)
  end

  defp foreign_keys(entity) do
    for key <- get_in(entity, ["constraints", "foreign_keys"]) || [],
        do: {key["columns"], key["references"]["entity"], key["references"]["columns"]}
  end

  describe "joined schemas" do
    test "a joined schema's fields must all be bound" do
      {manifest, _schema} = synthesize!(star_domains())
      item = [:schemas, :item]

      domains =
        star_domains()
        |> update_in(["orders" | item] ++ [:fields], &(&1 ++ [:sku]))
        |> put_in(["orders" | item] ++ [:columns, :sku], %{type: :string})

      assert {:error, %Error{code: :unbound_domain_fields, details: details}} =
               Manifest.compile(manifest, domains)

      assert details == %{entity: "items", fields: ["orders.item.sku"]}
    end

    test "a joined member must have the column's type" do
      {manifest, _schema} = synthesize!(star_domains())

      domains =
        put_in(star_domains(), ["orders", :schemas, :item, :columns, :name, :type], :integer)

      assert {:error, %Error{code: :incompatible_field_types}} =
               Manifest.compile(manifest, domains)
    end

    test "a joined member must name a schema that reads the entity" do
      {manifest, _schema} = synthesize!(star_domains())

      for {member, code} <- [
            {"orders.nope.name", :unknown_domain_schema},
            {"orders.category.label", :entity_source_mismatch},
            {"orders.item.nope", :unknown_domain_field}
          ] do
        changed =
          update_entity(manifest, "items", fn items ->
            path = ["fields", Access.filter(&(&1["column"] == "name")), "members"]
            update_in(items, path, &(&1 ++ [member]))
          end)

        assert {:error, %Error{code: ^code}} = Manifest.compile(changed, star_domains())
      end
    end

    test "an entity that nothing reads is refused" do
      {manifest, _schema} = synthesize!(star_domains())
      domains = update_in(star_domains(), ["orders", :schemas], &Map.delete(&1, :category))

      assert {:error, %Error{code: :unused_entity, details: %{entity: "categories"}}} =
               Manifest.compile(manifest, domains)
    end

    test "an entity's id may differ from its table" do
      {manifest, _schema} = synthesize!(star_domains())

      manifest =
        manifest
        |> update_entity("items", &Map.put(&1, "id", "product"))
        |> Map.update!("domains", fn entries -> Enum.map(entries, &Map.take(&1, ["id"])) end)
        |> update_entity("orders", &Map.delete(&1, "constraints"))

      assert {:ok, schema} = Manifest.compile(manifest, star_domains())
      assert PhysicalSchema.fetch_table(schema, "public", "items").id == "product"
    end

    test "a computed field needs no binding" do
      computed = %{type: :boolean, computed: %{kind: :predicate, expression: ["eq", "id", 1]}}

      domains =
        Enum.reduce([[:source], [:schemas, :item]], star_domains(), fn path, domains ->
          domains
          |> update_in(["orders" | path] ++ [:fields], &(&1 ++ [:first]))
          |> put_in(["orders" | path] ++ [:columns, :first], computed)
        end)

      {manifest, _schema} = synthesize!(domains)
      refute field(entity(manifest, "orders"), "first")
      refute field(entity(manifest, "items"), "first")
    end

    test "a domain store manifest ignores joins, but still records their columns" do
      joined = %{customer: relation("customers", id: :integer, region: :string)}
      domains = put_in(domains(), ["orders", Access.key(:schemas)], joined)
      store = %{manifest() | "format" => "selecto-domain-store/v1"}

      assert {:ok, schema} = Manifest.compile(store, domains)
      assert Enum.any?(schema.bindings, &(&1.member == "orders.customer.region"))

      assert {:error, %Error{code: :unbound_domain_fields}} =
               Manifest.compile(manifest(), domains)
    end
  end

  describe "synthesize" do
    test "merges a table's root and joined readers into one entity" do
      {manifest, schema} = synthesize!(star_domains(), store_id: "shop")

      assert manifest["store"] == %{"id" => "shop"}
      assert Enum.map(manifest["entities"], & &1["id"]) == ["categories", "items", "orders"]

      items = entity(manifest, "items")
      assert Enum.map(items["fields"], & &1["column"]) == ~w(id tenant_id name sku weight)
      assert field(items, "id")["members"] == ["items.id", "orders.item.id"]
      assert field(items, "name")["members"] == ["items.name", "orders.item.name"]
      assert field(items, "sku")["members"] == ["items.sku"]
      assert %{"nullable" => false, "primary_key" => true} = field(items, "id")
      assert field(items, "tenant_id")["nullable"] == false
      assert items["ownership_key"] == "tenant_id"

      members = for %{table: "items", column: "name"} = read <- schema.bindings, do: read.member
      assert members == ["items.name", "orders.item.name"]
    end

    test "scopes a foreign key by tenant when both tables have one" do
      {manifest, schema} = synthesize!(star_domains())

      assert foreign_keys(entity(manifest, "orders")) == [
               {["category_id"], "categories", ["id"]},
               {["item_id"], "items", ["id"]}
             ]

      orders = PhysicalSchema.fetch_table(schema, "public", "orders")

      assert [
               %{columns: ["category_id"], composite_tenant_fk: false},
               %{
                 columns: ["tenant_id", "item_id"],
                 references: %{table: "items", columns: ["tenant_id", "id"]},
                 composite_tenant_fk: true
               }
             ] = orders.constraints.foreign_keys
    end

    test "a table only joined to needs no domain of its own" do
      {manifest, schema} = synthesize!(star_domains())
      refute Enum.any?(manifest["domains"], &(&1["root_entity"] == "categories"))

      assert %{primary_key: ["id"], ownership_key: nil} =
               PhysicalSchema.fetch_table(schema, "public", "categories")

      assert field(entity(manifest, "categories"), "label")["members"] ==
               ["orders.category.label"]
    end

    test "refuses what domains disagree on" do
      item = ["orders", :schemas, :item]
      name = [:columns, :name]

      cases = [
        incompatible_field_types: &put_in(&1, item ++ name ++ [:type], :integer),
        duplicate_table: &put_in(&1, item ++ [:source_table], "Items"),
        invalid_primary_key: &put_in(&1, item ++ [Access.key(:primary_key)], :name),
        tenant_column_conflict: &put_in(&1, item ++ [Access.key(:tenant_field)], :name),
        unknown_domain_field: &put_in(&1, item ++ [:columns], %{id: %{type: :integer}}),
        invalid_identifier: &put_in(&1, item ++ [:source_table], "items; drop")
      ]

      for {code, change} <- cases do
        assert {code, synthesis_error(change.(star_domains())).code} == {code, code}
      end

      assert synthesis_error(%{}).code == :invalid_domain
      error = synthesis_error(cases[:incompatible_field_types].(star_domains()))
      assert error.details.members == %{"items.name" => "string", "orders.item.name" => "integer"}
    end

    test "keeps column metadata, the root's before a joined schema's" do
      name = [:columns, :name]

      domains =
        star_domains()
        |> update_in(
          ["items", :source | name],
          &Map.merge(&1, %{max_length: 80, nullable: false})
        )
        |> update_in(["orders", :schemas, :item | name], &Map.put(&1, :max_length, 40))
        |> update_in(
          ["items", :source, :columns, :weight],
          &Map.merge(&1, %{precision: 10, scale: 2, default: "0::numeric"})
        )
        |> update_in(["items", :source, :columns, :sku], &Map.put(&1, :default, "none"))
        |> update_in(
          ["items", :source, :columns, :id],
          &Map.merge(&1, %{default: "nextval('items_id_seq'::regclass)", precision: 32})
        )

      {manifest, schema} = synthesize!(domains)
      items = entity(manifest, "items")
      assert %{"length" => 80, "nullable" => false} = field(items, "name")
      assert %{"precision" => 10, "scale" => 2} = field(items, "weight")
      refute Map.has_key?(field(items, "id"), "precision")

      columns = PhysicalSchema.fetch_table(schema, "public", "items").columns
      defaults = Map.new(columns, &{&1.name, {&1.default, &1.identity}})
      assert defaults["weight"] == {"0::numeric", nil}
      assert defaults["sku"] == {"'none'", nil}
      assert defaults["id"] == {nil, :by_default}
    end

    test "equal readers may not disagree on a column's facts" do
      column = [:source, :columns, :name]

      domains =
        star_domains()
        |> put_in(["items" | column] ++ [Access.key(:max_length)], 80)
        |> then(&Map.put(&1, "stock", put_in(&1["items"], column ++ [:max_length], 40)))

      assert synthesis_error(domains).code == :incompatible_field_facts
    end

    test "writes a foreign key only where the parent's key is referenced" do
      association = fn domains, name, association ->
        put_in(domains, ["orders", :source, :associations, name], association)
      end

      lines = relation("lines", id: :integer, order_id: :integer)

      domains =
        star_domains()
        |> put_in(["orders", :schemas, :lines], lines)
        |> association.(:lines, %{queryable: :lines, owner_key: :id, related_key: :order_id})
        |> association.(:tags, %{
          queryable: :category,
          owner_key: :id,
          related_key: :id,
          join_through: "taggings"
        })
        |> association.(:absent, %{queryable: :absent, owner_key: :item_id, related_key: :id})
        |> association.(:other, %{queryable: :category, owner_key: :item_id, related_key: :id})

      {manifest, _schema} = synthesize!(domains)
      assert foreign_keys(entity(manifest, "lines")) == [{["order_id"], "orders", ["id"]}]

      # item_id joins to both items and categories, so it references neither.
      assert foreign_keys(entity(manifest, "orders")) == [{["category_id"], "categories", ["id"]}]
    end

    test "a table may reference itself" do
      employees = domain("employees", id: :integer, manager_id: :integer)

      domains = %{
        "employees" =>
          employees
          |> put_in([:source, :associations], %{
            manager: %{queryable: :manager, owner_key: :manager_id, related_key: :id}
          })
          |> Map.put(:schemas, %{manager: relation("employees", id: :integer)})
      }

      {manifest, _schema} = synthesize!(domains)
      assert [employees] = manifest["entities"]
      assert foreign_keys(employees) == [{["manager_id"], "employees", ["id"]}]
    end

    test "keeps tables of other schemas apart" do
      domains = %{
        "orders" => domain("orders", id: :integer),
        "archive" =>
          put_in(domain("orders", id: :integer), [:source, Access.key(:source_schema)], "old"),
        "sales" => domain("sales.orders", id: :integer)
      }

      {manifest, schema} = synthesize!(domains)
      assert Enum.map(manifest["entities"], & &1["id"]) == ~w(old.orders orders sales.orders)
      assert Enum.map(schema.tables, & &1.schema) == ["old", "public", "sales"]
    end

    test "reads decoded JSON and lists, with the same result" do
      {manifest, _schema} = synthesize!(star_domains())
      decoded = star_domains() |> Jason.encode!() |> Jason.decode!()
      assert Manifest.synthesize(decoded) == {:ok, manifest}

      # Without ids, domains are named for their tables.
      assert {:ok, listed} = Manifest.synthesize([decoded["items"], decoded["orders"]])
      assert listed == manifest
      assert {:ok, _schema} = Manifest.compile(listed, [decoded["items"], decoded["orders"]])
    end
  end

  describe "fingerprint" do
    test "ignores labels, ids and declaration order" do
      labelled =
        manifest()
        |> put_orders(%{"label" => "Orders", "description" => "All of them"})
        |> put_field("status", %{"id" => "f1", "label" => "State"})
        |> update_in(["entities", Access.at(1), "fields"], &Enum.reverse/1)
        |> Map.update!("entities", &Enum.reverse/1)

      assert PhysicalSchema.canonical_fingerprint(desired(labelled)) ==
               PhysicalSchema.canonical_fingerprint(desired())
    end

    test "covers physical facts" do
      original = PhysicalSchema.canonical_fingerprint(desired())
      assert original =~ ~r/\Asha256:[0-9a-f]{64}\z/

      for changes <- [%{"nullable" => true}, %{"length" => 21}, %{"default" => "open"}] do
        changed = manifest() |> put_field("status", changes) |> desired()
        refute PhysicalSchema.canonical_fingerprint(changed) == original
      end
    end
  end

  describe "expressions and types" do
    test "normalizes what a database rewrites, and keeps literals" do
      assert Expression.normalize("((status)::text <> 'It''s  A'::text)") ==
               Expression.normalize("status <> 'It''s  A'")

      refute Expression.normalize("status <> 'A'") == Expression.normalize("status <> 'a'")
      refute Expression.normalize("(a) or (b > 1)") == Expression.normalize("a or b > 2")
    end

    test "reads a default by its column's type" do
      assert Expression.normalize_default("0.00", "decimal") == "0"
      assert Expression.normalize_default("'0'::numeric", "decimal") == "0"
      assert Expression.normalize_default("1", "boolean") == "true"
      assert Expression.normalize_default("CURRENT_TIMESTAMP", "utc_datetime") == "now()"
      assert Expression.normalize_default("NULL::character varying", "string") == nil
    end

    test "only balanced single expressions are safe" do
      assert Expression.safe?("lower('a;b') <> \"Name\"")

      for sql <- ["a; b", "a) or (b", "a -- b", "a /* b", "'open", "", nil] do
        refute Expression.safe?(sql)
      end
    end

    test "integer accepts bigint, not the reverse" do
      assert Type.satisfies?("integer", "bigint", :postgresql)
      refute Type.satisfies?("bigint", "integer", :postgresql)
      assert Type.satisfies?("bigint", "integer", :sqlite)
      assert Type.canonical({:array, :string}) == {:ok, "array:string"}
      assert Type.canonical_or_unknown("tsvector") == "unknown:tsvector"
    end
  end

  describe "introspection" do
    test "reads SQLite's shape as the same portable form" do
      table =
        Introspection.from_adapter_table(%{
          table_name: "orders",
          schema: "main",
          source: :sqlite,
          primary_key: :id,
          fields: [:id, :status],
          columns: %{
            id: %{type: :integer, nullable: true, default: nil},
            status: %{
              type: :string,
              nullable: false,
              default: "'draft'",
              declared_type: "VARCHAR(40)"
            }
          },
          foreign_keys: [],
          indexes: [
            %{name: "sqlite_autoindex_orders_1", columns: ["status"], unique: true, origin: "u"},
            %{name: "orders_open", columns: ["status"], origin: "c", partial: true}
          ]
        })

      assert %{schema: "public", primary_key: ["id"], ownership: :external} = table
      assert [%{name: "id", nullable: false}, %{name: "status", max_length: 40}] = table.columns
      assert table.constraints.unique == [%{name: nil, columns: ["status"]}]
      assert [%{name: "orders_open", partial: true, predicate: nil}] = table.indexes
    end

    test "a sequence default is an identity, and a failed index does not exist" do
      tables =
        update_in(postgresql_tables(), ["orders"], fn orders ->
          orders
          |> put_in([:columns, :id, :identity], nil)
          |> put_in([:columns, :id, :default], "nextval('orders_id_seq'::regclass)")
          |> update_in([:indexes, Access.all()], &%{&1 | valid: false})
        end)

      orders = PhysicalSchema.fetch_table(actual(tables), "public", "orders")
      assert %{identity: :by_default, serial: true, default: nil} = hd(orders.columns)
      assert orders.indexes == []
    end
  end

  describe "verify" do
    test "a database built from the manifest has no differences" do
      assert {:ok, report} = Verify.verify(desired(), actual())
      assert %{status: :ok, tables: 2, differences: [], warnings: []} = report
      assert report.desired_fingerprint == PhysicalSchema.canonical_fingerprint(desired())
      assert report.actual_fingerprint == PhysicalSchema.canonical_fingerprint(actual())
    end

    test "reports each kind of difference" do
      status = ["orders", :columns, :status]
      extra = %{type: :string, physical_type: :text, nullable: true, default: nil}

      cases = [
        missing_table: &Map.delete(&1, "orders"),
        missing_column: &update_in(&1, ["orders", :fields], fn f -> f -- [:status] end),
        extra_column: fn tables ->
          tables
          |> update_in(["orders", :fields], &(&1 ++ [:extra]))
          |> put_in(["orders", :columns, :extra], extra)
        end,
        type_mismatch: &put_in(&1, status ++ [:physical_type], :integer),
        length_mismatch: &put_in(&1, status ++ [:max_length], 10),
        nullability_mismatch: &put_in(&1, status ++ [:nullable], true),
        default_mismatch: &put_in(&1, status ++ [:default], "'open'"),
        missing_index: &put_in(&1, ["orders", :indexes], []),
        index_mismatch:
          &put_in(&1, ["orders", :indexes, Access.at(1), :columns], ["customer_id"]),
        missing_constraint: &put_in(&1, ["orders", :check_constraints], []),
        constraint_mismatch:
          &put_in(&1, ["orders", :foreign_keys, Access.all(), :on_delete], :cascade)
      ]

      for {kind, change} <- cases do
        assert {:error, report} = Verify.verify(desired(), actual(change.(postgresql_tables())))
        assert report.status == :drift
        assert {kind, Enum.map(report.differences, & &1.kind)} == {kind, [kind]}
      end
    end

    test "checks external and host tables too" do
      for ownership <- ["external", "host"] do
        schema = manifest() |> put_orders(%{"ownership" => ownership}) |> desired()
        assert {:error, report} = Verify.verify(schema, PhysicalSchema.new(dialect: :postgresql))
        assert Enum.map(report.differences, & &1.table) == ["customers", "orders"]
      end
    end

    test "an unproven expression and an undeclared index are warnings" do
      tables =
        postgresql_tables()
        |> put_in(["orders", :check_constraints, Access.at(0), :expression], "(status <> 'x')")
        |> update_in(["orders", :indexes], fn [key, index] ->
          [key, index, %{index | name: "orders_by_hand", columns: ["tenant_id"]}]
        end)

      assert {:ok, report} = Verify.verify(desired(), actual(tables))
      assert Enum.map(report.warnings, & &1.kind) == [:expression_unverified, :extra_index]
    end
  end
end
