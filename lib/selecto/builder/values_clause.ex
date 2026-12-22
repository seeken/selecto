defmodule Selecto.Builder.ValuesClause do
  @moduledoc """
  SQL generation for portable VALUES clauses.

  Generates inline table definitions from literal data using the VALUES construct.
  Supports both list-of-lists and list-of-maps data formats with proper
  parameter binding and type handling.
  """

  alias Selecto.AdapterSQL
  alias Selecto.AdapterSupport
  alias Selecto.Advanced.ValuesClause.Spec
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.SQL.Params

  @doc """
  Generate SQL for a VALUES clause.

  Returns SQL in the form:
  - VALUES ('val1', 'val2', 123), ('val3', 'val4', 456) AS alias (col1, col2, col3)
  """
  def build_values_clause(%Spec{} = spec, adapter \\ nil) do
    case spec.validated do
      false ->
        raise ArgumentError, "VALUES clause specification must be validated before SQL generation"

      true ->
        generate_values_sql(spec, adapter)
    end
  end

  # Generate the complete VALUES SQL
  defp generate_values_sql(%Spec{} = spec, adapter) do
    values_rows = build_values_rows(spec.data, spec.data_type, adapter)
    column_list = build_column_list(spec.columns)

    [
      "VALUES ",
      values_rows,
      " AS ",
      quote_alias(spec.alias),
      " ",
      column_list
    ]
  end

  # Build the VALUES rows section
  defp build_values_rows(data, :list_of_lists, adapter) do
    data
    |> Enum.map(&build_values_row_from_list(&1, adapter))
    |> Enum.intersperse(", ")
  end

  defp build_values_rows(data, :list_of_maps, adapter) do
    data
    |> Enum.map(&build_values_row_from_map(&1, adapter))
    |> Enum.intersperse(", ")
  end

  # Build a single VALUES row from a list
  defp build_values_row_from_list(row, adapter) when is_list(row) do
    values =
      row
      |> Enum.map(&format_value(&1, adapter))
      |> Enum.intersperse(", ")

    ["(", values, ")"]
  end

  # Build a single VALUES row from a map (ordered by sorted keys)
  defp build_values_row_from_map(row, adapter) when is_map(row) do
    values =
      row
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map(fn {_key, value} -> format_value(value, adapter) end)
      |> Enum.intersperse(", ")

    ["(", values, ")"]
  end

  # Build the column list section
  defp build_column_list(columns) do
    column_names =
      columns
      |> Enum.map(&quote_identifier/1)
      |> Enum.intersperse(", ")

    ["(", column_names, ")"]
  end

  # Format individual values for SQL
  defp format_value(nil, _adapter), do: "NULL"
  defp format_value(value, adapter) when is_binary(value), do: text(value, adapter)
  defp format_value(value, _adapter) when is_integer(value), do: Integer.to_string(value)
  defp format_value(value, _adapter) when is_float(value), do: Float.to_string(value)
  defp format_value(true, _adapter), do: "TRUE"
  defp format_value(false, _adapter), do: "FALSE"
  defp format_value(%Date{} = date, adapter), do: date |> Date.to_string() |> text(adapter)

  defp format_value(%DateTime{} = datetime, adapter),
    do: datetime |> DateTime.to_iso8601() |> text(adapter)

  defp format_value(%NaiveDateTime{} = datetime, adapter),
    do: datetime |> NaiveDateTime.to_iso8601() |> text(adapter)

  defp format_value(value, adapter), do: value |> inspect() |> text(adapter)

  defp text(value, adapter), do: AdapterSQL.text_literal(adapter, value)

  # Quote SQL identifiers to handle reserved words and special characters
  defp quote_identifier(identifier) do
    escaped = identifier |> to_string() |> String.replace("\"", "\"\"")
    "\"#{escaped}\""
  end

  # A VALUES list's name, quoted exactly when a root or join naming it is
  # (Selecto.Builder.Sql.Helpers.needs_quoting?/1), so a mixed-case or reserved
  # name defines and reads the same list on every adapter.
  defp quote_alias(identifier) do
    identifier = to_string(identifier)

    if Helpers.needs_quoting?(identifier) do
      quote_identifier(identifier)
    else
      identifier
    end
  end

  @doc """
  Generate a CTE (Common Table Expression) version of the VALUES clause.

  Returns SQL in the form:
  WITH alias (col1, col2, col3) AS (VALUES ('val1', 'val2', 123), ('val3', 'val4', 456))
  """
  def build_values_cte(%Spec{} = spec, adapter \\ nil) do
    case spec.validated do
      false ->
        raise ArgumentError, "VALUES clause specification must be validated before CTE generation"

      true ->
        generate_values_cte_sql(spec, adapter)
    end
  end

  # Generate CTE-style VALUES SQL
  defp generate_values_cte_sql(%Spec{} = spec, adapter) do
    strategy = Selecto.DialectSupport.query_strategy(adapter, :values_cte, %{adapter: adapter})

    if strategy == :select_union or
         AdapterSupport.adapter_name(adapter) in [:mysql, :mariadb] do
      generate_select_union_cte_sql(spec, adapter)
    else
      generate_values_only_cte_sql(spec, adapter)
    end
  end

  defp generate_values_only_cte_sql(%Spec{} = spec, adapter) do
    values_rows = build_values_rows(spec.data, spec.data_type, adapter)
    column_list = build_column_list(spec.columns)

    [
      Helpers.list_identifier(adapter, spec.alias),
      " ",
      column_list,
      " AS (VALUES ",
      values_rows,
      ")"
    ]
  end

  defp generate_select_union_cte_sql(%Spec{} = spec, adapter) do
    select_rows = build_select_rows(spec.data, spec.data_type, spec.columns, adapter)

    [
      Helpers.list_identifier(adapter, spec.alias),
      " AS (",
      select_rows,
      ")"
    ]
  end

  defp build_select_rows(data, :list_of_lists, columns, adapter) do
    data
    |> Enum.map(&build_select_row_from_list(&1, columns, adapter))
    |> Enum.intersperse(" UNION ALL ")
  end

  defp build_select_rows(data, :list_of_maps, columns, adapter) do
    data
    |> Enum.map(&build_select_row_from_map(&1, columns, adapter))
    |> Enum.intersperse(" UNION ALL ")
  end

  defp build_select_row_from_list(row, columns, adapter) do
    selections =
      row
      |> Enum.zip(columns)
      |> Enum.map(fn {value, column} ->
        [format_value(value, adapter), " AS ", quote_identifier(column)]
      end)
      |> Enum.intersperse(", ")

    ["SELECT ", selections]
  end

  defp build_select_row_from_map(row, columns, adapter) do
    ordered_values =
      columns
      |> Enum.map(fn column ->
        map_column_value(row, column)
      end)

    build_select_row_from_list(ordered_values, columns, adapter)
  end

  @doc """
  Generate parameter-bound VALUES clause for use with prepared statements.

  Returns {sql_iodata, parameters} tuple where parameters is a flat list
  of values in the order they appear in the SQL.
  """
  def build_values_clause_with_params(
        %Spec{} = spec,
        adapter \\ AdapterSupport.default_adapter()
      ) do
    case spec.validated do
      false ->
        raise ArgumentError,
              "VALUES clause specification must be validated before parameterized SQL generation"

      true ->
        generate_parameterized_values_sql(spec, adapter)
    end
  end

  # Generate parameterized VALUES SQL with parameter binding
  defp generate_parameterized_values_sql(%Spec{} = spec, adapter) do
    {values_rows, parameters} = build_parameterized_values_rows(spec.data, spec.data_type, 1, [])
    column_list = build_column_list(spec.columns)

    sql = [
      "VALUES ",
      values_rows,
      " AS ",
      quote_alias(spec.alias),
      " ",
      column_list
    ]

    {finalized_sql, finalized_parameters} = Params.finalize(sql, adapter: adapter)

    if finalized_parameters == parameters do
      {finalized_sql, finalized_parameters}
    else
      raise ArgumentError, "VALUES parameter order changed during SQL finalization"
    end
  end

  # Build parameterized VALUES rows with parameter collection
  defp build_parameterized_values_rows([], _data_type, _param_index, parameters) do
    {[], parameters}
  end

  defp build_parameterized_values_rows([row | rest], :list_of_lists, param_index, parameters) do
    {row_sql, new_param_index, row_parameters} =
      build_parameterized_row_from_list(row, param_index)

    {rest_sql, rest_parameters} =
      build_parameterized_values_rows(
        rest,
        :list_of_lists,
        new_param_index,
        parameters ++ row_parameters
      )

    combined_sql =
      case rest_sql do
        [] -> row_sql
        _ -> [row_sql, ", ", rest_sql]
      end

    {combined_sql, rest_parameters}
  end

  defp build_parameterized_values_rows([row | rest], :list_of_maps, param_index, parameters) do
    {row_sql, new_param_index, row_parameters} =
      build_parameterized_row_from_map(row, param_index)

    {rest_sql, rest_parameters} =
      build_parameterized_values_rows(
        rest,
        :list_of_maps,
        new_param_index,
        parameters ++ row_parameters
      )

    combined_sql =
      case rest_sql do
        [] -> row_sql
        _ -> [row_sql, ", ", rest_sql]
      end

    {combined_sql, rest_parameters}
  end

  # Build parameterized row from list
  defp build_parameterized_row_from_list(row, param_index) do
    {values_sql, final_index, row_params} =
      row
      |> Enum.reduce({[], param_index, []}, fn value, {sql_acc, index, params_acc} ->
        param_placeholder = {:param, value}

        new_sql =
          case sql_acc do
            [] -> [param_placeholder]
            _ -> [sql_acc, ", ", param_placeholder]
          end

        {new_sql, index + 1, [value | params_acc]}
      end)

    row_sql = ["(", values_sql, ")"]
    {row_sql, final_index, Enum.reverse(row_params)}
  end

  # Build parameterized row from map (ordered by sorted keys)
  defp build_parameterized_row_from_map(row, param_index) do
    sorted_values =
      row
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map(fn {_key, value} -> value end)

    build_parameterized_row_from_list(sorted_values, param_index)
  end

  defp map_column_value(row, column) do
    case Enum.find(row, fn {key, _value} -> to_string(key) == to_string(column) end) do
      nil -> nil
      {_key, value} -> value
    end
  end
end
