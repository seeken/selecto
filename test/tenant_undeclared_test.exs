defmodule Selecto.TenantUndeclaredTest do
  use ExUnit.Case, async: true

  # In Domain v3, every database table declares `rows` (`"shared"`, `"owned"`, or
  # `{"tenant": "<column>"}`). Omitting `rows` refuses the domain with `rows_undeclared`.

  alias Selecto.Domain
  alias Selecto.Expr
  alias Selecto.Runtime.Context

  @file_name Path.expand("fixtures/tenant_undeclared_cases.json", __DIR__)
  @external_resource @file_name
  @cases @file_name |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")
  @adapter SelectoDBPostgreSQL.Adapter

  for %{"id" => id} = shared <- @cases do
    @shared_case shared
    test "tenant rows: #{id}" do
      %{"document" => document} = @shared_case
      result = Domain.check(document)
      loaded = Domain.load_json(Jason.encode!(document))

      if @shared_case["expect"] == "refused" do
        %{"code" => code, "pointer" => pointer} = @shared_case

        refute result["valid"]

        assert Enum.any?(result["errors"], &(&1["code"] == code and &1["pointer"] == pointer)),
               inspect(result["errors"])

        assert {:error, %Selecto.Error{}} = loaded
        assert {:error, _diagnostics} = Domain.validate_json(document)
        assert {:error, _diagnostics} = Domain.validate(document)
      else
        assert result["valid"] == true
        assert result["errors"] == []

        assert {:ok, domain} = loaded
        assert {:ok, engine} = configure(domain)

        for said <- [domain, engine] do
          assert {:ok, exported} = Domain.contract_json(said)
          assert rows_map(exported) == rows_map(document)
        end
      end
    end
  end

  test "no query and no write reads the tenant_field: false word itself" do
    domain = load_case("tables further away that all tenants share load")
    assert domain.schemas["product"].tenant_field == false
    assert {:ok, engine} = configure(domain)
    refute Map.has_key?(Selecto.domain(engine).schemas["product"], :tenant_field)
    refute Map.has_key?(SelectoUpdato.new(domain).domain.schemas["product"], :tenant_field)
  end

  test "saying that a table is shared changes no SQL" do
    pen = {"name", "pen"}

    queries = %{
      "tables further away that all tenants share load" => [
        &Selecto.select(&1, ["id", "product.name", "product.brand.name"]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("product", pen))),
        &(&1
          |> Selecto.select(["product.brand.name", {:count, "id"}])
          |> Selecto.group_by(["product.brand.name"])),
        &(&1 |> Selecto.retarget(:product) |> Selecto.select(["name"]))
      ],
      "a join table and its target that all tenants share load" => [
        &Selecto.select(&1, ["id", Expr.as(Expr.related_rows("tags", ["name"]), "tags")]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("tags", pen)))
      ],
      "owned rows and what they lead to load" => [
        &Selecto.select(&1, ["id", Expr.as(Expr.related_rows("lines", ["id"]), "lines")]),
        &(&1 |> Selecto.select(["id"]) |> Selecto.filter(Expr.related_exists("lines")))
      ]
    }

    for {id, builds} <- queries, {build, n} <- Enum.with_index(builds) do
      domain_with_word = load_case(id)
      domain_without_word = strip_shared_words(domain_with_word)

      [without, with_word] =
        for domain <- [domain_without_word, domain_with_word] do
          {:ok, engine} = configure(domain)
          engine |> Selecto.with_tenant(7) |> build.() |> Selecto.to_sql()
        end

      assert with_word == without, "#{id} #{n}"
    end
  end

  test "saying that a table is shared is enough for a write that refers to it" do
    doc =
      find_doc("tables further away that all tenants share load")
      |> put_in(["source", "columns", "id", "write"], ["insert"])
      |> put_in(["source", "columns", "product_id", "write"], ["insert"])
      |> Map.put("writes", %{"insert" => %{}})

    {:ok, domain} = doc |> Jason.encode!() |> Domain.load_json()

    assert {:ok, _command, _context} =
             domain
             |> SelectoUpdato.new(tenant: %{tenant_id: 7})
             |> SelectoUpdato.insert(%{id: 1, product_id: 2})
             |> SelectoUpdato.PortableCommand.compile()
  end

  test "a write of a domain that contradicts the word is refused" do
    domain =
      load_case("owned rows and what they lead to load")
      |> Map.delete(:v3_document)
      |> Map.delete(:schema_version)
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

  test "a check of a system without tenants passes cleanly with shared on every table" do
    doc = %{
      "schema_version" => 3,
      "name" => "items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer", "description" => "Id"}}
      }
    }

    assert %{"valid" => true, "errors" => [], "warnings" => []} = Domain.check(doc)
  end

  defp configure(domain),
    do: Selecto.configure(domain, Context.new(@adapter, :compile_only), adapter: @adapter)

  defp rows_map(doc) do
    schemas =
      Map.new(doc["schemas"] || %{}, fn {name, schema} -> {name, schema["rows"]} end)

    Map.put(schemas, "source", doc["source"]["rows"])
  end

  defp find_doc(id), do: Enum.find(@cases, &(&1["id"] == id))["document"]

  defp load_case(id) do
    {:ok, domain} = id |> find_doc() |> Jason.encode!() |> Domain.load_json()
    domain
  end

  defp strip_shared_words(domain) do
    Map.update!(domain, :schemas, fn schemas ->
      Map.new(schemas, fn {name, schema} ->
        if Map.get(schema, :tenant_field) == false,
          do: {name, Map.delete(schema, :tenant_field)},
          else: {name, schema}
      end)
    end)
  end
end
