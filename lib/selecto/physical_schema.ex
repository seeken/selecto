defmodule Selecto.PhysicalSchema do
  @moduledoc """
  The portable form of a physical database schema.

  A manifest (`Selecto.PhysicalSchema.Manifest`) and a live database
  (`Selecto.PhysicalSchema.Introspection`) both compile to this struct, so the
  two can be compared (`Selecto.PhysicalSchema.Verify`), diffed
  (`Selecto.PhysicalSchema.Diff`), planned (`Selecto.PhysicalSchema.Plan`) and
  applied (`Selecto.PhysicalSchema.Apply`).

  ## Tables

  Tables are plain maps, sorted by schema and name:

    * `:id` - stable id (the manifest entity id; `nil` for an introspected table
      unless an apply ledger supplied it)
    * `:schema`, `:table`
    * `:ownership` - `:managed` (planned and applied), `:external` or `:host`
      (verified only)
    * `:ownership_key` - the tenant column, or `nil`
    * `:renamed_from` - an explicit previous name
    * `:columns` - see `column/1`
    * `:primary_key` - column names in key order
    * `:constraints` - `%{unique: [], check: [], foreign_keys: []}`
    * `:indexes` - see `index/1`

  Types use the Selecto column vocabulary as strings (`"integer"`, `"string"`,
  `"utc_datetime"`, ...). Defaults, predicates and check expressions are SQL text.

  SQLite's `main` schema is represented as `public`, so one manifest describes
  both databases.
  """

  alias Selecto.PhysicalSchema.Expression

  @default_schema "public"

  @type ownership :: :managed | :external | :host
  @type column :: %{required(:name) => String.t(), optional(atom()) => term()}
  @type table :: %{required(:table) => String.t(), optional(atom()) => term()}
  @type t :: %__MODULE__{
          schema_version: 1,
          store_id: String.t() | nil,
          dialect: :postgresql | :sqlite | nil,
          tables: [table()],
          bindings: [map()]
        }

  # `bindings` lists the domain fields that read each physical column. It is
  # what lets a diff refuse to drop a column a domain still needs.
  defstruct schema_version: 1, store_id: nil, dialect: nil, tables: [], bindings: []

  @column_defaults %{
    id: nil,
    concept: nil,
    members: [],
    type: "string",
    nullable: true,
    default: nil,
    max_length: nil,
    precision: nil,
    scale: nil,
    identity: nil,
    serial: false,
    generated: false,
    generated_expression: nil,
    renamed_from: nil
  }

  @table_defaults %{
    id: nil,
    schema: @default_schema,
    ownership: :managed,
    ownership_key: nil,
    renamed_from: nil,
    columns: [],
    primary_key: [],
    primary_key_name: nil,
    constraints: %{},
    indexes: []
  }

  @index_defaults %{
    unique: false,
    method: "btree",
    predicate: nil,
    partial: false,
    concurrently: false
  }

  @doc "The schema a table belongs to when none is declared."
  @spec default_schema() :: String.t()
  def default_schema, do: @default_schema

  @doc "Builds a schema from atom-keyed attributes, filling defaults and sorting tables."
  @spec new(map() | keyword()) :: t()
  def new(attrs) do
    attrs = Map.new(attrs)
    tables = attrs |> Map.get(:tables, []) |> Enum.map(&table/1) |> sort_tables()

    %__MODULE__{
      store_id: Map.get(attrs, :store_id),
      dialect: Map.get(attrs, :dialect),
      tables: tables,
      bindings: Map.get(attrs, :bindings, [])
    }
  end

  @doc """
  Writes a schema manifest from domains. See
  `Selecto.PhysicalSchema.Manifest.synthesize/2`.
  """
  @spec synthesize(map() | list(), keyword() | map()) ::
          {:ok, map()} | {:error, Selecto.PhysicalSchema.Error.t()}
  defdelegate synthesize(domains, opts \\ []), to: Selecto.PhysicalSchema.Manifest

  @doc "Fills a table's defaults."
  @spec table(map()) :: table()
  def table(attrs) do
    table = Map.merge(@table_defaults, attrs)
    constraints = table.constraints

    %{
      table
      | columns: Enum.map(table.columns, &column/1),
        indexes: Enum.map(table.indexes, &index/1),
        constraints: %{
          unique: Map.get(constraints, :unique, []),
          check: Map.get(constraints, :check, []),
          foreign_keys: constraints |> Map.get(:foreign_keys, []) |> Enum.map(&foreign_key/1)
        }
    }
  end

  @doc "Fills a column's defaults."
  @spec column(map()) :: column()
  def column(attrs), do: Map.merge(@column_defaults, attrs)

  @doc "Fills an index's defaults."
  @spec index(map()) :: map()
  def index(attrs) do
    index = Map.merge(@index_defaults, attrs)
    %{index | partial: index.partial or not is_nil(index.predicate)}
  end

  @doc "Fills a foreign key's defaults."
  @spec foreign_key(map()) :: map()
  def foreign_key(attrs) do
    Map.merge(
      %{name: nil, on_delete: "no_action", on_update: "no_action", composite_tenant_fk: false},
      attrs
    )
  end

  @doc "Sorts tables by schema and name."
  @spec sort_tables([table()]) :: [table()]
  def sort_tables(tables), do: Enum.sort_by(tables, &{&1.schema, &1.table})

  @doc "Finds a table by schema and name."
  @spec fetch_table(t(), String.t(), String.t()) :: table() | nil
  def fetch_table(%__MODULE__{tables: tables}, schema, table) do
    Enum.find(tables, &(&1.schema == schema and &1.table == table))
  end

  @doc """
  SHA-256 over canonical sorted JSON of the physical facts.

  Labels, descriptions, concepts, domain members, stable ids, `renamed_from`,
  ownership and the build hint `concurrently` are not physical facts, so editing
  them leaves the fingerprint unchanged. Column order is not a fact either.
  """
  @spec canonical_fingerprint(t()) :: String.t()
  def canonical_fingerprint(%__MODULE__{} = schema) do
    hash(%{
      schema_version: schema.schema_version,
      tables: schema.tables |> sort_tables() |> Enum.map(&physical_table/1)
    })
  end

  @doc "The `sha256:` hash of a term's canonical JSON."
  @spec hash(term()) :: String.t()
  def hash(term) do
    digest = :crypto.hash(:sha256, canonical_json(term))
    "sha256:" <> Base.encode16(digest, case: :lower)
  end

  @doc "JSON with object keys sorted at every depth."
  @spec canonical_json(term()) :: String.t()
  def canonical_json(%_{} = struct), do: struct |> Map.from_struct() |> canonical_json()

  def canonical_json(map) when is_map(map) do
    members =
      map
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, value} ->
        Jason.encode!(key) <> ":" <> canonical_json(value)
      end)

    "{" <> members <> "}"
  end

  def canonical_json(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical_json/1) <> "]"

  def canonical_json(value), do: Jason.encode!(value)

  defp physical_table(table) do
    %{
      schema: table.schema,
      table: table.table,
      columns: table.columns |> Enum.map(&physical_column/1) |> Enum.sort_by(& &1.name),
      primary_key: table.primary_key,
      unique: sorted(table.constraints.unique, &Map.take(&1, [:name, :columns])),
      check:
        sorted(table.constraints.check, fn check ->
          %{name: check.name, expression: Expression.normalize(check.expression)}
        end),
      foreign_keys:
        sorted(
          table.constraints.foreign_keys,
          &Map.take(&1, [:name, :columns, :references, :on_delete, :on_update])
        ),
      indexes:
        sorted(table.indexes, fn index ->
          index
          |> Map.take([:name, :columns, :unique, :method, :partial])
          |> Map.put(:predicate, Expression.normalize(index.predicate))
        end)
    }
  end

  defp physical_column(column) do
    column
    |> Map.take([
      :name,
      :type,
      :nullable,
      :max_length,
      :precision,
      :scale,
      :identity,
      :generated
    ])
    |> Map.put(:default, Expression.normalize_default(column.default, column.type))
    |> Map.put(:generated_expression, Expression.normalize(column.generated_expression))
  end

  defp sorted(items, mapper), do: items |> Enum.map(mapper) |> Enum.sort_by(&canonical_json/1)
end
