defmodule Selecto.PhysicalSchemaFixtures do
  @moduledoc false

  # A two-table, tenant-scoped shop: its manifest, its domains, and what each
  # adapter's `introspect_table/3` returns once the manifest is in place.

  alias Selecto.PhysicalSchema

  def manifest do
    %{
      "format" => "selecto-schema/v1",
      "store" => %{"id" => "shop"},
      "domains" => [%{"id" => "customers"}, %{"id" => "orders"}],
      "entities" => [
        %{
          "id" => "customers",
          "table" => "customers",
          "ownership_key" => "tenant_id",
          "primary_key" => "id",
          "fields" => [key("customers"), tenant("customers")]
        },
        %{
          "id" => "orders",
          "table" => "orders",
          "ownership" => "managed",
          "ownership_key" => "tenant_id",
          "primary_key" => "id",
          "fields" => [
            key("orders"),
            tenant("orders"),
            %{
              "concept" => "customer_id",
              "column" => "customer_id",
              "members" => ["orders.customer_id"],
              "nullable" => false,
              "references" => %{"entity" => "customers", "on_delete" => "restrict"}
            },
            %{
              "concept" => "status",
              "column" => "status",
              "members" => ["orders.status"],
              "nullable" => false,
              "default" => "draft",
              "length" => 20
            }
          ],
          "constraints" => %{
            "check" => [%{"name" => "orders_status_check", "expression" => "status <> ''"}]
          },
          "indexes" => [%{"columns" => ["status"]}]
        }
      ]
    }
  end

  def domains do
    %{
      "customers" => domain("customers", id: :integer, tenant_id: :string),
      "orders" =>
        domain("orders",
          id: :integer,
          tenant_id: :string,
          customer_id: :integer,
          status: :string
        )
    }
  end

  def domain(table, fields) do
    %{
      name: "A label",
      source: %{
        source_table: table,
        primary_key: :id,
        fields: Keyword.keys(fields),
        columns: Map.new(fields, fn {name, type} -> {name, %{type: type}} end)
      }
    }
  end

  @doc """
  Orders that join to items, which have a domain of their own, and to
  categories, which do not.
  """
  def star_domains do
    orders =
      domain("orders",
        id: :integer,
        tenant_id: :string,
        item_id: :integer,
        category_id: :integer
      )

    items =
      domain("items",
        id: :integer,
        tenant_id: :string,
        name: :string,
        sku: :string,
        weight: :decimal
      )

    %{
      "orders" =>
        orders
        |> put_in([:source, :tenant_field], :tenant_id)
        |> put_in([:source, :associations], %{
          item: %{queryable: :item, owner_key: :item_id, related_key: :id},
          category: %{queryable: :category, owner_key: :category_id, related_key: :id}
        })
        |> Map.put(:schemas, %{
          item: relation("items", id: :integer, name: :string),
          category: relation("categories", id: :integer, label: :string)
        }),
      "items" => put_in(items, [:source, :tenant_field], :tenant_id)
    }
  end

  @doc "A joined schema, which declares no primary key."
  def relation(table, fields) do
    %{
      source_table: table,
      fields: Keyword.keys(fields),
      columns: Map.new(fields, fn {name, type} -> {name, %{type: type}} end)
    }
  end

  @doc "Changes a field of the orders entity."
  def put_field(manifest, concept, changes) do
    path = ["entities", Access.at(1), "fields", Access.filter(&(&1["concept"] == concept))]
    update_in(manifest, path, &Map.merge(&1, changes))
  end

  @doc "Changes the orders entity."
  def put_orders(manifest, changes),
    do: update_in(manifest, ["entities", Access.at(1)], &Map.merge(&1, changes))

  def desired(manifest \\ manifest()) do
    {:ok, schema} = PhysicalSchema.Manifest.compile(manifest, domains())
    schema
  end

  def postgresql_tables do
    %{
      "customers" => %{
        table_name: "customers",
        schema: "public",
        source: :postgresql,
        primary_key: :id,
        fields: [:id, :tenant_id],
        field_types: %{id: :integer, tenant_id: :string},
        columns: %{
          id: pg_column(:integer, precision: 32, scale: 0, identity: :by_default),
          tenant_id: pg_column(:text)
        },
        primary_key_constraint: %{name: "customers_pkey", columns: [:id]},
        unique_constraints: [%{name: "customers_tenant_id_id_key", columns: [:tenant_id, :id]}],
        check_constraints: [],
        foreign_keys: [],
        indexes: [pg_index("customers_pkey", ["id"], unique: true, constraint: true)]
      },
      "orders" => %{
        table_name: "orders",
        schema: "public",
        source: :postgresql,
        primary_key: :id,
        fields: [:id, :tenant_id, :customer_id, :status],
        field_types: %{id: :integer, tenant_id: :string, customer_id: :integer, status: :string},
        columns: %{
          id: pg_column(:integer, precision: 32, scale: 0, identity: :by_default),
          tenant_id: pg_column(:text),
          customer_id: pg_column(:integer, precision: 32, scale: 0),
          status: pg_column(:string, max_length: 20, default: "'draft'::character varying")
        },
        primary_key_constraint: %{name: "orders_pkey", columns: [:id]},
        unique_constraints: [],
        check_constraints: [
          %{name: "orders_status_check", expression: "((status)::text <> ''::text)"}
        ],
        foreign_keys: [
          pg_reference(:tenant_id, :tenant_id),
          pg_reference(:customer_id, :id)
        ],
        indexes: [
          pg_index("orders_pkey", ["id"], unique: true, constraint: true),
          pg_index("orders_status_index", ["status"])
        ]
      }
    }
  end

  defp key(domain) do
    %{
      "concept" => "id",
      "column" => "id",
      "members" => ["#{domain}.id"],
      "nullable" => false,
      "primary_key" => true,
      "generated" => true
    }
  end

  defp tenant(domain) do
    %{
      "concept" => "tenant_id",
      "column" => "tenant_id",
      "members" => ["#{domain}.tenant_id"],
      "nullable" => false
    }
  end

  defp pg_column(type, facts \\ []) do
    Map.merge(
      %{
        type: type,
        physical_type: type,
        nullable: false,
        default: nil,
        max_length: nil,
        precision: nil,
        scale: nil,
        identity: nil,
        generated: false,
        generated_expression: nil
      },
      Map.new(facts)
    )
  end

  defp pg_index(name, columns, facts \\ []) do
    Map.merge(
      %{
        name: name,
        columns: columns,
        unique: false,
        method: "btree",
        predicate: nil,
        valid: true,
        constraint: false
      },
      Map.new(facts)
    )
  end

  defp pg_reference(column, foreign_column) do
    %{
      constraint_name: "orders_tenant_id_customer_id_fkey",
      column_name: column,
      foreign_table_schema: "public",
      foreign_table_name: "customers",
      foreign_column_name: foreign_column,
      on_delete: :restrict,
      on_update: :no_action
    }
  end
end

defmodule Selecto.PhysicalSchemaFakeAdapter do
  @moduledoc false

  # A PostgreSQL stand-in over an Agent: it serves fixed table metadata, records
  # each statement, and keeps the ledger rows an apply inserts.

  def start(tables) do
    Agent.start_link(fn -> %{tables: tables, ledger: [], log: [], fail_on: nil} end)
  end

  def update(connection, fun), do: Agent.update(connection, fun)
  def log(connection), do: Agent.get(connection, &Enum.reverse(&1.log))
  def ledger(connection), do: Agent.get(connection, & &1.ledger)

  def name, do: :postgresql
  def placeholder(index), do: ["$", Integer.to_string(index)]

  def list_tables(connection, schema: "public") do
    state = Agent.get(connection, & &1)
    ledger = if state.ledger == [], do: [], else: ["_selecto_schema"]
    {:ok, Map.keys(state.tables) ++ ledger}
  end

  def introspect_table(connection, table, _opts),
    do: {:ok, Agent.get(connection, &Map.fetch!(&1.tables, table))}

  def execute(connection, statement, params, _opts) do
    Agent.update(connection, &%{&1 | log: [statement | &1.log]})
    fail_on = Agent.get(connection, & &1.fail_on)

    cond do
      fail_on && statement =~ fail_on ->
        {:error, :refused}

      String.starts_with?(statement, "INSERT INTO") ->
        Agent.update(connection, &%{&1 | ledger: [params | &1.ledger]})
        {:ok, %{rows: [], columns: []}}

      String.starts_with?(statement, "SELECT \"manifest_fingerprint\"") ->
        {:ok, %{rows: connection |> ledger() |> Enum.take(1), columns: []}}

      true ->
        {:ok, %{rows: [], columns: []}}
    end
  end

  def transaction(connection, fun, _opts) do
    Agent.update(connection, &%{&1 | log: ["BEGIN" | &1.log]})
    result = fun.(connection)
    Agent.update(connection, &%{&1 | log: ["COMMIT" | &1.log]})
    {:ok, result}
  catch
    {:rollback, reason} ->
      Agent.update(connection, &%{&1 | log: ["ROLLBACK" | &1.log]})
      {:error, reason}
  end

  def rollback(_connection, reason), do: throw({:rollback, reason})
end
