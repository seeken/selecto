defmodule Selecto.Builder.CaseExpression do
  @moduledoc """
  SQL generation for standard CASE expressions.

  Generates SQL for both simple and searched CASE expressions with proper
  condition handling, value escaping, and nested expressions.
  """

  require Logger
  alias Selecto.Advanced.CaseExpression.Spec
  alias Selecto.Builder.Sql.{Select, Where}
  alias Selecto.Builder.TimeText

  @doc """
  Build CASE expression SQL from specification.

  Returns `{case_expression_iodata, parameters}` with adapter-ready
  CASE syntax and parameter bindings.
  """
  def build_case_expression(%Spec{} = spec, selecto \\ nil) do
    {case_sql, _joins, params} = build(spec, selecto, %{})
    {case_sql, params}
  end

  @doc """
  Build CASE expression SQL for SELECT clause integration.

  Returns formatted CASE expression with proper aliasing for column selection.
  """
  def build_case_for_select(%Spec{} = spec, selecto \\ nil) do
    {case_sql, _joins, params} = build_selector(spec, selecto, %{})
    {case_sql, params}
  end

  @doc false
  # The aliased expression with the joins its fields need.
  def build_selector(%Spec{} = spec, selecto, retarget_aliases) do
    {case_sql, joins, params} = build(spec, selecto, retarget_aliases)

    case spec.alias do
      nil -> {case_sql, joins, params}
      alias_name -> {[case_sql, " AS ", escape_identifier(alias_name)], joins, params}
    end
  end

  defp build(%Spec{validated: false}, _selecto, _retarget_aliases) do
    raise ArgumentError, "CASE expression specification must be validated before SQL generation"
  end

  defp build(%Spec{validated: true} = spec, selecto, retarget_aliases),
    do: generate_case_sql(spec, selecto, retarget_aliases)

  # Generate SQL for simple CASE expression. The column is a field of the
  # query, resolved as any selected field is, never text to write as given.
  defp generate_case_sql(%Spec{type: :simple}, nil, _retarget_aliases) do
    raise ArgumentError, "a simple CASE expression needs the query that its column belongs to"
  end

  defp generate_case_sql(%Spec{type: :simple} = spec, selecto, retarget_aliases) do
    {column_sql, joins, column_params} =
      Select.prep_selector(selecto, spec.column, retarget_aliases)

    # A naive datetime column on SQLite is compared with its digits.
    when_clauses =
      if Select.sqlite_naive?(selecto, spec.column),
        do:
          Enum.map(spec.when_clauses, fn {value, result} ->
            {Select.naive_value(value), result}
          end),
        else: spec.when_clauses

    {column_sql, column_params, compared} =
      case TimeText.simple_case(selecto, spec.column, column_sql) do
        nil -> {column_sql, column_params, &{:param, &1}}
        {key, compared} -> {key, Select.bound_values(key), compared}
      end

    {when_clauses_sql, when_params} = build_simple_when_clauses(when_clauses, compared)

    # Build ELSE clause
    {else_sql, else_params} = build_else_clause(spec.else_clause)

    # Combine into CASE expression
    case_parts = [
      "CASE ",
      column_sql,
      when_clauses_sql,
      else_sql,
      " END"
    ]

    case_sql = Enum.reject(case_parts, &(&1 == ""))
    combined_params = column_params ++ when_params ++ else_params

    {case_sql, List.wrap(joins), combined_params}
  end

  # Generate SQL for searched CASE expression (needs selecto context)
  defp generate_case_sql(%Spec{type: :searched} = spec, selecto, _retarget_aliases) do
    # Build WHEN clauses with conditions
    {when_clauses_sql, joins, when_params} =
      build_searched_when_clauses(spec.when_clauses, selecto)

    # Build ELSE clause
    {else_sql, else_params} = build_else_clause(spec.else_clause)

    # Combine into CASE expression
    case_parts = [
      "CASE",
      when_clauses_sql,
      else_sql,
      " END"
    ]

    case_sql = Enum.reject(case_parts, &(&1 == ""))
    combined_params = when_params ++ else_params

    {case_sql, joins, combined_params}
  end

  # Build WHEN clauses for simple CASE
  defp build_simple_when_clauses(when_clauses, compared) do
    {when_parts, all_params} =
      when_clauses
      |> Enum.map(fn {value, result} ->
        value_sql = compared.(value)
        when_clause = [" WHEN ", value_sql, " THEN ", {:param, result}]
        params = Select.bound_values(value_sql) ++ [result]

        {when_clause, params}
      end)
      |> Enum.unzip()

    when_clauses_sql = List.flatten(when_parts)
    combined_params = List.flatten(all_params)

    {when_clauses_sql, combined_params}
  end

  # Build WHEN clauses for searched CASE
  defp build_searched_when_clauses(when_clauses, selecto) do
    {when_parts, joins, all_params} =
      when_clauses
      |> Enum.map(fn {conditions, result} ->
        # Build condition SQL using Where builder
        {conditions_sql, joins, conditions_params} = build_when_conditions(conditions, selecto)

        # For simple string literals, just use parameter tokens directly
        when_clause = [" WHEN ", conditions_sql, " THEN ", {:param, result}]
        combined_params = conditions_params ++ [result]

        {when_clause, joins, combined_params}
      end)
      |> Enum.reduce({[], [], []}, fn {part, joins, params}, {parts, all_joins, all_params} ->
        {[part | parts], [joins | all_joins], [params | all_params]}
      end)

    when_clauses_sql = when_parts |> Enum.reverse() |> List.flatten()
    combined_params = all_params |> Enum.reverse() |> List.flatten()

    {when_clauses_sql, joins |> Enum.reverse() |> List.flatten(), combined_params}
  end

  # Build condition SQL for searched CASE WHEN clauses
  defp build_when_conditions(conditions, selecto) when is_list(conditions) do
    # Use the provided selecto context, or create a minimal one
    working_selecto = selecto || %{set: %{}, domain: %{}, config: %{}}
    Logger.debug("Building WHEN conditions with selecto context: #{inspect(working_selecto)}")
    # Build the WHERE conditions using the existing Where builder
    {joins, conditions_iodata, conditions_params} =
      Where.build(working_selecto, {:and, conditions})

    {conditions_iodata, List.wrap(joins), conditions_params}
  end

  # Build ELSE clause
  defp build_else_clause(nil), do: {"", []}

  defp build_else_clause(else_value) do
    # For simple literals, just use parameter tokens directly
    else_clause = [" ELSE ", {:param, else_value}]
    {else_clause, [else_value]}
  end

  # Escape SQL identifier (table names, column names)
  defp escape_identifier(identifier) when is_binary(identifier) do
    # Simple identifier escaping - quote if contains special characters
    if String.match?(identifier, ~r/^[a-zA-Z_][a-zA-Z0-9_]*$/) and
         not String.match?(
           identifier,
           ~r/^(select|from|where|order|group|having|with|case|when|then|else|end)$/i
         ) do
      identifier
    else
      "\"#{String.replace(identifier, "\"", "\"\"")}\""
    end
  end
end
