defmodule Selecto.RefusedPathsTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  defmodule Adapter do
    def name, do: :postgresql
    def connect(_config), do: {:ok, :connected}
    def execute(_connection, _sql, _params, _opts), do: {:ok, %{rows: [], columns: []}}
    def placeholder(index), do: "$#{index}"
    def quote_identifier(name), do: ~s("#{name}")
    def supports?(_feature), do: true
  end

  @tenant %{"rows" => %{"tenant" => "tenant_id"}}
  @shared %{"rows" => "shared"}
  @owned_rows %{"rows" => "owned"}
  @owned %{"owned" => true}

  # ------------------------------------------------------------- shared to tenant

  test "a path from a shared table to a tenant's table is refused" do
    refused(
      lines(%{"rows" => "shared"}, %{}),
      "shared_to_tenant",
      "/schemas/line/associations/item"
    )

    allowed(lines(@owned_rows, @owned))

    refused(
      document(relation("products", @shared, edges(next: edge("next"))), %{
        "next" => relation("orders", @tenant)
      }),
      "shared_to_tenant",
      "/source/associations/next"
    )

    # A self join where one entry says shared and another says tenant disagrees on rows.
    refused(
      document(relation("orders", @shared, edges(next: edge("next"))), %{
        "next" => relation("orders", @tenant)
      }),
      "rows_disagree",
      "/source/rows"
    )

    allowed(tenant_orders([next: edge("next")], %{"next" => relation("products", @shared)}))

    allowed(
      document(relation("orders", @shared, edges(next: edge("next"))), %{
        "next" => relation("lines", @shared)
      })
    )
  end

  test "an association in the middle of a path is judged" do
    doc =
      tenant_orders([product: edge("product")], %{
        "product" => relation("products", @shared, edges(ratings: edge("rating"))),
        "rating" => relation("ratings", @tenant)
      })

    refused(doc, "shared_to_tenant", "/schemas/product/associations/ratings")
  end

  test "a shared table that leads to a derived table of a tenant is refused" do
    derived = %{
      "query" => %{"from" => "order", "select" => ["id"]},
      "primary_key" => "id",
      "columns" => %{"id" => %{"type" => "integer"}}
    }

    doc =
      document(
        relation("products", @shared, edges(recent: edge("recent", %{"on" => %{"id" => "id"}}))),
        %{"order" => relation("orders", @tenant), "recent" => derived}
      )

    refused(doc, "shared_to_tenant", "/source/associations/recent")
    allowed(put_in(doc, ["source", "rows"], %{"tenant" => "tenant_id"}))
  end

  test "a child without a tenant column is refused alone and allowed below its parent" do
    child =
      document(relation("order_lines", @shared, edges(item: edge("item"))), %{
        "item" => relation("items", @tenant)
      })

    refused(child, "shared_to_tenant", "/source/associations/item")

    allowed(
      tenant_orders(
        [lines: edge("line", %{"owned" => true, "write" => ["insert"]})],
        %{
          "line" => relation("order_lines", @owned_rows, edges(item: edge("item"))),
          "item" => relation("items", @tenant)
        },
        %{"writes" => %{"insert" => %{}}}
      )
    )

    # Without owned: true on the association, a shared line table leading to tenant items is refused.
    refused(
      tenant_orders(
        [lines: edge("line")],
        %{
          "line" => relation("order_lines", @shared, edges(item: edge("item"))),
          "item" => relation("items", @tenant)
        }
      ),
      "shared_to_tenant",
      "/schemas/line/associations/item"
    )
  end

  test "writes from a tenant's orders to shared products via refers_to are allowed" do
    doc =
      tenant_orders(
        [product: edge("product")],
        %{"product" => relation("products", @shared)},
        %{"writes" => %{"insert" => %{}}}
      )
      |> put_in(["source", "columns", "parent_id", "write"], ["insert"])

    allowed(doc)
  end

  # ----------------------------------------------------------------- join tables

  test "a join table without a tenant column leading to a tenant's table is refused" do
    tags = fn root_rows, tag_rows, link_schemas ->
      through = %{
        "schema" => "link",
        "from" => %{"id" => "parent_id"},
        "to" => %{"id" => "id"}
      }

      document(
        relation(
          "orders",
          root_rows,
          edges(
            tags: %{
              "to" => "tag",
              "cardinality" => "many",
              "join" => "left",
              "through" => through
            }
          )
        ),
        Map.merge(%{"tag" => relation("tags", tag_rows)}, link_schemas)
      )
    end

    refused(
      tags.(@tenant, @tenant, %{}),
      "association_target_not_found",
      "/source/associations/tags/through/schema"
    )

    refused(
      tags.(@tenant, @tenant, %{"link" => relation("order_tags", @shared)}),
      "shared_to_tenant",
      "/source/associations/tags/through"
    )

    refused(
      tags.(@shared, @shared, %{"link" => relation("order_tags", @tenant)}),
      "shared_to_tenant",
      "/source/associations/tags/through"
    )

    allowed(tags.(@tenant, @tenant, %{"link" => relation("order_tags", @tenant)}))
    allowed(tags.(@tenant, @shared, %{"link" => relation("order_tags", @shared)}))
    allowed(tags.(@shared, @shared, %{"link" => relation("order_tags", @shared)}))
  end

  test "owned lines are a join table to a tenant's table" do
    order = fn line_rows, lines_assoc, from_key ->
      through = %{
        "schema" => "line",
        "from" => %{"id" => from_key},
        "to" => %{"tenant_id" => "id"}
      }

      tenant_orders(
        [
          lines: edge("line", lines_assoc),
          items: %{
            "to" => "item",
            "cardinality" => "many",
            "join" => "left",
            "through" => through
          }
        ],
        %{"line" => relation("lines", line_rows), "item" => relation("items", @tenant)}
      )
    end

    allowed(order.(@owned_rows, @owned, "parent_id"))

    # Without owned rows/association, a shared join table cannot lead to a tenant table.
    refused(
      order.(@shared, %{}, "parent_id"),
      "shared_to_tenant",
      "/source/associations/items/through"
    )

    # A different join key than the owning association's key is refused.
    refused(
      order.(@owned_rows, @owned, "id"),
      "owned_rows_without_owner",
      "/source/associations/items/through"
    )
  end

  # -------------------------------------------------------------- tenant columns

  test "definitions of one table agree about its rows" do
    self = fn table, more ->
      tenant_orders([next: edge("next")], %{"next" => relation(table, more)})
    end

    for table <- ["orders", "ORDERS", "sales.orders"] do
      refused(self.(table, @shared), "rows_disagree", "/source/rows")
    end

    refused(
      self.("orders", %{"rows" => %{"tenant" => "parent_id"}}),
      "rows_disagree",
      "/source/rows"
    )

    allowed(self.("orders", @tenant))
    allowed(self.("ORDERS", @tenant))
  end

  test "tables of two database schemas are two tables" do
    allowed(
      document(
        relation("sales.orders", @tenant, edges(next: edge("next"))),
        %{"next" => relation("archive.orders", @shared)}
      )
    )

    refused(
      document(
        relation("archive.orders", @tenant, edges(next: edge("next"))),
        %{"next" => relation("archive.orders", @shared)}
      ),
      "rows_disagree",
      "/source/rows"
    )
  end

  test "refers_to from a shared table to a tenant's table is refused" do
    doc =
      document(
        relation("products", @shared)
        |> put_in(["columns", "parent_id", "refers_to"], "buyer"),
        %{"buyer" => relation("buyers", @tenant)}
      )

    refused(doc, "shared_to_tenant", "/source/columns/parent_id/refers_to")

    allowed(put_in(doc, ["source", "rows"], %{"tenant" => "tenant_id"}))
  end

  # ------------------------------------------------------------------- ownership

  test "ownership that cannot hold is refused" do
    lines_edge = edge("line", @owned)

    allowed(
      tenant_orders([tag: edge("tag"), lines: lines_edge], %{
        "line" => relation("lines", @owned_rows),
        "tag" => relation("tags", @shared)
      })
    )

    # A second non-owned association to an owned table is refused.
    refused(
      tenant_orders([tag: edge("tag"), lines: lines_edge, other: edge("line")], %{
        "line" => relation("lines", @owned_rows),
        "tag" => relation("tags", @shared)
      }),
      "owned_rows_without_owner",
      "/source/associations/other"
    )

    # A shared table cannot own a table with rows: "owned".
    refused(
      tenant_orders([tag: edge("tag")], %{
        "tag" => relation("tags", @shared, edges(lines: lines_edge)),
        "line" => relation("lines", @owned_rows)
      }),
      "ownership_contradiction",
      "/schemas/tag/associations/lines/owned"
    )
  end

  # ------------------------------------------------------- domains written in Elixir

  test "a version 1 or 2 document is refused with invalid_schema_version" do
    for version <- [1, 2] do
      legacy = %{
        "schema_version" => version,
        "name" => "test",
        "source" => %{
          "source_table" => "orders",
          "primary_key" => "id",
          "columns" => %{"id" => %{"type" => "integer"}}
        }
      }

      assert %{"valid" => false, "errors" => [%{"code" => "invalid_schema_version"}]} =
               Domain.check(legacy)

      assert {:error, %{code: :invalid_schema_version}} = Domain.load_json(Jason.encode!(legacy))
      assert {:error, %{errors: [%{code: :invalid_schema_version}]}} = Domain.validate(legacy)
    end
  end

  test "a many-to-many association and a custom join are paths too in native Elixir domains" do
    products = native_relation("products")
    order = native_relation("orders", tenant_field: :tenant_id)
    base = %{name: "Test", source: products, schemas: %{order: order}, joins: %{}}

    many = %{
      queryable: :order,
      join_through: "product_orders",
      join_keys: [product_id: :id, order_id: :id]
    }

    base
    |> put_in([:source, :associations], %{orders: many})
    |> refused_native(:shared_to_tenant, "source.associations.orders")

    custom = %{non_assoc: true, source: "orders", owner_key: :id, related_key: :parent_id}

    base
    |> Map.put(:joins, %{past: custom})
    |> refused_native(:shared_to_tenant, "joins.past")
  end

  test "a tenant column that a table does not list makes it a tenant's all the same" do
    domain = %{
      name: "Test",
      source:
        native_relation("products",
          associations: %{
            orders: %{queryable: :order, owner_key: :id, related_key: :parent_id}
          }
        ),
      schemas: %{order: native_relation("orders", tenant_field: :org_id)},
      joins: %{}
    }

    refused_native(domain, :shared_to_tenant, "source.associations.orders")
  end

  test "an overlay cannot add an unsafe path" do
    base =
      document(relation("products", @shared), %{"order" => relation("orders", @tenant)})

    overlay = %{
      "source" => %{"associations" => %{"orders" => edge("order")}}
    }

    assert {:error, diagnostics} = Domain.compose(base, [overlay])
    assert Enum.any?(diagnostics.errors, &(&1.code == "shared_to_tenant"))
  end

  test "a query of a part of a safe domain judges no path again" do
    {:ok, domain} = lines(@owned_rows, @owned) |> Jason.encode!() |> Domain.load_json()
    engine = Selecto.configure!(domain, nil, adapter: Adapter) |> Selecto.with_tenant(7)

    for path <- ["lines", "lines.item"] do
      query = engine |> Selecto.retarget(path) |> Selecto.select(["id"])
      assert {sql, _params} = Selecto.to_sql(query)
      assert sql =~ "order_lines"
    end
  end

  # ------------------------------------------------------------------ every way in

  defp refused(document, code, pointer) do
    json = Jason.encode!(document)

    result = Domain.check(document)
    refute result["valid"]
    refute Map.has_key?(result, "fingerprint")

    found =
      Enum.find(result["errors"], &(&1["code"] == code and &1["pointer"] == pointer))

    assert found, "expected #{code} at #{pointer}, got: #{inspect(result["errors"])}"

    assert {:error, %Selecto.Error{} = error} = Domain.load_json(json)
    assert Enum.any?(error.details.errors, &(&1.code == code and &1.pointer == pointer))

    assert {:error, diagnostics} = Domain.validate_json(document)
    assert Enum.any?(diagnostics.errors, &(&1.code == code and &1.pointer == pointer))

    assert {:error, diagnostics} = Domain.validate(document)
    assert Enum.any?(diagnostics.errors, &(&1.code == code and &1.pointer == pointer))

    assert {:error, %Selecto.Error{}} = Selecto.configure(document, nil, adapter: Adapter)
  end

  defp refused_native(domain, code, path) do
    segments = String.split(path, ".")

    for options <- [[], [validate: false]] do
      assert {:error, %Selecto.Error{code: ^code} = error} =
               Selecto.configure(domain, nil, [adapter: Adapter] ++ options)

      assert %{code: code, path: segments} in error.details.errors
      assert error.message =~ path <> ": "
    end

    operations = %{operations: %{insert: %{enabled: true}}, fields: %{id: %{insertable: true}}}

    domain =
      Map.update(domain, :writes, operations, fn writes -> Map.merge(operations, writes) end)

    engine =
      Selecto.configure!(
        %{name: "Test", source: native_relation("orders"), schemas: %{}, joins: %{}},
        nil,
        adapter: Adapter
      )

    assert {:error, %Selecto.Error{type: :invalid_domain}} =
             domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.insert(%{id: 1})
             |> SelectoUpdato.preview(engine)
  end

  defp allowed(document) do
    assert Domain.check(document)["errors"] == []
    assert {:ok, domain} = Domain.load_json(Jason.encode!(document))
    assert {:ok, _normalized, _diagnostics} = Domain.validate(document)

    for validate <- [true, false] do
      assert {:ok, _engine} = Selecto.configure(domain, nil, adapter: Adapter, validate: validate)
    end
  end

  # ---------------------------------------------------------------------- domains

  defp lines(line_rows, assoc_more) do
    tenant_orders([lines: edge("line", assoc_more)], %{
      "line" => relation("order_lines", line_rows, edges(item: edge("item"))),
      "item" => relation("items", @tenant)
    })
  end

  defp tenant_orders(edges, schemas, more \\ %{}),
    do: document(relation("orders", @tenant, edges(edges)), schemas, more)

  defp document(source, schemas, more \\ %{}) do
    base = %{"schema_version" => 3, "name" => "test", "source" => source}
    base = if map_size(schemas) > 0, do: Map.put(base, "schemas", schemas), else: base
    Map.merge(base, more)
  end

  defp relation(table, rows_map, more \\ %{}) do
    names = ["id", "parent_id", "tenant_id"]

    %{
      "source_table" => table,
      "primary_key" => "id",
      "columns" => Map.new(names, &{&1, %{"type" => "integer", "description" => "The #{&1}"}})
    }
    |> Map.merge(rows_map)
    |> Map.merge(more)
  end

  defp edges([]), do: %{}
  defp edges(edges), do: %{"associations" => Map.new(edges, fn {id, e} -> {to_string(id), e} end)}

  defp edge(to, more \\ %{}) do
    Map.merge(
      %{"to" => to, "on" => %{"id" => "parent_id"}, "cardinality" => "many", "join" => "left"},
      more
    )
  end

  defp native_relation(table, opts \\ []) do
    fields = [:id, :parent_id, :tenant_id]

    %{
      source_table: table,
      primary_key: :id,
      fields: fields,
      redact_fields: [],
      columns: Map.new(fields, &{&1, %{type: :integer}}),
      associations: Keyword.get(opts, :associations, %{})
    }
    |> then(fn rel ->
      case Keyword.get(opts, :tenant_field) do
        nil -> rel
        tf -> Map.put(rel, :tenant_field, tf)
      end
    end)
  end
end
