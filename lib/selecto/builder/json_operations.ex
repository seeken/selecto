defmodule Selecto.Builder.JsonOperations do
  @moduledoc """
  Compiles validated portable JSON intent through the configured dialect.

  Core owns the finite operation vocabulary and alias composition. Database
  adapters own native JSON functions, operators, paths, casts, and feature
  support.
  """

  alias Selecto.AdapterSupport
  alias Selecto.Advanced.JsonOperations, as: JsonIntent
  alias Selecto.Advanced.JsonOperations.Spec
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.TypedOperator
  alias Selecto.Dialect.Json.Operation
  alias Selecto.DialectSupport
  alias Selecto.Error

  @doc "Generate SQL for a JSON operation in a SELECT clause."
  def build_json_select(%Spec{} = spec, opts \\ []) do
    build(spec, :select, opts)
  end

  @doc "Generate SQL for a JSON operation in a WHERE clause."
  def build_json_filter(%Spec{} = spec, opts \\ []) do
    build(spec, :filter, opts)
  end

  @doc "Generate SQL for a JSON operation in an ORDER BY clause."
  def build_json_order(%Spec{} = spec, opts \\ []) do
    build(spec, :order, opts)
  end

  @doc "Generate SQL for multiple JSON SELECT operations."
  def build_json_operations(specs, opts \\ []) when is_list(specs) do
    sql_parts = specs |> Enum.map(&build_json_select(&1, opts)) |> Enum.intersperse(", ")
    {sql_parts, []}
  end

  defp build(%Spec{validated: false}, _clause, _opts) do
    raise ArgumentError, "JSON operation specification must be validated before SQL generation"
  end

  defp build(%Spec{} = spec, clause, opts) do
    adapter = Keyword.fetch!(opts, :adapter)
    # A dialect writes `*_sql` options as given; a spec's options cannot set them.
    :ok = Selecto.QueryValidator.refuse_sql_text_options!(spec.options)
    validate_spec!(spec)
    validate_clause!(spec, clause)
    {column, table_alias, type} = resolve_column(spec.column, opts)

    fragment = %Operation{
      operation: spec.operation,
      clause: clause,
      column: column,
      path: spec.path,
      value: spec.value,
      key_field: spec.key_field,
      value_field: spec.value_field,
      table_alias: table_alias,
      # A dialect that holds JSON as text aggregates the value, not its text.
      options: (spec.options || %{}) |> json_options(type) |> object_options(spec, opts)
    }

    case DialectSupport.render_json(adapter, :render_json_operation, fragment, %{
           adapter: adapter
         }) do
      {:ok, sql} ->
        sql
        |> add_filter_comparison(spec, clause, adapter)
        |> add_alias(spec.alias, adapter, clause)

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise Error.normalize(render_error(adapter, spec.operation, reason))
    end
  end

  defp json_options(options, type),
    do: if(json_type?(type), do: Map.put(options, :json_value, true), else: options)

  # The key and the value of an object, each resolved as a column is.
  defp object_options(options, %Spec{operation: :json_object_agg} = spec, opts) do
    {key_sql, _type} = qualified_column(spec.key_field, opts)
    {value_sql, type} = qualified_column(spec.value_field, opts)

    options
    |> Map.delete(:json_value)
    |> json_options(type)
    |> Map.merge(%{key_sql: key_sql, value_sql: value_sql})
  end

  defp object_options(options, _spec, _opts), do: options

  defp qualified_column(column, opts) do
    adapter = Keyword.fetch!(opts, :adapter)

    case resolve_column(column, opts) do
      {name, nil, type} ->
        {Selecto.SqlName.name(adapter, name), type}

      {name, table_alias, type} ->
        {[
           Selecto.SqlName.name(adapter, table_alias),
           ".",
           Selecto.SqlName.name(adapter, name)
         ], type}
    end
  end

  @doc false
  # Whether a column of this type holds a JSON value or an array.
  @spec json_type?(term()) :: boolean()
  def json_type?({:array, _element}), do: true
  def json_type?(type), do: type in [:json, :jsonb, :array, "json", "jsonb", "array"]

  defp resolve_column(column, opts) do
    fallback_alias = Keyword.get(opts, :table_alias)

    case Keyword.get(opts, :selecto) do
      %Selecto{} = selecto when is_binary(column) ->
        case Selecto.field(selecto, column) do
          %{requires_join: join} = field when join not in [nil, :selecto_root, "selecto_root"] ->
            {to_string(Map.get(field, :field, Map.get(field, :name, column))), to_string(join),
             Map.get(field, :type)}

          %{field: field} = column ->
            {to_string(field), fallback_alias, Map.get(column, :type)}

          _ ->
            {column, fallback_alias, nil}
        end

      _ ->
        {column, fallback_alias, nil}
    end
  end

  defp validate_spec!(spec) do
    case JsonIntent.validate_json_operation(spec) do
      {:ok, _validated_spec} -> :ok
      {:error, validation_error} -> raise validation_error
    end
  end

  defp validate_clause!(spec, clause) do
    case JsonIntent.validate_operation_clause(spec, clause) do
      :ok -> :ok
      {:error, validation_error} -> raise validation_error
    end
  end

  # A generated comparison: the adapter renders a Decimal operand for its
  # operator class, as a field filter's (TypedOperator.operand/3).
  defp add_filter_comparison(sql, %Spec{options: options}, :filter, adapter) do
    case Map.get(options || %{}, :comparison) do
      {operator, value} ->
        operator = comparison_operator(operator)

        [
          "(",
          sql,
          " ",
          operator,
          " ",
          TypedOperator.operand(%{adapter: adapter}, operator, {:param, value}),
          ")"
        ]

      nil ->
        sql
    end
  end

  defp add_filter_comparison(sql, _spec, _clause, _adapter), do: sql

  defp comparison_operator(operator) when operator in [:=, :==], do: "="
  defp comparison_operator(operator) when operator in [:!=, :<>], do: "<>"
  defp comparison_operator(:>), do: ">"
  defp comparison_operator(:>=), do: ">="
  defp comparison_operator(:<), do: "<"
  defp comparison_operator(:<=), do: "<="

  defp add_alias(sql, nil, _adapter, _clause), do: sql
  defp add_alias(sql, _alias_name, _adapter, clause) when clause != :select, do: sql

  defp add_alias(sql, alias_name, adapter, :select) do
    [sql, " AS ", Selecto.SqlName.name(adapter, to_string(alias_name))]
  end

  defp render_error(adapter, operation, reason) do
    Error.validation_error("Adapter could not render the requested JSON operation", %{
      adapter: AdapterSupport.adapter_name(adapter),
      operation: operation,
      reason: reason,
      unsupported_feature: :json_operation
    })
  end
end
