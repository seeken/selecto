defmodule Selecto.UndescribedJoinTableTest do
  @moduledoc """
  A join table is described by the domain, or the domain does not load. A query with a tenant
  and a public read of a part of one are refused too. The rows of `links` and `guests` belong to two tenants, and nothing in the first
  domain says so.
  """
  use ExUnit.Case, async: true

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Expr
  alias Selecto.Tenant
  alias Selecto.Write.Members
  alias SelectoDBSQLite.Adapter
  alias SelectoTest.RefusedDomains

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)

    for sql <- [
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, product_id INTEGER, name TEXT)",
          "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE links (tenant_id INTEGER, product_id INTEGER, tag_id INTEGER)",
          "INSERT INTO orders VALUES (1, 10, 1, 'o1'), (2, 20, 1, 'o2')",
          "INSERT INTO products VALUES (1, 'p1')",
          "INSERT INTO tags VALUES (1, 'of ten'), (2, 'of twenty')",
          "INSERT INTO links VALUES (10, 1, 1), (20, 1, 2)",
          # Both tenants have a sale 1, and a guest of tenant 20 names sale 2 of tenant 10.
          "CREATE TABLE sales (id INTEGER, tenant_id INTEGER, note TEXT)",
          "CREATE TABLE guests (tenant_id INTEGER, sale_id INTEGER, buyer_id INTEGER, person_id INTEGER)",
          "CREATE TABLE buyers (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE people (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)",
          "INSERT INTO sales (id, tenant_id) VALUES (1, 10), (1, 20), (2, 10)",
          "INSERT INTO buyers VALUES (31, 'own'), (32, 'equal'), (33, 'hostile')",
          "INSERT INTO people VALUES (41, 10, 'own'), (42, 20, 'equal')",
          "INSERT INTO guests VALUES (10, 1, 31, 41), (20, 1, 32, 42), (20, 2, 33, 41)"
        ],
        do: {:ok, _} = Adapter.execute(connection, sql, [], [])

    Process.put(:connection, connection)
    :ok
  end

  # Each way to read the tags of a product, from an order or from a product.
  forms = [
    {"a join", quote(do: &Selecto.select(&1, [&2 <> "tags.name"]))},
    {"a filter on a joined field",
     quote(do: &Selecto.filter(&1, {&2 <> "tags.name", "of twenty"}))},
    {"a sort by a joined field", quote(do: &Selecto.order_by(&1, [&2 <> "tags.name"]))},
    {"a related filter", quote(do: &Selecto.filter(&1, Expr.related_exists(&2 <> "tags")))},
    {"a related filter with a condition",
     quote(do: &Selecto.filter(&1, Expr.related_exists(&2 <> "tags", {"name", "of twenty"})))},
    {"no related row",
     quote(
       do: &Selecto.filter(&1, {:not, Expr.related_exists(&2 <> "tags", {"name", "of twenty"})})
     )},
    {"a collection", quote(do: &collection/2)},
    {"a computed count", quote(do: &Selecto.select(&1, [&2 <> "tag_count"]))},
    {"a nested related filter", quote(do: &nested_filter/2)},
    {"a retarget", quote(do: &(&1 |> Selecto.retarget(&2 <> "tags") |> Selecto.select(["name"])))}
  ]

  for {form, build} <- forms, root <- [:orders, :products] do
    test "#{form} from #{root} with a tenant" do
      query = unquote(root) |> domain() |> query() |> limited(unquote(root))
      assert answer(fn -> read(query, unquote(root), unquote(build)) end) == :missing_tenant_scope
    end

    test "#{form} from #{root} in a public read" do
      query = unquote(root) |> domain() |> query()
      query = if unquote(root) == :orders, do: Selecto.with_tenant(query, 10), else: query

      answer =
        answer(fn ->
          case Tenant.require_read_boundary(query) do
            {:ok, public} -> read(public, unquote(root), unquote(build))
            {:error, error} -> raise error
          end
        end)

      assert answer == :missing_tenant_scope
    end

    test "#{form} from #{root} by a join table that is described as shared" do
      query = unquote(root) |> domain(:shared) |> query() |> limited(unquote(root))
      assert {:rows, _rows} = answer(fn -> read(query, unquote(root), unquote(build)) end)
    end
  end

  test "a join table with a declared tenant is held to it" do
    for root <- [:orders, :products] do
      query = root |> domain(:tenant) |> query()
      query = if root == :orders, do: Selecto.with_tenant(query, 10), else: attach(query)
      path = if root == :orders, do: "product.tags", else: "tags"
      build = &Selecto.filter(&1, Expr.related_exists(path, {"name", &2}))
      assert {:rows, []} = answer(fn -> build.(query, "of twenty") end)
      assert {:rows, [_row]} = answer(fn -> build.(query, "of ten") end)
    end
  end

  # Reads of a tenant's sales through `buyers`, which are shared, or `people`, which are
  # the tenant's, and what tenant 10 gets where the domain describes the join table: sale 1
  # has one row there, by the name own, and sale 2 none.
  sales = [
    {"a join", quote(do: &only(&1, ["id", &2 <> ".name"])), [[1, "own"], [2, nil]]},
    {"a filter on a joined field", quote(do: &Selecto.filter(&1, {:not, {&2 <> ".name", "own"}})),
     []},
    {"a related filter", quote(do: &of_another/2), []},
    {"no related row", quote(do: &Selecto.filter(&1, {:not, Expr.related_exists(&2)})), [[2]]},
    {"a group", quote(do: &group/2), [["own"]]},
    {"an aggregate", quote(do: &only(&1, [{:max, &2 <> ".name"}])), [["own"]]},
    {"a computed count", quote(do: &only(&1, ["id", "count_of_" <> &2])), [[1, 1], [2, nil]]},
    {"a collection", quote(do: &sale_collection/2), nil},
    {"a retarget", quote(do: &(&1 |> Selecto.retarget(&2) |> Selecto.select(["name"]))),
     [["own"]]},
    {"a set operand", quote(do: &Selecto.union(none(&1), of_another(&1, &2))), []},
    {"a nested query", quote(do: &Selecto.filter(&1, Expr.subquery_in("id", of_another(&1, &2)))),
     []},
    {"a CTE", quote(do: &cte/2), []},
    {"a recursive CTE", quote(do: &recursive/2), []}
  ]

  for {form, build, described} <- sales,
      reader <- [:tenant, :required_filter, :public],
      path <- ["buyers", "people"] do
    test "#{form} of a tenant's #{path}, limited by #{reader}" do
      read = fn domain ->
        answer(fn -> domain |> sales_of(unquote(reader)) |> unquote(build).(unquote(path)) end)
      end

      assert read.(sales()) == :missing_tenant_scope

      known = [guests(:tenant) | if(unquote(path) == "people", do: [paired(sales())], else: [])]

      for domain <- known do
        assert {:rows, rows} = read.(domain)
        if unquote(described) != nil, do: assert(Enum.sort(rows) == unquote(described))
        refute inspect(rows) =~ ~r/equal|hostile/
      end

      assert {:rows, _rows} = read.(guests(:shared))
    end
  end

  test "a required range of tenants is a limit too" do
    query =
      sales()
      |> Map.put(:required_filters, [{"tenant_id", {:<, 20}}])
      |> sale_query()
      |> Selecto.select(["buyers.name"])

    assert answer(fn -> query end) == :missing_tenant_scope
  end

  test "an exact count of a tenant's sales" do
    count = fn domain ->
      query = domain |> sales_of(:tenant) |> of_another("buyers")

      case Selecto.execute_count_with_metadata(query) do
        {:ok, count, _metadata} -> count
        {:error, error} -> error.details[:code]
      end
    end

    assert count.(sales()) == :missing_tenant_scope
    assert count.(guests(:tenant)) == 0
  end

  test "scope keys that do not name the tenant of the source do not count" do
    domain =
      put_in(paired(sales()), [:source, :associations, :people, :through, :source_scope_key], :id)

    query = domain |> sales_of(:tenant) |> Selecto.select(["people.name"])
    assert answer(fn -> query end) == :missing_tenant_scope
  end

  # A graph limits the rows that it changes to those that a query returns. The guest of
  # sale 2 is another tenant's.
  test "a graph changes no row that only another tenant's join row names" do
    for reader <- [:tenant, :required_filter, :public], path <- ["people", "buyers"] do
      members = fn domain ->
        domain
        |> sales_of(reader)
        |> Selecto.filter(Expr.related_exists(path))
        |> Members.new()
      end

      refusal = assert_raise ScopeRefusal, fn -> members.(sales()) end
      assert refusal.reason == :missing_tenant_scope

      described = [guests(:tenant)] ++ if(path == "people", do: [paired(sales())], else: [])

      for domain <- described do
        {:ok, rows} = members.(domain)
        assert changed(rows) == [[1]]
      end
    end
  end

  test "the domain does not load, so host code without a tenant reads nothing" do
    for {domain, code} <- [
          {sales(), :shared_to_tenant},
          {paired(sales()), :shared_to_tenant},
          {domain(:orders), :foreign_key_tenant_scope_undeclared}
        ] do
      assert {:error, %{code: ^code}} =
               Selecto.configure(domain, Process.get(:connection), adapter: Adapter)
    end

    assert {:error, error} = Tenant.require_read_boundary(sale_query(sales()))
    assert error.details.code == :missing_tenant_scope
  end

  test "a nested query is refused as well" do
    inner = :products |> domain() |> query() |> Selecto.filter(Expr.related_exists("tags"))
    inner = put_in(inner.set.selected, ["id"])
    outer = :orders |> domain() |> query() |> Selecto.with_tenant(10)

    assert answer(fn -> Selecto.filter(outer, Expr.subquery_in("product_id", inner)) end) ==
             :missing_tenant_scope
  end

  defp changed(members) do
    %{text: text, params: params} = Members.condition(members, "id", Adapter, 0)
    connection = Process.get(:connection)
    run = &Adapter.execute(connection, &1, &2, [])

    {:ok, _} = run.("UPDATE sales SET note = NULL", [])
    {:ok, _} = run.("UPDATE sales SET note = 'new' WHERE tenant_id = 10 AND " <> text, params)
    {:ok, %{rows: rows}} = run.("SELECT id FROM sales WHERE note = 'new' ORDER BY id", [])
    rows
  end

  defp read(query, :orders, build), do: build.(query, "product.")
  defp read(query, :products, build), do: build.(query, "")

  defp collection(query, prefix) do
    path = if prefix == "", do: [:tags], else: [:product, :tags]

    Selecto.subselect(query, [
      %{fields: ["name"], target_schema: :tags, format: :count, alias: "tags", join_path: path}
    ])
  end

  defp nested_filter(query, "product."),
    do: Selecto.filter(query, Expr.related_exists("product", Expr.related_exists("tags")))

  defp nested_filter(query, ""),
    do: Selecto.filter(query, {:or, [{"name", "none"}, Expr.related_exists("tags")]})

  defp of_another(query, path),
    do: Selecto.filter(query, Expr.related_exists(path, {:not, {"name", "own"}}))

  defp only(query, fields), do: put_in(query.set.selected, []) |> Selecto.select(fields)
  defp none(query), do: Selecto.filter(query, {"id", 99})

  defp group(query, path) do
    query
    |> Selecto.filter(Expr.related_exists(path))
    |> only([path <> ".name"])
    |> Selecto.group_by([path <> ".name"])
  end

  defp sale_collection(query, path) do
    target = String.to_existing_atom(path)

    Selecto.subselect(query, [
      %{
        fields: ["name"],
        target_schema: target,
        format: :json_agg,
        alias: "all",
        join_path: [target]
      }
    ])
  end

  defp cte(query, path) do
    Selecto.with_cte(query, "n", fn -> of_another(query, path) end,
      columns: ["id"],
      join: [type: :inner, owner_key: "id", related_key: "id", fields: %{id: %{type: :integer}}]
    )
  end

  defp recursive(query, path) do
    Selecto.with_recursive_cte(query, "tree",
      base_query: fn -> of_another(query, path) end,
      recursive_query: fn _cte -> none(query) end,
      columns: ["id"],
      join: [type: :inner, owner_key: "id", related_key: "id", fields: %{id: %{type: :integer}}]
    )
  end

  defp sale_query(domain) do
    domain
    |> RefusedDomains.configure!(Process.get(:connection), adapter: Adapter)
    |> Selecto.select(["id"])
  end

  defp sales_of(domain, :tenant), do: domain |> sale_query() |> Selecto.with_tenant(10)

  defp sales_of(domain, :required_filter),
    do: domain |> Map.put(:required_filters, [{"tenant_id", 10}]) |> sale_query()

  defp sales_of(domain, :public) do
    {:ok, public} = domain |> sales_of(:tenant) |> Tenant.require_read_boundary()
    public
  end

  defp sales do
    count = fn association ->
      %{
        type: :integer,
        computed: %{
          kind: :association_aggregate,
          association: association,
          function: :count,
          field: :id
        }
      }
    end

    through = fn queryable, key ->
      %{
        queryable: queryable,
        field: queryable,
        owner_key: :id,
        related_key: :id,
        cardinality: :many,
        through: %{table: "guests", owner_key: :sale_id, related_key: key}
      }
    end

    source =
      "sales"
      |> table([:id, :tenant_id], %{
        buyers: through.(:buyers, :buyer_id),
        people: through.(:people, :person_id)
      })
      |> Map.put(:tenant_field, :tenant_id)
      |> Map.update!(:fields, &(&1 ++ [:count_of_buyers, :count_of_people]))
      |> Map.update!(
        :columns,
        &Map.merge(&1, %{count_of_buyers: count.(:buyers), count_of_people: count.(:people)})
      )

    %{
      name: "Sales",
      source: source,
      schemas: %{
        buyers: table("buyers", [:id, :name]),
        people: "people" |> table([:id, :tenant_id, :name]) |> Map.put(:tenant_field, :tenant_id)
      },
      joins: %{buyers: %{name: "buyers", type: :left}, people: %{name: "people", type: :left}}
    }
  end

  defp guests(:shared),
    do: put_in(sales(), [:schemas, :guests], table("guests", [:sale_id, :buyer_id, :person_id]))

  defp guests(:tenant) do
    guests = table("guests", [:sale_id, :buyer_id, :person_id, :tenant_id])
    put_in(sales(), [:schemas, :guests], Map.put(guests, :tenant_field, :tenant_id))
  end

  # Scope keys that pair the tenants of the sale, the join table and the person.
  defp paired(domain) do
    update_in(domain, [:source, :associations, :people, :through], fn through ->
      Map.merge(through, %{
        source_scope_key: :tenant_id,
        through_scope_key: :tenant_id,
        target_scope_key: :tenant_id
      })
    end)
  end

  defp limited(query, :orders), do: Selecto.with_tenant(query, 10)
  defp limited(query, :products), do: attach(query)
  defp attach(query), do: Selecto.with_tenant(query, %{tenant_id: 10})

  defp query(domain) do
    domain
    |> RefusedDomains.configure!(Process.get(:connection), adapter: Adapter)
    |> Selecto.select(["name"])
  end

  defp answer(build) do
    case Selecto.execute(build.()) do
      {:ok, {rows, _columns, _aliases}} -> {:rows, rows}
      {:error, error} -> error.details[:code]
    end
  rescue
    refusal in ScopeRefusal -> refusal.reason
    violation in Selecto.PolicyViolation -> violation.type
    error in Selecto.Error -> error.details[:code]
    error in Selecto.Retarget.Error -> error.code
  end

  defp domain(root, links \\ nil) do
    tables = %{
      orders:
        table("orders", [:id, :tenant_id, :product_id, :name], %{
          product: %{
            queryable: :products,
            field: :product,
            owner_key: :product_id,
            related_key: :id
          }
        })
        |> Map.put(:tenant_field, :tenant_id),
      products:
        "products"
        |> table([:id, :name], %{tags: tags(:id)})
        |> put_in([:columns, :tag_count], %{
          type: :integer,
          computed: %{
            kind: :association_aggregate,
            association: :tags,
            function: :count,
            field: :id
          }
        })
        |> update_in([:fields], &(&1 ++ [:tag_count])),
      tags: table("tags", [:id, :name])
    }

    described =
      case links do
        nil ->
          %{}

        :shared ->
          %{links: table("links", [:product_id, :tag_id])}

        :tenant ->
          %{
            links:
              "links"
              |> table([:tenant_id, :product_id, :tag_id])
              |> Map.put(:tenant_field, :tenant_id)
          }
      end

    tags = %{tags: %{name: "tags", type: :left}}

    %{
      name: to_string(root),
      source: tables[root],
      schemas:
        tables
        |> Map.take(if(root == :orders, do: [:products, :tags], else: [:tags]))
        |> Map.merge(described),
      joins:
        if(root == :orders,
          do: %{product: %{name: "product", type: :left, joins: tags}},
          else: tags
        )
    }
  end

  defp tags(owner_key) do
    %{
      queryable: :tags,
      field: :tags,
      owner_key: owner_key,
      related_key: :id,
      cardinality: :many,
      through: %{table: "links", owner_key: :product_id, related_key: :tag_id}
    }
  end

  defp table(name, fields, associations \\ %{}) do
    %{
      source_table: name,
      primary_key: hd(fields),
      fields: fields,
      columns: Map.new(fields, &{&1, %{type: if(&1 == :name, do: :string, else: :integer)}}),
      associations: associations,
      redact_fields: []
    }
  end
end
