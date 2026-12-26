defmodule Selecto.Builder.CteSql do
  @moduledoc """
  SQL generation for Common Table Expressions (CTEs).

  Generates SQL for both non-recursive and recursive WITH clauses,
  handling dependency ordering, column specifications, and proper
  standard CTE statement structure.

  This module belongs to the SQL rendering layer (`Selecto.Builder.*`); it
  consumes validated specs from the intent layer (`Selecto.Advanced.CTE`).
  See `docs/architecture_layers.md`.
  """

  alias Selecto.Advanced.CTE
  alias Selecto.Advanced.CTE.Spec
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.SetOperations
  alias Selecto.Builder.Sql
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.DynamicJoin
  alias Selecto.SQL.Params
  alias Selecto.Tenant.NestedRows

  @doc """
  Build WITH clause SQL from a list of CTE specifications.

  Returns {with_clause_iodata, parameters} tuple with properly ordered
  CTEs and parameter bindings.
  """
  def build_with_clause(ctes, adapter \\ nil), do: build_with_clause(ctes, adapter, :unknown)

  defp build_with_clause([], _adapter, _query), do: {[], []}

  defp build_with_clause(ctes, adapter, query) when is_list(ctes) do
    {structured_ctes, raw_ctes, invalid_entries} = partition_ctes(ctes)

    if invalid_entries != [] do
      raise ArgumentError, "Unsupported CTE entries: #{inspect(invalid_entries)}"
    end

    ordered_structured_ctes =
      case structured_ctes do
        [] ->
          []

        list ->
          case CTE.validate_dependencies(list) do
            {:ok, ordered_ctes} ->
              ordered_ctes

            {:error, validation_error} ->
              raise validation_error
          end
      end

    build_ordered_with_clause(ordered_structured_ctes, raw_ctes, adapter, query)
  end

  @doc """
  Build a single CTE definition SQL.

  Returns {cte_definition_iodata, parameters} for a single CTE.
  """
  def build_cte_definition(%Spec{} = spec) do
    case spec.validated do
      false ->
        raise ArgumentError, "CTE specification must be validated before SQL generation"

      true ->
        generate_cte_sql(spec)
    end
  end

  # Build WITH clause from ordered CTEs
  defp build_ordered_with_clause(ordered_structured_ctes, raw_ctes, adapter, query) do
    # Raw CTE entries are already complete CTE definitions.
    {raw_definitions, raw_params} =
      raw_ctes
      |> Enum.map(fn
        {:raw_cte, cte_definition, params} ->
          {normalize_raw_cte_definition(cte_definition, params, adapter), params}

        {:raw_recursive_cte, cte_definition, params} ->
          {normalize_raw_cte_definition(cte_definition, params, adapter), params}
      end)
      |> Enum.unzip()

    # Build structured CTE definitions
    structured =
      ordered_structured_ctes
      |> Enum.map(&{&1, build_cte_definition(&1)})
      |> named_in_statement([query | raw_definitions], adapter)

    {structured_definitions, structured_params} =
      structured |> Enum.map(&elem(&1, 1)) |> Enum.unzip()

    # Check if any CTE is recursive
    has_recursive =
      Enum.any?(structured, fn {spec, _definition} -> spec.type == :recursive end) or
        Enum.any?(raw_ctes, &match?({:raw_recursive_cte, _, _}, &1))

    # Combine with proper WITH syntax
    cte_definitions = raw_definitions ++ structured_definitions
    cte_list = Enum.intersperse(cte_definitions, ",\n    ")
    combined_params = List.flatten(raw_params) ++ List.flatten(structured_params)

    if cte_definitions == [],
      do: {[], []},
      else: {[with_keyword(has_recursive, adapter) | cte_list], combined_params}
  end

  # MySQL gives a parameter of a CTE that nothing reads no type, and the driver
  # cannot read the prepared statement. Such a CTE changes no result, so it is left
  # out. A CTE that a later kept one names stays, and so does any that may be named.
  defp named_in_statement(structured, [query | _] = texts, adapter) do
    if query != :unknown and Selecto.AdapterSupport.adapter_name(adapter) == :mysql do
      {kept, _text} =
        structured
        |> Enum.reverse()
        |> Enum.reduce({[], statement_text(texts)}, fn {spec, {definition, _params}} = cte,
                                                       {kept, text} ->
          if names_relation?(text, spec.name),
            do: {[cte | kept], [text, " ", statement_text(definition)] |> IO.iodata_to_binary()},
            else: {kept, text}
        end)

      kept
    else
      structured
    end
  end

  # The name as a whole word that is not the column of a relation or an alias.
  defp names_relation?(text, name) do
    Regex.match?(
      ~r/(?<![\w$.])(?<!\.`)(?<!\bAS )(?<!\bAS `)#{Regex.escape(to_string(name))}(?![\w$])/iu,
      text
    )
  end

  defp statement_text(iodata), do: iodata |> text_only() |> IO.iodata_to_binary()

  defp text_only({:param, _value}), do: "?"
  defp text_only({:shared_param, _key, _value}), do: "?"
  defp text_only([head | tail]), do: [text_only(head) | text_only(tail)]
  defp text_only(text), do: text

  defp partition_ctes(ctes) do
    Enum.reduce(ctes, {[], [], []}, fn
      %Spec{} = cte, {structured, raw, invalid} ->
        {structured ++ [cte], raw, invalid}

      {:raw_cte, cte_definition, params}, {structured, raw, invalid} ->
        {structured, raw ++ [{:raw_cte, cte_definition, params}], invalid}

      {:raw_recursive_cte, cte_definition, params}, {structured, raw, invalid} ->
        {structured, raw ++ [{:raw_recursive_cte, cte_definition, params}], invalid}

      entry, {structured, raw, invalid} ->
        {structured, raw, invalid ++ [entry]}
    end)
  end

  # Generate SQL for individual CTE
  defp generate_cte_sql(%Spec{type: :normal} = spec) do
    # Execute the query builder to get the Selecto query
    selecto_query = spec.query_builder |> Selecto.ReadClock.builder() |> NestedRows.exact_groups()
    # Generate SQL from the Selecto query
    {sql_iodata, _aliases} = Sql.build_iodata(selecto_query, [])
    sql_iodata = rewrite_cte_root_alias(sql_iodata, spec.name)
    {sql_iodata, params} = rebound_body(sql_iodata, selecto_query.adapter)

    # Build CTE definition
    cte_name = Helpers.list_identifier(selecto_query.adapter, spec.name)

    cte_definition =
      case spec.columns do
        nil ->
          [cte_name, " AS (\n    ", sql_iodata, "\n)"]

        columns when is_list(columns) ->
          column_list = columns |> Enum.map(&escape_identifier/1) |> Enum.join(", ")
          [cte_name, " (", column_list, ") AS (\n    ", sql_iodata, "\n)"]
      end

    {cte_definition, params}
  end

  defp generate_cte_sql(%Spec{type: :recursive} = spec) do
    # For recursive CTEs, we need special handling of the CTE reference
    cte_ref = create_cte_reference(spec.name)

    {base_selecto, recursive_selecto, columns} =
      bound_recursion(
        spec,
        Selecto.ReadClock.builder(spec.base_query),
        Selecto.ReadClock.builder(fn -> spec.recursive_query.(cte_ref) end)
      )

    # Execute base query
    {base_sql_iodata, base_aliases} = Sql.build_iodata(base_selecto, [])

    recursive_selecto =
      DynamicJoin.declare_recursion(
        recursive_selecto,
        spec.name,
        base_selecto,
        Enum.map(columns || base_aliases, &to_string/1)
      )

    # Execute recursive query with CTE reference
    {recursive_sql_iodata, _recursive_aliases} =
      Sql.build_iodata(recursive_selecto, [])

    Selecto.Tenant.Nested.ensure_step!(base_selecto, recursive_selecto)

    base_sql_iodata = rewrite_cte_root_alias(base_sql_iodata, spec.name)

    recursive_sql_iodata =
      recursive_sql_iodata
      |> rewrite_cte_root_alias(spec.name)
      |> SetOperations.align_instants(base_selecto, recursive_selecto)

    {base_sql_iodata, base_params} = rebound_body(base_sql_iodata, base_selecto.adapter)

    {recursive_sql_iodata, recursive_params} =
      rebound_body(recursive_sql_iodata, recursive_selecto.adapter)

    # Build recursive CTE definition
    cte_name = Helpers.list_identifier(base_selecto.adapter, spec.name)

    cte_definition =
      case columns do
        nil ->
          [
            cte_name,
            " AS (\n    ",
            base_sql_iodata,
            "\n    UNION ALL\n    ",
            recursive_sql_iodata,
            "\n)"
          ]

        columns when is_list(columns) ->
          column_list = columns |> Enum.map(&escape_identifier/1) |> Enum.join(", ")

          [
            cte_name,
            " (",
            column_list,
            ") AS (\n    ",
            base_sql_iodata,
            "\n    UNION ALL\n    ",
            recursive_sql_iodata,
            "\n)"
          ]
      end

    combined_params = base_params ++ recursive_params
    {cte_definition, combined_params}
  end

  # A CTE body's own placeholders (a raw filter naming its first bound parameter)
  # are rebound as its params, and one it does not bind refuses, as for any
  # nested query (Selecto.SQL.Params.rebind_finalized/3): left as text, it
  # would bind the statement's earlier values.
  defp rebound_body(iodata, adapter) do
    {sql, params} = Params.finalize(iodata, adapter: adapter)
    {Params.rebind_finalized(sql, params, adapter), params}
  end

  @depth_column "selecto_depth"

  # A recursive CTE carries its level in a trailing selecto_depth column: 1 in
  # the anchor and the previous level + 1 in the step, which stops at
  # max_depth (default 100), so a cyclic or attacker-shaped hierarchy ends
  # instead of running until the database gives up. The step must reach the
  # CTE through a Selecto join; an explicit bound it cannot carry fails.
  defp bound_recursion(%Spec{} = spec, base_selecto, recursive_selecto) do
    explicit? = not is_nil(spec.max_depth) or spec.cycle_detection == true
    max_depth = spec.max_depth || CTE.default_max_depth()

    case recursive_join(recursive_selecto, spec.name) do
      nil when explicit? ->
        raise ArgumentError,
              "recursive CTE #{spec.name} max_depth and cycle_detection require its " <>
                "recursive query to join #{spec.name} with Selecto.join/3"

      nil ->
        {base_selecto, recursive_selecto, spec.columns}

      join_id ->
        if @depth_column in List.wrap(spec.columns) do
          raise ArgumentError, "recursive CTE column #{@depth_column} is reserved"
        end

        base_selecto =
          update_in(base_selecto.set.selected, &(&1 ++ [{:recursion_depth, :seed}]))

        recursive_selecto =
          update_in(
            recursive_selecto.set.selected,
            &(&1 ++ [{:recursion_depth, {:step, join_id}}])
          )

        recursive_selecto =
          update_in(
            recursive_selecto.set.filtered,
            &(&1 ++ [{:recursion_depth_below, join_id, max_depth}])
          )

        {base_selecto, recursive_selecto, spec.columns && spec.columns ++ [@depth_column]}
    end
  end

  defp recursive_join(%{set: set} = selecto, cte_name) when is_map(set) do
    selecto
    |> Selecto.joins()
    |> Enum.find_value(fn {join_id, config} ->
      if is_map(config) and to_string(Map.get(config, :source)) == cte_name, do: join_id
    end)
  end

  defp recursive_join(_selecto, _cte_name), do: nil

  @doc """
  Create a CTE reference that can be used in joins and queries.

  Returns a structure that represents the CTE as a queryable table.
  """
  def create_cte_reference(cte_name) when is_binary(cte_name) do
    # Return a simple reference structure
    # This would be used in the recursive query function
    %{
      __cte_reference__: true,
      name: cte_name,
      source: cte_name,
      type: :cte
    }
  end

  @doc """
  Integrate CTEs with a main query, combining the WITH clause with the query.

  Returns the complete SQL with CTEs at the top.
  """
  def integrate_ctes_with_query(ctes, query_iodata, query_params, adapter \\ nil)
      when is_list(ctes) do
    case build_with_clause(ctes, adapter, query_iodata) do
      {[], []} ->
        # No CTEs, return query as-is
        {query_iodata, query_params}

      {with_clause, cte_params} ->
        # Combine WITH clause with main query
        combined_iodata = [with_clause, "\n", query_iodata]
        combined_params = cte_params ++ query_params
        {combined_iodata, combined_params}
    end
  end

  defp with_keyword(false, _adapter), do: "WITH "

  defp with_keyword(true, adapter) do
    case Selecto.DialectSupport.query_strategy(adapter, :recursive_cte, %{adapter: adapter}) do
      :plain ->
        "WITH "

      _ ->
        "WITH RECURSIVE "
    end
  end

  # Escape SQL identifier (table names, column names)
  defp escape_identifier(identifier) when is_binary(identifier) do
    # Simple identifier escaping - quote if contains special characters
    if String.match?(identifier, ~r/^[a-zA-Z_][a-zA-Z0-9_]*$/) and
         not String.match?(
           identifier,
           ~r/^(select|from|where|order|group|having|with|recursive)$/i
         ) do
      identifier
    else
      "\"#{String.replace(identifier, "\"", "\"\"")}\""
    end
  end

  defp normalize_raw_cte_definition(cte_definition, [], _adapter), do: cte_definition

  defp normalize_raw_cte_definition(cte_definition, params, adapter) do
    if contains_param_marker?(cte_definition) do
      cte_definition
    else
      cte_definition = IO.iodata_to_binary(cte_definition)
      Params.rebind_finalized(cte_definition, params, adapter)
    end
  end

  defp contains_param_marker?({:param, _value}), do: true
  defp contains_param_marker?({:shared_param, _key, _value}), do: true

  defp contains_param_marker?(items) when is_list(items) do
    Enum.any?(items, &contains_param_marker?/1)
  end

  defp contains_param_marker?(_), do: false

  defp rewrite_cte_root_alias(sql, cte_name) when is_binary(sql) and is_binary(cte_name) do
    Regex.replace(~r/\bselecto_root\b/u, sql, cte_root_alias(cte_name))
  end

  defp rewrite_cte_root_alias(items, cte_name) when is_list(items),
    do: Enum.map(items, &rewrite_cte_root_alias(&1, cte_name))

  defp rewrite_cte_root_alias({:param, _value} = marker, _cte_name), do: marker
  defp rewrite_cte_root_alias({:shared_param, _key, _value} = marker, _cte_name), do: marker

  defp rewrite_cte_root_alias(other, _cte_name), do: other

  defp cte_root_alias(cte_name), do: "cte_#{Provenance.reference(cte_name)}"
end
