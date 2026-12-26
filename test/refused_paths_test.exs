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

  defmodule Registry do
    @behaviour Selecto.Domain.Registry
    @impl true
    def fetch(_id, %{domain: domain}), do: {:ok, domain}
  end

  @tenant %{"tenant_field" => "tenant_id"}
  @owned %{"ownership" => "owned"}

  # ------------------------------------------------------------- shared to tenant

  test "a path from a shared table to a tenant's table is refused" do
    refused(
      lines(%{}),
      :shared_to_tenant,
      "schemas.line.associations.item",
      [
        ~s(Path "lines.item" leads from shared table order_lines to tenant table items.),
        "Start from items, declare the tenant column of order_lines",
        ~s("ownership": "owned")
      ]
    )

    allowed(lines(@owned))

    refused(
      document(relation("products", edges(next: edge("next"))), %{
        "next" => relation("orders", @tenant)
      }),
      :shared_to_tenant,
      "source.associations.next"
    )

    # A self join of a table that only its second definition gives a tenant.
    refused(
      document(relation("orders", edges(next: edge("next"))), %{
        "next" => relation("orders", @tenant)
      }),
      :shared_to_tenant,
      "source.associations.next"
    )

    allowed(tenant_orders([next: edge("next")], %{"next" => relation("products")}))

    allowed(
      document(relation("orders", edges(next: edge("next"))), %{"next" => relation("lines")})
    )
  end

  test "an association that no join uses is judged, and one in the middle of a path" do
    unused =
      tenant_orders([product: edge("product")], %{
        "product" => relation("products", edges(ratings: edge("rating"))),
        "rating" => relation("ratings", @tenant)
      })

    refute Map.has_key?(unused, "joins")
    refused(unused, :shared_to_tenant, "schemas.product.associations.ratings")

    unused
    |> Map.put("joins", %{"product" => %{"joins" => %{"ratings" => %{}}}})
    |> refused(:shared_to_tenant, "schemas.product.associations.ratings")
  end

  test "a shared table that starts on a query member of a tenant is refused" do
    member = %{
      "source" => "order",
      "query" => %{"select" => ["id"]},
      "join" => %{"owner_key" => "id", "related_key" => "id"}
    }

    document =
      document(relation("products"), %{"order" => relation("orders", @tenant)}, %{
        "query_members" => %{"ctes" => %{"recent" => member}}
      })

    refused(document, :shared_to_tenant, "query_members.ctes.recent.source")
    allowed(put_in(document, ["source", "tenant_field"], "tenant_id"))
  end

  test "a child without a tenant column is refused alone and allowed below its parent" do
    child =
      document(relation("order_lines", edges(item: edge("item"))), %{
        "item" => relation("items", @tenant)
      })

    refused(child, :shared_to_tenant, "source.associations.item")

    allowed(written(@tenant, %{}, Map.merge(@owned, %{"domain" => child})))

    refused(
      written(@tenant, %{}, %{"ownership" => "shared_reference", "domain" => child}),
      :shared_to_tenant,
      "writes.relationships.lines.domain.source.associations.item"
    )
  end

  test "writes from a tenant's orders to shared products are allowed" do
    allowed(written(@tenant, %{}, %{"ownership" => "shared_reference"}))
  end

  # ----------------------------------------------------------------- join tables

  test "a join table that nothing describes is refused, and one without a tenant column" do
    tags = fn root, tag, link ->
      through = %{"table" => "order_tags", "owner_key" => "parent_id", "related_key" => "id"}

      document(
        relation("orders", Map.merge(root, edges(tags: edge("tag", %{"through" => through})))),
        Map.merge(%{"tag" => relation("tags", tag)}, link)
      )
    end

    refused(
      tags.(@tenant, @tenant, %{}),
      :shared_to_tenant,
      "source.associations.tags",
      ["order_tags"]
    )

    refused(
      tags.(@tenant, @tenant, %{"link" => relation("order_tags")}),
      :shared_to_tenant,
      "source.associations.tags",
      ["declare the tenant column of order_tags"]
    )

    refused(
      tags.(@tenant, %{}, %{}),
      :foreign_key_tenant_scope_undeclared,
      "source.associations.tags.through.table",
      ["order_tags", "Add a schema for the join table"]
    )

    refused(
      tags.(%{}, %{}, %{"link" => relation("order_tags", @tenant)}),
      :shared_to_tenant,
      "source.associations.tags.through.table"
    )

    allowed(tags.(@tenant, @tenant, %{"link" => relation("order_tags", @tenant)}))
    allowed(tags.(@tenant, %{}, %{"link" => relation("order_tags")}))
    allowed(tags.(%{}, %{}, %{}))
  end

  test "owned lines are a join table to a tenant's table" do
    order = fn lines, owner_key ->
      through = %{"table" => "lines", "owner_key" => owner_key, "related_key" => "tenant_id"}

      tenant_orders(
        [lines: edge("line", lines), items: edge("item", %{"through" => through})],
        %{"line" => relation("lines"), "item" => relation("items", @tenant)}
      )
    end

    allowed(order.(@owned, "parent_id"))

    # Without the word, and by another column, the lines are not known to be the order's.
    refused(order.(%{}, "parent_id"), :shared_to_tenant, "source.associations.items", [
      "declare the tenant column of lines"
    ])

    refused(order.(@owned, "id"), :shared_to_tenant, "source.associations.items")

    # The database schema of the source holds for the join table as well.
    allowed_native(
      put_in(native(order.(@owned, "parent_id")), [:source, :source_schema], "sales")
    )
  end

  # -------------------------------------------------------------- tenant columns

  test "definitions of one table agree about its tenant" do
    self = fn table, more ->
      tenant_orders([next: edge("next")], %{"next" => relation(table, more)})
    end

    for table <- ["orders", "ORDERS", "sales.orders"] do
      refused(self.(table, %{}), :invalid_tenant_field, "schemas.next.tenant_field", [
        "disagree about the tenant column",
        "Declare the same tenant column on both tables."
      ])
    end

    refused(
      self.("orders", %{"tenant_field" => "parent_id"}),
      :invalid_tenant_field,
      "schemas.next.tenant_field"
    )

    allowed(self.("orders", @tenant))
    allowed(self.("ORDERS", @tenant))
  end

  test "tables of two database schemas are two tables" do
    document =
      tenant_orders([next: edge("next")], %{
        "next" => relation("orders", %{"source_schema" => "archive"})
      })

    domain = native(document)
    allowed_native(put_in(domain, [:source, :source_schema], "sales"))

    domain
    |> put_in([:source, :source_schema], "archive")
    |> refused_native(:invalid_tenant_field, "schemas.next.tenant_field")
  end

  test "a tenant column that only a foreign key names is refused" do
    reference = fn tenant_field, schemas ->
      references = %{"relation" => "buyers", "field" => "id", "tenant_field" => tenant_field}
      key = %{"source" => "input", "references" => references}

      tenant_orders([], schemas, %{
        "writes" => %{"constraints" => %{"foreign_keys" => %{"parent_id" => key}}}
      })
    end

    path = "writes.constraints.foreign_keys.parent_id.references.tenant_field"

    refused(
      reference.("tenant_id", %{"buyer" => relation("buyers")}),
      :invalid_tenant_field,
      path,
      ["buyers", "declare this tenant column there"]
    )

    refused(reference.("tenant_id", %{}), :invalid_tenant_field, path, [
      "buyers",
      "Add a schema for the table"
    ])

    allowed(reference.("tenant_id", %{"buyer" => relation("buyers", @tenant)}))
    allowed(reference.("parent_id", %{"buyer" => relation("buyers", @tenant)}))
  end

  # ------------------------------------------------------------------- ownership

  test "ownership that cannot hold is refused" do
    order = fn tenant, edges ->
      document(relation("orders", Map.merge(tenant, edges([tag: edge("tag")] ++ edges))), %{
        "line" => relation("lines"),
        "tag" => relation("tags")
      })
    end

    lines = edge("line", @owned)

    allowed(order.(@tenant, lines: lines))

    refused(
      order.(@tenant, lines: lines, other: edge("line")),
      :invalid_relationship_ownership,
      "source.associations.other",
      ["both owned and shared"]
    )

    # No tenant anywhere.
    allowed(order.(%{}, lines: lines))
    allowed(order.(%{}, lines: lines, other: edge("line")))

    refused(
      tenant_orders([tag: edge("tag")], %{
        "tag" => relation("tags", edges(lines: lines)),
        "line" => relation("lines")
      }),
      :invalid_relationship_ownership,
      "schemas.tag.associations.lines",
      ["tags cannot own lines"]
    )
  end

  test "a write relationship says whose rows it writes" do
    refused(
      written(@tenant, %{}, %{}),
      :invalid_relationship_ownership,
      "writes.relationships.lines",
      ["whose rows", ~s("ownership": "owned")]
    )

    refused(
      written(@tenant, %{}, %{"ownership" => "mine"}),
      :invalid_relationship_ownership,
      "writes.relationships.lines"
    )

    allowed(written(@tenant, @owned, %{}))
    allowed(written(@tenant, %{}, @owned))
    allowed(written(@tenant, %{}, %{"ownership" => "shared_reference"}))
    allowed(written(%{}, %{}, %{}))
  end

  test "the table of a link is a join table" do
    link = fn tenant, child_key, writes ->
      written(tenant, %{}, %{
        "ownership" => "join_association",
        "child_key" => child_key,
        "domain" => document(relation("lines"), %{}, writes)
      })
    end

    shared = %{"writes" => %{"scope" => %{"shared" => true}}}
    path = "writes.relationships.lines"

    allowed(link.(@tenant, "parent_id", %{}))

    refused(link.(@tenant, "parent_id", shared), :invalid_relationship_ownership, path, [
      "shared by all tenants",
      "Describe the join table itself"
    ])

    refused(link.(@tenant, "id", %{}), :invalid_relationship_ownership, path, [
      "primary key of the child"
    ])

    allowed(link.(%{}, "parent_id", shared))
    allowed(link.(%{}, "id", %{}))
  end

  # ---------------------------------------------------------------- write scopes

  test "two write scopes are refused" do
    scoped = fn tenant, writes ->
      document(relation("orders", tenant), %{}, %{"writes" => writes})
    end

    scope = %{"tenant" => %{"field" => "tenant_id"}}

    for {tenant, writes} <- [
          {@tenant, %{"scope" => scope, "scopes" => scope}},
          {%{}, %{"scope" => %{"shared" => true}, "scopes" => %{"shared" => true}}}
        ] do
      refused(scoped.(tenant, writes), :conflicting_write_scope, "writes.scopes", [
        "Keep writes.scope"
      ])
    end

    allowed(scoped.(@tenant, %{"scopes" => scope}))
  end

  # ------------------------------------------------------- domains written in Elixir

  test "a version 2 document names its own places" do
    document =
      document(relation("orders", edges(next: edge("next"))), %{"next" => relation("orders")})
      |> Map.merge(%{"schema_version" => 2, "tenant" => %{"field" => "tenant_id"}})

    for table <- ["source", "next"], reduce: document do
      document ->
        path = if table == "source", do: ["source"], else: ["schemas", "next"]
        update_in(document, path, &Map.delete(&1, "fields"))
    end
    |> refused(:invalid_tenant_field, "schemas.next.tenant_field")
  end

  test "a many-to-many association and a custom join are paths too" do
    products = native(document(relation("products"), %{"order" => relation("orders", @tenant)}))

    many = %{
      queryable: :order,
      join_through: "product_orders",
      join_keys: [product_id: :id, order_id: :id]
    }

    products
    |> put_in([:source, :associations], %{orders: many})
    |> refused_native(:shared_to_tenant, "source.associations.orders")

    custom = %{non_assoc: true, source: "orders", owner_key: :id, related_key: :parent_id}

    products
    |> Map.put(:joins, %{past: custom})
    |> refused_native(:shared_to_tenant, "joins.past")
  end

  test "a tenant column that a table does not list makes it a tenant's all the same" do
    products =
      document(relation("products", edges(orders: edge("order"))), %{
        "order" => relation("orders", %{"tenant_field" => "org_id"})
      })

    refused_native(native(products), :shared_to_tenant, "source.associations.orders")
  end

  test "an extension or an overlay cannot add an unsafe path" do
    products =
      document(relation("products"), %{"order" => relation("orders", @tenant)}) |> native()

    overlay = %{source: %{associations: %{orders: atoms(edge("order"))}}}

    assert {:error, _diagnostics} = Domain.compose(products, overlay) |> validated()
  end

  test "a query of a part of a safe domain judges no path again" do
    domain =
      lines(@owned)
      |> Map.put("joins", %{"lines" => %{"joins" => %{"item" => %{}}}})
      |> native()

    engine = Selecto.configure!(domain, nil, adapter: Adapter)

    for path <- ["lines", "lines.item"] do
      query = engine |> Selecto.retarget(path) |> Selecto.select(["id"])
      assert {sql, _params} = Selecto.to_sql(query)
      assert sql =~ "order_lines"
    end
  end

  # ------------------------------------------------------------------ every way in

  defp refused(document, code, path, words \\ []) do
    json = Jason.encode!(document)

    result = Domain.check(document)
    refute result["valid"]
    refute Map.has_key?(result, "fingerprint")
    segments = String.split(path, ".")

    found =
      Enum.find(result["errors"], &(&1["code"] == to_string(code) and &1["path"] == segments))

    assert found, inspect(result["errors"])
    refute Enum.any?(result["warnings"], &(&1["code"] == to_string(code)))

    text = "#{path}: #{found["message"]} #{found["suggestion"]}"
    for word <- words, do: assert(text =~ word)

    assert {:error, %Selecto.Error{} = error} = Domain.load_json(json)
    assert error.message =~ text
    assert %{code: code, path: segments} in error.details.errors
    if result["errors"] == [found], do: assert(error.code == code)

    assert {:error, diagnostics} = Domain.validate_json(document)
    assert Enum.any?(diagnostics.errors, &(&1.code == code and &1.path == segments))

    assert {:error, diagnostics} = Domain.validate(document)

    if result["errors"] == [found],
      do: assert(Enum.any?(diagnostics.errors, &(&1.code == code and &1.message == text)))

    if document["schema_version"] == 2 do
      assert {:error, error} = Selecto.configure(document, nil, adapter: Adapter)
      # Another error of the domain makes it an invalid one.
      assert error.code in [code, :invalid_domain]
    else
      refused_native(native(document), code, path)
    end
  end

  defp refused_native(domain, code, path) do
    segments = String.split(path, ".")

    for options <- [[], [validate: false]] do
      assert {:error, %Selecto.Error{code: ^code} = error} =
               Selecto.configure(domain, nil, [adapter: Adapter] ++ options)

      assert %{code: code, path: segments} in error.details.errors
      assert error.message =~ path <> ": "
    end

    assert {:error, %Selecto.Error{} = error} =
             Selecto.configure_registered(:any, nil,
               registry: Registry,
               domain_context: %{domain: domain},
               adapter: Adapter
             )

    # What the declarations themselves lack is said first.
    if match?({:ok, _domain, _diagnostics}, Domain.validate_part(domain)),
      do: assert(Enum.any?(error.details.errors, &(&1.code == code and &1.path == segments)))

    operations = %{operations: %{insert: %{enabled: true}}, fields: %{id: %{insertable: true}}}

    domain =
      Map.update(domain, :writes, operations, fn writes -> Map.merge(operations, writes) end)

    # A write names a domain that no engine has loaded.
    engine = Selecto.configure!(native(document(relation("orders"))), nil, adapter: Adapter)

    assert {:error, %Selecto.Error{type: type}} =
             domain
             |> SelectoUpdato.new()
             |> SelectoUpdato.insert(%{id: 1})
             |> SelectoUpdato.preview(engine)

    assert type == :invalid_domain
  end

  defp allowed(document) do
    assert Domain.check(document)["errors"] == []
    assert {:ok, domain} = Domain.load_json(Jason.encode!(document))
    allowed_native(domain)
    allowed_native(native(document))
  end

  defp allowed_native(domain) do
    assert {:ok, _normalized, _diagnostics} = Domain.validate(domain)

    for validate <- [true, false] do
      assert {:ok, _engine} = Selecto.configure(domain, nil, adapter: Adapter, validate: validate)
    end
  end

  # ---------------------------------------------------------------------- domains

  defp lines(more) do
    tenant_orders([lines: edge("line", more)], %{
      "line" => relation("order_lines", edges(item: edge("item"))),
      "item" => relation("items", @tenant)
    })
  end

  # Orders whose relationship to their lines says `more`.
  defp written(tenant, association, more) do
    lines = Map.merge(%{"allowed_ops" => ["insert"]}, more)

    document(
      relation("orders", Map.merge(tenant, edges(lines: edge("line", association)))),
      %{"line" => relation("lines")},
      %{"writes" => %{"relationships" => %{"lines" => lines}}}
    )
  end

  defp tenant_orders(edges, schemas, more \\ %{}),
    do: document(relation("orders", Map.merge(@tenant, edges(edges))), schemas, more)

  defp document(source, schemas \\ %{}, more \\ %{}) do
    Map.merge(
      %{"schema_version" => 1, "name" => "Test", "source" => source, "schemas" => schemas},
      more
    )
  end

  defp relation(table, more \\ %{}) do
    names = ["id", "parent_id", "tenant_id"]

    Map.merge(
      %{
        "source_table" => table,
        "primary_key" => "id",
        "fields" => names,
        "columns" => Map.new(names, &{&1, %{"type" => "integer", "description" => "The #{&1}"}})
      },
      more
    )
  end

  defp edges(edges), do: %{"associations" => Map.new(edges, fn {id, e} -> {to_string(id), e} end)}

  defp edge(queryable, more \\ %{}) do
    Map.merge(
      %{"queryable" => queryable, "owner_key" => "id", "related_key" => "parent_id"},
      more
    )
  end

  @names ~w(id parent_id tenant_id product_id order_id)
  # The same domain as Elixir code writes it: atoms for keys and names.
  defp native(domain) do
    domain = atoms(domain) |> Map.put_new(:joins, %{})
    schemas = Map.new(domain.schemas, fn {id, s} -> {id, Map.put_new(s, :redact_fields, [])} end)
    %{domain | schemas: schemas} |> Map.update!(:source, &Map.put_new(&1, :redact_fields, []))
  end

  defp atoms(%{} = map),
    do: Map.new(map, fn {key, value} -> {String.to_atom(key), entry(key, value)} end)

  defp atoms(list) when is_list(list), do: Enum.map(list, &atoms/1)
  defp atoms(name) when name in @names, do: String.to_atom(name)
  defp atoms(value), do: value

  defp entry(key, value)
       when key in ~w(queryable type ownership) and is_binary(value),
       do: String.to_atom(value)

  defp entry("domain", value), do: native(value)
  defp entry(_key, value), do: atoms(value)

  defp validated({:ok, domain}), do: Domain.validate(domain)
  defp validated({:ok, domain, _diagnostics}), do: Domain.validate(domain)
  defp validated(%{} = domain), do: Domain.validate(domain)
  defp validated(error), do: error
end
