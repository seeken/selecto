defmodule Selecto.Builder.LateralJoin do
  @moduledoc """
  SQL generation for LATERAL joins.

  This module handles the conversion of LATERAL join specifications into
  adapter-selected lateral/table-function join syntax.
  """

  alias Selecto.AdapterSupport
  alias Selecto.Advanced.LateralJoin.Spec
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql
  alias Selecto.Builder.Sql.Select
  alias Selecto.Dialect.Collection.Operation, as: CollectionOperation
  alias Selecto.Dialect.TableFunction.Join, as: TableFunctionJoin
  alias Selecto.Error
  alias Selecto.SQL.Params
  alias Selecto.Tenant.Nested
  alias Selecto.Tenant.NestedRows

  @aggregate_names ~w(count count_distinct sum avg min max stddev variance array_agg json_agg jsonb_agg string_agg)a
  # alias Selecto.Builder.SQL

  @doc """
  Build LATERAL JOIN SQL clauses from specifications.

  Takes a list of LATERAL join specifications and generates the corresponding
  SQL JOIN clauses with LATERAL keyword and proper correlation handling.

  ## Examples

      iex> build_lateral_joins([lateral_spec])
      {["LEFT JOIN LATERAL (SELECT ...) AS recent_rentals ON true"], [param1, param2]}
  """
  def build_lateral_joins(lateral_specs, opts \\ [])

  def build_lateral_joins([], _opts), do: {[], []}

  def build_lateral_joins(lateral_specs, opts) when is_list(lateral_specs) do
    lateral_specs
    |> Enum.map(&build_lateral_join(&1, opts))
    |> Enum.reduce({[], []}, fn {sql, params}, {acc_sql, acc_params} ->
      {[sql | acc_sql], Enum.reverse(params, acc_params)}
    end)
    |> then(fn {sql, params} -> {Enum.reverse(sql), Enum.reverse(params)} end)
  end

  @doc """
  Build a single LATERAL JOIN SQL clause.
  """
  def build_lateral_join(%Spec{} = spec, opts \\ []) do
    selecto = Keyword.get(opts, :selecto)

    adapter =
      Keyword.get(opts, :adapter) || adapter_from(selecto) || AdapterSupport.default_adapter()

    case spec.subquery_builder do
      nil ->
        # Table function LATERAL join
        build_table_function_lateral_join(spec, adapter, selecto)

      subquery_builder when is_function(subquery_builder) ->
        # Subquery LATERAL join
        build_subquery_lateral_join(spec, adapter, selecto)
    end
  end

  # Build LATERAL join with table function
  defp build_table_function_lateral_join(
         %Spec{table_function: {:json_table, _, _, _}} = spec,
         adapter,
         _selecto
       ) do
    build_json_table_join(spec, adapter)
  end

  defp build_table_function_lateral_join(
         %Spec{table_function: {function_name, source_ref, path}} = spec,
         adapter,
         selecto
       )
       when function_name in [:json_each, :json_tree] do
    if not AdapterSupport.supports_feature?(adapter, :json_rowset) and
         AdapterSupport.supports_feature?(adapter, :json_table_rowset) do
      # Dialects without json_each render the rowset natively (MySQL and
      # MariaDB JSON_TABLE) and validate the path they must inline.
      fragment = %TableFunctionJoin{
        join_type: spec.join_type,
        alias: spec.alias,
        source_sql: [],
        source_kind: :json_rowset,
        options: %{function: function_name, source: source_ref, path: path}
      }

      {render_join_fragment!(adapter, fragment, selecto), []}
    else
      build_sqlite_json_rowset_join(spec, adapter)
    end
  end

  defp build_table_function_lateral_join(
         %Spec{table_function: {:udf_table, _, _}} = spec,
         adapter,
         selecto
       ) do
    {function_sql, _joins, params} = build_table_function_sql(spec.table_function, selecto)

    {render_join!(spec, adapter, selecto, function_sql, :table_function), params}
  end

  defp build_table_function_lateral_join(%Spec{} = spec, adapter, selecto) do
    {function_sql, params} = build_table_function_sql(spec.table_function, adapter, selecto)
    {render_join!(spec, adapter, selecto, function_sql, :table_function), params}
  end

  defp build_json_table_join(%Spec{} = spec, adapter) do
    cond do
      not AdapterSupport.supports_feature?(adapter, :json_table) ->
        adapter_name = AdapterSupport.adapter_name(adapter) || adapter

        error =
          Error.validation_error("Adapter does not support JSON_TABLE joins", %{
            adapter: adapter_name,
            unsupported_feature: :json_table
          })

        ScopeRefusal.lateral!(error)

      spec.join_type not in [:inner, :left] ->
        error =
          Error.validation_error("MySQL JSON_TABLE joins only support :inner and :left", %{
            adapter: AdapterSupport.adapter_name(adapter) || adapter,
            join_type: spec.join_type,
            supported_join_types: [:inner, :left],
            unsupported_feature: :json_table
          })

        ScopeRefusal.lateral!(error)

      true ->
        {function_sql, params} = build_table_function_sql(spec.table_function, adapter)
        join_sql = if spec.join_type == :left, do: "LEFT JOIN", else: "INNER JOIN"

        {[join_sql, " ", function_sql, " AS ", Provenance.reference(spec.alias), " ON true"],
         params}
    end
  end

  defp build_sqlite_json_rowset_join(%Spec{} = spec, adapter) do
    cond do
      not AdapterSupport.supports_feature?(adapter, :json_rowset) ->
        adapter_name = AdapterSupport.adapter_name(adapter) || adapter

        error =
          Error.validation_error("Adapter does not support SQLite JSON rowset joins", %{
            adapter: adapter_name,
            unsupported_feature: :json_rowset
          })

        ScopeRefusal.lateral!(error)

      spec.join_type not in [:inner, :left] ->
        error =
          Error.validation_error("SQLite JSON rowset joins only support :inner and :left", %{
            adapter: AdapterSupport.adapter_name(adapter) || adapter,
            join_type: spec.join_type,
            supported_join_types: [:inner, :left],
            unsupported_feature: :json_rowset
          })

        ScopeRefusal.lateral!(error)

      true ->
        {function_sql, params} = build_table_function_sql(spec.table_function, adapter)
        join_sql = if spec.join_type == :left, do: "LEFT JOIN", else: "INNER JOIN"

        {[join_sql, " ", function_sql, " AS ", Provenance.reference(spec.alias), " ON true"],
         params}
    end
  end

  # Build LATERAL join with correlated subquery
  defp build_subquery_lateral_join(%Spec{} = spec, adapter, selecto) do
    # Build the subquery - we need to pass a dummy base query since
    # the actual correlation will be resolved at SQL generation time
    dummy_base =
      selecto ||
        %Selecto{
          domain: %{},
          adapter: adapter,
          runtime: %Selecto.Runtime.Context{adapter: adapter, connection: :compile_only},
          connection: :compile_only,
          set: %{}
        }

    builder = spec.subquery_builder

    subquery =
      fn -> builder.(dummy_base) end
      |> Selecto.ReadClock.builder()
      |> Nested.keep({builder, dummy_base})

    if selecto, do: Selecto.QueryValidator.validate_correlations!(selecto, subquery)

    fragment = %TableFunctionJoin{
      join_type: spec.join_type,
      alias: spec.alias,
      source_sql: [],
      source_kind: :subquery,
      options: %{query: subquery}
    }

    case Selecto.DialectSupport.render_lateral_subquery(adapter, fragment, selecto) do
      :not_implemented ->
        build_native_subquery_join(spec, adapter, selecto, subquery)

      {:ok, sql} ->
        {sql, []}

      # The adapter cannot render this LATERAL shape: refused typed through
      # every execute entry point (Selecto.Builder.ScopeRefusal).
      {:error, %Error{} = error} ->
        ScopeRefusal.lateral!(error)

      {:error, reason} ->
        raise Selecto.Builder.ScopeRefusal,
          reason: :lateral_unsupported,
          message: "unsupported lateral subquery: #{inspect(reason)}"
    end
  end

  defp build_native_subquery_join(spec, adapter, selecto, subquery) do
    # Adapters declaring `:lateral_projection_aliases` (MySQL) name each
    # derived-row projection by its output alias, so the outer query can read
    # `matched.order_id` for `X.as("id", "order_id")`. Other adapters keep
    # their native column names (PostgreSQL's `count` for `count(*)`).
    # A query-member lateral publishes its declared output names (`lat.s`),
    # so its projection aliases are kept on every adapter.
    preserve? =
      spec.preserve_projection_aliases or
        AdapterSupport.supports_feature?(adapter, :lateral_projection_aliases) or
        Map.get(subquery.config || %{}, :preserve_projection_aliases) == true

    subquery =
      if preserve? do
        named = name_lateral_projections(subquery)
        validate_lateral_projection_aliases!(named)
        named
      else
        subquery
      end

    {subquery_sql, params} =
      subquery
      |> NestedRows.exact_groups()
      |> Selecto.to_sql(preserve_projection_aliases: preserve?)

    subquery_sql =
      subquery_sql
      |> rewrite_subquery_root_alias(build_subquery_root_alias(subquery))
      |> restore_outer_ref_alias()

    subquery_iodata =
      Params.rebind_finalized(subquery_sql, params, subquery.adapter || adapter)

    # Params are now embedded as {:param, value} markers in subquery_iodata.
    {render_join!(spec, adapter, selecto, ["(", subquery_iodata, ")"], :subquery), []}
  end

  # The finalized child is re-bound by placeholder position, so a `?` inside
  # a quoted output alias would shift every parameter; refuse it as invalid
  # input before any SQL is produced.
  defp validate_lateral_projection_aliases!(subquery) do
    {_iodata, aliases} = Sql.build_iodata(subquery, [])

    if Enum.any?(aliases, &(is_binary(&1) and String.contains?(&1, "?"))) do
      ScopeRefusal.lateral!(
        Error.validation_error("Lateral output aliases cannot contain '?'", %{
          unsupported_feature: :lateral_projection_alias
        })
      )
    end

    names = Enum.map(aliases, &to_string/1)

    keys =
      if AdapterSupport.adapter_name(subquery.adapter) in [:mysql, :mariadb],
        do: Enum.map(names, &String.downcase/1),
        else: names

    if length(keys) != length(Enum.uniq(keys)) do
      ScopeRefusal.lateral!(
        Error.validation_error("Lateral output aliases must be unique; use explicit aliases", %{
          unsupported_feature: :lateral_projection_alias,
          aliases: names
        })
      )
    end
  end

  # Generated result-metadata UUIDs are not published SQL column names. Name
  # only this derived row's anonymous selectors, leaving ordinary projection
  # metadata and every authored alias (even a UUID-shaped one) unchanged.
  defp name_lateral_projections(subquery) do
    selected =
      subquery.set.selected
      |> Enum.with_index(1)
      |> Enum.map(fn {selector, position} -> name_lateral_selector(selector, position) end)

    put_in(subquery.set.selected, selected)
  end

  defp name_lateral_selector(selector, _position) when is_binary(selector) or is_atom(selector),
    do: selector

  defp name_lateral_selector({:field, _selector, _alias} = selector, _position), do: selector
  defp name_lateral_selector({:row, _fields, _alias} = selector, _position), do: selector

  defp name_lateral_selector({:field, field}, _position)
       when is_binary(field) or is_atom(field) do
    {:field, field, field |> to_string() |> String.split(".") |> List.last()}
  end

  defp name_lateral_selector({:func, name, _args, opts} = selector, _position)
       when is_list(opts) do
    if Keyword.has_key?(opts, :as),
      do: selector,
      else: {:field, selector, function_projection_name(name)}
  end

  defp name_lateral_selector({:func, name, _args} = selector, _position),
    do: {:field, selector, function_projection_name(name)}

  defp name_lateral_selector({:func, name} = selector, _position),
    do: {:field, selector, function_projection_name(name)}

  defp name_lateral_selector(selector, _position)
       when is_tuple(selector) and tuple_size(selector) > 0 and
              elem(selector, 0) in @aggregate_names do
    name = if elem(selector, 0) == :count_distinct, do: :count, else: elem(selector, 0)
    {:field, selector, Atom.to_string(name)}
  end

  defp name_lateral_selector(selector, position),
    do: {:field, selector, Sql.projection_alias(position)}

  defp function_projection_name(name),
    do: name |> to_string() |> String.split(".") |> List.last() |> String.downcase()

  # Build table function SQL
  defp build_table_function_sql({:unnest, column_ref}, adapter, selecto) do
    fragment = %CollectionOperation{
      operation: :unnest,
      clause: :table,
      column: Provenance.reference(column_ref),
      order_by: [],
      options: %{}
    }

    case Selecto.DialectSupport.render_collection_operation(adapter, fragment, selecto) do
      {:ok, {sql, params}} ->
        {sql, params}

      {:ok, sql} ->
        {sql, []}

      {:error, %Error{} = error} ->
        ScopeRefusal.lateral!(error)

      {:error, reason} ->
        raise Selecto.Builder.ScopeRefusal,
          reason: :lateral_unsupported,
          message: "unsupported UNNEST operation: #{inspect(reason)}"
    end
  end

  defp build_table_function_sql(table_function, adapter, _selecto),
    do: build_table_function_sql(table_function, adapter)

  defp build_table_function_sql({:udf_table, function_id, args}, %Selecto{} = selecto),
    do: Select.build_udf(selecto, function_id, args, :lateral)

  defp build_table_function_sql({:function, func_name, args}, _adapter) do
    Selecto.ReadClock.require_clock!()
    arg_sql = build_function_args(args)

    function_sql = [
      func_name |> Provenance.reference() |> to_string() |> String.upcase(),
      "(",
      arg_sql,
      ")"
    ]

    {function_sql, []}
  end

  defp build_table_function_sql({:json_table, source_ref, path, columns}, adapter) do
    column_sql =
      columns
      |> Enum.map(&build_json_table_column_sql(&1, adapter))
      |> Enum.intersperse(", ")

    {[
       "JSON_TABLE(",
       Provenance.reference(source_ref),
       ", '",
       escape_sql_literal(path, adapter),
       "' COLUMNS (",
       column_sql,
       "))"
     ], []}
  end

  defp build_table_function_sql({function_name, source_ref, path}, _adapter)
       when function_name in [:json_each, :json_tree] do
    function_sql = String.upcase(to_string(function_name))

    {args, params} =
      case path do
        nil -> {[Provenance.reference(source_ref)], []}
        value -> {[Provenance.reference(source_ref), ", ", {:param, value}], [value]}
      end

    {[function_sql, "(", args, ")"], params}
  end

  defp build_table_function_sql(unknown, _adapter) do
    raise ArgumentError, "Unknown table function specification: #{inspect(unknown)}"
  end

  # Build function arguments with parameter binding
  defp build_function_args(args) do
    args
    |> Enum.map(&build_function_arg/1)
    |> Enum.intersperse(", ")
  end

  # Build individual function argument
  defp build_function_arg({:ref, field}) do
    # Correlation reference - no parameters
    column_reference!(field)
  end

  defp build_function_arg(value) when is_binary(value) do
    if String.contains?(value, ".") do
      # Column reference
      column_reference!(value)
    else
      # Literal string value
      {:param, value}
    end
  end

  defp build_function_arg(value) when is_number(value) or is_boolean(value) do
    {:param, value}
  end

  defp build_function_arg({:literal, value}) do
    {:param, value}
  end

  defp build_function_arg(unknown) do
    # Fallback - treat as parameter
    {:param, unknown}
  end

  # A dotted argument is written as a column, so it must be a name path and
  # nothing more; `{:literal, value}` binds text that is not one.
  defp column_reference!(reference) do
    unless Provenance.name?(reference) do
      raise ArgumentError,
            "a table function argument must be a column reference or {:literal, value}, got: " <>
              inspect(reference, limit: 5)
    end

    to_string(reference)
  end

  defp build_json_table_column_sql(%{name: name, for_ordinality: true}, _adapter) do
    [name |> Provenance.reference() |> to_string(), " FOR ORDINALITY"]
  end

  defp build_json_table_column_sql(%{name: name} = column, adapter) do
    path = Map.get(column, :path, "$")
    type = mysql_json_table_type(Map.get(column, :type, :string))

    [
      name |> Provenance.reference() |> to_string(),
      " ",
      type,
      " PATH '",
      escape_sql_literal(path, adapter),
      "'"
    ]
  end

  defp mysql_json_table_type(:integer), do: "INTEGER"
  defp mysql_json_table_type(:decimal), do: "DECIMAL(38, 10)"
  defp mysql_json_table_type(:float), do: "DOUBLE"
  defp mysql_json_table_type(:boolean), do: "BOOLEAN"
  defp mysql_json_table_type(:date), do: "DATE"
  defp mysql_json_table_type(:naive_datetime), do: "DATETIME"
  defp mysql_json_table_type(:utc_datetime), do: "DATETIME"
  defp mysql_json_table_type(:json), do: "JSON"
  defp mysql_json_table_type(_), do: "VARCHAR(255)"

  defp escape_sql_literal(value, adapter),
    do: Selecto.AdapterSQL.escape_literal(adapter, to_string(value))

  defp render_join!(spec, adapter, selecto, source_sql, source_kind) do
    fragment = %TableFunctionJoin{
      join_type: spec.join_type,
      source_sql: source_sql,
      alias: spec.alias,
      source_kind: source_kind
    }

    render_join_fragment!(adapter, fragment, selecto)
  end

  defp render_join_fragment!(adapter, fragment, selecto) do
    case Selecto.DialectSupport.render_table_function_join(adapter, fragment, selecto || %{}) do
      {:ok, sql} ->
        sql

      # The adapter cannot render this join shape: refused typed through every
      # execute entry point (Selecto.Builder.ScopeRefusal).
      {:error, %Error{} = error} ->
        ScopeRefusal.lateral!(error)

      {:error, reason} ->
        raise Selecto.Builder.ScopeRefusal,
          reason: :lateral_unsupported,
          message: "unsupported table-function join: #{inspect(reason)}"
    end
  end

  defp adapter_from(%Selecto{adapter: adapter}), do: adapter
  defp adapter_from(_selecto), do: nil

  @doc """
  Integrate LATERAL joins into the main SQL generation pipeline.

  This function is called by the main SQL builder to include LATERAL JOIN
  clauses in the generated SQL.
  """
  def integrate_lateral_joins_sql(base_sql_parts, lateral_specs) when is_list(lateral_specs) do
    case build_lateral_joins(lateral_specs) do
      {[], []} ->
        {base_sql_parts, []}

      {lateral_sql_parts, lateral_params} ->
        # Insert LATERAL JOINs after regular JOINs in the SQL
        updated_sql = insert_lateral_joins(base_sql_parts, lateral_sql_parts)
        {updated_sql, lateral_params}
    end
  end

  # Insert LATERAL JOIN clauses into the SQL structure
  defp insert_lateral_joins(base_sql_parts, lateral_sql_parts) do
    # Find the position after regular JOINs and before WHERE clause
    insertion_point = find_lateral_insertion_point(base_sql_parts)

    case insertion_point do
      nil ->
        # No specific insertion point found, append after FROM
        base_sql_parts ++ [" "] ++ lateral_sql_parts

      index ->
        # Insert at specific position
        {before_parts, after_parts} = Enum.split(base_sql_parts, index)
        before_parts ++ [" "] ++ lateral_sql_parts ++ [" "] ++ after_parts
    end
  end

  # Find the appropriate insertion point for LATERAL JOINs
  defp find_lateral_insertion_point(sql_parts) do
    sql_parts
    |> Enum.with_index()
    |> Enum.find_value(fn {part, index} ->
      cond do
        String.contains?(to_string(part), "WHERE") -> index
        String.contains?(to_string(part), "GROUP BY") -> index
        String.contains?(to_string(part), "HAVING") -> index
        String.contains?(to_string(part), "ORDER BY") -> index
        String.contains?(to_string(part), "LIMIT") -> index
        true -> nil
      end
    end)
  end

  defp build_subquery_root_alias(query_selecto) do
    table_segment =
      query_selecto
      |> Selecto.source_table()
      |> normalize_alias_segment("source")

    "subq_root_#{table_segment}"
  end

  defp normalize_alias_segment(value, fallback) do
    normalized =
      value
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "_")
      |> String.trim("_")

    if normalized == "", do: fallback, else: normalized
  end

  defp rewrite_subquery_root_alias(subquery_sql, alias_name) when is_binary(subquery_sql) do
    Regex.replace(~r/\bselecto_root\b/u, subquery_sql, alias_name)
  end

  defp restore_outer_ref_alias(subquery_sql) when is_binary(subquery_sql) do
    String.replace(subquery_sql, "__selecto_outer__.", "selecto_root.")
  end
end
