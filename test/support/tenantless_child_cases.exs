defmodule SelectoTest.TenantlessChildCases do
  # Orders have a tenant; their lines and the marks of a line have no tenant column. A
  # line or mark refers to a vendor: vendor 1 is of tenant 7, vendor 2 of tenant 8. It
  # never gets vendor 2, whatever its domain says of the vendors or leaves out.
  # Countries are shared by all tenants, and the domain says so.
  #
  # A memo belongs to a customer or to a vendor by one key, and its type says which.

  defmacro __using__(_opts) do
    quote do
      alias SelectoTest.TenantlessChildCases, as: Cases

      for variant <- Cases.variants(),
          deep <- [false, true],
          operation <- ["create", "update"],
          {host, tenant} <- [{"a tenant", %{}}, {"no tenant", %{filter: :none}}],
          host == "a tenant" or elem(variant, 2) != :stored do
        @variant variant
        @tenant tenant
        @place if deep, do: "a mark", else: "a line"
        @deep deep
        @operation operation

        test "#{elem(variant, 0)}, #{@place}, #{operation}, #{host}", %{db: db} do
          {_name, options, own, other} = @variant
          options = Map.merge(options, @tenant)

          for {vendor, expected} <- [{1, own}, {2, other}] do
            Cases.fill(db)
            result = Cases.refer(db, options, @deep, @operation, vendor)
            assert {vendor, Cases.outcome(result)} == {vendor, expected}, inspect(result)
            stored = if expected == :stored, do: [[vendor]], else: []
            assert {vendor, Cases.references(db)} == {vendor, stored}
          end
        end
      end

      for {name, options, own, other, none} <- Cases.types(),
          {host, tenant} <- Cases.hosts() do
        @options Map.merge(options, tenant)
        @expected [{1, own}, {2, other}, {3, none}]

        test "a new type, #{name}, #{host}", %{db: db} do
          for {memo, expected} <- @expected do
            Cases.fill(db)
            result = Cases.retype(db, @options, memo)
            assert {memo, Cases.outcome(result)} == {memo, expected}, inspect(result)

            assert {memo, Cases.retyped(db)} ==
                     {memo, if(expected == :stored, do: [[memo]], else: [])}
          end
        end
      end
    end
  end

  # These domains do not load: two of their parts name the tenant column of one table
  # differently.
  @refused :invalid_tenant_field
  @undeclared :foreign_key_tenant_scope_undeclared
  @conflict :foreign_key_tenant_field_conflict
  @ambiguous :foreign_key_relation_ambiguous

  # What the child's domain says of the vendors, and the answers for vendors 1 and 2.
  # `root`: the root's domain declares their tenant; `beside`: another child's does.
  def variants do
    [
      {"an association, nobody says", %{}, @undeclared, @undeclared},
      {"an association, the root says", %{root: true}, @refused, @refused},
      {"an association, another child says", %{beside: true}, @refused, @refused},
      {"an association, declared", %{schema: "tenant_id"}, :stored, :cardinality_mismatch},
      {"a key, nobody says", %{key: %{}}, @undeclared, @undeclared},
      {"a key, the root says", %{key: %{}, root: true}, @undeclared, @undeclared},
      {"a key, another child says", %{key: %{}, beside: true}, @undeclared, @undeclared},
      {"a key, declared", %{key: %{tenant_field: "tenant_id"}}, :stored, :cardinality_mismatch},
      {"a key to a shared table", %{key: %{relation: "tc_countries", tenant_field: false}},
       :stored, :stored},
      {"a key called shared, the root says", %{key: %{tenant_field: false}, root: true},
       @conflict, @conflict},
      {"a key called shared, another child says", %{key: %{tenant_field: false}, beside: true},
       @conflict, @conflict},
      {"a key by another name, another child says", %{key: %{tenant_field: "id"}, beside: true},
       @conflict, @conflict}
    ]
  end

  # The answers for a vendor of the tenant, one of another tenant and none at all.
  def types do
    [
      {"both tables declared", %{}, :stored, :cardinality_mismatch, :cardinality_mismatch},
      {"the vendors' tenant undeclared", %{vendor: nil}, @undeclared, @undeclared, @undeclared},
      {"vendors without conditions", %{plain: true}, @ambiguous, @ambiguous, @ambiguous}
    ]
  end

  # The tenant of the engine, or a limit that the host gives on the tenant column,
  # or none.
  def hosts do
    [
      {"a tenant", %{}},
      {"one tenant by a filter", %{filter: 7}},
      {"two tenants by a filter", %{filter: {:in, [7, 9]}}},
      {"no tenant", %{filter: :none}}
    ]
  end

  def create_tables(db, text \\ "TEXT") do
    for {table, columns} <- [
          tc_vendors: "tenant_id INTEGER, kind #{text}",
          tc_customers: "tenant_id INTEGER, kind #{text}",
          tc_countries: "kind #{text}",
          tc_orders: "tenant_id INTEGER, note #{text}",
          tc_notes: "order_id INTEGER, note #{text}",
          tc_lines: "order_id INTEGER, vendor_id INTEGER, note #{text}",
          tc_marks: "line_id INTEGER, vendor_id INTEGER, note #{text}",
          tc_memos: "tenant_id INTEGER, parent_id INTEGER, parent_type #{text}"
        ],
        do: sql(db, "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, #{columns})")
  end

  def fill(db) do
    for {table, rows} <- [
          tc_vendors: "(1, 7, 'vendor'), (2, 8, 'vendor')",
          tc_customers: "(1, 7, 'customer'), (2, 7, 'customer'), (3, 7, 'customer')",
          tc_countries: "(1, 'a'), (2, 'b')",
          tc_orders: "(1, 7, 'o')",
          tc_lines: "(1, 1, NULL, 'l')",
          tc_marks: "(1, 1, NULL, 'm')",
          tc_memos: "(1, 7, 1, 'customer'), (2, 7, 2, 'customer'), (3, 7, 3, 'customer')"
        ] do
      sql(db, "DELETE FROM #{table}")
      sql(db, "INSERT INTO #{table} VALUES #{rows}")
    end
  end

  def refer(db, options, deep, operation, vendor) do
    row = %{"id" => if(operation == "create", do: 2, else: 1), "vendor_id" => vendor}
    change = %{operation => [row]}
    marks = %{"update" => [%{"id" => 1, "note" => "x", "marks" => change}]}

    domain = orders(options, deep)

    with {:ok, engine} <- engine(db, domain, options[:filter]) do
      domain
      |> update(%{"note" => "x", "lines" => if(deep, do: marks, else: change)}, 1)
      |> SelectoUpdato.execute(engine)
    end
  end

  def references(db) do
    sql(
      db,
      "SELECT vendor_id FROM tc_lines WHERE vendor_id IS NOT NULL UNION ALL " <>
        "SELECT vendor_id FROM tc_marks WHERE vendor_id IS NOT NULL"
    )
  end

  def retype(db, options, memo) do
    domain = memos(options)

    with {:ok, engine} <- engine(db, domain, options[:filter]) do
      domain
      |> update(%{"parent_type" => "vendor"}, memo)
      |> SelectoUpdato.execute(engine)
    end
  end

  def retyped(db), do: sql(db, "SELECT id FROM tc_memos WHERE parent_type = 'vendor'")

  def outcome({:ok, _result}), do: :stored
  def outcome({:error, %{type: :invalid_domain, details: %{code: code}}}), do: code
  def outcome({:error, %{code: @refused}}), do: @refused
  def outcome({:error, %{type: type}}), do: type

  defp engine(db, domain, filter) do
    with {:ok, engine} <- Selecto.configure(domain, db.connection, adapter: db.adapter) do
      case filter do
        nil -> {:ok, Selecto.with_tenant(engine, 7)}
        :none -> {:ok, engine}
        filter -> {:ok, Selecto.with_tenant(engine, %{required_filters: [{"tenant_id", filter}]})}
      end
    end
  end

  defp update(domain, set, id) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(set)
    |> SelectoUpdato.filter({"id", id})
    |> SelectoUpdato.expected_cardinality({:exactly, 1})
  end

  defp orders(options, deep) do
    marks = %{"marks" => owned("line_id", referring("tc_marks", "line_id", options))}

    lines =
      if deep,
        do: domain("tc_lines", ~w(id order_id vendor_id note), nil, %{relationships: marks}),
        else: referring("tc_lines", "order_id", options)

    # Another child, whose domain declares the tenant of the vendors.
    notes = domain("tc_notes", ~w(id order_id note), nil, %{})
    notes = %{notes | schemas: %{"vendor" => vendors("tenant_id")}}

    relationships =
      if options[:beside],
        do: %{"lines" => owned("order_id", lines), "notes" => owned("order_id", notes)},
        else: %{"lines" => owned("order_id", lines)}

    orders =
      domain("tc_orders", ~w(id tenant_id note), "tenant_id", %{relationships: relationships})

    orders = if options[:filter], do: unscoped(orders), else: orders
    if options[:root], do: %{orders | schemas: %{"vendor" => vendors("tenant_id")}}, else: orders
  end

  defp referring(table, parent, %{key: key}) do
    references = Map.merge(%{relation: "tc_vendors", field: "id"}, key)
    keys = %{"vendor_id" => %{source: :input, references: references}}

    domain =
      domain(table, ["id", parent, "vendor_id", "note"], nil, %{
        constraints: %{foreign_keys: keys}
      })

    # A key that names the tenant column of a table needs a definition that declares it.
    if key[:tenant_field] == "tenant_id",
      do: %{domain | schemas: %{"vendor" => vendors("tenant_id")}},
      else: domain
  end

  defp referring(table, parent, options) do
    domain = domain(table, ["id", parent, "vendor_id", "note"], nil, %{})
    vendor = %{"vendor" => to_one("vendor", "vendor_id", [])}

    %{
      domain
      | source: %{domain.source | associations: vendor},
        schemas: %{"vendor" => vendors(options[:schema])}
    }
  end

  defp memos(options) do
    memos = domain("tc_memos", ~w(id tenant_id parent_id parent_type), "tenant_id", %{})
    conditions = [%{left: "parent_type", op: :eq, right: "kind"}]
    vendor = if options[:plain], do: [], else: conditions

    associations = %{
      "customer" => to_one("customer", "parent_id", conditions),
      "vendor" => to_one("vendor", "parent_id", vendor)
    }

    memos = if options[:filter], do: unscoped(memos), else: memos

    %{
      memos
      | source: %{memos.source | associations: associations},
        schemas: %{
          "customer" => relation("tc_customers", ~w(id tenant_id kind), "tenant_id"),
          "vendor" => vendors(Map.get(options, :vendor, "tenant_id"))
        }
    }
  end

  # Without a scope that asks for the tenant of the engine, the host may give a filter or
  # nothing.
  defp unscoped(domain), do: %{domain | writes: Map.delete(domain.writes, :scope)}

  defp vendors(tenant), do: relation("tc_vendors", ~w(id tenant_id kind), tenant)

  defp to_one(target, key, conditions) do
    association = %{
      queryable: target,
      field: target,
      owner_key: key,
      related_key: "id",
      cardinality: :one
    }

    if conditions == [], do: association, else: Map.put(association, :conditions, conditions)
  end

  defp owned(key, domain) do
    %{
      writable: true,
      ownership: :owned,
      cardinality: :many,
      parent_key: "id",
      child_key: key,
      identity_fields: ["id"],
      allowed_ops: [:insert, :update],
      write: %{modes: [:delta], omission: :unchanged},
      domain: domain
    }
  end

  defp domain(table, fields, tenant, writes) do
    scope = if tenant, do: %{scope: %{tenant: %{field: tenant, required: true}}}, else: %{}

    %{
      name: table,
      source: relation(table, fields, tenant),
      schemas: %{},
      joins: %{},
      writes:
        %{
          operations: %{insert: %{enabled: true}, update: %{enabled: true}},
          fields: Map.new(fields, &{&1, %{insertable: true, updatable: &1 != "id"}})
        }
        |> Map.merge(scope)
        |> Map.merge(writes)
    }
  end

  defp relation(table, fields, tenant) do
    %{
      source_table: table,
      primary_key: "id",
      tenant_field: tenant,
      fields: fields,
      columns:
        Map.new(fields, fn field ->
          {field, %{type: if(field in ~w(note kind parent_type), do: :string, else: :integer)}}
        end),
      associations: %{}
    }
  end

  defp sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end
end
