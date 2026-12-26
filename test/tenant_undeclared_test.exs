defmodule Selecto.TenantUndeclaredTest do
  use ExUnit.Case, async: true

  # A joined table says that all tenants share it with `tenant_field: false`. One that says
  # nothing counts as shared too, and the domain check lists it.

  alias Selecto.Domain
  alias Selecto.Expr
  alias Selecto.Runtime.Context

  @file_name Path.expand("fixtures/tenant_undeclared_cases.json", __DIR__)
  @external_resource @file_name
  @cases @file_name |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")
  @adapter SelectoDBPostgreSQL.Adapter
  @note "No table of this domain declares a tenant column, so its tenant paths were not checked."

  for %{"id" => id} = shared <- @cases do
    @shared_case shared
    test "tenant undeclared: #{id}" do
      %{"document" => document} = @shared_case
      result = Domain.check(document)
      loaded = Domain.load_json(Jason.encode!(document))

      if @shared_case["expect"] == "refused" do
        %{"code" => code, "path" => path} = @shared_case

        assert Enum.any?(result["errors"], &(&1["code"] == code and &1["path"] == path)),
               inspect(result["errors"])

        assert {:error, error} = loaded
        assert to_string(error.code) == code, Exception.message(error)
        assert {:error, _diagnostics} = Domain.validate_json(document)

        # In Elixir an empty name is none.
        unless @shared_case["id"] == "a tenant_field that is an empty text" do
          assert {:error, diagnostics} = Domain.validate(document)
          assert to_string(hd(diagnostics.errors).code) == code
        end
      else
        assert result["errors"] == []

        found =
          Enum.filter(
            result["warnings"],
            &(&1["code"] in ["tenant_undeclared", "possible_tenant_field"])
          )

        assert Enum.map(found, &Map.take(&1, ["code", "path"])) == @shared_case["warnings"]

        for %{"code" => "tenant_undeclared", "suggestion" => suggestion} <- found,
            way_out <- [
              "tenant column in tenant_field",
              ~s("tenant_field": false),
              ~s("ownership": "owned")
            ],
            do: assert(suggestion =~ way_out)

        # What the domain says stays in its own document.
        assert {:ok, domain} = loaded
        assert {:ok, engine} = configure(domain)

        for said <- [domain, engine] do
          assert {:ok, exported} = Domain.contract_json(said)
          assert words(exported) == words(document)
        end
      end
    end
  end

  test "no query and no write reads the word itself" do
    domain = says("tables further away", true)
    assert domain.schemas["product"].tenant_field == false
    assert {:ok, engine} = configure(domain)
    refute Map.has_key?(Selecto.domain(engine).schemas["product"], :tenant_field)
    refute Map.has_key?(SelectoUpdato.new(domain).domain.schemas["product"], :tenant_field)
  end

  test "saying that a table is shared changes no SQL" do
    pen = {"name", "pen"}

    queries = %{
      "tables further away" => [
        &Selecto.select(&1, ["id", "product.name", "product.brand.name"]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("product", pen))),
        &(&1
          |> Selecto.select(["product.brand.name", {:count, "id"}])
          |> Selecto.group_by(["product.brand.name"])),
        &(&1 |> Selecto.retarget(:product) |> Selecto.select(["name"]))
      ],
      "a join table and its target that say nothing" => [
        &Selecto.select(&1, ["id", Expr.as(Expr.related_rows("tags", ["name"]), "tags")]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("tags", pen)))
      ],
      "owned rows, and what they lead to" => [
        &Selecto.select(&1, ["id", Expr.as(Expr.related_rows("lines", ["id"]), "lines")]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("lines")))
      ]
    }

    for {id, builds} <- queries, {build, n} <- Enum.with_index(builds), tenant <- [7, nil] do
      [without, with_word] =
        for word? <- [false, true] do
          {:ok, engine} = id |> says(word?) |> configure()
          query = if tenant, do: Selecto.with_tenant(engine, tenant), else: engine
          query |> build.() |> Selecto.to_sql()
        end

      assert with_word == without, "#{id} #{n}, tenant #{inspect(tenant)}"
    end
  end

  test "saying that a table is shared is enough for a write that refers to it" do
    writes = %{
      operations: %{insert: %{enabled: true}},
      fields: Map.new([:id, :product_id, :tenant_id], &{&1, %{insertable: true}})
    }

    shared = %{
      product_id: %{references: %{relation: "products", field: :id, tenant_field: false}}
    }

    for keys <- [%{}, shared] do
      [without, with_word] =
        for word? <- [false, true] do
          domain =
            "tables further away"
            |> says(word?)
            |> Map.put(:writes, Map.put(writes, :constraints, %{foreign_keys: keys}))

          domain
          |> SelectoUpdato.new(tenant: %{tenant_id: 7})
          |> SelectoUpdato.insert(%{id: 1, product_id: 2})
          |> SelectoUpdato.PortableCommand.compile()
          |> case do
            {:ok, command, context} -> {:ok, command, context}
            {:error, error} -> {:error, error.type, error.details[:code]}
          end
        end

      assert elem(with_word, 0) == :ok

      if keys == %{},
        do: assert(without == {:error, :invalid_domain, :foreign_key_tenant_scope_undeclared}),
        else: assert(without == with_word)
    end
  end

  test "a write of a domain that contradicts the word is refused" do
    domain =
      "owned rows, and what they lead to"
      |> says(false)
      |> put_in([:schemas, "line", :tenant_field], false)
      |> Map.put(:writes, %{
        operations: %{insert: %{enabled: true}},
        fields: %{id: %{insertable: true}}
      })

    assert {:error, error} =
             domain
             |> SelectoUpdato.new(tenant: %{tenant_id: 7})
             |> SelectoUpdato.insert(%{id: 1})
             |> SelectoUpdato.PortableCommand.compile()

    assert error.details.code == :invalid_tenant_field
  end

  test "a check without any tenant says that it judged no tenant path" do
    document = fn tenant ->
      Map.merge(tenant, %{
        "schema_version" => 2,
        "name" => "Items",
        "source" => %{
          "source_table" => "items",
          "primary_key" => "id",
          "columns" => %{"id" => %{"type" => "integer", "description" => "Id"}}
        }
      })
    end

    assert %{"valid" => true, "warnings" => [], "notes" => [@note]} = Domain.check(document.(%{}))

    for other <- [document.(%{"tenant" => %{"field" => "id"}}), "no document"],
        do: refute(Map.has_key?(Domain.check(other), "notes"))
  end

  defp configure(domain),
    do: Selecto.configure(domain, Context.new(@adapter, :compile_only), adapter: @adapter)

  # What each schema of a document says about its tenant.
  defp words(%{"schemas" => schemas}),
    do: Map.new(schemas, fn {name, schema} -> {name, schema["tenant_field"]} end)

  # One of the domains above in which every table without a tenant column says so, or none.
  defp says(id, word?) do
    %{"document" => document} = Enum.find(@cases, &(&1["id"] == id))

    schemas =
      Map.new(document["schemas"], fn {name, schema} ->
        silent? = is_nil(schema["tenant_field"]) and schema["source_table"] != "lines"
        {name, if(silent? and word?, do: Map.put(schema, "tenant_field", false), else: schema)}
      end)

    left = fn joins -> %{"type" => "left", "joins" => joins} end
    edges = document["source"]["associations"]
    joins = Map.new(edges, fn {name, _edge} -> {name, left.(%{})} end)

    joins =
      if schemas["brand"],
        do: Map.put(joins, "product", left.(%{"brand" => left.(%{})})),
        else: joins

    joins =
      if schemas["line"],
        do: Map.put(joins, "lines", left.(%{"product" => left.(%{})})),
        else: joins

    document = Map.merge(document, %{"schemas" => schemas, "joins" => joins})
    {:ok, domain} = document |> Jason.encode!() |> Domain.load_json()
    domain
  end
end
