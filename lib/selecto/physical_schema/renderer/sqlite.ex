defmodule Selecto.PhysicalSchema.Renderer.Sqlite do
  @moduledoc """
  Renders the compatible-only SQLite profile of a `Selecto.PhysicalSchema.Plan`.

  SQLite can add a table, a column or an index to an existing database, but
  changes most other things only by rebuilding the table. Rather than rebuild
  one, this renderer refuses the plan with `:resnapshot_required`: take a new
  database from a snapshot instead.

  Storage types are the domain store's: whole numbers and booleans are
  `INTEGER`, decimals and floats `REAL`, and text, temporal, uuid and json values
  `TEXT`.
  """

  import Selecto.PhysicalSchema.Renderer.SQL, only: [constraint_name: 1, names: 1, quote_name: 1]

  alias Selecto.PhysicalSchema.{Error, Expression, Plan, Type}
  alias Selecto.PhysicalSchema.Renderer.SQL

  @doc "The plan's statements, or the first operation the profile refuses."
  @spec render(Plan.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def render(%Plan{operations: operations}), do: SQL.render(operations, &render_operation/1)

  @doc "The plan as one SQL script."
  @spec to_sql(Plan.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def to_sql(%Plan{} = plan) do
    with {:ok, statements} <- render(plan), do: {:ok, SQL.script(statements)}
  end

  @doc "Renders one operation."
  @spec render_operation(map()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def render_operation(%{op: :create_table, classification: :compatible} = operation) do
    identity = identity_key(operation)

    with {:ok, columns} <- SQL.render(operation.columns, &column(&1, identity)) do
      %{unique: unique, check: check, foreign_keys: foreign_keys} = operation.constraints

      primary_key =
        if identity, do: [], else: ["PRIMARY KEY (#{names(operation.primary_key)})"]

      constraints =
        primary_key ++
          Enum.map(unique, &"#{constraint_name(&1.name)}UNIQUE (#{names(&1.columns)})") ++
          Enum.map(check, &"#{constraint_name(&1.name)}CHECK (#{&1.expression})") ++
          Enum.map(foreign_keys, &foreign_key/1)

      body = Enum.map_join(columns ++ constraints, ",\n", &("  " <> &1))
      {:ok, ["CREATE TABLE #{qualified(operation, operation.table)} (\n#{body}\n)"]}
    end
  end

  def render_operation(%{op: :add_column, classification: :compatible} = operation) do
    definition = operation.definition

    if constant?(definition.default) do
      with {:ok, [column]} <- column(definition, nil) do
        {:ok, ["ALTER TABLE #{qualified(operation, operation.table)} ADD COLUMN #{column}"]}
      end
    else
      refuse(operation, "SQLite adds a column only with a constant default")
    end
  end

  def render_operation(%{op: :add_index, classification: :compatible} = operation) do
    index = operation.index
    unique = if index.unique, do: "UNIQUE ", else: ""
    where = if index.predicate, do: " WHERE #{index.predicate}", else: ""

    {:ok,
     [
       "CREATE #{unique}INDEX #{qualified(operation, index.name)} " <>
         "ON #{quote_name(operation.table)} (#{names(index.columns)})#{where}"
     ]}
  end

  def render_operation(operation),
    do: refuse(operation, "SQLite plans support only compatible additions")

  defp refuse(operation, message) do
    Error.error(:resnapshot_required, message, %{
      key: operation.key,
      op: operation.op,
      classification: operation.classification
    })
  end

  defp qualified(%{schema: schema}, name) when schema in ["public", "main"], do: quote_name(name)
  defp qualified(%{schema: schema}, name), do: "#{quote_name(schema)}.#{quote_name(name)}"

  # Only an inline INTEGER PRIMARY KEY generates its own values.
  defp identity_key(%{primary_key: [key], columns: columns}) do
    if Enum.any?(columns, &(&1.name == key and not is_nil(&1.identity))), do: key
  end

  defp identity_key(_operation), do: nil

  defp column(%{name: name}, name),
    do: {:ok, ["#{quote_name(name)} INTEGER PRIMARY KEY AUTOINCREMENT"]}

  defp column(definition, _identity) do
    case Type.sqlite(definition.type) do
      nil ->
        Error.error(:unsupported_storage_type, "no SQLite storage type is known", %{
          type: definition.type
        })

      type ->
        null = if definition.nullable, do: "", else: " NOT NULL"
        {:ok, ["#{quote_name(definition.name)} #{type}#{value(definition)}#{null}"]}
    end
  end

  defp value(%{generated: true, generated_expression: sql}),
    do: " GENERATED ALWAYS AS (#{sql}) STORED"

  defp value(%{default: nil}), do: ""

  defp value(%{default: default, type: type}) do
    case Expression.normalize_default(default, type) do
      "now()" -> " DEFAULT CURRENT_TIMESTAMP"
      "true" -> " DEFAULT 1"
      "false" -> " DEFAULT 0"
      _other -> if constant?(default), do: " DEFAULT #{default}", else: " DEFAULT (#{default})"
    end
  end

  defp constant?(nil), do: true

  defp constant?(default),
    do: default =~ ~r/\A(?:'(?:[^']|'')*'|[+-]?\d+(?:\.\d+)?(?:e[+-]?\d+)?|true|false|null)\z/i

  # SQLite resolves a reference within the table's own database.
  defp foreign_key(%{references: target} = key) do
    "#{constraint_name(key.name)}FOREIGN KEY (#{names(key.columns)}) " <>
      SQL.references(key, quote_name(target.table))
  end
end
