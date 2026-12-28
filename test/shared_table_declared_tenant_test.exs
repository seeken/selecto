defmodule Selecto.SharedTableDeclaredTenantTest do
  @moduledoc """
  A table that one part of a domain marks as shared by all tenants has no tenant column
  in another part: such a domain does not load.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.SharedTables

  defmodule Extension do
    @behaviour Selecto.Extension

    @impl true
    def merge_domain(domain, _opts),
      do: put_in(domain, [:schemas, :rates, :tenant_field], :tenant_id)
  end

  @marked "writes.scope.shared"
  @lines "writes.relationships.lines.domain"
  @tenant %{tenant: %{field: :tenant_id, required: true}}

  # {name, domain, the mark, the tenant column}
  defp refused do
    rates = %{rates: relation("rates", tenant: true)}
    plain = %{rates: relation("rates")}
    shared_lines = %{lines: domain(shared: true)}
    keys = [source_scope_key: :tenant_id, target_scope_key: :tenant_id]
    regions = %{regions: relation("regions", tenant: true)}

    [
      {"the source", domain(shared: true, tenant: true), @marked, "source.tenant_field"},
      {"the write scope", domain(shared: true, scope: @tenant), @marked, "writes.scope.tenant"},
      {"a schema", domain(shared: true, schemas: rates), @marked, "schemas.rates.tenant_field"},
      {"the second schema of a table",
       domain(shared: true, schemas: %{a: relation("rates"), b: relation("rates", tenant: true)}),
       @marked, "schemas.b.tenant_field"},
      {"a joined schema",
       domain(shared: true, schemas: rates, to: %{rates: to(:rates)}, joins: %{rates: %{}}),
       @marked, "schemas.rates.tenant_field"},
      {"a foreign key", domain(shared: true, key: %{relation: "rates", tenant_field: :tenant_id}),
       @marked, "writes.constraints.foreign_keys.parent_id.references.tenant_field"},
      {"the target of scope keys",
       domain(
         table: "orders",
         tenant: true,
         schemas: plain,
         to: %{rates: to(:rates, keys)},
         children: shared_lines
       ), "#{@lines}.#{@marked}", "source.associations.rates.target_scope_key"},
      {"the owner of scope keys",
       domain(shared: true, schemas: regions, to: %{region: to(:regions, keys)}), @marked,
       "source.associations.region.source_scope_key"},
      {"a bridge",
       domain(
         table: "orders",
         tenant: true,
         schemas: Map.merge(regions, plain),
         to: %{
           regions:
             to(:regions, [
               {:through,
                Map.new([
                  {:table, "rates"},
                  {:owner_key, :parent_id},
                  {:related_key, :id},
                  {:through_scope_key, :tenant_id} | keys
                ])},
               {:cardinality, :many}
             ])
         },
         children: shared_lines
       ), "#{@lines}.#{@marked}", "source.associations.regions.through.through_scope_key"},
      {"a nested domain", domain(shared: true, children: %{lines: domain(tenant: true)}), @marked,
       "#{@lines}.source.tenant_field"},
      {"the write scope of a nested domain",
       domain(shared: true, children: %{lines: domain(scope: @tenant)}), @marked,
       "#{@lines}.writes.scope.tenant"},
      {"a nested mark under the source", domain(tenant: true, children: shared_lines),
       "#{@lines}.#{@marked}", "source.tenant_field"},
      {"a nested mark under a schema",
       domain(table: "orders", tenant: true, schemas: rates, children: shared_lines),
       "#{@lines}.#{@marked}", "schemas.rates.tenant_field"},
      {"both in one nested domain",
       domain(
         table: "orders",
         tenant: true,
         children: %{lines: domain(shared: true, schemas: rates)}
       ), "#{@lines}.#{@marked}", "#{@lines}.schemas.rates.tenant_field"},
      {"two nested domains",
       domain(
         table: "orders",
         tenant: true,
         children: %{a: domain(tenant: true), b: domain(shared: true)}
       ), "writes.relationships.b.domain.#{@marked}",
       "writes.relationships.a.domain.source.tenant_field"},
      {"two levels down",
       domain(
         shared: true,
         children: %{
           lines: domain(table: "lines", tenant: true, children: %{lines: domain(tenant: true)})
         }
       ), @marked, "#{@lines}.#{@lines}.source.tenant_field"}
    ]
  end

  test "each place that declares the tenant column is refused, and named" do
    for {name, domain, mark, column} <- refused() do
      message =
        "#{mark} says that all tenants share the table rates, and #{column} declares its " <>
          "tenant column: remove one of them"

      assert {name, [message]} == {name, Enum.map(SharedTables.conflicts(domain), & &1.message)}

      for options <- [[], [validate: false]] do
        error =
          assert_raise Selecto.Error, fn ->
            Selecto.configure!(domain, nil, options)
          end

        assert Exception.message(error) =~ message
        assert error.code == :invalid_domain
      end

      assert {:error, %{type: :invalid_domain}} = Selecto.Domain.WriteContract.compile(domain)
    end
  end

  # The write settings of these name a column that a definition of the table lacks.
  @half_declared [
    "the write scope",
    "a nested domain",
    "the write scope of a nested domain",
    "two nested domains",
    "two levels down"
  ]

  test "without the mark each of them loads once every definition declares the column" do
    for {name, domain, _mark, _column} <- refused() do
      domain = unmark(domain)
      assert {name, []} == {name, SharedTables.conflicts(domain)}
      errors = Selecto.Domain.DeclaredTenants.errors(domain)
      assert {name, errors != []} == {name, name in @half_declared}
      domain = declare(domain)
      assert %Selecto{} = Selecto.configure!(domain, nil, validate: false)
      assert :ok = Selecto.DomainValidator.validate_domain(domain)
    end
  end

  test "a domain without the contradiction loads" do
    regions = %{regions: relation("regions", tenant: true)}
    countries = %{countries: relation("countries")}
    country = [source_scope_key: :label, target_scope_key: :label]

    for {name, domain} <- [
          plain: domain(shared: true, schemas: %{rates: relation("rates")}),
          another_table: domain(shared: true, schemas: regions),
          both_marked: domain(shared: true, children: %{lines: domain(shared: true)}),
          nested: domain(tenant: true, children: %{lines: domain(table: "lines", shared: true)}),
          foreign_key: domain(shared: true, key: %{relation: "rates", tenant_field: false}),
          no_tenant_keys:
            domain(shared: true, schemas: countries, to: %{country: to(:countries, country)})
        ] do
      assert {name, []} == {name, SharedTables.conflicts(domain)}
      assert %Selecto{} = Selecto.configure!(domain, nil)
      assert :ok = Selecto.DomainValidator.validate_domain(domain)
    end
  end

  test "a table is its name and its schema" do
    tenant = &put_in(relation("rates", tenant: true), [:source_schema], &1)
    marked = domain(shared: true)
    in_app = put_in(marked, [:source, :source_schema], "app")

    for {domain, schema, conflict?} <- [
          {in_app, "app", true},
          # A schema without one has the source's.
          {in_app, nil, true},
          {in_app, "other", false},
          # A name without one is that of the table in any schema.
          {marked, "app", true}
        ] do
      domain = put_in(domain, [:schemas], %{rates: tenant.(schema)})
      assert {schema, conflict?} == {schema, SharedTables.conflicts(domain) != []}
    end

    # A foreign key may name the table with or without its schema.
    for {name, conflict?} <- [{"rates", true}, {"app.rates", true}, {"other.rates", false}] do
      domain =
        put_in(
          domain(shared: true, key: %{relation: name, tenant_field: :tenant_id}),
          [:source, :source_schema],
          "app"
        )

      assert {name, conflict?} == {name, SharedTables.conflicts(domain) != []}
    end
  end

  test "string keys, JSON and an overlay are held to the same" do
    valid = domain(shared: true, schemas: %{rates: relation("rates")})

    v3_valid = %{
      "schema_version" => 3,
      "name" => "rates",
      "source" => %{
        "source_table" => "rates",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "tenant_id" => %{"type" => "integer"},
          "parent_id" => %{"type" => "integer"},
          "label" => %{"type" => "string", "write" => ["update"]}
        }
      },
      "schemas" => %{
        "rates" => %{
          "source_table" => "rates",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{
            "id" => %{"type" => "integer"},
            "tenant_id" => %{"type" => "integer"},
            "parent_id" => %{"type" => "integer"},
            "label" => %{"type" => "string"}
          }
        }
      },
      "writes" => %{"update" => %{}}
    }

    {:ok, document} = Selecto.Domain.contract_json(v3_valid)
    assert {:ok, _domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()

    conflicting = put_in(document, ["schemas", "rates", "rows"], %{"tenant" => "tenant_id"})
    assert {:error, error} = conflicting |> Jason.encode!() |> Selecto.Domain.load_json()
    assert Enum.any?(error.details.errors, &(&1.code == "rows_disagree"))

    assert {:error, diagnostics} =
             Selecto.Domain.compose(v3_valid, %{
               "schemas" => %{"rates" => %{"rows" => %{"tenant" => "tenant_id"}}}
             })

    assert diagnostics.errors != []

    for {base, overlay} <- [
          {valid, %{schemas: %{rates: %{tenant_field: :tenant_id}}}},
          {domain(schemas: %{rates: relation("rates", tenant: true)}),
           %{writes: %{scope: %{shared: true}}}}
        ] do
      merged = Selecto.Config.Overlay.merge(base, overlay)
      assert [%{relation: "rates"}] = SharedTables.conflicts(merged)
    end
  end

  test "a write authored beside its association is a nested domain" do
    association = Map.put(to(:lines), :write, %{domain: domain(tenant: true)})
    domain = domain(shared: true, to: %{lines: association})
    assert [%{tenant_path: path}] = SharedTables.conflicts(domain)
    assert path == [:source, :associations, :lines, :write, :domain, :source, :tenant_field]
  end

  test "an extension cannot add the tenant column" do
    domain = domain(shared: true, schemas: %{rates: relation("rates")})
    assert %Selecto{} = Selecto.configure!(domain, nil)

    assert_raise Selecto.Error, ~r/schemas.rates.tenant_field declares/, fn ->
      domain |> Map.put(:extensions, [Extension]) |> Selecto.configure!(nil, validate: false)
    end
  end

  test "scope keys of an association without a schema reach the nested domain's table" do
    keys = [source_scope_key: :tenant_id, target_scope_key: :tenant_id]

    domain =
      domain(
        table: "orders",
        tenant: true,
        to: %{lines: to(:lines, keys)},
        children: %{lines: domain(shared: true)}
      )

    assert [%{tenant_path: path}] = SharedTables.conflicts(domain)
    assert path == [:source, :associations, :lines, :target_scope_key]
  end

  # What the refusal prevents: the marked part gives the write no tenant condition.
  test "the marked part would write every tenant's rows" do
    marked = domain(shared: true, schemas: %{rates: relation("rates")})
    engine = marked |> Selecto.configure!(nil) |> Selecto.with_tenant(%{tenant_id: 7})

    operation =
      engine
      |> Selecto.write()
      |> SelectoUpdato.filter({"id", 2})
      |> SelectoUpdato.update(%{label: "x"})

    assert {:ok, bound, options} =
             SelectoUpdato.Executor.bind_engine_tenant(operation, engine, [])

    assert {:ok, command, _context} = SelectoUpdato.PortableCommand.compile(bound, options)
    refute inspect(command.predicate) =~ "tenant_id"
  end

  defp declare(%{source_table: "rates"} = relation),
    do: Map.put(relation, :tenant_field, :tenant_id)

  defp declare(%{} = map), do: Map.new(map, fn {key, value} -> {key, declare(value)} end)
  defp declare(value), do: value

  defp unmark(%{} = map),
    do: for({key, value} <- map, key != :shared, into: %{}, do: {key, unmark(value)})

  defp unmark(value), do: value

  defp relation(table, options \\ []) do
    columns = [id: :integer, tenant_id: :integer, parent_id: :integer, label: :string]

    %{
      source_table: table,
      primary_key: :id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: options[:to] || %{}
    }
    |> Map.merge(if options[:tenant], do: %{tenant_field: :tenant_id}, else: %{})
  end

  defp to(schema, options \\ []) do
    Map.merge(
      %{queryable: schema, field: schema, owner_key: :parent_id, related_key: :id},
      Map.new([{:cardinality, :one} | options])
    )
  end

  defp domain(options) do
    scope =
      Map.merge(options[:scope] || %{}, if(options[:shared], do: %{shared: true}, else: %{}))

    children =
      Map.new(options[:children] || %{}, fn {name, child} ->
        {name,
         %{
           writable: true,
           ownership: :composition,
           cardinality: :many,
           table: child.source.source_table,
           parent_key: :id,
           child_key: :parent_id,
           identity_fields: [:id],
           allowed_ops: [:insert, :update, :delete],
           domain: child
         }}
      end)

    keys =
      if key = options[:key],
        do: %{
          foreign_keys: %{parent_id: %{source: :input, references: Map.put(key, :field, :id)}}
        },
        else: %{}

    %{
      name: "Rates",
      source: relation(options[:table] || "rates", options),
      schemas: options[:schemas] || %{},
      joins: options[:joins] || %{},
      writes: %{
        operations: %{update: %{enabled: true}},
        fields: %{label: %{updatable: true}, parent_id: %{updatable: true}},
        scope: scope,
        constraints: keys,
        relationships: children
      }
    }
  end
end
