defmodule Selecto.UndescribedJoinTableTest do
  @moduledoc """
  A join table that is reached from a table without a tenant is described by the domain, or
  a query with a tenant and a public read are refused. The rows of `links` belong to two
  tenants, and nothing in the first domain says so.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  alias Selecto.Tenant
  alias SelectoDBSQLite.Adapter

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
          "INSERT INTO links VALUES (10, 1, 1), (20, 1, 2)"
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

    test "#{form} from #{root} in host code without a tenant" do
      query = unquote(root) |> domain() |> query()
      assert {:rows, _rows} = answer(fn -> read(query, unquote(root), unquote(build)) end)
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

  test "a join table that is reached from a tenant's row needs no description" do
    domain =
      :orders
      |> domain()
      |> put_in([:source, :associations, :tags], tags(:product_id))
      |> put_in([:joins, :tags], %{name: "tags", type: :left})

    query = domain |> query() |> Selecto.with_tenant(10) |> Selecto.select(["tags.name"])
    assert {:rows, [_, _]} = answer(fn -> query end)
  end

  test "a nested query is refused as well" do
    inner = :products |> domain() |> query() |> Selecto.filter(Expr.related_exists("tags"))
    inner = put_in(inner.set.selected, ["id"])
    outer = :orders |> domain() |> query() |> Selecto.with_tenant(10)

    assert answer(fn -> Selecto.filter(outer, Expr.subquery_in("product_id", inner)) end) ==
             :missing_tenant_scope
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

  defp limited(query, :orders), do: Selecto.with_tenant(query, 10)
  defp limited(query, :products), do: attach(query)
  defp attach(query), do: Selecto.with_tenant(query, %{tenant_id: 10})

  defp query(domain) do
    domain
    |> Selecto.configure!(Process.get(:connection), adapter: Adapter)
    |> Selecto.select(["name"])
  end

  defp answer(build) do
    case Selecto.execute(build.()) do
      {:ok, {rows, _columns, _aliases}} -> {:rows, rows}
      {:error, error} -> error.details[:code]
    end
  rescue
    refusal in Selecto.Builder.ScopeRefusal -> refusal.reason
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
