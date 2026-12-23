defmodule Selecto.PhysicalSchema.Plan do
  @moduledoc """
  A reviewable, deterministic plan that takes a database from one schema to
  another.

  The plan's JSON (`to_json/1`) is the canonical artifact. SQL and Ecto
  migrations are renderings of it:

    * `Selecto.PhysicalSchema.Renderer.Postgresql`
    * `Selecto.PhysicalSchema.Renderer.Sqlite`
    * `Selecto.PhysicalSchema.Renderer.Ecto`

  `plan_hash` covers everything else in the plan, and `validate/1` recomputes it,
  so an edited plan is refused rather than applied. Equal inputs give equal
  plans: there is no timestamp.
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Diff, Error, SkipScan}

  @dialects [:postgresql, :sqlite]

  @enforce_keys [
    :dialect,
    :actual_fingerprint,
    :desired_fingerprint,
    :classification,
    :transactional
  ]
  defstruct schema_version: 1,
            store_id: nil,
            dialect: nil,
            actual_fingerprint: nil,
            desired_fingerprint: nil,
            plan_hash: nil,
            classification: :noop,
            transactional: true,
            operations: [],
            external_findings: [],
            warnings: [],
            tables: [],
            identities: []

  @type classification :: :noop | :compatible | :review_required | :breaking
  @type t :: %__MODULE__{
          schema_version: 1,
          store_id: String.t() | nil,
          dialect: :postgresql | :sqlite,
          actual_fingerprint: String.t(),
          desired_fingerprint: String.t(),
          plan_hash: String.t() | nil,
          classification: classification(),
          transactional: boolean(),
          operations: [Diff.operation()],
          external_findings: [map()],
          warnings: [map()],
          tables: [%{schema: String.t(), table: String.t()}],
          identities: [map()]
        }

  # Reading a plan creates no atoms: these are the keys and atom values one has.
  @keys [
          :op,
          :key,
          :kind,
          :object,
          :name,
          :expected,
          :actual,
          :id,
          :column,
          :definition,
          :from,
          :to,
          :reason,
          :type,
          :nullable,
          :default,
          :max_length,
          :precision,
          :scale,
          :identity,
          :serial,
          :generated,
          :generated_expression,
          :schema,
          :table,
          :columns,
          :primary_key,
          :constraints,
          :constraint,
          :constraint_type,
          :unique,
          :check,
          :foreign_keys,
          :references,
          :on_delete,
          :on_update,
          :composite_tenant_fk,
          :expression,
          :index,
          :method,
          :predicate,
          :partial,
          :concurrently,
          :schema_version,
          :store_id,
          :dialect,
          :actual_fingerprint,
          :desired_fingerprint,
          :plan_hash,
          :classification,
          :transactional,
          :operations,
          :external_findings,
          :warnings,
          :tables,
          :identities,
          :covered_by,
          :skipped_columns,
          :min_pg_version,
          :message
        ]
        |> Map.new(&{Atom.to_string(&1), &1})

  @atom_values %{
    op: [
      :create_table,
      :drop_table,
      :rename_table,
      :add_column,
      :drop_column,
      :rename_column,
      :alter_column_type,
      :alter_column_nullability,
      :alter_column_default,
      :add_index,
      :drop_index,
      :add_constraint,
      :drop_constraint
    ],
    kind: [
      :missing_table,
      :missing_column,
      :extra_column,
      :type_mismatch,
      :nullability_mismatch,
      :default_mismatch,
      :length_mismatch,
      :missing_index,
      :index_mismatch,
      :extra_index,
      :missing_constraint,
      :constraint_mismatch,
      :extra_constraint,
      :expression_unverified,
      :skip_scan_redundant_index
    ],
    classification: [:noop, :compatible, :review_required, :breaking],
    dialect: @dialects,
    identity: [:always, :by_default]
  }

  @doc """
  Plans the change from `actual` to `desired`.

  Options:
    * `:dialect` (`:postgresql` or `:sqlite`; default: the actual schema's, else `:postgresql`)
    * `:pg_version` (integer major version, e.g. `18` or `19`; enables PG 18+ B-tree Skip Scan advisories)
    * `:deduplicate_skip_scan` (boolean; when `true` and `:pg_version >= 18`, elides redundant `:add_index` ops covered by a wider composite B-tree index)
  """
  @spec plan(PhysicalSchema.t(), PhysicalSchema.t(), keyword()) ::
          {:ok, t()} | {:error, Error.t()}
  def plan(%PhysicalSchema{} = desired, %PhysicalSchema{} = actual, opts \\ []) do
    dialect = opts[:dialect] || actual.dialect || :postgresql
    pg_version = opts[:pg_version]
    dedupe_skip_scan? = opts[:deduplicate_skip_scan] == true

    with :ok <- validate_dialect(dialect, actual.dialect),
         {:ok, diff} <- Diff.diff(desired, %{actual | dialect: dialect}) do
      skip_findings =
        if dialect == :postgresql and is_integer(pg_version) and pg_version >= 18 do
          SkipScan.analyze_schema(desired)
        else
          []
        end

      redundant_keys =
        if dedupe_skip_scan? do
          MapSet.new(skip_findings, &{&1.schema, &1.table, &1.name})
        else
          MapSet.new()
        end

      operations =
        diff.operations
        |> Enum.reject(fn
          %{op: :add_index, schema: s, table: t, index: %{name: name}} ->
            MapSet.member?(redundant_keys, {s, t, name})

          _ ->
            false
        end)
        |> Enum.map(&for_dialect(&1, dialect))

      plan = %__MODULE__{
        store_id: desired.store_id,
        dialect: dialect,
        actual_fingerprint: PhysicalSchema.canonical_fingerprint(actual),
        desired_fingerprint: PhysicalSchema.canonical_fingerprint(desired),
        classification: classify(operations),
        transactional: not Enum.any?(operations, &concurrent?/1),
        operations: operations,
        external_findings: diff.external_findings,
        warnings: diff.warnings ++ skip_findings,
        tables: scope(desired, actual),
        identities: identities(desired)
      }

      {:ok, %{plan | plan_hash: compute_hash(plan)}}
    end
  end

  @doc "Whether an operation builds its index outside a transaction."
  @spec concurrent?(map()) :: boolean()
  def concurrent?(%{op: :add_index, index: %{concurrently: true}}), do: true
  def concurrent?(_operation), do: false

  @doc "The operations of a class."
  @spec operations(t(), classification()) :: [Diff.operation()]
  def operations(%__MODULE__{operations: operations}, classification),
    do: Enum.filter(operations, &(&1.classification == classification))

  @doc "The plan as a plain map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = plan), do: Map.from_struct(plan)

  @doc "The plan as deterministic, indented JSON."
  @spec to_json(t()) :: String.t()
  def to_json(%__MODULE__{} = plan) do
    plan |> to_map() |> PhysicalSchema.canonical_json() |> Jason.Formatter.pretty_print()
  end

  @doc "Reads a plan's JSON and checks its hash."
  @spec from_json(String.t()) :: {:ok, t()} | {:error, Error.t()}
  def from_json(json) do
    with {:ok, map} when is_map(map) <- Jason.decode(json),
         {:ok, attrs} <- atomize(map),
         true <- complete?(attrs) do
      validate(struct(__MODULE__, attrs))
    else
      {:error, %Error{}} = error -> error
      _ -> Error.error(:invalid_plan, "not a schema plan")
    end
  end

  @doc "Checks a plan's version, dialect and hash."
  @spec validate(t()) :: {:ok, t()} | {:error, Error.t()}
  def validate(%__MODULE__{} = plan) do
    cond do
      plan.schema_version != 1 or plan.dialect not in @dialects ->
        Error.error(:invalid_plan, "unsupported plan version or dialect")

      plan.plan_hash != compute_hash(plan) ->
        Error.error(:plan_hash_mismatch, "the plan was changed after it was made")

      true ->
        {:ok, plan}
    end
  end

  defp compute_hash(plan), do: plan |> to_map() |> Map.delete(:plan_hash) |> PhysicalSchema.hash()

  defp validate_dialect(dialect, _actual) when dialect not in @dialects do
    Error.error(:unsupported_dialect, "a plan targets postgresql or sqlite", %{dialect: dialect})
  end

  defp validate_dialect(dialect, actual) when actual in [nil, dialect], do: :ok

  defp validate_dialect(dialect, actual) do
    Error.error(:dialect_mismatch, "the actual schema is of another dialect", %{
      dialect: dialect,
      actual: actual
    })
  end

  # SQLite has no concurrent index build.
  defp for_dialect(%{index: index} = operation, :sqlite),
    do: %{operation | index: %{index | concurrently: false}}

  defp for_dialect(operation, _dialect), do: operation

  defp classify([]), do: :noop

  defp classify(operations) do
    classes = Enum.map(operations, & &1.classification)
    Enum.find([:breaking, :review_required, :compatible], &(&1 in classes))
  end

  # What an apply reads again to check that the database has not moved.
  defp scope(desired, actual) do
    wanted =
      for table <- desired.tables,
          name <- [table.table, table.renamed_from],
          not is_nil(name),
          do: %{schema: table.schema, table: name}

    found = Enum.map(actual.tables, &Map.take(&1, [:schema, :table]))
    (wanted ++ found) |> Enum.uniq() |> Enum.sort_by(&{&1.schema, &1.table})
  end

  # Recorded by an apply, so that the next diff can match stable ids.
  defp identities(desired) do
    for table <- desired.tables, table.ownership == :managed do
      columns = for column <- table.columns, column.id, do: %{id: column.id, column: column.name}
      %{id: table.id, schema: table.schema, table: table.table, columns: columns}
    end
  end

  @doc false
  # Restores known keys and atom values, refusing any other key.
  def atomize(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {name, value}, {:ok, acc} ->
      with {:ok, key} <- Map.fetch(@keys, name),
           {:ok, value} <- atomize_value(key, value) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ ->
          {:halt, Error.error(:invalid_plan, "unknown plan member or value", %{member: name})}
      end
    end)
  end

  def atomize(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case atomize(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  def atomize(value), do: {:ok, value}

  defp atomize_value(key, value) when is_map_key(@atom_values, key) and is_binary(value) do
    case Enum.find(@atom_values[key], &(Atom.to_string(&1) == value)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp atomize_value(_key, value), do: atomize(value)

  defp complete?(attrs) do
    Enum.all?([:plan_hash | @enforce_keys], &is_map_key(attrs, &1)) and
      Enum.all?([:operations, :tables, :identities], &is_list(attrs[&1])) and
      Enum.all?(attrs.operations, &(is_map(&1) and is_map_key(&1, :op)))
  end
end
