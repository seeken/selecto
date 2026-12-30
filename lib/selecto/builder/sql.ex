defmodule Selecto.Builder.Sql do
  @moduledoc """
  Main SQL compilation entry point for a configured `Selecto` query.

  This module orchestrates the full query pipeline by composing SELECT, FROM,
  JOIN, WHERE, GROUP BY, ORDER BY, LIMIT/OFFSET, and optional advanced features
  such as CTEs, retarget queries, set operations, lateral joins, and UNNEST clauses.

  The public `build/2` function returns `{sql, aliases, params}` where `sql` is
  the finalized query string and `params` is the ordered bind parameter list.

  Passing `unique_projection_aliases: true` names every selected column
  `selecto_projection_<n>` (1-based position, see `projection_alias/1`). Use it
  when the query becomes a derived table: MySQL, MariaDB and SQL Server reject
  a derived table with duplicate or unnamed columns, such as `name` selected
  from both the root and a joined table. The aliases change only the output
  column names, never the rows, so DISTINCT, GROUP BY and ORDER BY keep their
  meaning.

  Adapter lowerings may instead set `preserve_projection_aliases: true` to emit
  each selected expression's authored output alias in a derived row query.
  """

  import Selecto.Builder.Sql.Helpers
  # import Selecto.Types - removed to avoid circular dependency

  alias Selecto.AdapterSQL
  alias Selecto.Advanced.ArrayOperations, as: ArrayIntent
  alias Selecto.Builder.Association
  alias Selecto.Builder.CteSql, as: Cte
  alias Selecto.Builder.Enclosing
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Instant
  alias Selecto.Builder.JsonOperations
  alias Selecto.Builder.LateralJoin
  alias Selecto.Builder.OwnerKey
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.RawCte
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.SetOperations
  alias Selecto.Builder.Sql.Group
  alias Selecto.Builder.Sql.Hierarchy
  alias Selecto.Builder.Sql.Order
  alias Selecto.Builder.Sql.RollupTotal
  alias Selecto.Builder.Sql.Select
  alias Selecto.Builder.Sql.Where
  alias Selecto.Builder.TableFilters, as: FilteredTable
  alias Selecto.Builder.TimeText
  alias Selecto.Builder.TypedOperator
  alias Selecto.Builder.ValuesClause
  alias Selecto.Builder.Window
  alias Selecto.Dialect.Collection.Operation, as: CollectionOperation
  alias Selecto.Dialect.TableFunction.Join, as: TableFunctionJoin
  alias Selecto.Domain.CallerCapabilities
  alias Selecto.Domain.Contract.Shared.Core, as: ContractCore
  alias Selecto.Domain.JoinConditions
  alias Selecto.Domain.JoinRules
  alias Selecto.Domain.TableFilters
  alias Selecto.QueryMembers.Data, as: QueryMemberData
  alias Selecto.RelatedRowFilter
  alias Selecto.SQL.Params

  @spec build(Selecto.Types.t(), Selecto.Types.sql_generation_options()) ::
          {String.t(), list(), [any()]}
  def build(selecto, opts) do
    {sql, aliases, params, _joins} = build_with_joins(selecto, opts)
    {sql, aliases, params}
  end

  @doc false
  # Internal composition keeps parameter markers until the complete statement
  # is finalized. Parsing placeholder text out of finalized SQL cannot safely
  # distinguish binds from quoted literals or comments.
  def build_iodata(selecto, opts) do
    {iodata, aliases, _joins} = build_iodata_with_joins(selecto, opts)
    {iodata, aliases}
  end

  @doc false
  # Adapter compositions preserve parameter markers and the resolved joins.
  def build_iodata_with_joins(selecto, opts) do
    Selecto.Tenant.Prefix.ensure_compile_scope!(selecto)

    # Storage types loaded for the read reach every nested compile (query
    # members, set operands) through the compile's storage context.
    Selecto.ReadClock.with_context(selecto, fn ->
      ExactCompare.with_storage_context(selecto, fn ->
        Selecto.Tenant.Nested.compile(selecto, Keyword.get(opts, :declared, false), fn ->
          build_iodata_with_joins_in_context(selecto, opts)
        end)
      end)
    end)
  end

  defp build_iodata_with_joins_in_context(selecto, opts) do
    # Check for Set Operations first as they completely override query structure
    if SetOperations.has_set_operations?(selecto) do
      {iodata, aliases} = build_set_operation_iodata(selecto, opts)
      {iodata, aliases, nil}
    else
      :ok = Selecto.Policy.validate_query!(selecto)
      Enclosing.within(selecto, fn -> build_query_iodata_with_joins(selecto, opts) end)
    end
  end

  @doc false
  # build/2, also returning the joins the query resolved, in join order, so a
  # caller can inspect them without building the query a second time. The
  # joins are `nil` for set operations, which do not resolve joins this way.
  @spec build_with_joins(Selecto.Types.t(), Selecto.Types.sql_generation_options()) ::
          {String.t(), list(), [any()], list() | nil}
  def build_with_joins(selecto, opts) do
    {iodata, aliases, joins} = build_iodata_with_joins(selecto, opts)

    {sql, params} = Params.finalize(iodata, adapter: selecto.adapter)
    {RelatedRowFilter.number_aliases(sql), aliases, params, joins}
  end

  @doc """
  Output column name given to the selected column at 1-based `position` when
  building with `unique_projection_aliases: true`.
  """
  @spec projection_alias(pos_integer()) :: String.t()
  def projection_alias(position) when is_integer(position) and position > 0,
    do: "selecto_projection_#{position}"

  @doc false
  def benchmark_components(selecto) do
    {aliases, sel_joins, select_iodata, select_params} = build_select_with_subselects(selecto)

    {window_joins, window_iodata, window_params} =
      Window.build_window_functions(selecto)

    {filter_joins, where_iolist, _where_params} = build_where(selecto)
    {group_by_joins, group_by_iodata, _group_by_params} = benchmark_group_by(selecto)
    {order_by_joins, order_by_iodata, _order_by_params} = build_order_by(selecto)

    requested_joins =
      collect_requested_joins(selecto, [
        sel_joins,
        window_joins,
        filter_joins,
        group_by_joins,
        order_by_joins
      ])

    joins_in_order = Selecto.Builder.Join.get_join_order(Selecto.joins(selecto), requested_joins)
    {from_iodata, from_params, required_ctes} = build_from_with_ctes(selecto, joins_in_order)

    values_ctes = build_values_clauses_as_ctes(selecto, joins_in_order)

    user_ctes =
      benchmark_user_ctes(selecto)

    all_required_ctes = required_ctes ++ values_ctes ++ user_ctes
    {lateral_join_iodata, lateral_join_params} = build_lateral_joins(selecto)
    {unnest_iodata, unnest_params} = build_unnest_operations(selecto)

    combined_from_iodata =
      combine_from_with_lateral_and_unnest(from_iodata, lateral_join_iodata, unnest_iodata)

    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())

    {where_section, where_finalized_params} = finalize_section(where_iolist, adapter, :where)

    {group_by_section, group_by_finalized_params} =
      finalize_section(group_by_iodata, adapter, :group_by)

    is_rollup_query = group_by_section != "" and wrapped_rollup?(selecto)

    {order_by_section, order_by_finalized_params} =
      finalize_order_section(selecto, order_by_iodata, adapter, is_rollup_query)

    combined_select_iodata =
      select_with_window_iodata(window_iodata, select_iodata)

    base_iodata = [
      "\n        select ",
      combined_select_iodata,
      "\n        from ",
      combined_from_iodata
    ]

    requires_order_for_pagination? = AdapterSQL.requires_order_for_pagination?(selecto)

    where_iodata_section =
      if where_section == "", do: [], else: ["\n        where ", where_iolist, "\n      "]

    group_by_iodata_section =
      if group_by_section == "",
        do: [],
        else: ["\n        group by ", group_by_iodata, "\n      "]

    order_by_iodata_section =
      pagination_order_iodata(
        order_by_section,
        order_by_iodata,
        requires_order_for_pagination?,
        selecto
      )

    {limit_iodata_section, offset_iodata_section} = pagination_sections(selecto, adapter)
    rollup_sort_fix_enabled? = rollup_sort_fix_enabled?(selecto)

    base_query_iodata =
      if is_rollup_query and order_by_section != "" and rollup_sort_fix_enabled? do
        [
          "select * from (",
          base_iodata,
          where_iodata_section,
          group_by_iodata_section,
          ") as rollupfix",
          order_by_section,
          limit_iodata_section,
          offset_iodata_section
        ]
      else
        base_iodata ++
          where_iodata_section ++
          group_by_iodata_section ++
          order_by_iodata_section ++ limit_iodata_section ++ offset_iodata_section
      end

    all_base_params =
      select_params ++
        window_params ++
        from_params ++
        lateral_join_params ++
        unnest_params ++
        where_finalized_params ++ group_by_finalized_params ++ order_by_finalized_params

    {final_query_iodata, _cte_integrated_params} =
      Cte.integrate_ctes_with_query(
        all_required_ctes,
        base_query_iodata,
        all_base_params,
        adapter
      )

    %{
      aliases: aliases,
      requested_joins: requested_joins,
      joins_in_order: joins_in_order,
      from_iodata: from_iodata,
      combined_from_iodata: combined_from_iodata,
      final_query_iodata: final_query_iodata,
      adapter: adapter
    }
  end

  @doc false
  def benchmark_join_order(selecto, requested_joins) do
    Selecto.Builder.Join.get_join_order(Selecto.joins(selecto), requested_joins)
  end

  @doc false
  def benchmark_build_from(selecto, joins_in_order) do
    build_from_with_ctes(selecto, joins_in_order)
  end

  defp build_standard_query_iodata_with_joins(selecto, opts) do
    # Phase 4: All SQL builders now use iodata parameterization.
    {aliases, sel_joins, select_iodata, _select_params} =
      build_select_with_subselects(selecto, %{}, opts)

    {window_joins, window_iodata, _window_params} =
      Window.build_window_functions(selecto)

    {window_clause_joins, window_clause_iodata, _window_clause_params} =
      Window.build_window_clause(selecto)

    {filter_joins, where_iolist, _where_params} = build_where(selecto)
    {group_by_joins, group_by_iodata, _group_by_params} = build_group_by(selecto)

    # An emulated QUALIFY orders outside its derived table, by the table's
    # columns (Window.qualify_outer_order/1), so the inner query is unordered.
    qualify? = Window.qualify?(selecto)
    emulated_qualify? = qualify? and not Window.native_qualify?(selecto)

    {order_by_joins, order_by_iodata, _order_by_params} =
      if emulated_qualify?, do: {[], [], []}, else: build_order_by(selecto)

    group_keys = Group.bound_keys(selecto, [select_iodata, group_by_iodata])
    select_iodata = Params.share(select_iodata, group_keys)
    group_by_iodata = Params.share(group_by_iodata, group_keys)
    order_by_iodata = Params.share(order_by_iodata, group_keys)

    joins_in_order =
      resolve_standard_joins(
        selecto,
        sel_joins,
        window_joins,
        window_clause_joins,
        filter_joins,
        group_by_joins,
        order_by_joins
      )

    :ok = Selecto.Policy.validate_flat_aggregates!(selecto, joins_in_order)

    # Phase 1: Enhanced FROM builder with CTE detection
    {from_iodata, _from_params, required_ctes} = build_from_with_ctes(selecto, joins_in_order)

    # Add VALUES clauses as CTEs
    values_ctes = build_values_clauses_as_ctes(selecto, joins_in_order)

    # Add user-defined CTEs
    user_ctes =
      standard_user_ctes(opts, selecto)

    all_required_ctes =
      case {required_ctes, values_ctes, user_ctes} do
        {[], [], []} -> []
        _ -> required_ctes ++ values_ctes ++ user_ctes
      end

    # Add LATERAL joins to FROM clause
    {lateral_join_iodata, _lateral_join_params} = build_lateral_joins(selecto)

    # Add UNNEST operations to FROM clause
    {unnest_iodata, _unnest_params} = build_unnest_operations(selecto)

    combined_from_iodata =
      combine_from_with_lateral_and_unnest(from_iodata, lateral_join_iodata, unnest_iodata)

    has_where? = where_iolist not in [[], ["()"], "()"]

    {group_by_section, is_rollup_query} =
      if group_by_iodata in [[], [""]] do
        {"", false}
      else
        {section, _params} = standard_group_section(group_by_iodata, selecto)
        {section, section != "" and wrapped_rollup?(selecto)}
      end

    {has_order_by?, rollup_order_section} =
      cond do
        order_by_iodata in [[], [""]] ->
          {false, ""}

        is_rollup_query ->
          {section, _params} = finalize_rollup_order(selecto, order_by_iodata)
          {section != "", section}

        true ->
          {true, ""}
      end

    # Phase 4: Build complete iodata structure - all SQL clauses converted
    # Combine regular select fields with window functions
    combined_select_iodata =
      select_with_window_iodata(window_iodata, select_iodata)

    base_iodata = [
      "\n        select ",
      combined_select_iodata,
      "\n        from ",
      combined_from_iodata
    ]

    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())
    requires_order_for_pagination? = AdapterSQL.requires_order_for_pagination?(selecto)

    # Convert sections to iodata
    where_iodata_section =
      if has_where?, do: ["\n        where ", where_iolist, "\n      "], else: []

    group_by_iodata_section =
      if group_by_section == "",
        do: [],
        else: ["\n        group by ", group_by_iodata, "\n      "]

    order_by_iodata_section =
      pagination_order_iodata(
        has_order_by?,
        order_by_iodata,
        requires_order_for_pagination?,
        selecto
      )

    {limit_iodata_section, offset_iodata_section} =
      pagination_sections(selecto, adapter)

    # Named windows (WINDOW w AS (...)) follow GROUP BY; a native QUALIFY
    # follows them.
    window_clause_section =
      if window_clause_iodata == [],
        do: [],
        else: ["\n        ", window_clause_iodata, "\n      "]

    if qualify? and is_rollup_query,
      do:
        Selecto.Builder.ScopeRefusal.unsupported!(
          Selecto.Error.validation_error("QUALIFY cannot be combined with ROLLUP", %{
            unsupported_feature: :qualify
          })
        )

    native_qualify? = qualify? and not emulated_qualify?

    qualify_section =
      if native_qualify?,
        do: ["\n        qualify ", Window.build_qualify_predicate(selecto), "\n      "],
        else: []

    # Build base query iodata
    rollup_sort_fix_enabled? = is_rollup_query and rollup_sort_fix_enabled?(selecto)

    base_query_iodata =
      if emulated_qualify? do
        # Emulated QUALIFY: the query, unordered and unpaginated, becomes a
        # derived table filtered on its window aliases; ordering and
        # pagination apply outside it.
        outer_order_section =
          cond do
            List.wrap(Map.get(selecto.set, :order_by)) != [] ->
              ["\n        order by ", Window.qualify_outer_order(selecto), "\n      "]

            requires_order_for_pagination? and
                (not is_nil(Map.get(selecto.set, :limit)) or
                   not is_nil(Map.get(selecto.set, :offset))) ->
              ["\n        order by (select 1)\n      "]

            true ->
              []
          end

        [
          "select * from (",
          base_iodata,
          where_iodata_section,
          group_by_iodata_section,
          window_clause_section,
          "\n      ) as selecto_qualify\n        where ",
          Window.build_qualify_predicate(selecto),
          outer_order_section,
          limit_iodata_section,
          offset_iodata_section
        ]
      else
        post_group_iodata =
          case {group_by_iodata_section, window_clause_section, qualify_section} do
            {[], [], []} -> []
            _ -> [group_by_iodata_section, window_clause_section, qualify_section]
          end

        build_base_query_iodata(
          is_rollup_query,
          rollup_order_section,
          rollup_sort_fix_enabled?,
          base_iodata,
          where_iodata_section,
          post_group_iodata,
          order_by_iodata_section,
          limit_iodata_section,
          offset_iodata_section
        )
      end

    # Phase 1: Integrate CTEs with main query
    final_query_iodata =
      if all_required_ctes == [] do
        base_query_iodata
      else
        {iodata, _cte_integrated_params} =
          Cte.integrate_ctes_with_query(all_required_ctes, base_query_iodata, [], adapter)

        iodata
      end

    {final_query_iodata, aliases, joins_in_order}
  end

  defp build_base_query_iodata(
         is_rollup_query,
         rollup_order_section,
         rollup_sort_fix_enabled?,
         base_iodata,
         where_iodata_section,
         group_by_iodata_section,
         order_by_iodata_section,
         limit_iodata_section,
         offset_iodata_section
       ) do
    if is_rollup_query and rollup_order_section != "" and rollup_sort_fix_enabled? do
      # Rollup case: wrap in subquery
      [
        "select * from (",
        base_iodata,
        where_iodata_section,
        group_by_iodata_section,
        ") as rollupfix",
        rollup_order_section,
        limit_iodata_section,
        offset_iodata_section
      ]
    else
      # Normal case: combine all sections as iodata without intermediate list copies
      [
        base_iodata,
        where_iodata_section,
        group_by_iodata_section,
        order_by_iodata_section,
        limit_iodata_section,
        offset_iodata_section
      ]
    end
  end

  defp resolve_standard_joins(
         %{set: set} = selecto,
         sel_joins,
         window_joins,
         window_clause_joins,
         filter_joins,
         group_by_joins,
         order_by_joins
       ) do
    if Map.get(set, :active_joins) in [nil, []] and
         Map.get(set, :json_selects) in [nil, []] and
         Map.get(set, :json_filters) in [nil, []] and
         Map.get(set, :json_order_by) in [nil, []] and
         Map.get(set, :array_operations) in [nil, []] do
      case scan_root_only_joins(
             [
               sel_joins,
               window_joins,
               window_clause_joins,
               filter_joins,
               group_by_joins,
               order_by_joins
             ],
             false
           ) do
        {:ok, true} ->
          [:selecto_root]

        {:ok, false} ->
          []

        :other ->
          Selecto.Builder.Join.get_join_order(
            Selecto.joins(selecto),
            collect_requested_joins(selecto, [
              sel_joins,
              window_joins,
              window_clause_joins,
              filter_joins,
              group_by_joins,
              order_by_joins
            ])
          )
      end
    else
      Selecto.Builder.Join.get_join_order(
        Selecto.joins(selecto),
        collect_requested_joins(selecto, [
          sel_joins,
          window_joins,
          window_clause_joins,
          filter_joins,
          group_by_joins,
          order_by_joins
        ])
      )
    end
  end

  defp scan_root_only_joins([], seen_root?), do: {:ok, seen_root?}
  defp scan_root_only_joins(:selecto_root, _seen_root?), do: {:ok, true}
  defp scan_root_only_joins(nil, seen_root?), do: {:ok, seen_root?}

  defp scan_root_only_joins([head | tail], seen_root?) do
    case scan_root_only_joins(head, seen_root?) do
      {:ok, next_seen?} -> scan_root_only_joins(tail, next_seen?)
      :other -> :other
    end
  end

  defp scan_root_only_joins(_other, _seen_root?), do: :other

  defp build_query_iodata_with_joins(%{set: %{group_by: []}} = selecto, opts) do
    build_standard_query_iodata_with_joins(selecto, opts)
  end

  defp build_query_iodata_with_joins(selecto, opts) do
    rollup? = Enum.any?(selecto.set.group_by, &match?({:rollup, _}, &1))
    selecto = rollup_null_tie_order(selecto)

    if (rollup? or Selecto.GroupingSets.mode(selecto) in [:cube, :grouping_sets]) and
         adapter_window_extensions?(selecto) and adapter_rendered_grouping?(selecto, rollup?),
       do:
         Selecto.Builder.ScopeRefusal.unsupported!(
           Selecto.Error.validation_error(
             "Named windows and QUALIFY are not supported with this adapter's ROLLUP/GROUPING SETS rendering",
             %{unsupported_feature: :window_clause}
           )
         )

    cond do
      # CUBE / GROUPING SETS: refused here when the adapter lacks the mode or
      # an ordering names no selected output; orderings become positions.
      Selecto.GroupingSets.mode(selecto) in [:cube, :grouping_sets] ->
        selecto = Selecto.GroupingSets.with_position_orders!(selecto)

        if Selecto.AdapterSupport.callback_available?(
             selecto.adapter,
             :render_grouping_sets,
             2
           ),
           do: selecto.adapter.render_grouping_sets(selecto, opts),
           else: build_standard_query_iodata_with_joins(selecto, opts)

      rollup? and
          Selecto.AdapterSupport.callback_available?(selecto.adapter, :render_rollup, 2) ->
        selecto.adapter.render_rollup(selecto, opts)

      # A native WITH ROLLUP that drops the empty-input grand total gets it
      # back as a UNION ALL branch (Selecto.Builder.Sql.RollupTotal).
      rollup? and RollupTotal.applies?(selecto, opts) ->
        render_rollup_total(selecto, opts)

      true ->
        build_standard_query_iodata_with_joins(selecto, opts)
    end
  end

  # A selected GROUPING marker distinguishes real NULL dimensions from subtotals.
  # Apply the same ordering before native and adapter-emulated rollups dispatch.
  defp rollup_null_tie_order(selecto) do
    with [rollup: dimensions] when length(dimensions) > 1 <- selecto.set.group_by,
         orders when orders != [] <- selecto.set.order_by,
         index when not is_nil(index) <-
           Enum.find_index(selecto.set.selected, fn item ->
             expression =
               selected_expression(item)

             expression == {:grouping, dimensions}
           end) do
      selecto = Selecto.GroupingSets.with_position_orders!(selecto)
      marker = {{:literal_position, index + 1}, :desc}
      put_in(selecto.set.order_by, selecto.set.order_by ++ [marker])
    else
      _ -> selecto
    end
  end

  defp finalize_section(iodata, _adapter, _type) when iodata in [[], [""], ["()"], "", "()"],
    do: {"", []}

  defp finalize_section(iodata, adapter, _type) do
    Params.finalize(iodata, adapter: adapter)
  end

  defp finalize_order_section(selecto, order_by_iodata, adapter, is_rollup_query) do
    cond do
      order_by_iodata in [[], [""]] ->
        {"", []}

      is_rollup_query ->
        finalize_benchmark_rollup_order(selecto, order_by_iodata, adapter)

      true ->
        Params.finalize(order_by_iodata, adapter: adapter)
    end
  end

  defp rollup_sort_fix_enabled?(%{config: config}) when is_map(config) do
    Map.get(config, :rollup_sort_fix, true)
  end

  defp rollup_sort_fix_enabled?(_), do: true

  @order_directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  defp all_positions?(orders),
    do: orders != [] and Enum.all?(orders, &match?({{:literal_position, _}, _}, &1))

  # A wrapped rollup is ordered outside the query that computes it, where a
  # column is known by its position only. An ordering that names no selected
  # output has none, so that query is not wrapped and orders by expressions.
  defp wrapped_rollup?(selecto) do
    rollup_query?(selecto) and rollup_sort_fix_enabled?(selecto) and
      Selecto.GroupingSets.position_orders(selecto) != nil
  end

  defp rollup_position_orders(selecto) do
    positions = Selecto.GroupingSets.position_orders(selecto)

    selecto.set.order_by
    |> Enum.zip(positions)
    |> Enum.map_join(", ", fn {order_spec, {{:literal_position, index}, _direction}} ->
      rollup_literal_order_sql(selecto, order_spec, index)
    end)
  end

  defp rollup_literal_order_sql(selecto, order_spec, index) do
    case rollup_order_direction(order_spec) do
      nil ->
        selecto
        |> AdapterSQL.rollup_literal_order(index)
        |> IO.iodata_to_binary()

      direction ->
        {_joins, order_iodata, []} =
          Order.order(
            selecto,
            {{:literal_position, index}, direction}
          )

        {order_sql, []} =
          Params.finalize(order_iodata,
            adapter: Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())
          )

        order_sql
    end
  end

  defp rollup_order_direction({direction, _order}) when direction in @order_directions,
    do: direction

  defp rollup_order_direction({_order, direction}) when direction in @order_directions,
    do: direction

  defp rollup_order_direction(_order_spec), do: nil

  defp json_builder_opts(selecto) do
    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())

    strategy = Selecto.DialectSupport.query_strategy(adapter, :json_root_alias, selecto)

    if strategy == :qualified or
         Selecto.AdapterSupport.adapter_name(adapter) in [:mysql, :mariadb, :sqlite] do
      [adapter: adapter, table_alias: "selecto_root", selecto: selecto]
    else
      [adapter: adapter, selecto: selecto]
    end
  end

  defp collect_requested_joins(selecto, inferred_join_groups) do
    explicit_joins = selecto.set |> Map.get(:active_joins, []) |> List.wrap()

    json_joins =
      [:json_selects, :json_filters, :json_order_by]
      |> Enum.flat_map(&Map.get(selecto.set, &1, []))
      |> Enum.flat_map(fn
        {%{column: column}, _direction} ->
          json_column_join(selecto, column)

        %{column: column} = spec ->
          json_column_join(selecto, column) ++
            json_column_join(selecto, Map.get(spec, :value_field))
      end)

    array_joins =
      selecto.set
      |> Map.get(:array_operations, [])
      |> List.wrap()
      |> Enum.flat_map(&array_operation_joins(selecto, &1))

    inferred_join_groups
    |> List.flatten()
    |> Kernel.++(explicit_joins)
    |> Kernel.++(json_joins)
    |> Kernel.++(array_joins)
    |> Enum.uniq()
  end

  # An array operation always reads the root, also when it is all that is selected.
  defp array_operation_joins(selecto, spec) do
    ordered =
      spec.order_by
      |> List.wrap()
      |> Enum.map(fn
        {column, _direction} -> column
        column -> column
      end)

    [:selecto_root | Enum.flat_map([spec.column | ordered], &json_column_join(selecto, &1))]
  end

  defp json_column_join(selecto, column) when is_binary(column) do
    case Selecto.field(selecto, column) do
      %{requires_join: join} when not is_nil(join) -> [join]
      _ -> []
    end
  end

  defp json_column_join(_selecto, _column), do: []

  defp build_set_operation_iodata(selecto, opts) do
    case SetOperations.validate_set_operations_for_sql(selecto) do
      :ok ->
        :ok

      {:error, reason} ->
        raise ArgumentError, reason
    end

    :ok = Selecto.Policy.validate_query!(selecto)

    # Build set operations using the dedicated builder. Outer NULL-placement
    # terms read the operands' projections by collision-free names.
    operand_opts =
      if SetOperations.should_apply_outer_order_by?(selecto) and
           Order.set_projection_aliases?(
             selecto,
             SetOperations.outer_order_by(selecto)
           ),
         do: Keyword.put(opts, :unique_projection_aliases, true),
         else: opts

    {set_op_iodata, _set_op_params} =
      SetOperations.build_set_operations(selecto, operand_opts)

    # Check if we need to add ORDER BY to the entire set operation result
    {order_by_iodata, _order_by_params} =
      if SetOperations.should_apply_outer_order_by?(selecto) do
        outer_order_selecto =
          put_in(
            selecto.set.order_by,
            SetOperations.outer_order_by(selecto)
          )

        {_order_by_joins, order_by_iodata_result, order_by_params_result} =
          build_order_by(outer_order_selecto)

        order_iodata =
          if order_by_iodata_result != [], do: ["\nORDER BY ", order_by_iodata_result], else: []

        {order_iodata, order_by_params_result}
      else
        {[], []}
      end

    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())
    {limit_iodata, offset_iodata} = pagination_sections(selecto, adapter, "\n")

    # Combine set operations with any outer ORDER BY/LIMIT/OFFSET
    final_iodata = [set_op_iodata] ++ order_by_iodata ++ limit_iodata ++ offset_iodata

    # For set operations, we don't return field aliases since the result schema
    # depends on the left query's structure
    aliases = []

    {final_iodata, aliases}
  end

  defp pagination_sections(selecto, adapter, prefix \\ "\n        ") do
    limit_value = Map.get(selecto.set, :limit)
    offset_value = Map.get(selecto.set, :offset)

    if AdapterSQL.offset_fetch_pagination?(adapter) do
      pagination_iodata =
        cond do
          is_nil(limit_value) and is_nil(offset_value) ->
            []

          is_nil(limit_value) ->
            [prefix, "offset ", Integer.to_string(offset_value), " rows"]

          true ->
            [
              prefix,
              "offset ",
              Integer.to_string(offset_value || 0),
              " rows fetch next ",
              Integer.to_string(limit_value),
              " rows only"
            ]
        end

      {[], pagination_iodata}
    else
      limit_iodata =
        limit_section(limit_value, offset_value, adapter, prefix)

      offset_iodata =
        case offset_value do
          nil -> []
          value -> [prefix, "offset ", Integer.to_string(value)]
        end

      {limit_iodata, offset_iodata}
    end
  end

  # Enhanced SELECT builder that includes subselects
  defp build_select_with_subselects(selecto) do
    build_select_with_subselects(selecto, %{}, [])
  end

  defp build_select_with_subselects(selecto, retarget_aliases, opts) do
    source_alias = "selecto_root"

    # Build regular SELECT fields
    {aliases, sel_joins, select_iodata, select_params} =
      build_select(selecto, retarget_aliases, opts)

    # Build JSON operations SELECT fields if they exist
    {json_select_clauses, json_select_params} =
      build_json_selects(selecto)

    # Build Array operations SELECT fields if they exist
    {array_select_clauses, array_select_params} =
      build_array_selects(selecto)

    # Add subselect fields if they exist
    if Selecto.Subselect.has_subselects?(selecto) do
      {subselect_clauses, subselect_params} =
        Selecto.Builder.Subselect.build_subselect_clauses(selecto, source_alias)

      # Combine regular, JSON, array, and subselect fields
      all_select_parts =
        [select_iodata, json_select_clauses, array_select_clauses, subselect_clauses]
        |> Enum.reject(&(&1 == []))

      combined_select =
        if length(all_select_parts) > 1 do
          Enum.intersperse(all_select_parts, ", ") |> List.flatten()
        else
          List.flatten(all_select_parts)
        end

      {aliases, sel_joins, combined_select,
       select_params ++ json_select_params ++ array_select_params ++ subselect_params}
    else
      # No subselects, but might have JSON or array operations
      extra_clauses = json_select_clauses ++ array_select_clauses

      if extra_clauses != [] do
        combined_select =
          combine_extra_selects(select_iodata, extra_clauses)

        {aliases, sel_joins, combined_select,
         select_params ++ json_select_params ++ array_select_params}
      else
        {aliases, sel_joins, select_iodata, select_params}
      end
    end
  end

  # Phase 4: SELECT now uses iodata by default.

  @spec build_where(Selecto.Types.t()) ::
          {Selecto.Types.join_dependencies(), Selecto.Types.iodata_with_markers(),
           Selecto.Types.sql_params()}
  defp build_where(%{set: set} = selecto) do
    raw_filtered = set.filtered
    domain_required_filters = Map.get(Selecto.domain(selecto), :required_filters, [])
    set_required_filters = Map.get(set, :required_filters, [])
    engine_filters = Selecto.Tenant.engine_filters(selecto)
    host_filtered = Map.get(set, :host_filtered)

    if domain_required_filters == [] and
         set_required_filters == [] and
         engine_filters == [] and
         host_filtered in [nil, []] and
         Map.get(set, :json_filters) in [nil, []] and
         Map.get(set, :array_filters) in [nil, []] and
         is_nil(Map.get(set, :retarget_state)) and
         not has_binary_filter?(raw_filtered) do
      Where.build(selecto, {:and, raw_filtered})
    else
      build_where_full(
        selecto,
        raw_filtered,
        domain_required_filters,
        set_required_filters,
        engine_filters,
        List.wrap(host_filtered)
      )
    end
  end

  defp has_binary_filter?([]), do: false
  defp has_binary_filter?([filter | _]) when is_binary(filter), do: true
  defp has_binary_filter?([_ | rest]), do: has_binary_filter?(rest)

  defp build_where_full(
         selecto,
         raw_filtered,
         domain_required_filters,
         set_required_filters,
         engine_filters,
         host_filtered
       ) do
    # Combine regular filters with JSON and array filters
    # Filter out any bucket_ranges strings that shouldn't be filters
    set_filters =
      Enum.reject(raw_filtered, fn
        filter when is_binary(filter) ->
          # Check if this looks like a bucket range string
          String.match?(filter, ~r/^\d+-\d+,\d+\+$|^\d+,\d+-\d+|\d+\+/)

        _ ->
          false
      end)

    # A trusted engine tenant is bound onto the root of every read.
    # Scope filters (required, trusted, engine tenant, and caller filters the
    # read boundary recorded as host evidence or a query member authored)
    # are marked by provenance, so their comparisons compile exactly on the
    # adapter's storage while the caller's own keep native semantics.
    scope = fn filter ->
      declared = filter in domain_required_filters
      {:selecto_scope, if(declared, do: Provenance.domain_filter(filter), else: filter)}
    end

    scoped = domain_required_filters ++ set_required_filters ++ engine_filters

    # Scope is admitted once; caller conjunctions retain call/parameter order,
    # including repetitions. A predicate equal to authority keeps its provenance.
    regular_filters =
      (Enum.uniq(scoped) ++ Enum.reject(set_filters, &(&1 in scoped)))
      |> Enum.map(fn filter ->
        cond do
          filter in scoped -> scope.(filter)
          filter in host_filtered -> {:selecto_host_filter, filter}
          true -> filter
        end
      end)

    # Add JSON filters if they exist
    json_filters =
      case Map.get(selecto.set, :json_filters) do
        nil ->
          []

        json_specs when is_list(json_specs) ->
          # Qualified, so that a joined table may have a column of the same name.
          json_builder_opts =
            Keyword.put(json_builder_opts(selecto), :table_alias, "selecto_root")

          Enum.map(json_specs, fn spec ->
            Provenance.generated_filter(
              {:raw_sql_filter, JsonOperations.build_json_filter(spec, json_builder_opts)}
            )
          end)
      end

    # Add Array filters if they exist
    array_filters =
      case Map.get(selecto.set, :array_filters) do
        nil ->
          []

        array_specs when is_list(array_specs) ->
          # Wrap array specs in a tuple to identify them in WHERE builder
          Enum.map(array_specs, fn spec ->
            {:array_filter, spec}
          end)
      end

    # A retargeted query is restricted to the target rows its context reaches.
    retarget_filters = List.wrap(Selecto.Retarget.context_filter(selecto))

    all_filters = regular_filters ++ json_filters ++ array_filters ++ retarget_filters

    Where.build(selecto, {:and, all_filters})
  end

  @spec build_group_by(Selecto.Types.t()) ::
          {Selecto.Types.join_dependencies(), Selecto.Types.iodata_with_markers(),
           Selecto.Types.sql_params()}
  defp build_group_by(%{set: %{group_by: []}}), do: {[], [], []}

  defp build_group_by(selecto) do
    :ok = CallerCapabilities.check_groups!(selecto)
    Group.build(selecto)
  end

  # An adapter that renders a ROLLUP statement itself (render_rollup/2) has no
  # ROLLUP clause to give; its dimensions join what a plain grouping on them
  # joins, which is all the components need.
  defp benchmark_group_by(selecto) do
    group_by = selecto.set.group_by

    if Enum.any?(group_by, &match?({:rollup, _}, &1)) and
         Selecto.AdapterSupport.callback_available?(selecto.adapter, :render_rollup, 2) do
      dimensions =
        Enum.flat_map(group_by, fn
          {:rollup, groups} -> List.wrap(groups)
          group -> [group]
        end)

      build_group_by(%{selecto | set: Map.put(selecto.set, :group_by, dimensions)})
    else
      build_group_by(selecto)
    end
  end

  @spec build_order_by(Selecto.Types.t()) ::
          {Selecto.Types.join_dependencies(), Selecto.Types.iodata_with_markers(),
           Selecto.Types.sql_params()}
  defp build_order_by(%{set: %{order_by: []} = set} = selecto) do
    if Map.get(set, :json_order_by) in [nil, []] do
      {[], [], []}
    else
      build_order_by_full(selecto)
    end
  end

  defp build_order_by(selecto), do: build_order_by_full(selecto)

  defp build_order_by_full(selecto) do
    # Build regular ORDER BY clauses
    {order_joins, order_iodata, order_params} = Order.build(selecto)

    # Build JSON ORDER BY clauses if they exist
    case Map.get(selecto.set, :json_order_by) do
      nil ->
        {order_joins, order_iodata, order_params}

      [] ->
        {order_joins, order_iodata, order_params}

      json_sorts when is_list(json_sorts) ->
        json_builder_opts = json_builder_opts(selecto)

        {json_order_joins, json_order_iodata, json_order_params} =
          json_sorts
          |> Enum.map(fn {spec, direction} ->
            build_json_order_clause(selecto, spec, direction, json_builder_opts)
          end)
          |> Enum.reduce({[], [], []}, fn {j, c, p}, {acc_j, acc_c, acc_p} ->
            {Enum.reverse(j, acc_j), [c | acc_c], Enum.reverse(p, acc_p)}
          end)
          |> then(fn {joins, clauses, params} ->
            {Enum.reverse(joins), Enum.reverse(clauses), Enum.reverse(params)}
          end)

        # Combine regular and JSON ORDER BY clauses
        all_joins = order_joins ++ json_order_joins

        all_iodata =
          if order_iodata != [] and json_order_iodata != [] do
            order_iodata ++ [", "] ++ Enum.intersperse(json_order_iodata, ", ")
          else
            order_iodata ++ json_order_iodata
          end

        all_params = order_params ++ json_order_params

        {all_joins, all_iodata, all_params}
    end
  end

  # Phase 4: SELECT now uses iodata by default
  defp build_select(selecto, retarget_aliases, opts) do
    {aliases, joins, selects_iodata, params} =
      build_select_loop(selecto, retarget_aliases, selecto.set.selected, [], [], [], [])

    selects_iodata =
      if opts == [],
        do: selects_iodata,
        else: maybe_alias_projections(selects_iodata, selecto, opts, aliases)

    # SELECT clauses are now native iodata, just intersperse with commas
    final_select_iodata = Enum.intersperse(selects_iodata, ", ")

    {aliases, joins, final_select_iodata, params}
  end

  defp build_select_loop(_selecto, _retarget_aliases, [], aliases, joins, selects, params) do
    {Enum.reverse(aliases), Enum.reverse(joins), Enum.reverse(selects), Enum.reverse(params)}
  end

  defp build_select_loop(
         selecto,
         retarget_aliases,
         [s | rest],
         aliases,
         joins,
         selects,
         params
       ) do
    {select_iodata, j, p, as} = Select.build(selecto, s, retarget_aliases)
    params = if p == [], do: params, else: Enum.reverse(p, params)

    build_select_loop(
      selecto,
      retarget_aliases,
      rest,
      [as | aliases],
      [j | joins],
      [select_iodata | selects],
      params
    )
  end

  defp maybe_alias_projections(selects_iodata, selecto, opts, aliases) do
    cond do
      Keyword.get(opts, :preserve_projection_aliases, false) ->
        Enum.zip_with(selects_iodata, aliases, fn expression, name ->
          [expression, " AS ", quote_identifier(selecto, name)]
        end)

      Keyword.get(opts, :unique_projection_aliases, false) ->
        selects_iodata
        |> Enum.with_index(1)
        |> Enum.map(fn {select_iodata, position} ->
          [select_iodata, " AS ", quote_identifier(selecto, projection_alias(position))]
        end)

      names = Keyword.get(opts, :projection_names) ->
        name_projections(selects_iodata, names, selecto)

      true ->
        selects_iodata
    end
  end

  # A name for each selected column that needs one, else nil.
  defp name_projections([expression | rest], [name | names], selecto) do
    named =
      if is_nil(name),
        do: expression,
        else: [expression, " AS ", quote_identifier(selecto, name)]

    [named | name_projections(rest, names, selecto)]
  end

  defp name_projections(expressions, _names, _selecto), do: expressions

  # Phase 1: Enhanced FROM builder with CTE detection and hierarchy support
  defp build_from_with_ctes(selecto, [:selecto_root]) do
    {[[root_join_table(selecto), root_source(selecto, "selecto_root")]], [], []}
  end

  defp build_from_with_ctes(selecto, joins) do
    joins_config = Selecto.joins(selecto)

    {from, params, ctes} =
      case build_basic_from_with_ctes(selecto, joins, joins_config) do
        {:ok, result} -> result
        :generic -> build_from_with_ctes_generic(selecto, joins, joins_config)
      end

    {Association.anchor_tenant(selecto, from), params, ctes}
  end

  # An aggregate over an association reads its join table beside its root
  # (Selecto.AssociationAggregate).
  defp root_join_table(selecto), do: Map.get(selecto.set, :root_join_table, [])

  # The root's table and its name. A governed TABLESAMPLE follows the name that the table
  # itself has.
  defp root_source(selecto, root_alias) do
    source = Selecto.domain(selecto).source
    table = relation_identifier(selecto, Selecto.source_table(selecto))
    sample = Selecto.Reproducibility.from_clause(selecto)

    if TableFilters.of(source) == [],
      do: [table, " ", root_alias, sample],
      else: [FilteredTable.table(selecto, source, table, sample), " ", root_alias]
  end

  defp build_from_with_ctes_generic(selecto, joins, joins_config) do
    Enum.reduce(joins, {[], [], []}, fn
      :selecto_root, {fc, p, ctes} ->
        root_alias = build_join_string(selecto, "selecto_root")
        {fc ++ [[root_join_table(selecto), root_source(selecto, root_alias)]], p, ctes}

      join, {fc, p, ctes} ->
        build_generic_join(selecto, join, joins_config, fc, p, ctes)
    end)
  end

  defp build_basic_from_with_ctes(selecto, joins, joins_config) do
    joins
    |> Enum.reduce_while([], fn
      :selecto_root, acc ->
        root_alias = build_join_string(selecto, "selecto_root")
        {:cont, [[root_join_table(selecto), root_source(selecto, root_alias)] | acc]}

      join, acc ->
        build_basic_join(selecto, join, joins_config, acc)
    end)
    |> case do
      :generic -> :generic
      from_clauses -> {:ok, {Enum.reverse(from_clauses), [], []}}
    end
  end

  # A join Selecto renders as one relation: `<keyword> <relation> <alias> on
  # <conditions>`.
  #
  # RIGHT and FULL joins keep the target rows their ON clause rejects, so the
  # target's own restrictions (its association `where`, and a tenant bound
  # reached across an untenanted hop that is not paired with the root row)
  # filter the target first, in a derived table, and ON keeps only the
  # conditions that pair the two sides. The root's required predicate, tenant
  # scope and filters stay in WHERE, after the join. An adapter without the
  # join refuses before any SQL is sent (see check_outer_joins!/1).
  defp basic_join_iodata(selecto, join, config) do
    case JoinRules.outer_type(config) do
      nil ->
        if lateral_bridge?(selecto, config) do
          [
            " left join lateral (select ",
            build_join_string(selecto, join),
            ".* from ",
            joined_through(selecto, join, config),
            " where ",
            build_join_on_clause(selecto, join, config, :joined),
            ") ",
            build_join_string(selecto, join),
            " on true"
          ]
        else
          [
            sql_join_keyword(config),
            joined_through(selecto, join, config),
            " on ",
            build_join_on_clause(selecto, join, config, :joined)
          ]
        end

      type ->
        require_outer_join!(selecto, join, type)
        {on_config, target_only} = preserved_target(selecto, join, config)

        relation =
          case target_only do
            [] ->
              FilteredTable.joined(selecto, config)

            conditions ->
              [
                "(select * from ",
                FilteredTable.joined(selecto, config),
                " ",
                build_join_string(selecto, join),
                " where ",
                Enum.intersperse(conditions, " and "),
                ")"
              ]
          end

        [
          sql_join_keyword(config),
          relation,
          " ",
          build_join_string(selecto, join),
          " on ",
          build_join_on_clause(selecto, join, on_config)
        ]
    end
  end

  # The relation that a LEFT or INNER join adds. A target behind a join table
  # stands beside it, as one operand of the join: a row of the join table then
  # counts as often as it is stored, and a row without a target adds none.
  defp joined_through(selecto, join, config) do
    target = [
      FilteredTable.joined(selecto, config),
      " ",
      build_join_string(selecto, join)
    ]

    case Association.bridge_source(
           selecto,
           Map.get(config, :portable_association) || %{},
           to_string(join)
         ) do
      {table, pair} -> ["(", table, " inner join ", target, " on ", pair, ")"]
      nil -> target
    end
  end

  # On MySQL a left join through a bridge table filters the target in a lateral
  # derived table, so that no condition of the join stands in the ON of an outer
  # join (see Association.mark_outer_join/1).
  defp lateral_bridge?(selecto, config) do
    Association.unsafe_outer_subquery?(selecto) and sql_join_keyword(config) == " left join " and
      is_map(ContractCore.map_value(Map.get(config, :portable_association) || %{}, :through))
  end

  # The join config whose ON clause keeps only the pairing conditions, and the
  # conditions that confine the target alone.
  defp preserved_target(selecto, join, config) do
    target_alias = to_string(join)

    {config, policy} =
      preserved_association_policy(selecto, target_alias, config)

    policy = policy ++ preserved_tenant_bound(selecto, target_alias, config)

    case Map.get(config, :carry_tenant_field) do
      nil ->
        {config, policy}

      field ->
        if Selecto.Tenant.source_tenant_column(selecto, to_string(field)) do
          # Paired with the root row: it stays in ON, and the root's tenant
          # scope in WHERE removes the unmatched target rows.
          {config, policy}
        else
          preserved_carried_tenant(selecto, target_alias, field, config, policy)
        end
    end
  end

  # A tenant-paired target is bound by the pair in ON, which a preserved row
  # escapes: the engine tenant binds the target's tenant field too (as Perl's
  # derived table does).
  defp preserved_tenant_bound(selecto, target_alias, config) do
    relations = join_relations(selecto, config)

    paired =
      Map.get(config, :tenant_scope) ||
        case {tenant_field(relations.source), tenant_field(relations.target)} do
          {source, target} when not is_nil(source) and not is_nil(target) -> {source, target}
          _ -> nil
        end

    case {paired, Selecto.Tenant.engine_filters(selecto)} do
      {{_source_tenant, target_tenant}, [{_root_field, tenant_id}]} ->
        type = ExactCompare.declared_type_of(relations.target, target_tenant)

        [
          ExactCompare.eq(
            [target_alias, ".", Selecto.SqlName.name(selecto.adapter, to_string(target_tenant))],
            {:param, Where.typed_value(type, tenant_id)},
            ExactCompare.column?(selecto, target_tenant)
          )
        ]

      _ ->
        []
    end
  end

  defp tenant_field(relation) when is_map(relation),
    do: Map.get(relation, :tenant_field, Map.get(relation, "tenant_field"))

  defp tenant_field(_relation), do: nil

  defp drop_policy(association),
    do: association |> Map.delete(:where) |> Map.delete("where")

  defp drop_carried(nil), do: nil
  defp drop_carried(association), do: Map.delete(association, :carry_tenant_field)

  defp require_outer_join!(selecto, join, type) do
    feature = if type == :right, do: :right_join, else: :full_join
    adapter = Selecto.AdapterSQL.adapter(selecto)

    unless Selecto.AdapterSupport.supports_feature?(adapter, feature) do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "#{String.upcase(to_string(type))} JOIN is not supported by adapter #{inspect(adapter)}",
          %{unsupported_feature: feature, join: to_string(join)}
        )
      )
    end

    :ok
  end

  @doc false
  # Refuses, before any SQL is sent, a query whose compile reaches a RIGHT or
  # FULL join its adapter does not have. Only a domain declaring such a join
  # is compiled here; any other compile failure is left to the read itself.
  def check_outer_joins!(selecto) do
    adapter = Selecto.AdapterSQL.adapter(selecto)

    if Selecto.AdapterSupport.supports_feature?(adapter, :right_join) and
         Selecto.AdapterSupport.supports_feature?(adapter, :full_join) do
      :ok
    else
      absent? =
        selecto
        |> Selecto.joins()
        |> Enum.any?(fn {_id, config} ->
          outer_join_feature_absent?(config, adapter)
        end)

      if absent? do
        try do
          _ = build_iodata_with_joins(selecto, [])
          :ok
        rescue
          refusal in Selecto.Builder.ScopeRefusal ->
            if outer_join_refusal?(refusal), do: reraise(refusal, __STACKTRACE__), else: :ok

          _other ->
            :ok
        end
      else
        :ok
      end
    end
  end

  defp outer_join_refusal?(%{error: %Selecto.Error{details: %{unsupported_feature: feature}}}),
    do: feature in [:right_join, :full_join]

  defp outer_join_refusal?(_refusal), do: false

  # Dynamic subquery joins registered by Selecto.DynamicJoin.join_subquery/4.
  # `config.subquery` is finalized SQL and `config.subquery_params` carries its
  # values. Restore markers through the configured adapter so the outer query
  # can coordinate placeholders without assuming a database's syntax.
  defp build_subquery_join(selecto, join, config, fc, p, ctes) do
    if is_nil(Selecto.Tenant.Prefix.attached(selecto)) and not Selecto.Tenant.Prefix.compiling?(),
      do: Provenance.mark()

    {subquery_sql, subquery_params} =
      case Map.get(config, :subquery_query) do
        %Selecto{} = query ->
          {sql, _aliases, params} = Selecto.DynamicJoin.subquery_sql(query)
          root_alias = Map.fetch!(config, :subquery_root_alias)
          {Regex.replace(~r/\bselecto_root\b/u, sql, root_alias), params}

        nil ->
          Provenance.mark()
          {Map.fetch!(config, :subquery), Map.get(config, :subquery_params, [])}
      end

    subquery_adapter = Map.get(config, :subquery_adapter, selecto.adapter)

    subquery_iodata =
      Params.rebind_finalized(subquery_sql, subquery_params, subquery_adapter)

    on_conditions = Map.get(config, :on, [])
    requires_join = Map.get(config, :requires_join, :selecto_root)

    paths = Map.get(config, :on_paths, %{})
    on_iodata = build_on_conditions(selecto, join, requires_join, on_conditions, paths)

    join_iodata = [
      sql_join_keyword(config),
      "(",
      subquery_iodata,
      ") ",
      build_join_string(selecto, join),
      " on ",
      on_iodata
    ]

    {fc ++ [join_iodata], p ++ subquery_params, ctes}
  end

  defp build_on_conditions(_selecto, _join, _requires_join, [], _paths),
    do: raise(ArgumentError, "Subquery join requires at least one :on condition")

  defp build_on_conditions(selecto, join, requires_join, on_conditions, paths)
       when is_list(on_conditions) do
    on_conditions
    |> Enum.map(fn
      %{left: left, right: right} = condition ->
        left = on_side(selecto, requires_join, left, paths)
        right = on_side(selecto, join, right, paths)
        {left_sql, right_sql} = Instant.align_columns(selecto, left, right)

        operator = condition |> Map.get(:operator, "=") |> Provenance.operator() |> to_string()

        if operator == "=" do
          mode = tenant_pair(selecto, condition)
          guard = TimeText.join_guard(selecto, left, right)

          if mode,
            do: [ExactCompare.eq(left_sql, right_sql, mode), guard],
            else: [left_sql, " = ", right_sql, guard]
        else
          [left_sql, " ", operator, " ", right_sql]
        end

      other ->
        raise ArgumentError, "Invalid :on condition for join: #{inspect(other)}"
    end)
    |> Enum.intersperse(" and ")
  end

  # A condition on a tenant column compares the bytes, as a declared join does.
  defp tenant_pair(selecto, %{left: left, right: right}) do
    ExactCompare.strongest([
      ExactCompare.column?(selecto, left),
      ExactCompare.column?(selecto, right),
      ExactCompare.identity_pair(selecto, left, right)
    ])
  end

  # Every association join renders as one relation (basic_join_iodata/3)
  # except an adjacency-list hierarchy, which joins its recursive CTE.
  defp detect_advanced_join_pattern(config) do
    case Map.get(config, :join_type) do
      :hierarchical_adjacency -> {:hierarchy, :adjacency_list}
      _ -> :basic
    end
  end

  # Note: Using existing helper functions from Selecto.Builder.Sql.Helpers
  # build_join_string/2 and build_selector_string/3 are imported at the top of the module

  defp sql_join_keyword(config) do
    case Map.get(config, :type, :left) do
      type when type in [nil, :left, "left"] -> " left join "
      type when type in [:inner, "inner"] -> " inner join "
      type when type in [:right, "right"] -> " right join "
      type when type in [:full, "full"] -> " full join "
      other -> raise ArgumentError, "invalid_domain: unsupported join type #{inspect(other)}"
    end
  end

  @doc false
  # The ON conditions of association join `join`: its key equality,
  # `conditions`, scope keys, tenant pair and `where` (the hierarchy builder
  # joins its CTE on them).
  def association_on(selecto, join, config), do: build_join_on_clause(selecto, join, config)

  defp build_join_on_clause(selecto, join, config, join_table \\ :exists) do
    selecto =
      if sql_join_keyword(config) == " inner join ",
        do: selecto,
        else: Association.mark_outer_join(selecto)

    base_on =
      case Map.get(config, :portable_association) do
        association when is_map(association) ->
          Association.predicate(
            selecto,
            association,
            to_string(join),
            to_string(config.requires_join),
            selecto |> join_relations(config) |> Map.put(:join_table, join_table)
          )

        nil ->
          build_standard_join_on_clause(selecto, join, config)
      end

    append_param_filters_to_on_clause(
      selecto,
      join,
      base_on,
      Map.get(config, :param_filters, %{})
    )
  end

  defp build_standard_join_on_clause(selecto, join, config) do
    base_on =
      case Map.get(config, :on, []) do
        on_conditions when is_list(on_conditions) and on_conditions != [] ->
          requires_join = Map.get(config, :requires_join, :selecto_root)
          paths = Map.get(config, :on_paths, %{})
          build_on_conditions(selecto, join, requires_join, on_conditions, paths)

        _ ->
          relation =
            Map.get(config, :from_source) ||
              OwnerKey.relation(selecto, config.requires_join)

          computed =
            relation
            |> Selecto.ComputedOwnerKeys.column(config.owner_key)
            |> ContractCore.map_value(:computed)

          owner_sql =
            if is_map(computed),
              do:
                OwnerKey.sql(
                  selecto,
                  config.requires_join,
                  config.owner_key,
                  relation
                ),
              else: owner_key_sql(selecto, join, config)

          owner_sql =
            if Map.has_key?(config, :values_relation),
              do: values_owner_case(owner_sql, config),
              else: owner_sql

          relations = join_relations(selecto, config)

          mine =
            {Instant.joined_kind(selecto, join, config.my_key, relations.target),
             build_selector_string(selecto, join, config.my_key)}

          owner =
            {Instant.joined_kind(selecto, config.requires_join, config.owner_key, relation),
             owner_sql}

          {my_sql, owner_sql} = Instant.align_columns(selecto, mine, owner)

          # A join keyed on tenant/site columns pairs them exactly on MySQL
          # and MariaDB (Selecto.Builder.ExactCompare).
          TypedOperator.eq_aliases(
            selecto,
            {join, config.my_key, my_sql},
            {config.requires_join, config.owner_key, owner_sql},
            ExactCompare.strongest([
              ExactCompare.column?(selecto, config.my_key),
              ExactCompare.column?(selecto, config.owner_key),
              ExactCompare.identity_pair(selecto, config.my_key, config.owner_key),
              host_read_pair(selecto, config)
            ])
          )
          |> then(&[&1, TimeText.join_guard(selecto, mine, owner)])
          |> append_join_conditions(selecto, join, config)
      end

    append_association_scope_to_on_clause(selecto, join, base_on, config)
  end

  # A join takes its owner key from one relation, so a path is no key.
  defp owner_key_sql(selecto, join, config) do
    if String.contains?(to_string(config.owner_key), ".") do
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "Join #{join} takes its owner_key from another join (#{config.owner_key}); " <>
            "name a column of the relation that it joins to",
          %{unsupported_feature: :joined_owner_key, join: to_string(join)}
        )
      )
    else
      build_selector_string(selecto, config.requires_join, config.owner_key)
    end
  end

  # The association's `conditions`, right after its key equality.
  defp append_join_conditions(base_on, selecto, join, config) do
    case Map.get(config, :conditions) do
      conditions when is_list(conditions) and conditions != [] ->
        Enum.intersperse(
          [
            base_on
            | JoinConditions.sql(
                selecto,
                conditions,
                config.requires_join,
                join,
                join_relations(selecto, config)
              )
          ],
          " and "
        )

      _ ->
        base_on
    end
  end

  # A join whose owner-side key a host predicate reads (a required filter on
  # the root's org_key that a member CTE joins on) pairs as an identity:
  # exact on MySQL and MariaDB when either side may hold text, judged by both
  # sides' declared types (ADDENDUM 6), so a host-scoped key never joins the
  # collation-equal rows of other scopes.
  defp host_read_pair(selecto, config) do
    owner = to_string(config.owner_key)

    written =
      case Map.get(config, :requires_join, :selecto_root) do
        :selecto_root -> owner
        join -> "#{join}.#{owner}"
      end

    domain = Map.get(selecto, :domain)

    ExactCompare.enabled?(selecto) and ExactCompare.host_mode(selecto, written) and
      ExactCompare.dialect_mode(
        selecto,
        ExactCompare.strongest([
          ExactCompare.text_column?(domain, config.my_key),
          ExactCompare.text_column?(domain, config.owner_key)
        ])
      )
  end

  @doc false
  # The association boundary (scope keys, tenant pair, carried tenant) ANDed
  # onto a join's ON clause; shared with the many-to-many builder.
  def append_association_boundary(selecto, join, base_on, config),
    do: append_association_scope_to_on_clause(selecto, join, base_on, config)

  defp append_association_scope_to_on_clause(selecto, join, base_on, config) do
    %{source: source, target: target} = join_relations(selecto, config)
    source = {source, to_string(Map.get(config, :requires_join) || :selecto_root)}
    :ok = Selecto.Tenant.Nested.ensure_reach!(selecto, source, {target, to_string(join)})

    base_on
    |> append_scope_keys_to_on_clause(selecto, join, config)
    |> append_tenant_scope_to_on_clause(selecto, join, config)
    |> append_carried_tenant_to_on_clause(selecto, join, config)
    |> append_held_tenants_to_on_clause(selecto, join, config)
  end

  defp append_held_tenants_to_on_clause(base_on, selecto, join, config) do
    relations = join_relations(selecto, config)
    source = {to_string(config.requires_join), relations.source}

    selecto
    |> Association.held(relations.target, to_string(join), source)
    |> Enum.reduce(base_on, &[&2, " and ", &1])
  end

  # A tenant relation reached across an untenanted hop carries the query's
  # admitted tenants.
  defp append_carried_tenant_to_on_clause(base_on, selecto, join, config) do
    case Map.get(config, :carry_tenant_field) do
      nil ->
        base_on

      field ->
        case Association.carried_tenant(selecto, to_string(join), field) do
          [] -> base_on
          condition -> [base_on, " and ", condition]
        end
    end
  end

  # The tenant pair from Selecto.Schema.Join.association_boundary!/5, ANDed in
  # addition to any authored scope keys.
  defp append_tenant_scope_to_on_clause(base_on, selecto, join, config) do
    case Map.get(config, :tenant_scope) do
      nil ->
        base_on

      {source_tenant, target_tenant} ->
        [
          base_on,
          " and ",
          TypedOperator.eq_aliases(
            selecto,
            {config.requires_join, source_tenant,
             build_selector_string(selecto, config.requires_join, source_tenant)},
            {join, target_tenant, build_selector_string(selecto, join, target_tenant)},
            scope_pair_exact?(selecto, config, source_tenant, target_tenant)
          )
        ]
    end
  end

  # The relations of a join edge: its parent (`from_source`) and the one it
  # reads, which need not be the only one on its table. Either may be unknown
  # (nil, counted as undeclared).
  defp join_relations(selecto, config) do
    %{
      source: Map.get(config, :from_source),
      target:
        Map.get(config, :relation) ||
          ExactCompare.relation_for_table(selecto, Map.get(config, :source))
    }
  end

  # A scope-key or tenant pair decides tenant identity: exact on MySQL and
  # MariaDB when either column names a tenant column or may hold text by its
  # own declared type (Selecto.Builder.ExactCompare.pair?/3).
  defp scope_pair_exact?(selecto, config, source_field, target_field) do
    relations = join_relations(selecto, config)

    ExactCompare.strongest([
      ExactCompare.column?(selecto, source_field),
      ExactCompare.column?(selecto, target_field),
      ExactCompare.pair?(
        selecto,
        {relations.source, source_field},
        {relations.target, target_field}
      )
    ])
  end

  defp append_scope_keys_to_on_clause(base_on, selecto, join, config) do
    case {Map.get(config, :source_scope_key), Map.get(config, :target_scope_key)} do
      {nil, nil} ->
        base_on

      {source_scope_key, target_scope_key}
      when not is_nil(source_scope_key) and not is_nil(target_scope_key) ->
        [
          base_on,
          " and ",
          TypedOperator.eq_aliases(
            selecto,
            {config.requires_join, source_scope_key,
             build_selector_string(selecto, config.requires_join, source_scope_key)},
            {join, target_scope_key, build_selector_string(selecto, join, target_scope_key)},
            scope_pair_exact?(selecto, config, source_scope_key, target_scope_key)
          )
        ]

      _ ->
        raise ArgumentError,
              "join #{inspect(join)} scope requires both :source_scope_key and :target_scope_key"
    end
  end

  defp values_owner_case(sql, config) do
    column =
      config
      |> Map.get(:from_source, %{})
      |> Map.get(:columns, %{})
      |> Enum.find_value(fn {field, column} ->
        if to_string(field) == to_string(config.owner_key), do: column
      end)

    case column && (Map.get(column, :text_case) || Map.get(column, "text_case")) do
      mode when mode in [:uppercase, "uppercase"] -> ["UPPER(", sql, ")"]
      mode when mode in [:lowercase, "lowercase"] -> ["LOWER(", sql, ")"]
      _ -> sql
    end
  end

  defp append_param_filters_to_on_clause(_selecto, _join, base_on, nil), do: base_on

  defp append_param_filters_to_on_clause(_selecto, _join, base_on, param_filters)
       when map_size(param_filters) == 0,
       do: base_on

  defp append_param_filters_to_on_clause(selecto, join, base_on, param_filters)
       when is_map(param_filters) do
    filter_clauses =
      param_filters
      |> Enum.sort_by(fn {field, _value} -> to_string(field) end)
      |> Enum.map(fn {field, value} -> build_param_filter_clause(selecto, join, field, value) end)

    [base_on, " and ", Enum.intersperse(filter_clauses, " and ")]
  end

  defp build_param_filter_clause(selecto, join, field, nil) do
    [build_selector_string(selecto, join, field), " is null"]
  end

  # A join's parameterized filter compares as a WHERE filter does: through
  # TypedOperator, so the adapter renders a Decimal operand for its operator
  # class (MySQL rounded a bare range operand to the column's scale, MariaDB
  # rounded a bare value into an indexed key).
  @param_filter_operators %{not_eq: "!=", gt: ">", gte: ">=", lt: "<", lte: "<="}

  defp build_param_filter_clause(selecto, join, field, {op, value})
       when is_map_key(@param_filter_operators, op) do
    TypedOperator.compare(
      selecto,
      build_selector_string(selecto, join, field),
      Map.fetch!(@param_filter_operators, op),
      {:param, value}
    )
  end

  defp build_param_filter_clause(selecto, join, field, {:between, min_value, max_value}) do
    TypedOperator.between(
      selecto,
      build_selector_string(selecto, join, field),
      {:param, min_value},
      {:param, max_value}
    )
  end

  defp build_param_filter_clause(selecto, join, field, {:in, values}) when is_list(values) do
    if values == [] do
      "1 = 0"
    else
      selector = build_selector_string(selecto, join, field)
      placeholders = Enum.map(values, fn value -> {:param, value} end)

      case ExactCompare.column?(selecto, field) do
        false -> TypedOperator.in_list(selecto, selector, placeholders, false)
        mode -> ExactCompare.in_list(selector, placeholders, mode)
      end
    end
  end

  defp build_param_filter_clause(selecto, join, field, value) do
    selector = build_selector_string(selecto, join, field)

    mode = ExactCompare.column?(selecto, field)

    if mode == false,
      do: TypedOperator.compare(selecto, selector, "=", {:param, value}),
      else: ExactCompare.eq(selector, {:param, value}, mode)
  end

  # A path names a column of the join that Selecto.Domain.OnPaths found for it.
  defp on_side(selecto, default_join, field_ref, paths) do
    {join, field_ref} = Map.get(paths, field_ref, {default_join, field_ref})
    {on_side_kind(selecto, join, field_ref), resolve_on_side(selecto, join, field_ref)}
  end

  defp on_side_kind(selecto, default_join, field_ref)
       when is_binary(field_ref) or is_atom(field_ref) do
    case field_ref |> to_string() |> String.split(".", parts: 2) do
      [join, field] -> Instant.joined_kind(selecto, join, field)
      [field] -> Instant.joined_kind(selecto, default_join, field)
    end
  end

  defp on_side_kind(_selecto, _default_join, _field_ref), do: nil

  defp resolve_on_side(selecto, default_join, field_ref) when is_binary(field_ref) do
    if String.contains?(field_ref, ".") do
      Provenance.reference(field_ref)
    else
      build_selector_string(selecto, default_join, field_ref)
    end
  end

  defp resolve_on_side(selecto, default_join, field_ref) when is_atom(field_ref) do
    build_selector_string(selecto, default_join, field_ref)
  end

  defp resolve_on_side(_selecto, _default_join, field_ref) do
    Provenance.mark()
    to_string(field_ref)
  end

  # Phase 4: LATERAL join integration functions
  defp build_lateral_joins(selecto) do
    lateral_specs = Map.get(selecto.set, :lateral_joins, [])
    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())

    case lateral_specs do
      [] -> {[], []}
      specs -> LateralJoin.build_lateral_joins(specs, adapter: adapter, selecto: selecto)
    end
  end

  defp combine_from_with_lateral_and_unnest(from_iodata, lateral_join_iodata, unnest_iodata) do
    all_joins = lateral_join_iodata ++ unnest_iodata

    case all_joins do
      [] -> from_iodata
      joins -> from_iodata ++ [" "] ++ Enum.intersperse(joins, " ")
    end
  end

  defp build_unnest_operations(selecto) do
    case Map.get(selecto.set, :unnest, []) do
      [] ->
        {[], []}

      specs ->
        {unnest_clauses, params} =
          specs
          |> Enum.map(&build_single_unnest(selecto, &1))
          |> Enum.reduce({[], []}, fn {clause, p}, {clauses, params} ->
            {[clause | clauses], Enum.reverse(p, params)}
          end)

        unnest_clauses = Enum.reverse(unnest_clauses)
        params = Enum.reverse(params)

        # Format as comma-separated FROM clause additions
        {unnest_clauses, params}
    end
  end

  defp build_single_unnest(selecto, %{field: field, alias: alias_name, ordinality: ordinality}) do
    {field_iodata, field_params} =
      unnest_field_iodata(field, selecto)

    collection = %CollectionOperation{
      operation: :unnest,
      clause: :table,
      column: field_iodata,
      order_by: [],
      options: %{}
    }

    {source_sql, collection_params} =
      case Selecto.DialectSupport.render_collection_operation(
             selecto.adapter,
             collection,
             selecto
           ) do
        {:ok, {sql, params}} ->
          {sql, params}

        {:ok, sql} ->
          {sql, []}

        {:error, %Selecto.Error{} = error} ->
          ScopeRefusal.lateral!(error)

        {:error, reason} ->
          raise Selecto.Builder.ScopeRefusal,
            reason: :lateral_unsupported,
            message: "unsupported UNNEST operation: #{inspect(reason)}"
      end

    join = %TableFunctionJoin{
      join_type: :cross,
      source_sql: source_sql,
      alias: alias_name,
      ordinality_alias: ordinality,
      source_kind: :table_function
    }

    unnest_clause =
      case Selecto.DialectSupport.render_table_function_join(selecto.adapter, join, selecto) do
        {:ok, sql} ->
          sql

        {:error, %Selecto.Error{} = error} ->
          ScopeRefusal.lateral!(error)

        {:error, reason} ->
          raise Selecto.Builder.ScopeRefusal,
            reason: :lateral_unsupported,
            message: "unsupported table-function join: #{inspect(reason)}"
      end

    {unnest_clause, field_params ++ collection_params}
  end

  # Convert user CTE spec to builder format. Query members over a
  # tenant-scoped relation take the root's tenant scope as the root stands
  # when it is compiled, whatever order the query was built in.
  defp convert_user_cte_spec({tag, _definition, _params} = raw, _root)
       when tag in [:raw_cte, :raw_recursive_cte] do
    Provenance.mark()
    raw
  end

  defp convert_user_cte_spec(%{type: :recursive} = spec, root) do
    seen = carried_ctes(root, spec)

    %Selecto.Advanced.CTE.Spec{
      name: spec.name,
      type: :recursive,
      base_query: scoped_member_query(spec.base_query, root, spec, seen),
      recursive_query: scoped_member_query(spec.recursive_query, root, spec, seen),
      validated: true,
      dependencies: Map.get(spec, :dependencies, []),
      columns: Map.get(spec, :columns),
      max_depth: Map.get(spec, :max_depth),
      cycle_detection: Map.get(spec, :cycle_detection)
    }
  end

  defp convert_user_cte_spec(%{type: type} = spec, root) when type in [:normal, nil] do
    %Selecto.Advanced.CTE.Spec{
      name: spec.name,
      type: :normal,
      query_builder:
        scoped_member_query(
          spec.query_builder || spec.query,
          root,
          spec,
          carried_ctes(root, spec)
        ),
      validated: true,
      columns: Map.get(spec, :columns),
      dependencies: Map.get(spec, :dependencies, [])
    }
  end

  # A CTE body emits the CTEs it defines itself, as a WITH of its own. A copy of
  # a statement CTE the body can already see where it is emitted (one emitted
  # before it, or any under WITH RECURSIVE), and the body's own CTE, are left to
  # the statement; any other copy the body emits itself.
  defp scoped_member_query(builder, root, spec, seen) when is_function(builder, 0),
    do: fn ->
      builder.()
      |> Selecto.Tenant.Nested.keep(builder)
      |> held_member(root, spec)
      |> own_ctes(seen)
      |> visible_lists(root, seen)
    end

  defp scoped_member_query(builder, root, spec, seen) when is_function(builder, 1),
    do: fn cte_ref ->
      builder.(cte_ref)
      |> Selecto.Tenant.Nested.keep(builder)
      |> held_member(root, spec)
      |> own_ctes(seen)
      |> visible_lists(root, seen)
    end

  defp scoped_member_query(builder, _root, _spec, _seen), do: builder

  # A named query shows rows only beside rows of the same tenant.
  defp held_member(member, root, spec) do
    member
    |> QueryMemberData.scope_member(root)
    |> QueryMemberData.hold_member!(root, QueryMemberData.cte_pairs(member, root, spec))
  end

  @doc false
  # What a body leaves to the statement: its own spec, the statement CTEs it sees
  # at its emitted position (visible_ctes/2), and the statement's VALUES lists,
  # which the WITH emits first. A body's copy of any of them is identical, so the
  # statement's serves it.
  def carried_ctes(root, spec) do
    values = List.wrap(Map.get(Map.get(root, :set) || %{}, :values_clauses))
    [spec | visible_ctes(root, spec)] ++ values
  end

  @doc false
  # The statement's user CTEs a body at `spec`'s position sees on every adapter:
  # those the WITH emits before it, in dependency order
  # (Selecto.Advanced.CTE.validate_dependencies/1: the first in list order whose
  # dependencies are out, repeatedly). Under WITH RECURSIVE, PostgreSQL and
  # MariaDB also show a body the CTEs after it and MySQL does not, so only the
  # ones before count.
  def visible_ctes(root, spec) do
    root
    |> Map.get(:set)
    |> Kernel.||(%{})
    |> Map.get(:ctes)
    |> List.wrap()
    |> emitted_order()
    |> Enum.take_while(&(&1 != spec))
  end

  @doc false
  def emitted_order(ctes), do: emitted_order(ctes, [])

  defp emitted_order([], ordered), do: Enum.reverse(ordered)

  defp emitted_order(pending, ordered) do
    out = for %{name: name} <- ordered, do: to_string(name)

    ready =
      Enum.find(pending, fn
        %{} = spec ->
          spec |> Map.get(:dependencies, []) |> List.wrap() |> Enum.all?(&(to_string(&1) in out))

        # A raw CTE ({:raw_cte, sql, params}) declares no dependencies.
        _raw ->
          true
      end)

    case ready do
      nil -> Enum.reverse(ordered) ++ pending
      spec -> emitted_order(List.delete(pending, spec), [spec | ordered])
    end
  end

  @doc false
  # The lists of the statement a body sees (`seen`, carried_ctes/2) and those
  # its root saw, so a root or join naming one writes it as its definition is
  # written (Selecto.Builder.Sql.Helpers.relation_identifier/2). A set-operation
  # body is left as built.
  defp visible_lists(%{set: %{set_operations: [_ | _]}} = body, _root, _seen), do: body

  defp visible_lists(%{set: %{} = set} = body, root, seen) do
    lists =
      Enum.flat_map(seen, &list_entries(&1, root)) ++
        List.wrap(Map.get(Map.get(root, :set) || %{}, :visible_lists))

    %{body | set: Map.put(set, :visible_lists, lists)}
  end

  defp visible_lists(body, _root, _seen), do: body

  defp list_entries(%{alias: name}, _root) when not is_nil(name), do: [{to_string(name), :list}]
  defp list_entries(%{name: name}, _root) when not is_nil(name), do: [{to_string(name), :list}]

  defp list_entries({tag, sql, _params}, root) when tag in [:raw_cte, :raw_recursive_cte] do
    case RawCte.entries(sql, Selecto.Executor.dialect(root)) do
      {:ok, entries} ->
        for {n, quoted?} <- entries, do: {n, if(quoted?, do: :quoted_raw, else: :raw)}

      :error ->
        []
    end
  end

  defp list_entries(_list, _root), do: []

  # A set-operation body is left as built: its members carry their own lists, and
  # its result must stay the left member's set (Selecto.Builder.SetOperations).
  # Otherwise only a list that loses a copy is rewritten.
  def own_ctes(%{set: %{set_operations: [_ | _]}} = body, _seen), do: body

  def own_ctes(%{set: %{} = set} = body, seen) do
    set =
      Enum.reduce([:ctes, :values_clauses], set, fn key, set ->
        remove_seen_ctes(set, key, seen)
      end)

    %{body | set: set}
  end

  def own_ctes(body, _seen), do: body

  # Phase 4.2: VALUES clause integration as CTEs
  defp build_values_clauses_as_ctes(selecto, requested_joins) do
    values_specs = Map.get(selecto.set, :values_clauses, [])
    adapter = Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())

    authored_ctes =
      Enum.map(values_specs, fn spec ->
        values_cte_sql = ValuesClause.build_values_cte(spec, adapter)
        # Raw CTE entry handled directly by Selecto.Builder.CteSql.
        {:raw_cte, values_cte_sql, []}
      end)

    relation_ctes =
      requested_joins
      |> Enum.map(&Map.get(Selecto.joins(selecto), &1))
      |> Enum.filter(&(is_map(&1) and is_map(Map.get(&1, :values_relation))))
      |> Enum.uniq_by(& &1.source)
      |> Enum.map(&values_relation_cte(selecto, &1))

    relation_ctes ++ authored_ctes
  end

  defp values_relation_cte(selecto, join) do
    %{fields: fields, rows: rows} = join.values_relation

    selects =
      rows
      |> Enum.with_index()
      |> Enum.map(fn {row, row_index} ->
        values_relation_row(selecto, fields, row, row_index)
      end)

    sql = [
      quote_identifier(selecto, join.source),
      " AS (",
      Enum.intersperse(selects, " UNION ALL "),
      ")"
    ]

    {:raw_cte, sql, []}
  end

  # Phase 1: Legacy join builders removed - replaced with CTE-enhanced versions above
  # Phase 2+: Full advanced join functionality will be implemented in specialized modules

  # Read from the query, not its SQL: a column or literal may be named rollup.
  defp rollup_query?(%{set: set}) do
    case Map.get(set, :group_by) do
      group_by when is_list(group_by) -> Enum.any?(group_by, &match?({:rollup, _}, &1))
      group_by -> match?({:rollup, _}, group_by)
    end
  end

  defp finalize_rollup_order(selecto, order_by_iodata) do
    case all_positions?(selecto.set.order_by) do
      true ->
        # Already using literal positions, finalize normally
        {order_by_sql, order_by_sql_params} =
          Params.finalize(order_by_iodata,
            adapter: Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())
          )

        {"\n        order by #{order_by_sql}\n      ", order_by_sql_params}

      false ->
        rollup_order_parts = rollup_position_orders(selecto)

        if rollup_order_parts == "" do
          {"", []}
        else
          {"\n        order by #{rollup_order_parts}\n      ", []}
        end
    end
  end

  defp build_json_selects(selecto) do
    case Map.get(selecto.set, :json_selects) do
      nil ->
        {[], []}

      json_specs when is_list(json_specs) ->
        json_builder_opts = json_builder_opts(selecto)

        clauses =
          Enum.map(json_specs, fn spec ->
            JsonOperations.build_json_select(spec, json_builder_opts)
          end)

        if clauses == [] do
          {[], []}
        else
          # JSON select builders currently return iodata expressions directly.
          {clauses, []}
        end
    end
  end

  defp build_array_selects(selecto) do
    case Map.get(selecto.set, :array_operations) do
      nil ->
        {[], []}

      array_specs when is_list(array_specs) ->
        array_specs
        |> Enum.filter(fn spec -> not ArrayIntent.is_unnest?(spec) end)
        |> Enum.map(fn spec ->
          ArrayIntent.to_sql(spec, [], selecto)
        end)
        |> Enum.unzip()
        |> case do
          {[], []} -> {[], []}
          {clauses, params} -> {clauses, List.flatten(params)}
        end
    end
  end

  defp combine_extra_selects(select_iodata, extra_clauses) do
    if select_iodata != [] do
      [select_iodata, ", "] ++ Enum.intersperse(extra_clauses, ", ")
    else
      Enum.intersperse(extra_clauses, ", ")
    end
  end

  defp build_json_order_clause(selecto, spec, direction, json_builder_opts) do
    json_sql = JsonOperations.build_json_order(spec, json_builder_opts)

    dir_str =
      case direction do
        :desc -> " desc"
        _ -> " asc"
      end

    # `:postgresql_null_order` adapters place NULLs as PostgreSQL does.
    clause =
      if Selecto.AdapterSupport.supports_feature?(selecto.adapter, :postgresql_null_order) and
           not AdapterSQL.native_null_ordering?(selecto) do
        null_rank = if direction == :desc, do: " THEN 0 ELSE 1", else: " THEN 1 ELSE 0"
        ["CASE WHEN ", json_sql, " IS NULL", null_rank, " END asc, ", json_sql, dir_str]
      else
        [json_sql, dir_str]
      end

    {[], clause, []}
  end

  defp build_generic_advanced_join(selecto, join, config, fc, p, ctes) do
    case detect_advanced_join_pattern(config) do
      {:hierarchy, pattern} ->
        Hierarchy.build_hierarchy_join_with_cte(
          selecto,
          join,
          config,
          pattern,
          fc,
          p,
          ctes
        )

      :basic ->
        {fc ++ [basic_join_iodata(selecto, join, config)], p, ctes}
    end
  end

  defp build_generic_join(selecto, join, joins_config, fc, p, ctes) do
    config = joins_config[join]

    # Skip if join doesn't exist in config
    if config == nil do
      {fc, p, ctes}
    else
      if Map.get(config, :join_type) == :subquery do
        build_subquery_join(selecto, join, config, fc, p, ctes)
      else
        build_generic_advanced_join(selecto, join, config, fc, p, ctes)
      end
    end
  end

  defp build_basic_join(selecto, join, joins_config, acc) do
    case joins_config[join] do
      nil ->
        {:cont, acc}

      %{join_type: :subquery} ->
        {:halt, :generic}

      config ->
        if detect_advanced_join_pattern(config) == :basic do
          {:cont, [basic_join_iodata(selecto, join, config) | acc]}
        else
          {:halt, :generic}
        end
    end
  end

  defp preserved_association_policy(selecto, target_alias, config) do
    case Map.get(config, :portable_association) do
      %{} = association ->
        policy = Map.get(association, :where, Map.get(association, "where"))

        if is_map(policy) and map_size(policy) > 0 do
          conditions =
            Association.policy_conditions(
              selecto,
              target_alias,
              policy,
              join_relations(selecto, config).target
            )

          {Map.put(config, :portable_association, drop_policy(association)), conditions}
        else
          {config, []}
        end

      _ ->
        {config, []}
    end
  end

  defp preserved_carried_tenant(selecto, target_alias, field, config, policy) do
    case Association.carried_tenant(selecto, target_alias, field) do
      [] ->
        {config, policy}

      bound ->
        {config
         |> Map.delete(:carry_tenant_field)
         |> Map.update(:portable_association, nil, &drop_carried/1), policy ++ [bound]}
    end
  end

  defp outer_join_feature_absent?(config, adapter) do
    case JoinRules.outer_type(config) do
      nil ->
        false

      type ->
        feature = if type == :right, do: :right_join, else: :full_join
        not Selecto.AdapterSupport.supports_feature?(adapter, feature)
    end
  end

  defp remove_seen_ctes(set, key, seen) do
    case Map.fetch(set, key) do
      {:ok, lists} when is_list(lists) ->
        case Enum.reject(lists, &(&1 in seen)) do
          ^lists -> set
          kept -> Map.put(set, key, kept)
        end

      _absent ->
        set
    end
  end

  defp values_relation_row(selecto, fields, row, row_index) do
    columns =
      fields
      |> Enum.map(fn field ->
        {_, value} = Enum.find(row, fn {key, _} -> to_string(key) == to_string(field) end)
        marker = {:param, value}

        if row_index == 0,
          do: [marker, " AS ", quote_identifier(selecto, field)],
          else: marker
      end)

    ["SELECT ", Enum.intersperse(columns, ", ")]
  end

  defp selected_expression(item) do
    case item do
      {:field, expression, _alias} -> expression
      expression -> expression
    end
  end

  defp finalized_rollup_order(rollup_order_parts) do
    if rollup_order_parts == "", do: {"", []}, else: {rollup_order_parts, []}
  end

  defp limit_section(limit_value, offset_value, adapter, prefix) do
    case limit_value do
      nil ->
        if not is_nil(offset_value) and
             Selecto.AdapterSupport.adapter_name(adapter) == :sqlite,
           do: [prefix, "limit -1"],
           else: []

      value ->
        [prefix, "limit ", Integer.to_string(value)]
    end
  end

  defp benchmark_user_ctes(selecto) do
    case Map.get(selecto.set, :ctes) do
      nil -> []
      ctes when is_list(ctes) -> Enum.map(ctes, &convert_user_cte_spec(&1, selecto))
    end
  end

  defp standard_user_ctes(opts, selecto) do
    if Keyword.get(opts, :emit_user_ctes, true) do
      case Map.get(selecto.set, :ctes) do
        nil ->
          []

        ctes when is_list(ctes) ->
          Enum.map(ctes, &convert_user_cte_spec(&1, selecto))
      end
    else
      []
    end
  end

  defp standard_group_section(group_by_iodata, selecto) do
    if group_by_iodata in [[], [""]] do
      {"", []}
    else
      {group_by_sql, group_by_sql_params} =
        Params.finalize(group_by_iodata,
          adapter: Map.get(selecto, :adapter, Selecto.AdapterSupport.default_adapter())
        )

      {"\n        group by #{group_by_sql}\n      ", group_by_sql_params}
    end
  end

  defp adapter_window_extensions?(selecto),
    do:
      Map.get(selecto.set, :named_windows, []) != [] or
        Map.get(selecto.set, :qualify, []) != []

  defp adapter_rendered_grouping?(selecto, rollup?) do
    if rollup?,
      do: Selecto.AdapterSupport.callback_available?(selecto.adapter, :render_rollup, 2),
      else: Selecto.AdapterSupport.callback_available?(selecto.adapter, :render_grouping_sets, 2)
  end

  @doc false
  # What each column of the query's result selects, in order: the selected
  # columns, then the related lists (nil) and the window functions.
  @spec output_selectors(Selecto.t()) :: [term()]
  def output_selectors(%{set: set}) do
    set.selected ++
      Enum.map(Map.get(set, :subselected, []), fn _list -> nil end) ++
      Map.get(set, :window_functions, [])
  end

  defp select_with_window_iodata(window_iodata, select_iodata) do
    case {window_iodata, select_iodata} do
      {[], _} -> select_iodata
      {_, []} -> window_iodata
      _ -> [select_iodata, ", ", window_iodata]
    end
  end

  defp pagination_order_iodata(
         has_order_by?,
         order_by_iodata,
         requires_order_for_pagination?,
         selecto
       ) do
    cond do
      has_order_by? ->
        ["\n        order by ", order_by_iodata, "\n      "]

      requires_order_for_pagination? and
          (not is_nil(Map.get(selecto.set, :limit)) or
             not is_nil(Map.get(selecto.set, :offset))) ->
        ["\n        order by (select 1)\n      "]

      true ->
        []
    end
  end

  defp render_rollup_total(selecto, opts) do
    case RollupTotal.render(selecto, opts) do
      :native -> build_standard_query_iodata_with_joins(selecto, opts)
      rendered -> rendered
    end
  end

  defp finalize_benchmark_rollup_order(selecto, order_by_iodata, adapter) do
    if all_positions?(selecto.set.order_by),
      do: Params.finalize(order_by_iodata, adapter: adapter),
      else: selecto |> rollup_position_orders() |> finalized_rollup_order()
  end

  defp unnest_field_iodata(field, selecto) do
    case field do
      f when is_binary(f) ->
        # Simple field reference - use adapter-aware quoting
        {
          [
            force_quote_identifier(selecto, "selecto_root"),
            ".",
            force_quote_identifier(selecto, field)
          ],
          []
        }

      {:array, _} = array_expr ->
        # Array construction expression
        {expression, _joins, params} =
          Select.prep_selector(selecto, array_expr)

        {expression, params}
    end
  end
end
