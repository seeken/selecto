defmodule Selecto.Builder.Subselect do
  @moduledoc """
  SQL generation logic for Subselect functionality.

  This module handles the construction of correlated subqueries that return
  aggregated data from related tables as JSON arrays, collection values,
  or other aggregate formats.
  """

  import Selecto.Builder.Sql.Helpers, only: [quote_identifier: 2, relation_identifier: 2]
  # alias Selecto.SQL.Params
  alias Selecto.Builder.JsonOperations
  alias Selecto.AdapterSupport
  alias Selecto.Builder.Association
  alias Selecto.Builder.CollectionJoins
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.TableFilters
  alias Selecto.Dialect.Collection.Operation, as: CollectionOperation
  alias Selecto.Dialect.Json.Operation, as: JsonOperation
  alias Selecto.Schema.Join
  alias Selecto.Types

  @doc """
  Build subselect clauses for the SELECT portion of the query.

  Returns a list of SQL fragments that can be included in the main SELECT clause.
  Each subselect becomes a correlated subquery that aggregates related data.
  """
  @spec build_subselect_clauses(Types.t()) :: {[Types.iodata_with_markers()], Types.sql_params()}
  def build_subselect_clauses(selecto) do
    source_alias = "selecto_root"

    build_subselect_clauses(selecto, source_alias)
  end

  @spec build_subselect_clauses(Types.t(), String.t()) ::
          {[Types.iodata_with_markers()], Types.sql_params()}
  def build_subselect_clauses(selecto, source_alias) do
    subselects = Selecto.Subselect.get_subselect_configs(selecto)

    if subselects != [] do
      {clauses, all_params} =
        Enum.map(subselects, &build_single_subselect(selecto, &1, source_alias))
        |> Enum.unzip()

      # Join multiple subselect clauses with commas
      combined_clauses =
        case clauses do
          [single] -> single
          multiple -> Enum.intersperse(multiple, ", ")
        end

      {combined_clauses, List.flatten(all_params)}
    else
      {[], []}
    end
  end

  @doc """
  Build a single correlated subquery for a subselect configuration.
  """
  @spec build_single_subselect(Types.t(), Types.subselect_selector()) ::
          {Types.iodata_with_markers(), Types.sql_params()}
  def build_single_subselect(selecto, subselect_config) do
    source_alias = "selecto_root"

    build_single_subselect(selecto, subselect_config, source_alias)
  end

  @spec build_single_subselect(Types.t(), Types.subselect_selector(), String.t()) ::
          {Types.iodata_with_markers(), Types.sql_params()}
  def build_single_subselect(selecto, subselect_config, source_alias) do
    # Build the complete subselect with aggregation function
    {subselect_iodata, subselect_params} =
      build_aggregated_subselect(selecto, subselect_config, source_alias)

    # Add alias for the subselect field
    field_with_alias = [
      "(",
      subselect_iodata,
      ") AS ",
      adapter_quote_identifier(selecto, subselect_config.alias)
    ]

    {field_with_alias, subselect_params}
  end

  @doc false
  def build_collection_value(selecto, config) do
    {sql, params} = build_aggregated_subselect(selecto, config, "selecto_root")
    {empty, empty_params} = render_empty_json_array!(selecto)
    {["COALESCE((", sql, "), ", empty, ")"], params ++ empty_params}
  end

  defp build_aggregated_subselect(selecto, subselect_config, source_alias) do
    target_table = get_target_table(selecto, subselect_config.target_schema)
    target_alias = generate_subquery_alias(subselect_config.target_schema)
    adapter_name = AdapterSupport.adapter_name(Map.get(selecto, :adapter))

    if Map.get(subselect_config, :limit) && adapter_name not in [:postgresql, :sqlite] &&
         not dialect_collection_limit?(selecto, subselect_config) do
      unsupported_collection!("this database cannot limit the rows of a collection per parent")
    end

    if subselect_config.format in [:json_agg, :array_agg] and
         Selecto.DialectSupport.query_hook?(Map.get(selecto, :adapter), :render_collection_query) do
      build_dialect_collection_query(
        selecto,
        subselect_config,
        source_alias,
        target_table,
        target_alias
      )
    else
      do_build_aggregated_subselect(
        selecto,
        subselect_config,
        source_alias,
        target_table,
        target_alias
      )
    end
  end

  defp do_build_aggregated_subselect(
         selecto,
         subselect_config,
         source_alias,
         target_table,
         target_alias
       ) do
    # Build SELECT fields for the subquery based on aggregation type
    {select_clause, select_params} =
      aggregate_select_clause(selecto, subselect_config, target_alias)

    # Build correlation WHERE clause
    {target_table, correlation_where, correlation_params} =
      correlated_source(
        selecto,
        subselect_config,
        target_table,
        target_alias,
        source_alias
      )

    # Build additional filters if specified
    {additional_where, additional_params} =
      build_additional_filters(
        selecto,
        subselect_config,
        target_alias
      )

    parent_primary_key =
      if Map.get(subselect_config, :after), do: root_parent_primary_key(selecto), else: nil

    {cursor_where, cursor_params} =
      build_collection_cursor_condition(
        selecto,
        subselect_config,
        target_alias,
        source_alias,
        parent_primary_key
      )

    # Combine all WHERE conditions
    all_where_conditions =
      [correlation_where] ++
        if(additional_where != [], do: [additional_where], else: []) ++
        if cursor_where != [], do: [cursor_where], else: []

    where_clause =
      case all_where_conditions do
        [single] -> single
        multiple -> Enum.intersperse(multiple, [" AND "])
      end

    # A per-parent limit belongs inside the correlated rowset, before JSON
    # aggregation. Limiting the aggregate query itself would not limit children.
    subselect_iodata = [
      "SELECT ",
      select_clause,
      " FROM ",
      collection_from_clause(
        selecto,
        subselect_config,
        target_table,
        target_alias,
        where_clause
      ),
      windowed_aggregate_limit(selecto, subselect_config)
    ]

    subselect_iodata =
      if guard = Map.get(subselect_config, :guard) do
        guarded_collection(
          selecto,
          subselect_config,
          guard,
          target_table,
          target_alias,
          where_clause,
          select_clause
        )
      else
        subselect_iodata
      end

    all_params = select_params ++ correlation_params ++ additional_params ++ cursor_params
    {subselect_iodata, all_params}
  end

  # The query is right; only this database cannot run it. An API answers 501.
  @spec unsupported_collection!(String.t()) :: no_return()
  defp unsupported_collection!(message) do
    message
    |> Selecto.Error.validation_error(%{unsupported_feature: :collection_limit})
    |> ScopeRefusal.unsupported!()
  end

  # Materialize only cap+1 scalar rows. Count and byte checks precede every JSON
  # constructor/aggregate in the CASE's selected branch. The native correlation
  # renderer supplies association policy, tenant pairing and fixed predicates.
  defp guarded_collection(selecto, config, guard, table, target_alias, where, aggregate) do
    adapter = AdapterSupport.adapter_name(Map.get(selecto, :adapter))

    unless adapter in [:postgresql, :sqlite],
      do: unsupported_collection!("this database cannot limit the size of a collection")

    q = &adapter_quote_identifier(selecto, to_string(&1))

    sizes =
      Enum.map(config.fields, fn field ->
        value = [target_alias, ".", q.(field)]

        case adapter do
          :postgresql -> ["COALESCE(octet_length(CAST(", value, " AS TEXT)),4)"]
          :sqlite -> ["COALESCE(length(CAST(", value, " AS BLOB)),4)"]
        end
      end)

    overhead = 2 + Enum.sum(Enum.map(config.fields, &(6 * byte_size(to_string(&1)) + 8)))
    row_bytes = [Integer.to_string(overhead), " + 6 * (", Enum.intersperse(sizes, " + "), ")"]
    too_large = Enum.map(sizes, &[&1, " > ", Integer.to_string(guard.max_scalar_bytes)])

    order_fields =
      Enum.map(stable_collection_order(selecto, config), fn
        {_direction, field} -> field
        field -> field
      end)

    fields =
      Enum.map(
        Enum.uniq(Enum.map(config.fields ++ order_fields, &to_string/1)),
        &[target_alias, ".", q.(&1)]
      )

    {order, []} = build_subquery_order_by(selecto, config, target_alias)

    [
      "WITH __selecto_children AS MATERIALIZED (SELECT ",
      Enum.intersperse(fields, ", "),
      " FROM ",
      table,
      " ",
      target_alias,
      " WHERE ",
      where,
      " ORDER BY ",
      order,
      " LIMIT ",
      Integer.to_string(config.limit),
      "), __selecto_budget AS (SELECT COUNT(*) AS n, COALESCE(SUM(",
      row_bytes,
      "),0) + 2 AS b, COALESCE(MAX(CASE WHEN ",
      Enum.intersperse(too_large, " OR "),
      " THEN 1 ELSE 0 END),0) AS bad FROM __selecto_children ",
      target_alias,
      ") SELECT CASE WHEN n > ",
      Integer.to_string(guard.max_rows),
      " OR b > ",
      Integer.to_string(guard.max_projected_bytes),
      " OR bad > 0 THEN NULL ELSE COALESCE((SELECT ",
      aggregate,
      " FROM __selecto_children ",
      target_alias,
      "), '[]') END FROM __selecto_budget"
    ]
  end

  defp build_json_object_pairs(selecto, subselect_config, target_alias) do
    field_pairs =
      Enum.map(subselect_config.fields, fn field ->
        field_key = escape_string(json_field_key(field))
        [field_key, ", ", nested_json_field_value(selecto, subselect_config, target_alias, field)]
      end)

    {nested_pairs, nested_params} =
      subselect_config
      |> nested_subselects()
      |> Enum.map(&build_nested_json_pair(selecto, subselect_config, &1, target_alias))
      |> Enum.unzip()

    joined_pairs =
      Enum.map(CollectionJoins.joined(subselect_config), fn item ->
        [
          escape_string(item.key),
          ", ",
          joined_json_value(selecto, subselect_config, target_alias, item)
        ]
      end)

    {field_pairs ++ joined_pairs ++ nested_pairs, List.flatten(nested_params)}
  end

  defp nested_json_field_value(selecto, subselect_config, target_alias, field) do
    if field in Map.get(subselect_config, :text_fields, []) do
      field_sql = [target_alias, ".", adapter_quote_identifier(selecto, to_string(field))]
      ["CAST(", field_sql, " AS TEXT)"]
    else
      json_item(selecto, subselect_config, target_alias, field)
    end
  end

  defp joined_json_value(selecto, config, target_alias, item) do
    path = config_join_path!(selecto, config)
    column = CollectionJoins.column(selecto, config, path, item) || %{}
    type = Map.get(column, :type) || Map.get(column, "type")

    # Ordered and limited rows come from a derived table that has the field already.
    field_sql =
      if rowset?(selecto, config),
        do: [target_alias, ".", adapter_quote_identifier(selecto, item.key)],
        else: joined_column(selecto, config, target_alias, item)

    value =
      if sqlite?(selecto) and JsonOperations.json_type?(type),
        do: json_value!(selecto, field_sql),
        else: field_sql

    exact_json_field_value(selecto, type, value)
  end

  defp joined_column(selecto, config, target_alias, item) do
    [
      CollectionJoins.joined_alias(config, target_alias, item.path),
      ".",
      adapter_quote_identifier(selecto, to_string(item.field))
    ]
  end

  # Whether `collection_from_clause/5` reads the rows from a derived table.
  defp rowset?(selecto, config) do
    limit = Map.get(config, :limit)
    adapter = Map.get(selecto, :adapter)

    if sqlite?(selecto),
      do: not is_nil(limit) or Map.get(config, :order_by, []) != [],
      else:
        not is_nil(limit) and
          (AdapterSupport.adapter_name(adapter) == :postgresql or
             AdapterSupport.supports_feature?(adapter, :correlated_derived_table))
  end

  # The target's table and those of its joined fields.
  defp source_rows(selecto, config, table, target_alias) do
    case CollectionJoins.joined(config) do
      [] ->
        [table, " ", target_alias]

      _ ->
        path = config_join_path!(selecto, config)
        CollectionJoins.from(selecto, config, path, table, target_alias)
    end
  end

  # A field in a JSON list, alone or in the object of its row.
  defp json_item(selecto, subselect_config, target_alias, field) do
    schema = get_target_schema_config(selecto, subselect_config.target_schema)
    column = column_config(Map.get(schema, :columns) || %{}, field)
    type = if is_map(column), do: Map.get(column, :type) || Map.get(column, "type")

    exact_json_field_value(
      selecto,
      type,
      json_element(selecto, subselect_config, target_alias, field)
    )
  end

  # A field as an element of a JSON array or object. SQLite holds a JSON value as
  # text, and would put it into the document as a string.
  defp json_element(selecto, subselect_config, target_alias, field) do
    field_sql = [target_alias, ".", adapter_quote_identifier(selecto, to_string(field))]

    if sqlite?(selecto) and json_field?(selecto, subselect_config, field),
      do: json_value!(selecto, field_sql),
      else: field_sql
  end

  defp json_field?(selecto, subselect_config, field) do
    schema = get_target_schema_config(selecto, subselect_config.target_schema)

    Enum.any?(Map.get(schema, :columns) || %{}, fn {name, column} ->
      to_string(name) == to_string(field) and is_map(column) and
        JsonOperations.json_type?(Map.get(column, :type) || Map.get(column, "type"))
    end)
  end

  # The columns of a domain are keyed by atoms or by text, as fields are named.
  defp column_config(columns, field) do
    Map.get(columns, field) ||
      Enum.find_value(columns, fn {name, column} ->
        if to_string(name) == to_string(field), do: column
      end)
  end

  defp json_value!(selecto, value_sql) do
    {value_sql, []} =
      render_json_operation!(selecto, %JsonOperation{
        operation: :json_value,
        clause: :select,
        options: %{column_sql: value_sql}
      })

    value_sql
  end

  defp sqlite?(selecto), do: AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :sqlite

  defp exact_json_field_value(selecto, type, field_sql) do
    if type in [:decimal, :numeric, :number, "decimal", "numeric", "number"] and
         AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :postgresql do
      # JSON decoders commonly turn JSON numeric literals into IEEE floats.
      # Project declared exact decimals as strings before JSON serialization.
      {value_sql, []} =
        render_json_operation!(selecto, %JsonOperation{
          operation: :json_exact_decimal_value,
          clause: :select,
          options: %{column_sql: field_sql}
        })

      value_sql
    else
      field_sql
    end
  end

  defp build_nested_json_pair(selecto, parent_config, child_config, parent_alias) do
    child_key = nested_key(child_config)
    child_alias = nested_alias(parent_alias, child_key)
    {child_select, child_params} = build_nested_json_agg(selecto, child_config, child_alias)
    child_table = get_target_table(selecto, child_config.target_schema)

    {child_table, correlation_where, correlation_params} =
      build_nested_correlation_condition(
        selecto,
        parent_config,
        child_config,
        child_table,
        parent_alias,
        child_alias
      )

    {additional_where, additional_params} =
      build_additional_filters(selecto, child_config, child_alias)

    parent_primary_key =
      if Map.get(child_config, :after) do
        get_target_schema_config(selecto, parent_config.target_schema).primary_key
      end

    {cursor_where, cursor_params} =
      build_collection_cursor_condition(
        selecto,
        child_config,
        child_alias,
        parent_alias,
        parent_primary_key
      )

    where_clause =
      build_combined_where_clause(
        build_combined_where_clause(correlation_where, additional_where),
        cursor_where
      )

    {empty_json, empty_params} = render_empty_json_array!(selecto)

    subquery = [
      "COALESCE((SELECT ",
      child_select,
      " FROM ",
      collection_from_clause(selecto, child_config, child_table, child_alias, where_clause),
      windowed_aggregate_limit(selecto, child_config),
      "), ",
      empty_json,
      ")"
    ]

    # SQLite does not promise that a subquery's value keeps its JSON type, and
    # from 3.54 it does not: json_object would hold the array as a string.
    subquery =
      if sqlite?(selecto),
        do: ["json(", subquery, ")"],
        else: subquery

    {[escape_string(child_key), ", ", subquery],
     child_params ++ correlation_params ++ additional_params ++ cursor_params ++ empty_params}
  end

  defp build_nested_json_agg(selecto, subselect_config, target_alias) do
    cond do
      subselect_config.format == :json_agg and
        length(subselect_config.fields) == 1 and nested_subselects(subselect_config) == [] ->
        [field] = subselect_config.fields

        render_json_aggregate!(
          selecto,
          json_item(selecto, subselect_config, target_alias, field),
          subselect_config,
          target_alias
        )

      subselect_config.format == :json_agg ->
        {json_pairs, nested_params} =
          build_json_object_pairs(selecto, subselect_config, target_alias)

        {json_object, object_params} = render_json_object!(selecto, json_pairs)

        {json_build, aggregate_params} =
          render_json_aggregate!(selecto, json_object, subselect_config, target_alias)

        {json_build, nested_params ++ object_params ++ aggregate_params}

      true ->
        raise ArgumentError,
              "Nested subselects currently require json_agg format, got #{inspect(subselect_config.format)}"
    end
  end

  defp render_json_aggregate!(selecto, expression, subselect_config, target_alias) do
    {order_by_sql, []} = build_subquery_order_by(selecto, subselect_config, target_alias)

    # SQLite consumes the ordered derived relation below, which also works
    # before aggregate ORDER BY was added in SQLite 3.44.
    order_by_sql =
      if AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :sqlite,
        do: nil,
        else: order_by_sql

    options = %{column_sql: expression, order_by_sql: order_by_sql}

    # Dialects that bound the aggregate itself (MariaDB's JSON_ARRAYAGG ...
    # LIMIT) receive the per-parent limit with the ordering.
    options =
      if AdapterSupport.supports_feature?(Map.get(selecto, :adapter), :json_agg_limit),
        do: Map.put(options, :limit, Map.get(subselect_config, :limit)),
        else: options

    render_json_operation!(selecto, %JsonOperation{
      operation: :json_agg,
      clause: :select,
      options: options
    })
  end

  # Per-parent limits beyond PostgreSQL and SQLite are adapter-declared:
  # `:correlated_derived_table` limits a correlated derived rowset (MySQL
  # 8.0.14+), and `:json_agg_limit` limits the JSON aggregate itself.
  defp dialect_collection_limit?(selecto, config) do
    adapter = Map.get(selecto, :adapter)

    AdapterSupport.supports_feature?(adapter, :correlated_derived_table) or
      (json_rendered?(selecto, config) and
         AdapterSupport.supports_feature?(adapter, :json_agg_limit))
  end

  # A dialect whose ordered JSON aggregate is a full-frame window function
  # (MySQL's JSON_ARRAYAGG has no ORDER BY) repeats the whole array on every
  # row of the scalar subquery, so the subquery reads one of them.
  defp windowed_aggregate_limit(selecto, config) do
    {order_by_sql, []} = build_subquery_order_by(selecto, config, "selecto_window_order")

    if json_rendered?(selecto, config) and order_by_sql != [] and
         AdapterSupport.supports_feature?(Map.get(selecto, :adapter), :windowed_json_agg),
       do: " LIMIT 1",
       else: []
  end

  defp collection_from_clause(selecto, config, table, target_alias, where_clause) do
    adapter_name = AdapterSupport.adapter_name(Map.get(selecto, :adapter))
    limit = Map.get(config, :limit)

    if adapter_name == :sqlite and
         (Map.get(config, :order_by, []) != [] or not is_nil(limit)) and
         (is_nil(limit) or (is_integer(limit) and limit > 0)) do
      {order_by_sql, []} = build_subquery_order_by(selecto, config, target_alias)

      [
        "(SELECT ",
        collection_projection(selecto, config, target_alias),
        " FROM ",
        source_rows(selecto, config, table, target_alias),
        " WHERE ",
        where_clause,
        " ORDER BY ",
        order_by_sql,
        if(limit, do: [" LIMIT ", Integer.to_string(limit)], else: []),
        ") ",
        target_alias
      ]
    else
      collection_from_clause_with_limit(selecto, config, table, target_alias, where_clause)
    end
  end

  defp collection_from_clause_with_limit(selecto, config, table, target_alias, where_clause) do
    case Map.get(config, :limit) do
      nil ->
        [source_rows(selecto, config, table, target_alias), " WHERE ", where_clause]

      limit when is_integer(limit) and limit > 0 ->
        adapter = Map.get(selecto, :adapter)

        limited_collection_source(
          selecto,
          config,
          table,
          target_alias,
          where_clause,
          limit,
          adapter
        )

      _ ->
        raise ArgumentError, "per-parent collection limit must be a positive integer"
    end
  end

  defp limited_collection_rowset(selecto, config, table, target_alias, where_clause, limit) do
    {order_by_sql, []} = build_subquery_order_by(selecto, config, target_alias)

    [
      "(SELECT ",
      collection_projection(selecto, config, target_alias),
      " FROM ",
      source_rows(selecto, config, table, target_alias),
      " WHERE ",
      where_clause,
      " ORDER BY ",
      order_by_sql,
      " LIMIT ",
      Integer.to_string(limit),
      ") ",
      target_alias
    ]
  end

  # The ordered rowset needs only output, ordering and child-correlation
  # columns. Selecting table.* also requests unrelated, ungranted columns.
  defp collection_projection(selecto, config, target_alias) do
    relation = get_target_schema_config(selecto, config.target_schema)

    order_fields =
      Enum.map(stable_collection_order(selecto, config), fn
        {_direction, field} -> field
        field -> field
      end)

    child_fields =
      Enum.flat_map(nested_subselects(config), fn child ->
        path = nested_join_path!(selecto, config, child)
        {:ok, [edge | _]} = resolve_join_edges(selecto, relation, path, [])
        association = bridge_join_through!(edge.association_id, edge.association)

        boundary =
          Join.association_boundary!(
            edge.association_id,
            association,
            relation,
            edge.target_relation,
            selecto.domain
          )

        tenant_source =
          case boundary[:tenant_scope] do
            {source, _target} -> source
            nil -> nil
          end

        [
          association.owner_key,
          boundary[:source_scope_key],
          tenant_source,
          get_in(association, [:through, :source_scope_key]),
          if(Map.get(child, :after), do: relation.primary_key)
        ]
      end)

    fields =
      (config.fields ++ order_fields ++ child_fields)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    joined =
      Enum.map(CollectionJoins.joined(config), fn item ->
        [
          joined_column(selecto, config, target_alias, item),
          " AS ",
          adapter_quote_identifier(selecto, item.key)
        ]
      end)

    case Enum.map(fields, &[target_alias, ".", adapter_quote_identifier(selecto, &1)]) ++ joined do
      [] -> "1"
      columns -> Enum.intersperse(columns, ", ")
    end
  end

  defp render_json_object!(selecto, pairs) do
    render_json_operation!(selecto, %JsonOperation{
      operation: :json_build_object,
      clause: :select,
      options: %{pairs_sql: Enum.intersperse(pairs, [", "])}
    })
  end

  defp render_empty_json_array!(selecto) do
    render_json_operation!(selecto, %JsonOperation{
      operation: :json_empty_array,
      clause: :select
    })
  end

  defp render_json_operation!(selecto, operation) do
    selecto.adapter
    |> Selecto.DialectSupport.render_json(:render_json_operation, operation, selecto)
    |> unwrap_dialect_fragment!()
  end

  defp render_collection_aggregate!(selecto, operation, expression, opts) do
    {order_by, opts} = Keyword.pop(opts, :order_by, [])

    fragment = %CollectionOperation{
      operation: operation,
      clause: :select,
      column: expression,
      distinct: false,
      order_by: order_by,
      options: Map.new(opts)
    }

    selecto.adapter
    |> Selecto.DialectSupport.render_collection_operation(fragment, selecto)
    |> unwrap_dialect_fragment!()
  end

  defp unwrap_dialect_fragment!({:ok, {iodata, params}}), do: {iodata, params}
  defp unwrap_dialect_fragment!({:ok, iodata}), do: {iodata, []}

  defp unwrap_dialect_fragment!({:error, %Selecto.Error{} = error}),
    do: ScopeRefusal.unsupported!(error)

  defp unwrap_dialect_fragment!({:error, reason}),
    do: raise(ArgumentError, "unsupported subselect dialect fragment: #{inspect(reason)}")

  defp build_nested_correlation_condition(
         selecto,
         parent_config,
         child_config,
         child_table,
         parent_alias,
         child_alias
       ) do
    parent_schema_config = get_target_schema_config(selecto, parent_config.target_schema)
    child_path = nested_join_path!(selecto, parent_config, child_config)

    with {:ok, edges} <- resolve_join_edges(selecto, parent_schema_config, child_path, []),
         :ok <-
           validate_correlation_target(
             selecto,
             List.last(edges).association.queryable,
             child_config.target_schema
           ) do
      {child_table, condition} =
        case edges do
          [edge] ->
            joined_edge(selecto, edge, child_table, child_alias, parent_alias)

          _ ->
            {intermediate_edges, [final_edge]} = Enum.split(edges, -1)

            {join_clauses, start_correlation, end_correlation} =
              render_join_chain(
                selecto,
                intermediate_edges,
                final_edge,
                parent_alias,
                child_alias
              )

            {child_table,
             [
               "EXISTS (SELECT 1 FROM ",
               join_clauses,
               " WHERE ",
               start_correlation,
               " AND ",
               end_correlation,
               ")"
             ]}
        end

      {child_table, condition, []}
    else
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp nested_join_path!(selecto, parent_config, child_config) do
    parent_path = config_join_path!(selecto, parent_config)
    child_path = config_join_path!(selecto, child_config)

    cond do
      length(child_path) > length(parent_path) and
          Enum.take(child_path, length(parent_path)) == parent_path ->
        Enum.drop(child_path, length(parent_path))

      length(child_path) == 1 ->
        child_path

      true ->
        raise ArgumentError,
              "Nested subselect path #{inspect(child_path)} must extend its parent path #{inspect(parent_path)}"
    end
  end

  defp config_join_path!(selecto, config) do
    case Map.get(config, :join_path) do
      path when is_list(path) and path != [] ->
        normalize_join_path(path)

      _ ->
        case Selecto.Subselect.resolve_join_path(selecto, config.target_schema) do
          {:ok, path} -> normalize_join_path(path)
          {:error, reason} -> raise ArgumentError, reason
        end
    end
  end

  defp nested_subselects(config), do: Map.get(config, :nested, Map.get(config, "nested", []))

  defp nested_key(config) do
    Map.get(config, :key) ||
      Map.get(config, "key") ||
      Map.get(config, :alias) ||
      Map.get(config, "alias") ||
      Map.get(config, :join_path, []) |> List.last() |> to_string()
  end

  defp nested_alias(parent_alias, child_key) do
    safe_child =
      child_key
      |> to_string()
      |> String.replace(~r/[^A-Za-z0-9_]+/, "_")

    "#{parent_alias}_#{safe_child}"
  end

  defp normalize_join_path(path) when is_list(path), do: Enum.map(path, &normalize_join_segment/1)
  defp normalize_join_path(_path), do: []

  defp normalize_join_segment(segment) when is_atom(segment), do: segment

  defp normalize_join_segment(segment) do
    segment |> to_string() |> String.to_existing_atom()
  rescue
    ArgumentError -> to_string(segment)
  end

  defp fetch_equivalent_key(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        Enum.find_value(map, fn {candidate, value} ->
          equivalent_key_value(candidate, key, value)
        end)
    end
  end

  defp equivalent_key?(left, right) when is_atom(left) and is_binary(right),
    do: Atom.to_string(left) == right

  defp equivalent_key?(left, right) when is_binary(left) and is_atom(right),
    do: left == Atom.to_string(right)

  defp equivalent_key?(_left, _right), do: false

  defp json_field_key(field) do
    field
    |> to_string()
    |> String.split(".")
    |> List.last()
  end

  defp build_dialect_collection_query(selecto, config, source_alias, table, target_alias) do
    if CollectionJoins.joined(config) != [],
      do: raise(ArgumentError, "this adapter has no joined fields in a collection")

    {table, correlation, correlation_params} =
      correlated_source(selecto, config, table, target_alias, source_alias)

    {additional, additional_params} = build_additional_filters(selecto, config, target_alias)

    fields =
      if config.format == :array_agg do
        [field] = config.fields
        [field]
      else
        config.fields
      end

    projections =
      Enum.map(fields, fn field ->
        field_string = to_string(field)
        schema = get_target_schema_config(selecto, config.target_schema)

        expression =
          case Selecto.Json.parse_field_reference(field_string, schema) do
            {:json_path, column, path} ->
              Selecto.Json.build_extraction(column, path,
                adapter: Map.get(selecto, :adapter),
                table_alias: target_alias
              )

            {:regular, _} ->
              [target_alias, ".", adapter_quote_identifier(selecto, field_string)]
          end

        alias_name = field_string |> String.split(".") |> List.last()
        {expression, adapter_quote_identifier(selecto, alias_name)}
      end)

    fragment = %Selecto.Dialect.Query.Collection{
      format: config.format,
      fields: projections,
      table: table,
      table_alias: target_alias,
      where: build_combined_where_clause(correlation, additional),
      params: correlation_params ++ additional_params
    }

    selecto.adapter
    |> Selecto.DialectSupport.render_collection_query(fragment, selecto)
    |> unwrap_dialect_fragment!()
  end

  defp build_combined_where_clause(correlation_where, additional_where) do
    all_where_conditions =
      [correlation_where] ++ if additional_where != [], do: [additional_where], else: []

    case all_where_conditions do
      [single] -> single
      multiple -> Enum.intersperse(multiple, [" AND "])
    end
  end

  @doc """
  Build the correlated subquery that fetches related data.
  """
  @spec build_correlated_subquery(Types.t(), Types.subselect_selector()) ::
          {Types.iodata_with_markers(), Types.sql_params()}
  def build_correlated_subquery(selecto, subselect_config) do
    source_alias = "selecto_root"

    build_correlated_subquery(selecto, subselect_config, source_alias)
  end

  @spec build_correlated_subquery(Types.t(), Types.subselect_selector(), String.t()) ::
          {Types.iodata_with_markers(), Types.sql_params()}
  def build_correlated_subquery(selecto, subselect_config, source_alias) do
    target_table = get_target_table(selecto, subselect_config.target_schema)
    target_alias = generate_subquery_alias(subselect_config.target_schema)

    # Build SELECT fields for the subquery
    {select_fields, select_params} =
      build_subquery_select_fields(selecto, subselect_config, target_alias)

    # Build correlation WHERE clause
    {target_table, correlation_where, correlation_params} =
      correlated_source(
        selecto,
        subselect_config,
        target_table,
        target_alias,
        source_alias
      )

    # Build additional filters if specified
    {additional_where, additional_params} =
      build_additional_filters(
        selecto,
        subselect_config,
        target_alias
      )

    # Build ORDER BY if specified
    {order_clause, order_params} =
      build_subquery_order_by(
        selecto,
        subselect_config,
        target_alias
      )

    # Combine all WHERE conditions
    all_where_conditions =
      [correlation_where] ++
        if additional_where != [], do: [additional_where], else: []

    where_clause =
      case all_where_conditions do
        [single] -> single
        multiple -> Enum.intersperse(multiple, [" AND "])
      end

    base_subquery = [
      "SELECT ",
      select_fields,
      " FROM ",
      target_table,
      " ",
      target_alias,
      " WHERE ",
      where_clause
    ]

    subquery_iodata =
      if order_clause != [] do
        base_subquery ++ [" ORDER BY ", order_clause]
      else
        base_subquery
      end

    all_params = select_params ++ correlation_params ++ additional_params ++ order_params
    {subquery_iodata, all_params}
  end

  @doc """
  Wrap subquery results in the appropriate aggregation function.
  """
  @spec wrap_in_aggregation(
          Types.iodata_with_markers(),
          Types.sql_params(),
          Types.subselect_format(),
          Types.subselect_selector()
        ) ::
          {Types.iodata_with_markers(), Types.sql_params()}
  def wrap_in_aggregation(subquery_iodata, subquery_params, format, _config) do
    case format do
      :json_agg ->
        {["(", subquery_iodata, ")"], subquery_params}

      :array_agg ->
        {["(", subquery_iodata, ")"], subquery_params}

      :string_agg ->
        {["(", subquery_iodata, ")"], subquery_params}

      :count ->
        # For count, we need to modify the SELECT clause
        count_subquery =
          String.replace(
            IO.iodata_to_binary(subquery_iodata),
            "SELECT ",
            "SELECT count(*) FROM (SELECT "
          )

        count_subquery = count_subquery <> ") _count_sub"
        {[count_subquery], subquery_params}
    end
  end

  @doc """
  Resolve the join condition needed to correlate the subquery with the main query.
  """
  @spec resolve_join_condition(Types.t(), atom()) ::
          {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def resolve_join_condition(selecto, target_schema) do
    # Find the relationship path from source to target
    case Selecto.Subselect.resolve_join_path(selecto, target_schema) do
      {:ok, join_path} ->
        # Get the final connection fields
        {source_field, target_field} = get_connection_fields(selecto, target_schema, join_path)
        {:ok, {source_field, target_field}}

      {:error, reason} ->
        {:error, "Cannot resolve join condition: #{reason}"}
    end
  end

  @spec resolve_join_condition_with_path(Types.t(), atom()) ::
          {:ok, Types.iodata_with_markers()} | {:error, String.t()}
  def resolve_join_condition_with_path(selecto, target_schema) do
    source_alias = "selecto_root"

    resolve_join_condition_with_path(selecto, target_schema, source_alias, nil)
  end

  @spec resolve_join_condition_with_path(Types.t(), atom(), String.t()) ::
          {:ok, Types.iodata_with_markers()} | {:error, String.t()}
  def resolve_join_condition_with_path(selecto, target_schema, source_alias) do
    resolve_join_condition_with_path(selecto, target_schema, source_alias, nil)
  end

  @spec resolve_join_condition_with_path(Types.t(), atom(), String.t(), [atom()] | nil) ::
          {:ok, Types.iodata_with_markers()} | {:error, String.t()}
  def resolve_join_condition_with_path(selecto, target_schema, source_alias, explicit_join_path) do
    if is_list(explicit_join_path) and explicit_join_path != [] do
      build_join_condition_from_path(selecto, target_schema, explicit_join_path, source_alias)
    else
      do_resolve_join_condition_with_path(selecto, target_schema, source_alias)
    end
  end

  defp do_resolve_join_condition_with_path(selecto, target_schema, source_alias) do
    # Use join path resolution for all cases
    case Selecto.Subselect.resolve_join_path(selecto, target_schema) do
      {:ok, []} ->
        # Direct relationship - build simple correlation
        build_direct_correlation(selecto, target_schema, source_alias)

      {:ok, [single_schema]} when single_schema == target_schema ->
        # Single-step direct foreign key relationship
        build_direct_correlation(selecto, target_schema, source_alias)

      {:ok, join_path} ->
        # Multi-step relationship - build EXISTS condition
        build_exists_correlation(selecto, target_schema, join_path, source_alias)

      {:error, reason} ->
        {:error, "Cannot resolve join condition: #{reason}"}
    end
  end

  defp build_join_condition_from_path(selecto, target_schema, [assoc_name], source_alias) do
    build_direct_correlation_with_assoc(selecto, target_schema, assoc_name, source_alias)
  end

  defp build_join_condition_from_path(selecto, target_schema, join_path, source_alias) do
    build_exists_correlation(selecto, target_schema, join_path, source_alias)
  end

  # Private helper functions

  # Removed application-specific correlation functions.
  # These should be handled by the general join path resolution above.

  defp build_direct_correlation(selecto, target_schema, source_alias) do
    target_alias = generate_subquery_alias(target_schema)

    current_schema_config = selecto.domain.source
    association = Map.get(current_schema_config.associations, target_schema)

    if association do
      ensure_correlation_target!(selecto, association.queryable, target_schema)

      condition =
        build_association_correlation_condition(
          selecto,
          target_schema,
          association,
          current_schema_config,
          get_target_schema_config(selecto, association.queryable),
          target_alias,
          source_alias
        )

      {:ok, condition}
    else
      # No association found - raise error instead of using incorrect fallback
      {:error,
       "Cannot find association from #{inspect(current_schema_config.source_table)} to #{target_schema}"}
    end
  end

  # Build direct correlation when we already know the association name
  defp build_direct_correlation_with_assoc(selecto, target_schema, assoc_name, source_alias) do
    target_alias = generate_subquery_alias(target_schema)

    current_schema_config = selecto.domain.source
    association = Map.get(current_schema_config.associations, assoc_name)

    if association do
      ensure_correlation_target!(selecto, association.queryable, target_schema)

      condition =
        build_association_correlation_condition(
          selecto,
          assoc_name,
          association,
          current_schema_config,
          get_target_schema_config(selecto, association.queryable),
          target_alias,
          source_alias
        )

      {:ok, condition}
    else
      # No association found
      {:error,
       "Cannot find association #{assoc_name} from #{inspect(current_schema_config.source_table)}"}
    end
  end

  defp build_association_correlation_condition(
         selecto,
         association_id,
         association,
         source_relation,
         target_relation,
         target_alias,
         source_alias,
         join_table \\ :exists
       ) do
    # Resolve the relation boundary through the schema (scope keys and tenant
    # pair, validated against both relations), then render the shared
    # domain-owned association predicate (through bridges, policies, quoting).
    association = bridge_join_through!(association_id, association)

    association =
      Map.merge(
        association,
        Join.association_boundary!(
          association_id,
          association,
          source_relation,
          target_relation,
          selecto.domain
        )
      )

    Association.predicate(
      selecto,
      association,
      target_alias,
      source_alias,
      %{source: source_relation, target: target_relation, join_table: join_table}
    )
  end

  # A many-to-many `join_through` association correlates through its join
  # table, as a through bridge, never by matching the target key to the owner
  # key directly.
  defp bridge_join_through!(association_id, %{join_through: table} = association) do
    table =
      cond do
        is_binary(table) -> table
        is_atom(table) and function_exported?(table, :__schema__, 1) -> table.__schema__(:source)
        true -> nil
      end

    case Map.get(association, :join_keys) do
      [{owner_fk, owner_key}, {related_fk, related_key} | _] when is_binary(table) ->
        association
        |> Map.drop([:join_through, :join_keys])
        |> Map.merge(%{
          owner_key: owner_key,
          related_key: related_key,
          through: %{table: table, owner_key: owner_fk, related_key: related_fk}
        })

      _ ->
        raise ArgumentError,
              "many-to-many association #{inspect(association_id)} needs a join table and " <>
                "join_keys to correlate a subselect"
    end
  end

  defp bridge_join_through!(_association_id, association), do: association

  defp build_exists_correlation(selecto, target_schema, [assoc_name], source_alias) do
    build_direct_correlation_with_assoc(selecto, target_schema, assoc_name, source_alias)
  end

  defp build_exists_correlation(selecto, target_schema, join_path, source_alias) do
    target_alias = generate_subquery_alias(target_schema)

    case build_join_chain(selecto, join_path, source_alias, target_schema, target_alias) do
      {:ok, {join_clauses, start_correlation, end_correlation}} ->
        {:ok,
         [
           "EXISTS (SELECT 1 FROM ",
           join_clauses,
           " WHERE ",
           start_correlation,
           " AND ",
           end_correlation,
           ")"
         ]}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_join_chain(selecto, join_path, source_alias, target_schema, target_alias) do
    if length(join_path) < 2 do
      {:error, "Multi-step path must have at least 2 associations"}
    else
      with {:ok, edges} <- resolve_join_edges(selecto, selecto.domain.source, join_path, []),
           :ok <-
             validate_correlation_target(
               selecto,
               List.last(edges).association.queryable,
               target_schema
             ) do
        {intermediate_edges, [final_edge]} = Enum.split(edges, -1)

        {:ok,
         render_join_chain(selecto, intermediate_edges, final_edge, source_alias, target_alias)}
      end
    end
  end

  defp resolve_join_edges(_selecto, _current_relation, [], edges), do: {:ok, edges}

  defp resolve_join_edges(selecto, current_relation, [association_id | remaining_path], edges) do
    case fetch_equivalent_key(current_relation.associations || %{}, association_id) do
      nil ->
        {:error,
         "No association found from #{current_relation.source_table} to #{association_id}"}

      association ->
        case fetch_equivalent_key(selecto.domain.schemas, association.queryable) do
          nil ->
            {:error,
             "Schema #{association.queryable} not found in domain (from association #{association_id})"}

          target_relation ->
            edge = %{
              association_id: association_id,
              association: association,
              source_relation: current_relation,
              target_relation: target_relation
            }

            resolve_join_edges(selecto, target_relation, remaining_path, edges ++ [edge])
        end
    end
  end

  defp render_join_chain(
         selecto,
         [first_edge | remaining_edges],
         final_edge,
         source_alias,
         target_alias
       ) do
    reserved_aliases = [source_alias, target_alias]
    first_alias = available_join_alias(first_edge.association_id, reserved_aliases)
    first_table = [relation_table(selecto, first_edge.target_relation), " ", first_alias]
    start_correlation = edge_correlation(selecto, first_edge, first_alias, source_alias)

    {join_clauses, parent_alias, _aliases} =
      remaining_edges
      |> Enum.reduce({[first_table], first_alias, [first_alias | reserved_aliases]}, fn edge,
                                                                                        {clauses,
                                                                                         parent_alias,
                                                                                         aliases} ->
        join_alias = available_join_alias(edge.association_id, aliases)

        join_clause = [
          " INNER JOIN ",
          relation_table(selecto, edge.target_relation),
          " ",
          join_alias,
          " ON ",
          edge_correlation(selecto, edge, join_alias, parent_alias)
        ]

        {clauses ++ [join_clause], join_alias, [join_alias | aliases]}
      end)

    # Bind the selected row through the final association itself. An internal
    # target row with the same primary key does not establish path membership.
    end_correlation = edge_correlation(selecto, final_edge, target_alias, parent_alias)
    {join_clauses, start_correlation, end_correlation}
  end

  defp available_join_alias(association_id, aliases) do
    base_alias = "j_#{association_id}"
    occupied_aliases = MapSet.new(aliases, &String.downcase/1)

    Enum.find_value(0..length(aliases), fn index ->
      candidate = if index == 0, do: base_alias, else: "#{base_alias}_#{index}"
      if MapSet.member?(occupied_aliases, String.downcase(candidate)), do: nil, else: candidate
    end)
  end

  defp edge_correlation(selecto, edge, target_alias, source_alias, join_table \\ :exists) do
    build_association_correlation_condition(
      selecto,
      edge.association_id,
      edge.association,
      edge.source_relation,
      edge.target_relation,
      target_alias,
      source_alias,
      join_table
    )
  end

  defp validate_correlation_target(selecto, actual_schema, target_schema) do
    actual_relation = get_target_schema_config(selecto, actual_schema)
    target_relation = get_target_schema_config(selecto, target_schema)

    if actual_relation.source_table == target_relation.source_table do
      :ok
    else
      {:error,
       "Join path terminates at #{actual_schema}, which does not match target schema #{target_schema}"}
    end
  end

  defp ensure_correlation_target!(selecto, actual_schema, target_schema) do
    case validate_correlation_target(selecto, actual_schema, target_schema) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp build_subquery_select_fields(selecto, subselect_config, target_alias) do
    case subselect_config.format do
      :json_agg ->
        build_json_select_fields(selecto, subselect_config.fields, target_alias)

      :count ->
        # For count, we just need any field
        {["1"], []}

      _ ->
        build_simple_select_fields(selecto, subselect_config.fields, target_alias)
    end
  end

  defp build_json_select_fields(selecto, fields, target_alias) do
    case fields do
      [single_field] ->
        # Single field - return the value directly for json_agg
        field_name = adapter_quote_identifier(selecto, to_string(single_field))
        {[target_alias, ".", field_name], []}

      multiple_fields ->
        # Multiple fields - build JSON object
        json_pairs =
          Enum.map(multiple_fields, fn field ->
            field_name = adapter_quote_identifier(selecto, to_string(field))
            # Use literal string for field key, not parameter
            field_key = escape_string(to_string(field))
            [field_key, ", ", target_alias, ".", field_name]
          end)

        render_json_object!(selecto, json_pairs)
    end
  end

  defp build_simple_select_fields(selecto, fields, target_alias) do
    field_clauses =
      Enum.map(fields, fn field ->
        field_name = adapter_quote_identifier(selecto, to_string(field))
        [target_alias, ".", field_name]
      end)

    select_clause =
      case field_clauses do
        [single] -> single
        multiple -> Enum.intersperse(multiple, [", "])
      end

    {select_clause, []}
  end

  # The table of a list and the condition that ties it to the outer row. When one
  # association leads there through a join table, that table stands beside the
  # target, so a row is listed as often as its pair is stored. A longer path stays
  # an EXISTS: it lists the rows that the path reaches, each of them once.
  defp correlated_source(selecto, subselect_config, table, target_alias, source_alias) do
    source = selecto.domain.source

    with [association_id] <- list_path(selecto, subselect_config),
         %{} = association <- Map.get(source.associations || %{}, association_id),
         %{through: %{}} = association <- bridge_join_through!(association_id, association) do
      ensure_correlation_target!(
        selecto,
        association.queryable,
        subselect_config.target_schema
      )

      edge = %{
        association_id: association_id,
        association: association,
        source_relation: source,
        target_relation: get_target_schema_config(selecto, association.queryable)
      }

      {table, condition} = joined_edge(selecto, edge, table, target_alias, source_alias)
      {table, condition, []}
    else
      _direct_or_longer ->
        {condition, params} =
          build_correlation_condition(selecto, subselect_config, target_alias, source_alias)

        {table, condition, params}
    end
  end

  defp list_path(selecto, %{target_schema: target_schema} = subselect_config) do
    path =
      case Map.get(subselect_config, :join_path) do
        [_ | _] = path -> path
        _ -> selecto |> Selecto.Subselect.resolve_join_path(target_schema) |> elem(1)
      end

    if path == [], do: [target_schema], else: path
  end

  defp joined_edge(selecto, edge, table, target_alias, source_alias) do
    association = bridge_join_through!(edge.association_id, edge.association)

    case Association.bridge_source(selecto, association, target_alias) do
      {_table, pair} ->
        {[Association.bridge_prefix(selecto, association, target_alias), table],
         [pair, " AND ", edge_correlation(selecto, edge, target_alias, source_alias, :joined)]}

      nil ->
        {table, edge_correlation(selecto, edge, target_alias, source_alias)}
    end
  end

  defp build_correlation_condition(selecto, subselect_config, _target_alias, source_alias) do
    case resolve_join_condition_with_path(
           selecto,
           subselect_config.target_schema,
           source_alias,
           Map.get(subselect_config, :join_path)
         ) do
      {:ok, condition_sql} ->
        {condition_sql, []}

      {:error, reason} ->
        # This should not happen if domain is properly configured
        # Raise an error instead of using an incorrect fallback
        raise ArgumentError, "Cannot build correlation condition for subselect: #{reason}"
    end
  end

  defp build_additional_filters(selecto, subselect_config, target_alias) do
    case Map.get(subselect_config, :filters, []) do
      [] ->
        {[], []}

      filters ->
        # Build WHERE conditions for additional filters
        build_filter_conditions(selecto, filters, target_alias)
    end
  end

  defp build_subquery_order_by(selecto, subselect_config, target_alias) do
    case stable_collection_order(selecto, subselect_config) do
      [] ->
        {[], []}

      order_specs ->
        # The collection cursor predicate assumes PostgreSQL NULL placement
        # (last ascending, first descending); SQLite and
        # `:postgresql_null_order` adapters emulate it with a leading term.
        adapter = Map.get(selecto, :adapter)

        postgresql_nulls? =
          AdapterSupport.adapter_name(adapter) == :sqlite or
            AdapterSupport.supports_feature?(adapter, :postgresql_null_order)

        order_clauses =
          Enum.map(order_specs, fn
            {direction, field} ->
              field_name = adapter_quote_identifier(selecto, to_string(field))

              collection_order_term(
                [target_alias, ".", field_name],
                collection_order_direction(direction),
                postgresql_nulls?
              )

            field when is_atom(field) ->
              field_name = adapter_quote_identifier(selecto, to_string(field))
              collection_order_term([target_alias, ".", field_name], nil, postgresql_nulls?)

            field when is_binary(field) ->
              field_name = adapter_quote_identifier(selecto, field)
              collection_order_term([target_alias, ".", field_name], nil, postgresql_nulls?)
          end)

        order_clause = Enum.intersperse(order_clauses, [", "])
        {order_clause, []}
    end
  end

  defp collection_order_term(column, nil, false), do: column

  defp collection_order_term(column, nil, true),
    do: collection_order_term(column, {:asc, nil}, true)

  defp collection_order_term(column, {direction, nil}, false),
    do: [column, " ", order_sql(direction)]

  # PostgreSQL places NULL last for ASC and first for DESC.
  defp collection_order_term(column, {direction, nulls}, _postgresql_nulls?) do
    [
      null_key(column),
      " ",
      order_sql(nulls || direction),
      ", ",
      column,
      " ",
      order_sql(direction)
    ]
  end

  # Orders NULL last when ascending, first when descending, on every database.
  defp null_key(column), do: ["(", column, " IS NULL)"]

  defp order_sql(:asc), do: "ASC"
  defp order_sql(:desc), do: "DESC"

  defp stable_collection_order(selecto, config) do
    orders = Map.get(config, :order_by, [])

    if Map.get(config, :limit) do
      primary_key = get_target_schema_config(selecto, config.target_schema).primary_key

      if not (is_atom(primary_key) or is_binary(primary_key)) do
        raise ArgumentError, "per-parent collection limit requires a target primary key"
      end

      ensure_collection_key_order(orders, primary_key)
    else
      orders
    end
  end

  defp root_parent_primary_key(selecto) do
    Map.fetch!(selecto.domain.source, :primary_key)
  end

  defp build_collection_cursor_condition(selecto, config, child_alias, parent_alias, parent_key) do
    case Map.get(config, :after) do
      nil ->
        {[], []}

      cursor ->
        do_build_collection_cursor_condition(
          selecto,
          config,
          child_alias,
          parent_alias,
          parent_key,
          cursor
        )
    end
  end

  defp do_build_collection_cursor_condition(
         selecto,
         config,
         child_alias,
         parent_alias,
         parent_key,
         %{parent_key: parent_value, values: values}
       ) do
    orders = stable_collection_order(selecto, config)

    order_columns =
      Enum.map(orders, fn
        {direction, field} ->
          {[child_alias, ".", adapter_quote_identifier(selecto, to_string(field))], direction}

        field ->
          {[child_alias, ".", adapter_quote_identifier(selecto, to_string(field))], :asc}
      end)
      |> Enum.map(fn {column, direction} -> {column, collection_order_direction(direction)} end)

    seek_terms =
      order_columns
      |> Enum.with_index()
      |> Enum.map(fn {{column, direction}, index} ->
        prefix =
          order_columns
          |> Enum.take(index)
          |> Enum.zip(Enum.take(values, index))
          |> Enum.map(fn {{prior_column, _}, prior_value} ->
            collection_cursor_prefix(prior_column, prior_value)
          end)

        comparison = cursor_after_comparison(column, direction, Enum.at(values, index))

        ["(", Enum.intersperse(prefix ++ [comparison], " AND "), ")"]
      end)

    parent_column = [parent_alias, ".", adapter_quote_identifier(selecto, to_string(parent_key))]

    clause = [
      "(",
      parent_column,
      " IS DISTINCT FROM ",
      {:param, parent_value},
      " OR (",
      Enum.intersperse(seek_terms, " OR "),
      "))"
    ]

    {clause, extract_params(clause)}
  end

  defp cursor_after_comparison(column, {direction, nulls}, value) do
    case {nulls || direction, value} do
      {:asc, nil} -> "FALSE"
      {:desc, nil} -> [column, " IS NOT NULL"]
      {:asc, value} -> ["(", after_value(column, direction, value), " OR ", column, " IS NULL)"]
      {:desc, value} -> after_value(column, direction, value)
    end
  end

  defp after_value(column, :asc, value), do: [column, " > ", {:param, value}]
  defp after_value(column, :desc, value), do: [column, " < ", {:param, value}]

  defp build_filter_conditions(selecto, filters, target_alias) do
    # Use existing filter building logic, adapted for subquery context
    # This is simplified - in reality, we'd reuse Selecto.Builder.Sql.Where logic
    condition_clauses =
      Enum.map(filters, fn
        {field, value} ->
          field_name = adapter_quote_identifier(selecto, to_string(field))
          value_param = {:param, value}

          ExactCompare.eq(
            [target_alias, ".", field_name],
            value_param,
            ExactCompare.column?(selecto, to_string(field))
          )
      end)

    condition_sql =
      case condition_clauses do
        [] ->
          {[], []}

        [single] ->
          {single, extract_params(single)}

        multiple ->
          combined = Enum.intersperse(multiple, [" AND "])
          {combined, extract_params(combined)}
      end

    condition_sql
  end

  defp get_target_table(selecto, target_schema) do
    case Map.get(selecto.domain.schemas, target_schema) do
      nil -> raise ArgumentError, "Target schema #{target_schema} not found"
      schema_config -> relation_table(selecto, schema_config)
    end
  end

  defp relation_table(selecto, relation),
    do: TableFilters.table(selecto, relation, relation_identifier(selecto, relation.source_table))

  defp get_target_schema_config(selecto, target_schema) do
    case Map.get(selecto.domain.schemas, target_schema) do
      nil -> raise ArgumentError, "Target schema #{target_schema} not found"
      schema_config -> schema_config
    end
  end

  defp generate_subquery_alias(target_schema) do
    "sub_" <> to_string(target_schema)
  end

  defp get_connection_fields(selecto, _target_schema, join_path) do
    # Determine the fields that connect the main query to the subquery target
    # This is a simplified implementation - needs refinement based on actual join path
    case join_path do
      [] ->
        # Direct relationship
        # Simplified assumption
        {"id", "parent_id"}

      [first_join | _rest] ->
        # Get the association configuration for the first join
        association = get_association_config(selecto, first_join)
        source_field = to_string(association.owner_key)
        target_field = to_string(association.related_key)
        {source_field, target_field}
    end
  end

  defp get_association_config(selecto, join_name) do
    # Look up association configuration
    case Map.get(selecto.domain.source.associations, join_name) do
      nil ->
        # Look in schemas
        Enum.find_value(selecto.domain.schemas, fn {_name, schema} ->
          Map.get(schema.associations, join_name)
        end) || raise ArgumentError, "Association #{join_name} not found"

      assoc ->
        assoc
    end
  end

  defp extract_params(iodata) when is_list(iodata) do
    # Extract parameter values from iodata structure
    Enum.flat_map(iodata, fn
      {:param, value} -> [value]
      {:shared_param, _key, value} -> [value]
      item when is_list(item) -> extract_params(item)
      _ -> []
    end)
  end

  defp extract_params(_), do: []

  defp escape_string(string) do
    # Escape SQL string literals
    "'#{String.replace(string, "'", "''")}'"
  end

  defp adapter_quote_identifier(selecto, identifier) do
    adapter = Map.fetch!(selecto, :adapter)

    if Selecto.AdapterSupport.callback_available?(adapter, :quote_identifier, 1) do
      Selecto.SqlName.name(adapter, to_string(identifier))
    else
      quote_identifier(selecto, identifier)
    end
  end

  defp aggregate_select_clause(selecto, subselect_config, target_alias) do
    case subselect_config.format do
      :json_agg ->
        if length(subselect_config.fields) == 1 and nested_subselects(subselect_config) == [] and
             CollectionJoins.joined(subselect_config) == [] and
             is_nil(Map.get(subselect_config, :guard)) do
          [field] = subselect_config.fields

          render_json_aggregate!(
            selecto,
            json_item(selecto, subselect_config, target_alias, field),
            subselect_config,
            target_alias
          )
        else
          # Multiple fields - build JSON objects
          {json_pairs, nested_params} =
            build_json_object_pairs(selecto, subselect_config, target_alias)

          {json_object, object_params} = render_json_object!(selecto, json_pairs)

          {json_build, aggregate_params} =
            render_json_aggregate!(selecto, json_object, subselect_config, target_alias)

          {json_build, nested_params ++ object_params ++ aggregate_params}
        end

      :array_agg ->
        field = array_field!(subselect_config)
        value = json_element(selecto, subselect_config, target_alias, field)

        if json_rendered?(selecto, subselect_config) do
          render_json_aggregate!(selecto, value, subselect_config, target_alias)
        else
          render_collection_aggregate!(selecto, :array_agg, value,
            order_by: array_aggregate_order(selecto, subselect_config, target_alias)
          )
        end

      :string_agg ->
        # Simplify for now
        [field] = subselect_config.fields
        field_name = adapter_quote_identifier(selecto, to_string(field))
        separator = Map.get(subselect_config, :separator, ",")

        render_collection_aggregate!(
          selecto,
          :string_agg,
          [target_alias, ".", field_name],
          delimiter: separator
        )

      :count ->
        {["count(*)"], []}

      :sum ->
        [field] = subselect_config.fields
        field_name = adapter_quote_identifier(selecto, to_string(field))
        {["COALESCE(SUM(", target_alias, ".", field_name, "), 0)"], []}
    end
  end

  defp array_field!(%{fields: [field]}), do: field

  defp array_field!(%{fields: fields}) do
    raise ArgumentError,
          "an array_agg collection takes exactly one field, got: #{inspect(fields)}"
  end

  # SQLite aggregates an ordered derived table (`collection_from_clause/5`).
  defp array_aggregate_order(selecto, config, target_alias) do
    if AdapterSupport.adapter_name(Map.get(selecto, :adapter)) == :sqlite do
      []
    else
      Enum.flat_map(stable_collection_order(selecto, config), fn
        {direction, field} ->
          column = [target_alias, ".", adapter_quote_identifier(selecto, field)]

          case collection_order_direction(direction) do
            {direction, nil} -> [{column, direction}]
            {direction, nulls} -> [{null_key(column), nulls}, {column, direction}]
          end

        field ->
          [{[target_alias, ".", adapter_quote_identifier(selecto, field)], :asc}]
      end)
    end
  end

  # MySQL and MariaDB arrays are JSON arrays: their ordered array aggregate is
  # the ordered JSON aggregate.
  defp json_rendered?(_selecto, %{format: :json_agg}), do: true

  defp json_rendered?(selecto, %{format: :array_agg} = config) do
    adapter = Map.get(selecto, :adapter)

    Map.get(config, :order_by, []) != [] and
      (AdapterSupport.supports_feature?(adapter, :windowed_json_agg) or
         AdapterSupport.supports_feature?(adapter, :json_agg_limit))
  end

  defp json_rendered?(_selecto, _config), do: false

  # The direction, and that of `null_key/1` where the order places NULL itself.
  defp collection_order_direction(:asc), do: {:asc, nil}
  defp collection_order_direction(:desc), do: {:desc, nil}
  defp collection_order_direction(:asc_nulls_first), do: {:asc, :desc}
  defp collection_order_direction(:asc_nulls_last), do: {:asc, :asc}
  defp collection_order_direction(:desc_nulls_first), do: {:desc, :desc}
  defp collection_order_direction(:desc_nulls_last), do: {:desc, :asc}

  defp collection_order_direction(direction),
    do: raise(ArgumentError, "invalid collection order direction: #{inspect(direction)}")

  defp ensure_collection_key_order(orders, primary_key) do
    if Enum.any?(orders, fn
         {_direction, field} -> to_string(field) == to_string(primary_key)
         field -> to_string(field) == to_string(primary_key)
       end) do
      orders
    else
      orders ++ [{:asc, primary_key}]
    end
  end

  defp collection_cursor_prefix(prior_column, prior_value) do
    if is_nil(prior_value) do
      [prior_column, " IS NULL"]
    else
      [prior_column, " IS NOT DISTINCT FROM ", {:param, prior_value}]
    end
  end

  defp limited_collection_source(
         selecto,
         config,
         table,
         target_alias,
         where_clause,
         limit,
         adapter
       ) do
    cond do
      AdapterSupport.adapter_name(adapter) == :postgresql or
          AdapterSupport.supports_feature?(adapter, :correlated_derived_table) ->
        limited_collection_rowset(selecto, config, table, target_alias, where_clause, limit)

      json_rendered?(selecto, config) and
          AdapterSupport.supports_feature?(adapter, :json_agg_limit) ->
        # The JSON aggregate carries the ordered limit.
        [source_rows(selecto, config, table, target_alias), " WHERE ", where_clause]

      true ->
        unsupported_collection!("this database cannot limit the rows of a collection per parent")
    end
  end

  defp equivalent_key_value(candidate, key, value) do
    if equivalent_key?(candidate, key), do: value
  end
end
