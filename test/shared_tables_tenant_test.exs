defmodule Selecto.SharedTablesTenantTest do
  @moduledoc """
  A tenant is taken on a domain without a tenant column only where every table that the
  domain can reach is described there and shared by all tenants.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias Selecto.Tenant
  alias SelectoDBSQLite.Adapter

  # `links` has rows of the tenants 10 and 20. The domain below describes the join table
  # `product_tags`, which is shared.
  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, brand_id INTEGER)",
          "CREATE TABLE brands (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE product_tags (product_id INTEGER, tag_id INTEGER)",
          "CREATE TABLE links (tenant_id INTEGER, product_id INTEGER, tag_id INTEGER, name TEXT)",
          "INSERT INTO products VALUES (1, 'p1', 1), (2, 'p2', 1)",
          "INSERT INTO brands VALUES (1, 'b1')",
          "INSERT INTO tags VALUES (1, 't1'), (2, 't2')",
          "INSERT INTO product_tags VALUES (1, 1), (2, 2)",
          "INSERT INTO links VALUES (10, 1, 1, 'ten'), (20, 2, 2, 'twenty')"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    Process.put(:connection, connection)
    :ok
  end

  describe "a domain that describes only shared tables" do
    for {name, tenant} <- [
          {"an id", 10},
          {"a context", quote(do: %{tenant_id: 10})},
          {"a column of its own", quote(do: %{tenant_id: 10, tenant_field: "org_id"})}
        ] do
      test "is read with #{name} as without a tenant" do
        query = domain() |> query()
        limited = Selecto.with_tenant(query, unquote(tenant))
        limited = Selecto.select(limited, ["brand.name", "tags.name"])
        free = Selecto.select(query, ["brand.name", "tags.name"])

        assert Tenant.validate_scope(limited) == :ok
        assert {:ok, public} = Tenant.require_read_boundary(limited)
        assert rows(limited) == rows(free)
        assert rows(public) == rows(free)
        assert length(rows(free)) == 2
        assert {_sql, []} = Selecto.to_sql(limited)
      end
    end

    test "is read through a related filter" do
      query = domain() |> query() |> Selecto.with_tenant(10)
      filtered = Selecto.filter(query, Expr.related_exists("tags", {"name", "t1"}))
      assert rows(filtered) == [["p1"]]
    end

    test "is not written with a tenant without the mark" do
      query = domain() |> query() |> Selecto.with_tenant(10)
      assert {:error, error} = Tenant.validate_scope(query, access: :write)
      assert error.details.code == :missing_tenant_scope
    end

    test "is written with a tenant where it has the mark" do
      query =
        domain() |> Map.put(:writes, %{scope: %{shared: true}}) |> query() |> attach(10)

      assert Tenant.validate_scope(query, access: :write) == :ok
    end
  end

  @tags [:source, :associations, :tags]
  @refused [
    {"a join table that nothing describes", quote(do: &undescribed/1)},
    {"a join table that is described with a tenant",
     quote(do: &put_in(&1, [:schemas, :product_tags, :tenant_field], :product_id))},
    {"a join table with a field called like the default tenant",
     quote(do: &put_in(&1, [:schemas, :product_tags, :fields], [:tenant_id, :product_id]))},
    {"a join table with a column called like the tenant, in other letters",
     quote(do: &put_in(&1, [:schemas, :product_tags, :columns, :Org_ID], %{type: :integer}))},
    {"a joined table with a field called like the tenant",
     quote(do: &put_in(&1, [:schemas, :brands, :fields], [:id, :org_id]))},
    {"a table that nothing joins and that has a tenant",
     quote(do: &put_in(&1, [:schemas, :lone], Map.put(table("lone"), :tenant_field, :name)))},
    {"a join table of another database schema",
     quote(do: &put_in(&1, [:schemas, :product_tags, :source_schema], "archive"))},
    {"a join table without a name",
     quote(do: &update_in(&1, @tags ++ [:through], fn through -> Map.delete(through, :table) end))},
    {"a join table named by join_through",
     quote(do: &put_in(&1, [:source, :associations, :brand, :join_through], "links"))},
    {"a join table named by an atom",
     quote(do: &put_in(&1, [:source, :associations, :brand, :join_through], :links))},
    {"a table that an association names",
     quote(do: &put_in(&1, [:source, :associations, :brand, :table], "links"))},
    {"an undescribed join table below a joined table",
     quote(do: &put_in(&1, [:schemas, :brands, :associations], %{tags: tags("links")}))},
    {"an association to a table that nothing describes",
     quote(do: &put_in(&1, @tags ++ [:queryable], :links))},
    {"a join of its own", quote(do: &put_in(&1, [:joins, :links], custom("links")))},
    {"a join of its own that is named after its table",
     quote(do: &put_in(&1, [:joins, :links], Map.delete(custom("links"), :source)))},
    {"a join of its own below another",
     quote(do: &put_in(&1, [:joins, :brand, :joins], %{more: custom("links")}))},
    {"a scope key of the source", quote(do: &put_in(&1, @tags ++ [:source_scope_key], :name))},
    {"a scope key of the target",
     quote(do: &put_in(&1, [:source, :associations, :brand, :target_scope_key], :name))},
    {"a scope key of the join table",
     quote(do: &put_in(&1, @tags ++ [:through, :through_scope_key], :product_id))},
    {"a tenant for writes",
     quote(do: &Map.put(&1, :writes, %{scope: %{tenant: %{field: :name}}}))},
    {"a tenant for writes that names no column",
     quote(do: &Map.put(&1, :writes, %{scope: %{tenant: %{required: true}}}))},
    {"a tenant that the domain requires", quote(do: &Map.put(&1, :tenant_required, true))},
    {"the tenant of a foreign key",
     quote(
       do:
         &Map.put(&1, :writes, %{
           constraints: %{
             foreign_keys: %{
               brand_id: %{references: %{relation: "brands", tenant_field: :name}}
             }
           }
         })
     )},
    {"a nested domain with a tenant",
     quote(do: &nest(&1, fn domain -> put_in(domain, [:source, :tenant_field], :name) end))},
    {"a nested domain with an undescribed join table",
     quote(do: &nest(&1, fn d -> undescribed(d) end))},
    {"the domain of an association's rows",
     quote(
       do:
         &put_in(&1, [:source, :associations, :brand, :write], %{
           domain: undescribed(domain())
         })
     )}
  ]

  describe "a tenant is refused by" do
    for {name, change} <- @refused do
      test name do
        change = unquote(change)
        changed = change.(domain())
        assert_refused(%{(domain() |> query() |> attach(10)) | domain: changed})
      end
    end

    test "an undescribed join table, also by an id alone" do
      assert_raise ArgumentError, fn ->
        domain() |> undescribed() |> query() |> Selecto.with_tenant(10)
      end
    end

    # The query keeps its tenant on the domain it came from.
    test "the domain that the query was retargeted from" do
      retargeted =
        domain() |> query() |> attach(10) |> Selecto.retarget("brand") |> Selecto.select(["name"])

      assert rows(retargeted) == [["b1"]]

      changed =
        update_in(retargeted.set.retarget_state.origin, &%{&1 | domain: undescribed(domain())})

      assert refused(fn -> changed end) == :missing_tenant_scope
    end
  end

  test "a segment on an undescribed join table is refused with a tenant" do
    library = %{segments: %{tagged: %{filters: [Expr.related_exists("tags")]}}}

    for {change, answer} <- [
          {& &1, {:rows, [["p1"], ["p2"]]}},
          {&undescribed/1, :missing_tenant_scope}
        ] do
      query = domain() |> Map.put(:query_library, library) |> change.() |> query()

      assert refused(fn ->
               query |> attach(10) |> Selecto.QueryLibrary.apply_segment(:tagged)
             end) == answer
    end
  end

  # A related filter may start on a shared table and is held to the tenant on the way. It
  # was read before with a join table that nothing describes, so with everyone's rows.
  for {name, change} <- [
        {"that nothing describes", quote(do: &undescribed/1)},
        {"with a field called like the tenant",
         quote(do: &put_in(&1, [:schemas, :product_tags, :fields], [:org_id, :product_id]))}
      ],
      path <- ["tags", "brand"] do
    test "a related filter on #{path} by a join table #{name} is refused" do
      query = domain() |> unquote(change).() |> query() |> attach(10)

      filter =
        if unquote(path) == "tags",
          do: Expr.related_exists("tags"),
          else: Expr.or([Expr.related_exists("brand"), Expr.related_exists("tags")])

      assert refused(fn -> Selecto.filter(query, filter) end) == :missing_tenant_scope
    end
  end

  test "a related filter by a join table that declares its tenant holds it" do
    domain =
      domain()
      |> undescribed()
      |> put_in(
        [:schemas, :product_tags],
        Map.merge(links().source, %{fields: [:tenant_id, :product_id, :tag_id]})
        |> put_in([:columns, :tag_id], %{type: :integer})
      )

    query = domain |> query() |> Selecto.with_tenant(%{tenant_id: 10})
    assert query |> Selecto.filter(Expr.related_exists("tags")) |> rows() == [["p1"]]
  end

  # What a host adds to a query of shared tables.
  describe "a tenant's query of shared tables takes no" do
    test "join of a table that the domain does not describe" do
      assert_refused(join(limited(), "links"))
    end

    test "CTE written as SQL" do
      query = put_in(limited().set[:ctes], [{:raw_cte, "x AS (SELECT * FROM links)", []}])
      assert_refused(query)
    end

    test "function that reads a table" do
      lateral = %Selecto.Advanced.LateralJoin.Spec{
        join_type: :left,
        alias: "x",
        table_function: {:function, :read_links, []}
      }

      assert_refused(
        put_in(limited().set[:lateral_joins], [lateral]),
        Selecto.Builder.ScopeRefusal
      )
    end

    for kind <- [:cte, :join, :in, :exists] do
      test "nested query with an undescribed join table (#{kind})" do
        inner = undescribed(domain()) |> query() |> Selecto.filter(Expr.related_exists("tags"))

        assert refused(fn -> nest_in(unquote(kind), limited(), inner) end) ==
                 :missing_tenant_scope
      end

      test "nested query of a tenant's table without its tenant (#{kind})" do
        inner = query(links())

        assert refused(fn -> nest_in(unquote(kind), limited(), inner) end) ==
                 :missing_tenant_scope
      end

      test "nested query of another tenant (#{kind})" do
        inner = links() |> query() |> Selecto.with_tenant(20)

        assert refused(fn -> nest_in(unquote(kind), limited(), inner) end) ==
                 :tenant_scope_mismatch
      end
    end
  end

  describe "a tenant's query of shared tables takes" do
    test "a join of a table that the domain describes" do
      assert limited() |> join("product_tags") |> rows() |> length() == 2
    end

    for kind <- [:cte, :join, :in, :exists] do
      test "a nested query of shared tables (#{kind})" do
        inner = domain() |> query() |> Selecto.filter(Expr.related_exists("tags"))
        assert unquote(kind) |> nest_in(limited(), inner) |> rows() == [["p1"], ["p2"]]
      end
    end

    test "a nested query that has the same tenant" do
      inner = links() |> query() |> Selecto.with_tenant(10)
      assert :in |> nest_in(limited(), inner) |> rows() == [["p1"]]
    end
  end

  defp limited, do: domain() |> query() |> Selecto.with_tenant(10)
  defp attach(query, id), do: Selecto.with_tenant(query, %{tenant_id: id, tenant_field: "org_id"})

  defp query(domain) do
    domain
    |> SelectoTest.RefusedDomains.configure!(Process.get(:connection),
      adapter: Adapter,
      validate: false
    )
    |> Selecto.select(["name"])
    |> Selecto.order_by(["name"])
  end

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp assert_refused(query, raised \\ Selecto.Error) do
    assert {:error, error} = Tenant.validate_scope(query)
    assert error.details.code == :missing_tenant_scope
    assert {:error, error} = Tenant.require_read_boundary(query)
    assert error.details.code == :missing_tenant_scope
    assert refused(fn -> query end) == :missing_tenant_scope
    assert_raise raised, fn -> Selecto.to_sql(query) end
  end

  defp refused(build) do
    case Selecto.execute(build.()) do
      {:error, error} -> error.details[:code]
      {:ok, {rows, _columns, _aliases}} -> {:rows, rows}
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> refusal.reason
    error in Selecto.Error -> error.details[:code]
  end

  defp nest_in(:cte, outer, inner) do
    Selecto.with_cte(outer, "inner_rows", fn -> Selecto.select(inner, [key(inner)]) end,
      columns: ["name", "id"],
      join: [type: :inner, owner_key: :id, related_key: :id, fields: :infer]
    )
  end

  defp nest_in(:join, outer, inner) do
    Selecto.join_subquery(outer, :inner_rows, Selecto.select(inner, [key(inner)]),
      type: :inner,
      on: [%{left: "id", right: key(inner)}]
    )
  end

  defp nest_in(:in, outer, inner),
    do: Selecto.filter(outer, Expr.subquery_in("id", only_id(inner)))

  defp nest_in(:exists, outer, inner), do: Selecto.filter(outer, {:exists, only_id(inner)})

  defp only_id(query), do: put_in(query.set.selected, [key(query)])

  defp key(%{domain: %{name: "Links"}}), do: "product_id"
  defp key(_query), do: "id"

  defp join(query, table) do
    Selecto.join(query, :more,
      source: table,
      type: :inner,
      on: [%{left: "id", right: "product_id"}],
      fields: %{tag_id: %{type: :integer}}
    )
  end

  # The domain names the tenants' table instead of the shared one, and does not say so.
  defp undescribed(domain),
    do: put_in(domain, [:source, :associations, :tags, :through, :table], "links")

  defp nest(domain, change) do
    Map.put(domain, :writes, %{relationships: %{tags: %{domain: change.(domain())}}})
  end

  defp custom(table),
    do: %{non_assoc: true, source: table, owner_key: :id, related_key: :product_id, fields: %{}}

  defp table(name, columns \\ %{}, associations \\ %{}) do
    columns = Map.merge(%{id: %{type: :integer}, name: %{type: :string}}, columns)

    %{
      source_table: name,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: columns,
      associations: associations,
      redact_fields: []
    }
  end

  defp tags(table) do
    %{
      queryable: :tags,
      field: :tags,
      owner_key: :id,
      related_key: :id,
      cardinality: :many,
      through: %{table: table, owner_key: :product_id, related_key: :tag_id}
    }
  end

  defp links do
    source =
      table("links", %{tenant_id: %{type: :integer}, product_id: %{type: :integer}})
      |> Map.merge(%{primary_key: :product_id, tenant_field: :tenant_id})
      |> update_in([:columns], &Map.delete(&1, :id))
      |> Map.put(:fields, [:product_id, :tenant_id, :name])

    %{name: "Links", source: source, schemas: %{}, joins: %{}}
  end

  defp domain do
    integer = %{type: :integer}
    brand = %{queryable: :brands, field: :brand, owner_key: :brand_id, related_key: :id}

    %{
      name: "Products",
      source:
        table("products", %{brand_id: integer}, %{brand: brand, tags: tags("product_tags")}),
      schemas: %{
        brands: table("brands"),
        tags: table("tags"),
        product_tags: table("product_tags", %{product_id: integer, tag_id: integer})
      },
      joins: %{brand: %{name: "brand", type: :left}, tags: %{name: "tags", type: :left}}
    }
  end
end
