defmodule Selecto.PhysicalSchema.Renderer.Postgresql do
  @moduledoc """
  Renders a `Selecto.PhysicalSchema.Plan` as PostgreSQL DDL.

  Every name is quoted and every table schema-qualified. Defaults, predicates and
  check expressions are written as the manifest declares them.
  """

  import Selecto.PhysicalSchema.Renderer.SQL, only: [constraint_name: 1, names: 1, quote_name: 1]

  alias Selecto.PhysicalSchema.{Error, Plan}
  alias Selecto.PhysicalSchema.Renderer.SQL

  @types %{
    "smallint" => "smallint",
    "integer" => "integer",
    "bigint" => "bigint",
    "float" => "double precision",
    "text" => "text",
    "boolean" => "boolean",
    "date" => "date",
    "time" => "time without time zone",
    "naive_datetime" => "timestamp without time zone",
    "utc_datetime" => "timestamp with time zone",
    "uuid" => "uuid",
    "json" => "jsonb",
    "binary" => "bytea"
  }

  @doc "The plan's statements, in order."
  @spec render(Plan.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def render(%Plan{operations: operations}), do: SQL.render(operations, &render_operation/1)

  @doc "The plan as one SQL script."
  @spec to_sql(Plan.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def to_sql(%Plan{} = plan) do
    with {:ok, statements} <- render(plan), do: {:ok, SQL.script(statements)}
  end

  @doc "The native type of a column, with its length or precision."
  @spec native_type(map()) :: {:ok, String.t()} | {:error, Error.t()}
  def native_type(%{type: "array:" <> inner}) do
    with {:ok, type} <- native_type(%{type: inner, max_length: nil, precision: nil, scale: nil}),
         do: {:ok, type <> "[]"}
  end

  def native_type(%{type: "string", max_length: nil}), do: {:ok, "text"}
  def native_type(%{type: "string", max_length: n}), do: {:ok, "character varying(#{n})"}
  def native_type(%{type: "decimal", precision: nil}), do: {:ok, "numeric"}
  def native_type(%{type: "decimal", precision: p, scale: nil}), do: {:ok, "numeric(#{p})"}
  def native_type(%{type: "decimal", precision: p, scale: s}), do: {:ok, "numeric(#{p}, #{s})"}

  def native_type(%{type: type}) do
    case Map.fetch(@types, type) do
      {:ok, native} ->
        {:ok, native}

      :error ->
        Error.error(:unsupported_storage_type, "no PostgreSQL type is known", %{type: type})
    end
  end

  @doc "Renders one operation."
  @spec render_operation(map()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def render_operation(%{op: :create_table} = operation) do
    with {:ok, columns} <- SQL.render(operation.columns, &column/1) do
      %{unique: unique, check: check, foreign_keys: foreign_keys} = operation.constraints

      constraints =
        [%{name: nil, columns: operation.primary_key}]
        |> Enum.map(&constraint("primary_key", &1))
        |> Kernel.++(Enum.map(unique, &constraint("unique", &1)))
        |> Kernel.++(Enum.map(check, &constraint("check", &1)))
        |> Kernel.++(Enum.map(foreign_keys, &constraint("foreign_key", &1)))

      body = Enum.map_join(columns ++ constraints, ",\n", &("  " <> &1))
      {:ok, ["CREATE TABLE #{table(operation)} (\n#{body}\n)"]}
    end
  end

  def render_operation(%{op: :drop_table} = operation),
    do: {:ok, ["DROP TABLE #{table(operation)}"]}

  def render_operation(%{op: :rename_table, schema: schema, from: from, to: to}),
    do: alter(%{schema: schema, table: from}, "RENAME TO #{quote_name(to)}")

  def render_operation(%{op: :rename_column, from: from, to: to} = operation),
    do: alter(operation, "RENAME COLUMN #{quote_name(from)} TO #{quote_name(to)}")

  def render_operation(%{op: :add_column, definition: definition} = operation) do
    with {:ok, [column]} <- column(definition), do: alter(operation, "ADD COLUMN #{column}")
  end

  def render_operation(%{op: :drop_column, column: column} = operation),
    do: alter(operation, "DROP COLUMN #{quote_name(column)}")

  def render_operation(%{op: :alter_column_type, to: definition} = operation) do
    with {:ok, type} <- native_type(definition) do
      name = quote_name(operation.column)
      alter(operation, "ALTER COLUMN #{name} TYPE #{type} USING CAST(#{name} AS #{type})")
    end
  end

  def render_operation(%{op: :alter_column_nullability, to: %{nullable: nullable}} = operation) do
    action = if nullable, do: "DROP NOT NULL", else: "SET NOT NULL"
    alter(operation, "ALTER COLUMN #{quote_name(operation.column)} #{action}")
  end

  def render_operation(%{op: :alter_column_default, from: from, to: to} = operation) do
    if from.generated != to.generated do
      Error.error(
        :unsupported_operation,
        "a stored generated column cannot be changed in place; add a new column instead",
        %{key: operation.key}
      )
    else
      {:ok,
       for action <- default_actions(from, to) do
         "ALTER TABLE #{table(operation)} ALTER COLUMN #{quote_name(operation.column)} #{action}"
       end}
    end
  end

  def render_operation(%{op: :add_constraint} = operation),
    do: alter(operation, "ADD #{constraint(operation.constraint_type, operation.constraint)}")

  def render_operation(%{op: :drop_constraint, constraint: %{name: name}} = operation)
      when is_binary(name),
      do: alter(operation, "DROP CONSTRAINT #{quote_name(name)}")

  def render_operation(%{op: :add_index, index: index} = operation) do
    unique = if index.unique, do: "UNIQUE ", else: ""
    concurrently = if Plan.concurrent?(operation), do: "CONCURRENTLY ", else: ""
    where = if index.predicate, do: " WHERE #{index.predicate}", else: ""

    {:ok,
     [
       "CREATE #{unique}INDEX #{concurrently}#{quote_name(index.name)} ON #{table(operation)} " <>
         "USING #{quote_name(index.method)} (#{names(index.columns)})#{where}"
     ]}
  end

  def render_operation(%{op: :drop_index, schema: schema, index: index}),
    do: {:ok, ["DROP INDEX #{quote_name(schema)}.#{quote_name(index.name)}"]}

  def render_operation(operation) do
    Error.error(:unsupported_operation, "PostgreSQL cannot render the operation", %{
      key: Map.get(operation, :key)
    })
  end

  defp alter(table, action), do: {:ok, ["ALTER TABLE #{table(table)} #{action}"]}

  defp table(%{schema: schema, table: table}), do: "#{quote_name(schema)}.#{quote_name(table)}"

  defp column(definition) do
    with {:ok, type} <- native_type(definition) do
      value =
        cond do
          definition.generated ->
            " GENERATED ALWAYS AS (#{definition.generated_expression}) STORED"

          definition.identity ->
            " " <> generated_identity(definition.identity)

          definition.default ->
            " DEFAULT #{definition.default}"

          true ->
            ""
        end

      null = if definition.nullable, do: "", else: " NOT NULL"
      {:ok, ["#{quote_name(definition.name)} #{type}#{value}#{null}"]}
    end
  end

  defp generated_identity(:always), do: "GENERATED ALWAYS AS IDENTITY"
  defp generated_identity(:by_default), do: "GENERATED BY DEFAULT AS IDENTITY"

  # A serial column's identity is a default that reads a sequence.
  defp default_actions(%{serial: true} = from, to),
    do: ["DROP DEFAULT" | default_actions(%{from | serial: false, identity: nil}, to)]

  defp default_actions(%{identity: nil} = from, %{identity: identity})
       when not is_nil(identity) do
    drop = if from.default, do: ["DROP DEFAULT"], else: []
    drop ++ ["ADD " <> generated_identity(identity)]
  end

  defp default_actions(%{identity: same}, %{identity: same, default: nil}), do: ["DROP DEFAULT"]
  defp default_actions(%{identity: nil}, to), do: ["SET DEFAULT #{to.default}"]

  defp default_actions(_from, %{identity: nil} = to) do
    set = if to.default, do: ["SET DEFAULT #{to.default}"], else: []
    ["DROP IDENTITY" | set]
  end

  defp default_actions(_from, %{identity: :always}), do: ["SET GENERATED ALWAYS"]
  defp default_actions(_from, _to), do: ["SET GENERATED BY DEFAULT"]

  defp constraint("primary_key", constraint),
    do: "#{constraint_name(constraint.name)}PRIMARY KEY (#{names(constraint.columns)})"

  defp constraint("unique", constraint),
    do: "#{constraint_name(constraint.name)}UNIQUE (#{names(constraint.columns)})"

  defp constraint("check", constraint),
    do: "#{constraint_name(constraint.name)}CHECK (#{constraint.expression})"

  defp constraint("foreign_key", %{references: target} = constraint) do
    "#{constraint_name(constraint.name)}FOREIGN KEY (#{names(constraint.columns)}) " <>
      SQL.references(constraint, table(target))
  end
end
