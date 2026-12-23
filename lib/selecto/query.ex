defmodule Selecto.Query do
  @moduledoc """
  Core query building operations for Selecto.

  This module contains the basic query building functions like select, filter,
  order_by, group_by, limit, and offset.
  """

  alias Selecto.PathAliases.Names
  alias Selecto.SQL.Formatter

  @doc """
  Append fields in order, preserving duplicates and aliases. Empty input is a no-op.

  For macro-free query composition, prefer importing `Selecto.Expr` and passing
  string field paths plus runtime helper constructors.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.Query.select(["name", "email", as(count(), "total")])
      |> Selecto.Query.select(avg("price"))
  """
  @spec select(Selecto.Types.t(), [Selecto.Types.selector()]) :: Selecto.Types.t()
  def select(selecto, fields) when is_list(fields) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :select)
    normalized_fields = Names.selectors(selecto, Selecto.Expr.normalize(fields))
    Selecto.QueryValidator.validate_selectors!(selecto, normalized_fields)
    :ok = Selecto.Tenant.Nested.ensure_connection!(selecto, normalized_fields)
    set = selecto.set

    selected =
      case set.selected do
        [] -> normalized_fields
        existing -> existing ++ normalized_fields
      end

    %{selecto | set: %{set | selected: selected}}
  end

  @spec select(Selecto.Types.t(), Selecto.Types.selector()) :: Selecto.Types.t()
  def select(selecto, field) do
    select(selecto, [field])
  end

  @doc """
  Replace caller selections. Empty input restores the configured initial selection.
  Required filters, host scope and trusted tenant bindings are unaffected.
  """
  @spec replace_select(Selecto.Types.t(), [Selecto.Types.selector()] | Selecto.Types.selector()) ::
          Selecto.Types.t()
  def replace_select(selecto, []), do: clear_select(selecto)

  def replace_select(selecto, fields) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :select)
    select(put_in(selecto.set.selected, []), fields)
  end

  @doc "Restore the configured initial selection, without changing read authority."
  @spec clear_select(Selecto.Types.t()) :: Selecto.Types.t()
  def clear_select(selecto) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :select)
    put_in(selecto.set.selected, Map.get(Selecto.domain(selecto), :required_selected, []))
  end

  @doc """
  AND caller filters in call order. Empty input is a no-op; OR is explicit.

  For macro-free query composition, prefer importing `Selecto.Expr` and using
  runtime filter constructors like `eq/2`, `gte/2`, and `compact_and/1`.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.Query.filter(eq("active", true))
      |> Selecto.Query.filter(compact_and([gte("age", 18), not_null("email")]))
  """
  @spec filter(Selecto.Types.t(), [Selecto.Types.filter()]) :: Selecto.Types.t()
  def filter(selecto, []) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :filter)
    selecto
  end

  def filter(selecto, [op | _] = filter)
      when op in ~w(exists and or not eq ne neq gt gte lt lte is_null not_null in between),
      do: filter(selecto, [Selecto.Domain.Contract.ComputedPredicates.to_filter(filter)])

  def filter(selecto, filters) when is_list(filters) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :filter)

    normalized_filters =
      Names.filters(selecto, Enum.map(filters, &Selecto.Expr.normalize_filter/1))

    Selecto.QueryValidator.validate_filters!(selecto, normalized_filters)

    required_filters = required_filters(selecto)
    set = selecto.set

    # A retargeted query is rooted at its target, so its filters resolve and
    # apply there; its context filters live on the origin query.
    updated_set =
      if required_filters == [] do
        filtered =
          case set.filtered do
            [] -> normalized_filters
            existing -> existing ++ normalized_filters
          end

        Map.put(%{set | filtered: filtered}, :required_filters, [])
      else
        set
        |> Map.put(
          :filtered,
          Enum.reject(set.filtered, &(&1 in required_filters)) ++
            normalized_filters ++ required_filters
        )
        |> Map.put(:required_filters, required_filters)
      end

    # Checked against the filtered query: the same filters may hold its tenant.
    selecto = %{selecto | set: updated_set}
    :ok = Selecto.Tenant.Nested.ensure!(selecto, normalized_filters)
    selecto
  end

  @spec filter(Selecto.Types.t(), Selecto.Types.filter()) :: Selecto.Types.t()
  def filter(selecto, filter) do
    filter(selecto, [filter])
  end

  @doc """
  Replace regular caller filters on the current query root. On a retargeted
  query this is its target; origin context is retained. Required predicates,
  host-recorded filters and trusted tenant scope cannot be replaced.
  """
  @spec replace_filter(Selecto.Types.t(), [Selecto.Types.filter()] | Selecto.Types.filter()) ::
          Selecto.Types.t()
  def replace_filter(selecto, filters), do: selecto |> clear_filter() |> filter(filters)

  @doc "Clear regular caller filters while retaining required and host authority."
  @spec clear_filter(Selecto.Types.t()) :: Selecto.Types.t()
  def clear_filter(selecto) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :filter)

    authority =
      uniq_filters(
        required_filters(selecto) ++ List.wrap(Map.get(selecto.set, :host_filtered, []))
      )

    put_in(selecto.set.filtered, authority)
  end

  @doc """
  Append filters to the retarget context.

  On a retargeted query the filters apply to the origin query, whose filters
  decide which target rows are reached. On any other query they are ordinary
  root filters.
  """
  @spec pre_retarget_filter(Selecto.Types.t(), [Selecto.Types.filter()]) :: Selecto.Types.t()
  def pre_retarget_filter(selecto, filters) when is_list(filters) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :pre_retarget_filter)

    case Selecto.Retarget.get_retarget_config(selecto) do
      %{origin: origin} = state ->
        put_in(selecto.set[:retarget_state], %{
          state
          | origin: pre_retarget_filter(origin, filters)
        })

      nil ->
        root_filter(selecto, filters)
    end
  end

  @spec pre_retarget_filter(Selecto.Types.t(), Selecto.Types.filter()) :: Selecto.Types.t()
  def pre_retarget_filter(selecto, filter) do
    pre_retarget_filter(selecto, [filter])
  end

  defp root_filter(selecto, filters), do: filter(selecto, filters)

  @doc """
  Append filters to the target of a retargeted query.

  This is `filter/2` on a retargeted query. A query that has not been
  retargeted has no target to filter, so it is refused.
  """
  @spec post_retarget_filter(Selecto.Types.t(), [Selecto.Types.filter()]) :: Selecto.Types.t()
  def post_retarget_filter(selecto, filters) when is_list(filters) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :post_retarget_filter)

    unless Selecto.Retarget.has_retarget?(selecto) do
      raise ArgumentError, "post_retarget_filter requires a retargeted query; retarget first"
    end

    filter(selecto, filters)
  end

  @spec post_retarget_filter(Selecto.Types.t(), Selecto.Types.filter()) :: Selecto.Types.t()
  def post_retarget_filter(selecto, filter) do
    post_retarget_filter(selecto, [filter])
  end

  @doc """
  Return the root filters: on a retargeted query, the context filters of its
  origin query; otherwise `set.filtered`.
  """
  @spec pre_retarget_filters(Selecto.Types.t()) :: [Selecto.Types.filter()]
  def pre_retarget_filters(selecto) do
    case Selecto.Retarget.get_retarget_config(selecto) do
      %{origin: origin} -> Map.get(origin.set, :filtered, [])
      nil -> Map.get(selecto.set, :filtered, [])
    end
  end

  @doc """
  Return the filters applied to the target of a retargeted query, or `[]`
  for a query that has not been retargeted.
  """
  @spec post_retarget_filters(Selecto.Types.t()) :: [Selecto.Types.filter()]
  def post_retarget_filters(selecto) do
    if Selecto.Retarget.has_retarget?(selecto),
      do: Map.get(selecto.set, :filtered, []),
      else: []
  end

  @doc """
  Return required filters currently attached to the query.

  This includes domain-level required filters and query-level required filters
  added at runtime.
  """
  @spec required_filters(Selecto.Types.t()) :: [Selecto.Types.filter()]
  def required_filters(selecto) do
    domain_required = Map.get(Selecto.domain(selecto), :required_filters, [])
    set_required = Map.get(Map.get(selecto, :set, %{}), :required_filters, [])

    case {domain_required, set_required} do
      {[], []} -> []
      _ -> uniq_filters(domain_required ++ set_required)
    end
  end

  @doc """
  Return query filters across current buckets as a flat list.

  This is useful for integrations that need to copy filters between Selecto and
  other query/update builders.

  ## Options

  - `:include_post_retarget` - accepted for compatibility; a retargeted query
    keeps its target filters in `set.filtered`.
  - `:include_engine_tenant` - defaults to true. Trusted integrations inspecting
    separately authored host predicates may omit the implicit engine predicate;
    independently authored required filters remain present, while materialized
    engine predicates are omitted and the execution binding is unchanged.

  A retargeted query is refused: its filters describe the target rows, and
  its context restriction is not a filter list, so they cannot scope writes
  or be copied to another query.
  """
  @spec query_filters(Selecto.Types.t(), keyword()) :: [Selecto.Types.filter()]
  def query_filters(selecto, opts \\ []) do
    if Selecto.Retarget.has_retarget?(selecto) do
      raise ArgumentError,
            "query filters of a retargeted query do not include its retarget context"
    end

    include_post_retarget = Keyword.get(opts, :include_post_retarget, true)

    validate_tenant = Keyword.get(opts, :validate_tenant, true)

    if validate_tenant do
      Selecto.Tenant.ensure_scope!(selecto, opts)
    end

    set_filters =
      case Map.get(selecto, :set) do
        %{} = set -> Map.get(set, :filtered, [])
        _ -> []
      end

    post_retarget_filters =
      if include_post_retarget do
        case Map.get(selecto, :set) do
          %{} = set ->
            Map.get(set, :post_retarget_filters, [])

          _ ->
            []
        end
      else
        []
      end

    required = required_filters(selecto)

    required =
      if Keyword.get(opts, :include_engine_tenant, true),
        do: required,
        else:
          Enum.reject(required, fn filter ->
            filter in Map.get(selecto.set, :engine_tenant_filters, [])
          end)

    # The trusted engine tenant is bound onto every read and so onto every
    # query-scoped write built from these filters.
    [
      required,
      if(Keyword.get(opts, :include_engine_tenant, true),
        do: Selecto.Tenant.engine_filters(selecto),
        else: []
      ),
      set_filters,
      post_retarget_filters
    ]
    |> Enum.flat_map(fn
      filters when is_list(filters) -> filters
      _ -> []
    end)
    |> uniq_filters()
  end

  defp uniq_filters(filters) do
    Enum.reduce(filters, [], fn filter, acc ->
      if filter in acc do
        acc
      else
        acc ++ [filter]
      end
    end)
  end

  @doc """
  Add to the Order By clause.

  A bare name that is not a field may name the alias of exactly one selected
  output, such as `as(count(), "total")` or the `:as` of
  `Selecto.text_search_rank/3`; the ordering then uses that selected
  expression. A field of the same name always wins.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.Query.order_by([asc("created_at"), desc("name")])

      selecto
      |> Selecto.text_search_rank(["search_document"], query: "lathe", as: "score")
      |> Selecto.Query.order_by(desc("score"))
  """
  @spec order_by(Selecto.Types.t(), [Selecto.Types.order_spec()]) :: Selecto.Types.t()
  def order_by(selecto, orders) when is_list(orders) do
    normalized_orders =
      selecto
      |> Names.selectors(Selecto.Expr.normalize(orders))
      |> Enum.map(&validated_order!(selecto, &1))

    :ok = Selecto.Tenant.Nested.ensure_connection!(selecto, normalized_orders)
    set = selecto.set

    order_by =
      case set.order_by do
        [] -> normalized_orders
        existing -> existing ++ normalized_orders
      end

    %{selecto | set: %{set | order_by: order_by}}
  end

  @spec order_by(Selecto.Types.t(), Selecto.Types.order_spec()) :: Selecto.Types.t()
  def order_by(selecto, orders) do
    normalized_order =
      validated_order!(selecto, Names.selectors(selecto, Selecto.Expr.normalize(orders)))

    :ok = Selecto.Tenant.Nested.ensure_connection!(selecto, normalized_order)
    set = selecto.set

    order_by =
      case set.order_by do
        [] -> [normalized_order]
        existing -> existing ++ [normalized_order]
      end

    %{selecto | set: %{set | order_by: order_by}}
  end

  @order_directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  # A name that fails as a field falls back to the alias of one selected
  # output. The ordering keeps the selected expression itself, never the alias
  # text, so the SQL cannot resolve the name against a same-named table column.
  # That expression was admitted when it was selected (some, such as a
  # dialect-rendered text-search rank, carry bound values that field
  # validation would misread), so only the policy check runs on it again.
  # Policy refusals raise PolicyViolation and are never retried as an alias.
  defp validated_order!(selecto, order) do
    Selecto.QueryValidator.validate_order_specs!(selecto, order)
    order
  rescue
    error in ArgumentError ->
      case output_alias_order(selecto, order) do
        {:ok, resolved} ->
          Selecto.Policy.ensure_query_term_allowed!(selecto, resolved, [:order_by])
          resolved

        :error ->
          reraise error, __STACKTRACE__
      end
  end

  defp output_alias_order(selecto, {target, dir}) when dir in @order_directions do
    with {:ok, selected} <- selected_output(selecto, target), do: {:ok, {selected, dir}}
  end

  defp output_alias_order(selecto, {dir, target}) when dir in @order_directions do
    with {:ok, selected} <- selected_output(selecto, target), do: {:ok, {dir, selected}}
  end

  defp output_alias_order(selecto, target), do: selected_output(selecto, target)

  defp selected_output(selecto, name)
       when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) do
    name = to_string(name)

    selecto.set
    |> Map.get(:selected, [])
    |> Enum.filter(&(output_alias(&1) == name))
    |> case do
      [selected] -> {:ok, selected}
      _none_or_ambiguous -> :error
    end
  end

  defp selected_output(_selecto, _target), do: :error

  defp output_alias({:field, _selector, as}) when is_binary(as) or is_atom(as), do: to_string(as)
  defp output_alias({:as, _selector, as}) when is_binary(as) or is_atom(as), do: to_string(as)

  defp output_alias({:func, _name, _args, opts}) when is_list(opts) do
    case Keyword.get(opts, :as) do
      nil -> nil
      as -> to_string(as)
    end
  end

  defp output_alias(_selected), do: nil

  @doc """
  Add to the Group By clause.

  ## Examples

      import Selecto.Expr

      selecto
      |> Selecto.Query.group_by(["category", "region"])
      |> Selecto.Query.group_by(rollup(["status"]))

      # CUBE and GROUPING SETS must be the query's only grouping
      selecto |> Selecto.Query.group_by(cube(["region", "channel"]))
      selecto |> Selecto.Query.group_by(grouping_sets([["region"], ["channel"], []]))

  Raises `ArgumentError` for a malformed cube or grouping-set list (see
  `Selecto.GroupingSets`).
  """
  @spec group_by(Selecto.Types.t(), [Selecto.Types.field_name()]) :: Selecto.Types.t()
  def group_by(selecto, groups) when is_list(groups) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :group_by)
    normalized_groups = Names.selectors(selecto, Selecto.Expr.normalize(groups))
    :ok = Selecto.GroupingSets.validate_group_by!(selecto.set.group_by, normalized_groups)
    Selecto.QueryValidator.validate_group_specs!(selecto, normalized_groups)
    put_in(selecto.set.group_by, selecto.set.group_by ++ normalized_groups)
  end

  @spec group_by(Selecto.Types.t(), Selecto.Types.field_name()) :: Selecto.Types.t()
  def group_by(selecto, groups) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :group_by)
    normalized_group = Names.selectors(selecto, Selecto.Expr.normalize(groups))
    :ok = Selecto.GroupingSets.validate_group_by!(selecto.set.group_by, [normalized_group])
    Selecto.QueryValidator.validate_group_specs!(selecto, normalized_group)
    put_in(selecto.set.group_by, selecto.set.group_by ++ [normalized_group])
  end

  @doc """
  Limit the number of rows returned by the query.

  ## Examples

      # Limit to 10 rows
      selecto |> Selecto.Query.limit(10)

      # Limit with offset for pagination
      selecto |> Selecto.Query.limit(10) |> Selecto.Query.offset(20)
  """
  @spec limit(Selecto.Types.t(), non_neg_integer()) :: Selecto.Types.t()
  def limit(%{set: set} = selecto, limit_value)
      when is_integer(limit_value) and limit_value >= 0 do
    %{selecto | set: Map.put(set, :limit, limit_value)}
  end

  @doc """
  Set the offset for the query results.

  ## Examples

      # Skip first 20 rows
      selecto |> Selecto.Query.offset(20)

      # Pagination: page 3 with 10 items per page
      selecto |> Selecto.Query.limit(10) |> Selecto.Query.offset(20)
  """
  @spec offset(Selecto.Types.t(), non_neg_integer()) :: Selecto.Types.t()
  def offset(%{set: set} = selecto, offset_value)
      when is_integer(offset_value) and offset_value >= 0 do
    %{selecto | set: Map.put(set, :offset, offset_value)}
  end

  @doc """
  Remove root LIMIT and OFFSET while retaining the query's authorization,
  filters, selections, and ordering.

  This is intended for a separately executed exact count of the same filtered
  membership. It does not remove per-parent collection limits or mutate the
  original query.
  """
  @spec unpaginate(Selecto.Types.t()) :: Selecto.Types.t()
  def unpaginate(selecto) do
    %{selecto | set: Map.drop(selecto.set, [:limit, :offset])}
  end

  @doc """
  Build a root-row count input from a detail query without weakening its filters.

  The returned query selects only the verified root field and removes selections
  that cannot affect root membership, including correlated subselects, ordering,
  and root pagination. Execute it with `Selecto.execute_count_with_metadata/2`.
  Grouped queries require their own count semantics and are rejected.
  """
  @spec root_count_query(Selecto.Types.t(), Selecto.Types.field_name()) :: Selecto.Types.t()
  def root_count_query(selecto, field) when is_binary(field) or is_atom(field) do
    root_membership_query(selecto, field, :filtered)
  end

  @doc """
  Keep one row per authorized root while discarding display projections.

  `:page` retains root ordering and pagination; `:filtered` removes both.
  The result can receive a correlated per-root projection before a database-side
  fold. Grouped queries cannot define this root membership and are rejected.
  """
  @spec root_membership_query(Selecto.Types.t(), Selecto.Types.field_name(), :page | :filtered) ::
          Selecto.Types.t()
  def root_membership_query(selecto, field, scope)
      when (is_binary(field) or is_atom(field)) and scope in [:page, :filtered] do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :select)

    if Map.get(selecto.set, :group_by, []) != [] do
      raise ArgumentError, "root count requires an ungrouped detail query"
    end

    selected = Names.selectors(selecto, Selecto.Expr.normalize([field]))
    Selecto.QueryValidator.validate_selectors!(selecto, selected)

    set =
      selecto.set
      |> Map.put(:selected, selected)
      |> Map.put(:subselected, [])

    set =
      if scope == :filtered do
        set |> Map.put(:order_by, []) |> Map.drop([:limit, :offset])
      else
        set
      end

    %{selecto | set: set}
  end

  @doc """
  Generate SQL without executing - useful for debugging and caching.

  ## Examples

      {sql, params} = Selecto.Query.to_sql(selecto)
      IO.puts(sql)

  ## Options

  - `:pretty` - format SQL for readability
  - `:highlight` - apply highlighting (`:ansi` or `:markdown`)
  - `:indent` - indentation string used by pretty formatter
  - `:validate_tenant` - enforce required tenant scope (defaults to `true`)
  """
  @spec to_sql(Selecto.Types.t(), keyword()) :: {String.t(), list()}
  def to_sql(selecto, opts \\ []) do
    # gen_sql/2 enforces the tenant scope unless `validate_tenant: false`.
    {query, _aliases, params} = Selecto.gen_sql(selecto, opts)

    query =
      if Keyword.get(opts, :pretty, false) do
        Formatter.format(query, opts)
      else
        query
      end

    query =
      case Keyword.get(opts, :highlight) do
        nil -> query
        false -> query
        style -> Formatter.highlight(query, style)
      end

    {query, params}
  end
end
