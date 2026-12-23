defmodule Selecto.Builder.Window do
  @moduledoc """
  Builds SQL for window functions.

  This module handles the generation of SQL for window functions including:
  - Ranking functions (ROW_NUMBER, RANK, DENSE_RANK)
  - Offset functions (LAG, LEAD, FIRST_VALUE, LAST_VALUE)  
  - Aggregate functions with OVER clause, `FILTER (WHERE ...)` and governed
    expression arguments
  - `IGNORE NULLS` / `RESPECT NULLS` on value and offset functions
  - Window frame specifications: `ROWS`, `RANGE`, `GROUPS` and `EXCLUDE`
  - Named windows (`OVER w`, `OVER (w ...)`, `WINDOW w AS (...)`)
  - `QUALIFY` predicates over window aliases
  """

  alias Selecto.AdapterSupport
  alias Selecto.Builder.FilterExpression
  alias Selecto.Builder.FunctionHeads
  alias Selecto.Builder.Instant
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.{Helpers, Select, Where}
  alias Selecto.Builder.Statistics
  alias Selecto.Builder.TimeText
  alias Selecto.Dialect.Window.FrameBoundary
  alias Selecto.Error
  alias Selecto.Window.{Frame, Named, Spec}

  @aggregate_functions FunctionHeads.window_aggregates()
  @bivariate_functions FunctionHeads.window_bivariates()

  @no_filter_clause [:mysql, :mariadb]
  @no_frame_extensions [:mysql, :mariadb]
  @no_offset_default [:mariadb]
  @no_null_treatment [:sqlite, :mysql, :mariadb]
  @native_qualify [:duckdb, :snowflake, :databricks, :bigquery, :clickhouse, :teradata]

  @doc """
  Build window function SQL for SELECT clause.

  Returns iodata for window functions that can be appended to the SELECT clause.
  """
  @spec build_window_functions(Selecto.Types.t()) :: {[String.t()], iolist(), [any()]}
  def build_window_functions(selecto) do
    window_functions = Map.get(selecto.set, :window_functions, [])

    case window_functions do
      [] ->
        {[], [], []}

      functions ->
        {joins, iodata, params} =
          functions
          |> Enum.map(&build_single_window_function(selecto, &1))
          |> Enum.reduce({[], [], []}, fn {j, i, p}, {acc_j, acc_i, acc_p} ->
            {acc_j ++ j, acc_i ++ [", ", i], acc_p ++ p}
          end)

        # Remove the leading comma from iodata
        final_iodata =
          case iodata do
            [", " | rest] -> rest
            other -> other
          end

        {joins, final_iodata, params}
    end
  end

  # Build SQL for a single window function
  defp build_single_window_function(selecto, %Spec{} = window_spec) do
    {iodata, joins, params} = expression(selecto, window_spec)

    named =
      if window_spec.alias,
        do: [iodata, " AS ", quote_alias(selecto, window_spec.alias)],
        else: iodata

    {joins, named, params}
  end

  @doc false
  # A window function without its alias, as an operand of another expression.
  @spec expression(Selecto.Types.t(), Spec.t()) :: {iodata(), list(), list()}
  def expression(selecto, %Spec{function: function, arguments: [field, offset, default]} = spec)
      when function in [:lag, :lead] and is_integer(offset) do
    if adapter_name(selecto) in @no_offset_default,
      do: defaulted_offset(selecto, spec, Instant.like(selecto, field, default)),
      else: windowed(selecto, spec)
  end

  def expression(selecto, %Spec{} = spec), do: windowed(selecto, spec)

  # MariaDB's LAG and LEAD take no default. It stands for a row that is not there, never
  # for a NULL that is stored in one, so a second window asks for the row itself.
  defp defaulted_offset(selecto, %Spec{arguments: [field, offset, _default]} = spec, default) do
    {row, _joins, row_params} = windowed(selecto, %{spec | arguments: [1, offset]})
    {value, joins, params} = windowed(selecto, %{spec | arguments: [field, offset]})

    {["CASE WHEN ", row, " IS NULL THEN ", {:param, default}, " ELSE ", value, " END"], joins,
     row_params ++ [default] ++ params}
  end

  defp windowed(selecto, window_spec) do
    {function_iodata, function_joins, function_params} = build_function_call(selecto, window_spec)
    {over_iodata, over_joins, over_params} = build_over(selecto, window_spec)

    null_part =
      if adapter_name(selecto) == :duckdb, do: [], else: null_treatment_sql(window_spec)

    {_arguments, wrap} =
      window_extreme(
        selecto,
        window_spec.function,
        get_first_argument(window_spec.arguments),
        []
      )

    iodata = wrap.([function_iodata, null_part, " OVER ", over_iodata])

    # The joins the fields' selectors need, and any a related field names
    joins =
      Enum.uniq(function_joins ++ over_joins ++ extract_required_joins(selecto, window_spec))

    {iodata, joins, function_params ++ over_params}
  end

  # Build the function call part (e.g., "ROW_NUMBER()", "SUM(sales_amount)")
  defp build_function_call(selecto, %Spec{} = spec) do
    ensure_null_treatment_supported!(selecto, spec)

    {iodata, joins, params} = build_plain_function_call(selecto, spec)

    # DuckDB writes the null treatment inside the call: first_value(x IGNORE NULLS).
    iodata =
      case {adapter_name(selecto), spec.null_treatment} do
        {:duckdb, treatment} when not is_nil(treatment) ->
          inject_before_close(iodata, null_treatment_sql(spec))

        _ ->
          iodata
      end

    {iodata, joins, params}
  end

  defp build_plain_function_call(selecto, %Spec{function: function, arguments: arguments} = spec) do
    case function do
      # Ranking functions - no arguments
      func when func in [:row_number, :rank, :dense_rank, :percent_rank] ->
        {[String.upcase(to_string(func)), "()"], [], []}

      # NTILE function - takes bucket count
      :ntile ->
        bucket_count = get_ntile_bucket_count(arguments)
        {["NTILE(", {:param, bucket_count}, ")"], [], [bucket_count]}

      # Cumulative distribution
      :cume_dist ->
        {["CUME_DIST()"], [], []}

      # Offset functions - field and optional offset
      func when func in [:lag, :lead] ->
        build_offset_function(selecto, func, arguments)

      # Value functions - field argument
      func when func in [:first_value, :last_value, :nth_value] ->
        build_value_function(selecto, func, arguments)

      # Bivariate aggregates - (y, x)
      func when func in @bivariate_functions ->
        build_bivariate_function(selecto, func, arguments, spec.filter)

      # Aggregate functions - field or expression argument
      func when func in @aggregate_functions ->
        build_aggregate_function(selecto, func, arguments, spec.filter)

      other ->
        raise ArgumentError, "unsupported window function: #{inspect(other)}"
    end
  end

  # The call's closing parenthesis is the last element of every call iodata
  # this builder writes.
  defp inject_before_close(iodata, insert) do
    case List.last(iodata) do
      ")" -> List.replace_at(iodata, -1, [insert, ")"])
      _ -> [iodata, insert]
    end
  end

  defp null_treatment_sql(%Spec{null_treatment: :ignore}), do: " IGNORE NULLS"
  defp null_treatment_sql(%Spec{null_treatment: :respect}), do: " RESPECT NULLS"
  defp null_treatment_sql(_spec), do: []

  defp ensure_null_treatment_supported!(selecto, %Spec{null_treatment: treatment})
       when not is_nil(treatment) do
    adapter = adapter_name(selecto)

    if adapter in @no_null_treatment,
      do:
        unsupported!("#{adapter} does not support IGNORE NULLS / RESPECT NULLS", :null_treatment)

    :ok
  end

  defp ensure_null_treatment_supported!(_selecto, _spec), do: :ok

  # Build NTILE function - get bucket count from arguments
  # Default to quartiles
  defp get_ntile_bucket_count(nil), do: 4
  defp get_ntile_bucket_count([]), do: 4
  defp get_ntile_bucket_count([count | _]) when is_integer(count), do: count
  defp get_ntile_bucket_count(_), do: 4

  # Build offset functions (LAG, LEAD)
  defp build_offset_function(selecto, function, arguments) do
    {field, offset, default} = parse_offset_arguments(arguments)
    {resolved_field, joins, params} = resolve_field_reference(selecto, field)

    func_name = String.upcase(to_string(function))

    case {offset, default} do
      {1, :no_default} ->
        {[func_name, "(", resolved_field, ")"], joins, params}

      {offset, :no_default} when is_integer(offset) ->
        {[func_name, "(", resolved_field, ", ", {:param, offset}, ")"], joins, params ++ [offset]}

      {offset, default_val} when is_integer(offset) ->
        default_val = Instant.like(selecto, field, default_val)

        {[
           func_name,
           "(",
           resolved_field,
           ", ",
           {:param, offset},
           ", ",
           {:param, default_val},
           ")"
         ], joins, params ++ [offset, default_val]}
    end
  end

  # Parse arguments for LAG/LEAD functions
  defp parse_offset_arguments([field]), do: {field, 1, :no_default}

  defp parse_offset_arguments([field, offset]) when is_integer(offset),
    do: {field, offset, :no_default}

  defp parse_offset_arguments([field, offset, default]) when is_integer(offset),
    do: {field, offset, default}

  defp parse_offset_arguments([field | _]), do: {field, 1, :no_default}
  defp parse_offset_arguments(_), do: {nil, 1, :no_default}

  # Build value functions (FIRST_VALUE, LAST_VALUE, NTH_VALUE)
  defp build_value_function(selecto, function, arguments) do
    case function do
      :nth_value ->
        validate_nth_value_support!(selecto)

        # NTH_VALUE takes field and position
        case arguments do
          [field, n] when is_integer(n) ->
            {resolved_field, joins, params} = resolve_field_reference(selecto, field)
            {["NTH_VALUE(", resolved_field, ", ", {:param, n}, ")"], joins, params ++ [n]}

          _ ->
            raise ArgumentError, "NTH_VALUE requires field and position arguments"
        end

      func ->
        # FIRST_VALUE and LAST_VALUE take only field
        field = get_first_argument(arguments)
        {resolved_field, joins, params} = resolve_field_reference(selecto, field)
        func_name = String.upcase(to_string(func))
        {[func_name, "(", resolved_field, ")"], joins, params}
    end
  end

  # Build aggregate functions with OVER
  defp build_aggregate_function(selecto, function, arguments, filter) do
    field = get_first_argument(arguments)

    case {function, field} do
      {:count, star} when star in ["*", :*] ->
        filtered_call(selecto, "COUNT", :star, [], filter)

      {:count, nil} ->
        filtered_call(selecto, "COUNT", :star, [], filter)

      {func, field} when not is_nil(field) ->
        {resolved_field, joins, params} = resolve_field_reference(selecto, field)
        func_name = aggregate_function_name(selecto, func)

        {arguments, _wrap} = window_extreme(selecto, func, field, resolved_field)

        {sql, filter_joins, filter_params} =
          filtered_call(selecto, func_name, arguments, joins, filter)

        {sql, filter_joins, params ++ filter_params}
    end
  end

  # MIN and MAX of times that are kept as text; `wrap` goes around the window.
  defp window_extreme(selecto, function, field, sql) do
    if function in [:min, :max] and is_map(selecto.config) and map_size(selecto.config) > 0,
      do: TimeText.extreme(selecto, function, [field], [sql]),
      else: {[sql], &Function.identity/1}
  end

  defp build_bivariate_function(selecto, function, arguments, filter) do
    case List.wrap(arguments) do
      [y, x | _] ->
        {y_sql, y_joins, y_params} = resolve_field_reference(selecto, y)
        {x_sql, x_joins, x_params} = resolve_field_reference(selecto, x)
        name = function |> Atom.to_string() |> String.upcase()

        {sql, joins, filter_params} =
          filtered_call(selecto, name, [y_sql, x_sql], y_joins ++ x_joins, filter)

        {sql, joins, y_params ++ x_params ++ filter_params}

      _ ->
        raise ArgumentError, "#{function} window function requires two arguments (y, x)"
    end
  end

  # `FUNC(args) FILTER (WHERE ...)`. MySQL and MariaDB have no FILTER clause:
  # the filter moves into the arguments as CASE WHEN ... THEN arg END, which
  # every aggregate ignores as NULL when the filter does not hold.
  defp filtered_call(_selecto, name, :star, joins, nil), do: {[name, "(*)"], joins, []}

  defp filtered_call(_selecto, name, args, joins, nil),
    do: {[name, "(", Enum.intersperse(args, ", "), ")"], joins, []}

  defp filtered_call(selecto, name, args, joins, filter) do
    {filter_joins, filter_sql, filter_params} = Where.build(selecto, {:and, List.wrap(filter)})
    joins = joins ++ List.wrap(filter_joins)

    if adapter_name(selecto) in @no_filter_clause do
      args = if args == :star, do: ["1"], else: args
      cased = Enum.map(args, &["CASE WHEN ", filter_sql, " THEN ", &1, " END"])
      params = List.duplicate(filter_params, length(cased)) |> List.flatten()
      {[name, "(", Enum.intersperse(cased, ", "), ")"], joins, params}
    else
      call =
        if args == :star,
          do: [name, "(*)"],
          else: [name, "(", Enum.intersperse(args, ", "), ")"]

      {[call, " FILTER (WHERE ", filter_sql, ")"], joins, filter_params}
    end
  end

  # Get first argument from arguments list
  defp get_first_argument(nil), do: nil
  defp get_first_argument([]), do: nil
  defp get_first_argument([first | _]), do: first

  # `OVER w` for a bare named window; otherwise `OVER ([w] PARTITION BY ...
  # ORDER BY ... frame)`.
  defp build_over(selecto, %Spec{window: name} = spec) when is_binary(name) do
    named = named_windows(selecto)
    base = Map.get(named, name) || unknown_window!(name)

    if is_nil(spec.order_by) and is_nil(spec.frame) do
      {quote_alias(selecto, name), [], []}
    else
      check_copy!(named, name, base, spec.order_by, spec.frame, "window function")
      {clauses, joins, params} = build_over_clause(selecto, spec)
      {["(", quote_alias(selecto, name), " ", clauses, ")"], joins, params}
    end
  end

  defp build_over(selecto, %Spec{} = spec) do
    {clauses, joins, params} = build_over_clause(selecto, spec)
    {["(", clauses, ")"], joins, params}
  end

  # SQL copies a base window's PARTITION BY and ORDER BY: the copy may add an
  # ORDER BY only when the base has none, and the base may carry no frame.
  defp check_copy!(named, name, base, order_by, frame, what) do
    base_orders? = not is_nil(base.order_by) or inherited?(named, base, :order_by)

    if not is_nil(base.frame) or inherited?(named, base, :frame),
      do:
        raise(
          ArgumentError,
          "a #{what} cannot extend named window #{inspect(name)}, which has a frame; refer to it with over: #{inspect(name)}"
        )

    if order_by && base_orders?,
      do:
        raise(
          ArgumentError,
          "a #{what} cannot set order_by on named window #{inspect(name)}, which already orders"
        )

    if frame && frame.type == :groups && is_nil(order_by) && not base_orders?,
      do: raise(ArgumentError, "a GROUPS frame requires an order_by")

    :ok
  end

  defp inherited?(_named, %Named{window: nil}, _key), do: false

  defp inherited?(named, %Named{window: parent}, key) do
    case Map.get(named, parent) do
      nil -> false
      %Named{} = base -> not is_nil(Map.get(base, key)) or inherited?(named, base, key)
    end
  end

  defp named_windows(selecto) do
    selecto.set
    |> Map.get(:named_windows, [])
    |> Map.new(&{&1.name, &1})
  end

  @spec unknown_window!(String.t()) :: no_return()
  defp unknown_window!(name) do
    error =
      Error.validation_error("Unknown named window", %{
        window: name,
        expected: "a window defined with Selecto.window/3"
      })

    raise Error.normalize(error)
  end

  @doc """
  Build the `WINDOW name AS (...)` clause for the query's named windows.

  Returns `{joins, iodata, params}`; the iodata is empty when no window is named.
  """
  @spec build_window_clause(Selecto.Types.t()) :: {list(), iodata(), list()}
  def build_window_clause(selecto) do
    case Map.get(selecto.set, :named_windows, []) do
      [] ->
        {[], [], []}

      windows ->
        named = Map.new(windows, &{&1.name, &1})

        {defs, joins, params} =
          Enum.reduce(windows, {[], [], []}, fn %Named{} = window, {defs, joins, params} ->
            {sql, j, p} = build_named_definition(selecto, named, window)
            {[sql | defs], joins ++ j, params ++ p}
          end)

        {Enum.uniq(joins), ["WINDOW ", defs |> Enum.reverse() |> Enum.intersperse(", ")], params}
    end
  end

  defp build_named_definition(selecto, named, %Named{} = window) do
    spec = %Spec{
      partition_by: window.partition_by,
      order_by: window.order_by,
      frame: window.frame
    }

    {clauses, joins, params} = build_over_clause(selecto, spec)

    body =
      case window.window do
        nil ->
          clauses

        base_name ->
          base = Map.fetch!(named, base_name)
          check_copy!(named, base_name, base, window.order_by, window.frame, "named window")

          if is_empty_iodata(clauses),
            do: [quote_alias(selecto, base_name)],
            else: [quote_alias(selecto, base_name), " ", clauses]
      end

    field_joins = extract_required_joins(selecto, spec)

    {[quote_alias(selecto, window.name), " AS (", body, ")"], Enum.uniq(joins ++ field_joins),
     params}
  end

  @doc "True when the query filters on window results (`Selecto.qualify/2`)."
  @spec qualify?(Selecto.Types.t()) :: boolean()
  def qualify?(selecto), do: Map.get(selecto.set, :qualify, []) != []

  @doc "True when the adapter writes `QUALIFY` natively."
  @spec native_qualify?(Selecto.Types.t()) :: boolean()
  def native_qualify?(selecto) do
    adapter_name(selecto) in @native_qualify or
      AdapterSupport.supports_feature?(Map.get(selecto, :adapter), :qualify)
  end

  @doc """
  Build the predicate of the query's `QUALIFY` filters, over window aliases.

  The predicate names each window by its quoted alias, which both a native
  `QUALIFY` and the derived table that emulates it can read.
  """
  @spec build_qualify_predicate(Selecto.Types.t()) :: iodata()
  def build_qualify_predicate(selecto) do
    aliases =
      selecto.set
      |> Map.get(:window_functions, [])
      |> Enum.map(& &1.alias)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)

    selecto.set
    |> Map.get(:qualify, [])
    |> Enum.map(&qualify_term(selecto, aliases, &1))
    |> Enum.intersperse(" AND ")
  end

  defp qualify_term(selecto, aliases, {:and, filters}),
    do: [
      "(",
      filters |> Enum.map(&qualify_term(selecto, aliases, &1)) |> Enum.intersperse(" AND "),
      ")"
    ]

  defp qualify_term(selecto, aliases, {:or, filters}),
    do: [
      "(",
      filters |> Enum.map(&qualify_term(selecto, aliases, &1)) |> Enum.intersperse(" OR "),
      ")"
    ]

  defp qualify_term(selecto, aliases, {:not, filter}),
    do: ["NOT (", qualify_term(selecto, aliases, filter), ")"]

  defp qualify_term(selecto, aliases, {name, condition}) do
    name = to_string(name)

    unless name in aliases do
      error =
        Error.validation_error("QUALIFY names no window function alias", %{
          alias: name,
          available: aliases
        })

      raise Error.normalize(error)
    end

    ref = quote_alias(selecto, name)
    window = Enum.find(selecto.set.window_functions, &(to_string(&1.alias) == name))
    param = &FilterExpression.operand(selecto, nil, Instant.like(selecto, window, &1))

    case condition do
      nil ->
        [ref, " IS NULL"]

      :null ->
        [ref, " IS NULL"]

      :not_null ->
        [ref, " IS NOT NULL"]

      {:between, low, high} ->
        ["(", ref, " BETWEEN ", param.(low), " AND ", param.(high), ")"]

      {:in, values} ->
        in_list(ref, values, param)

      values when is_list(values) ->
        in_list(ref, values, param)

      {op, value} ->
        comparison(ref, Selecto.Window.qualify_op!(op), value, param)

      value ->
        [ref, " = ", param.(value)]
    end
  end

  defp in_list(ref, values, param),
    do: [ref, " IN (", values |> Enum.map(param) |> Enum.intersperse(", "), ")"]

  defp comparison(ref, op, nil, _param) when op in [:=, :==], do: [ref, " IS NULL"]
  defp comparison(ref, op, nil, _param) when op in [:!=, :<>], do: [ref, " IS NOT NULL"]
  defp comparison(ref, op, value, param) when op in [:=, :==], do: [ref, " = ", param.(value)]
  defp comparison(ref, op, value, param) when op in [:!=, :<>], do: [ref, " <> ", param.(value)]
  defp comparison(ref, op, value, param), do: [ref, " ", Atom.to_string(op), " ", param.(value)]

  @doc false
  # The outer ORDER BY of an emulated QUALIFY: each ordering is a window alias
  # (by name) or a selected column (by position) of the derived table.
  @spec qualify_outer_order(Selecto.Types.t()) :: iodata()
  def qualify_outer_order(selecto) do
    selected = List.wrap(Map.get(selecto.set, :selected))

    window_aliases =
      selecto.set
      |> Map.get(:window_functions, [])
      |> Enum.map(& &1.alias)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)

    selecto.set
    |> Map.get(:order_by, [])
    |> Enum.map(fn spec ->
      {term, dir} = order_term(spec)
      [outer_order_key(selecto, selected, window_aliases, term), " ", order_dir_sql(dir)]
    end)
    |> Enum.intersperse(", ")
  end

  @order_dirs [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  defp order_term({dir, term}) when dir in @order_dirs, do: {term, dir}
  defp order_term({term, dir}) when dir in @order_dirs, do: {term, dir}
  defp order_term(term), do: {term, :asc_nulls_first}

  defp outer_order_key(_selecto, _selected, _aliases, {:literal_position, n}) when is_integer(n),
    do: Integer.to_string(n)

  defp outer_order_key(selecto, selected, aliases, term) do
    position =
      Enum.find_index(selected, fn
        ^term -> true
        {:field, ^term, _as} -> true
        _ -> false
      end)

    cond do
      is_integer(position) ->
        Integer.to_string(position + 1)

      (is_binary(term) or is_atom(term)) and to_string(term) in aliases ->
        quote_alias(selecto, to_string(term))

      true ->
        error =
          Error.validation_error(
            "With QUALIFY on this adapter, order_by must name a selected column or a window alias",
            %{order_by: inspect(term), unsupported_feature: :qualify_order}
          )

        raise Error.normalize(error)
    end
  end

  defp order_dir_sql(:asc), do: "asc"
  defp order_dir_sql(:desc), do: "desc"
  defp order_dir_sql(:asc_nulls_first), do: "asc nulls first"
  defp order_dir_sql(:asc_nulls_last), do: "asc nulls last"
  defp order_dir_sql(:desc_nulls_first), do: "desc nulls first"
  defp order_dir_sql(:desc_nulls_last), do: "desc nulls last"

  # Build OVER clause
  defp build_over_clause(selecto, %Spec{
         partition_by: partition_by,
         order_by: order_by,
         frame: frame
       }) do
    {partition_iodata, partition_joins, partition_params} =
      build_partition_by(selecto, partition_by)

    {order_iodata, order_joins, order_params} = build_order_by(selecto, order_by)
    {frame_iodata, frame_params} = build_frame_clause(selecto, frame)

    # Combine clauses with appropriate spacing
    clauses =
      [partition_iodata, order_iodata, frame_iodata]
      |> Enum.reject(&is_empty_iodata/1)
      |> Enum.intersperse(" ")

    params = partition_params ++ order_params ++ frame_params

    {clauses, partition_joins ++ order_joins, params}
  end

  # Build PARTITION BY clause
  defp build_partition_by(_selecto, nil), do: {[], [], []}
  defp build_partition_by(_selecto, []), do: {[], [], []}

  defp build_partition_by(selecto, fields) do
    resolved = Enum.map(fields, &resolve_key(selecto, &1))
    resolved_fields = resolved |> Enum.map(&elem(&1, 0)) |> Enum.intersperse(", ")

    {["PARTITION BY ", resolved_fields], Enum.flat_map(resolved, &elem(&1, 1)),
     Enum.flat_map(resolved, &elem(&1, 2))}
  end

  # A field that the window sorts or divides its rows by.
  defp resolve_key(selecto, field) do
    {sql, joins, params} = resolve_field_reference(selecto, field)
    {if(params == [], do: time_key(selecto, field, sql), else: sql), joins, params}
  end

  defp time_key(selecto, field, sql) do
    if is_map(selecto.config) and map_size(selecto.config) > 0,
      do: TimeText.key(selecto, field, sql),
      else: sql
  end

  # Build ORDER BY clause for window
  defp build_order_by(_selecto, nil), do: {[], [], []}
  defp build_order_by(_selecto, []), do: {[], [], []}

  defp build_order_by(selecto, order_specs) do
    postgresql_nulls? =
      Selecto.AdapterSupport.supports_feature?(selecto.adapter, :postgresql_null_order)

    # Without NULLS FIRST and NULLS LAST, a CASE places the nulls.
    native =
      if Selecto.AdapterSQL.native_null_ordering?(selecto),
        do: @order_dirs,
        else: [:asc, :desc, "asc", "desc"]

    resolved =
      Enum.map(order_specs, fn {field, direction} ->
        {resolved_field, joins, params} = resolve_key(selecto, field)

        item =
          cond do
            AdapterSupport.adapter_name(selecto.adapter) == :sqlite ->
              null_placed_order(resolved_field, sqlite_order_direction(direction))

            postgresql_nulls? or direction not in native ->
              null_placed_order(resolved_field, direction)

            true ->
              [resolved_field, " ", native_direction(direction)]
          end

        {item, joins, params}
      end)

    order_items = resolved |> Enum.map(&elem(&1, 0)) |> Enum.intersperse(", ")

    {["ORDER BY ", order_items], Enum.flat_map(resolved, &elem(&1, 1)),
     Enum.flat_map(resolved, &elem(&1, 2))}
  end

  defp native_direction(direction),
    do: direction |> to_string() |> String.replace("_", " ") |> String.upcase()

  # The bounded SQLite lateral lowering passes these known string directions
  # through Window.Spec. Normalize only the SQLite path; other adapters retain
  # their existing ordering SQL and validation behavior.
  defp sqlite_order_direction("asc"), do: :asc
  defp sqlite_order_direction("desc"), do: :desc
  defp sqlite_order_direction("asc nulls first"), do: :asc_nulls_first
  defp sqlite_order_direction("asc nulls last"), do: :asc_nulls_last
  defp sqlite_order_direction("desc nulls first"), do: :desc_nulls_first
  defp sqlite_order_direction("desc nulls last"), do: :desc_nulls_last
  defp sqlite_order_direction(direction), do: direction

  # `:postgresql_null_order` adapters (MySQL, MariaDB) place NULLs as
  # PostgreSQL does inside window ORDER BY too; explicit placement wins.
  defp null_placed_order(field, direction) when direction in [:asc, :asc_nulls_last],
    do: ["CASE WHEN ", field, " IS NULL THEN 1 ELSE 0 END ASC, ", field, " ASC"]

  defp null_placed_order(field, direction) when direction in [:desc, :desc_nulls_first],
    do: ["CASE WHEN ", field, " IS NULL THEN 0 ELSE 1 END ASC, ", field, " DESC"]

  defp null_placed_order(field, :asc_nulls_first), do: [field, " ASC"]
  defp null_placed_order(field, :desc_nulls_last), do: [field, " DESC"]

  defp null_placed_order(_field, direction),
    do:
      raise(
        Selecto.Error.normalize(
          Selecto.Error.validation_error("Unsupported window ordering direction", %{
            direction: direction,
            unsupported_feature: :window_order
          })
        )
      )

  # Build window frame clause
  defp build_frame_clause(_selecto, nil), do: {[], []}

  defp build_frame_clause(selecto, %Frame{type: type, start: start_bound, end: end_bound} = frame) do
    exclude = Map.get(frame, :exclude)

    if (type == :groups or not is_nil(exclude)) and adapter_name(selecto) in @no_frame_extensions,
      do:
        unsupported!(
          "#{adapter_name(selecto)} does not support GROUPS frames or frame EXCLUDE",
          if(type == :groups, do: :window_groups_frame, else: :window_frame_exclude)
        )

    type_str = String.upcase(to_string(type))
    start_str = build_frame_boundary(selecto, start_bound)
    end_str = build_frame_boundary(selecto, end_bound)

    iodata = [type_str, " BETWEEN ", start_str, " AND ", end_str, exclusion_sql(exclude)]

    {iodata, []}
  end

  defp exclusion_sql(nil), do: []
  defp exclusion_sql(:current_row), do: " EXCLUDE CURRENT ROW"
  defp exclusion_sql(:group), do: " EXCLUDE GROUP"
  defp exclusion_sql(:ties), do: " EXCLUDE TIES"
  defp exclusion_sql(:no_others), do: " EXCLUDE NO OTHERS"

  # Build individual frame boundary
  defp build_frame_boundary(_selecto, :unbounded_preceding), do: "UNBOUNDED PRECEDING"
  defp build_frame_boundary(_selecto, :current_row), do: "CURRENT ROW"
  defp build_frame_boundary(_selecto, :unbounded_following), do: "UNBOUNDED FOLLOWING"

  defp build_frame_boundary(_selecto, {:preceding, n}) when is_integer(n) and n >= 0,
    do: "#{n} PRECEDING"

  defp build_frame_boundary(_selecto, {:following, n}) when is_integer(n) and n >= 0,
    do: "#{n} FOLLOWING"

  defp build_frame_boundary(selecto, {:interval, interval}),
    do: build_frame_boundary(selecto, {:interval, interval, :preceding})

  defp build_frame_boundary(selecto, {:preceding, {:interval, interval}}),
    do: build_frame_boundary(selecto, {:interval, interval, :preceding})

  defp build_frame_boundary(selecto, {:following, {:interval, interval}}),
    do: build_frame_boundary(selecto, {:interval, interval, :following})

  defp build_frame_boundary(selecto, {:interval, interval, direction})
       when direction in [:preceding, :following] do
    with {:ok, boundary} <- FrameBoundary.new(interval, direction),
         {:ok, sql} <-
           Selecto.DialectSupport.render_window_frame_boundary(
             selecto.adapter,
             boundary,
             selecto
           ) do
      sql
    else
      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        error =
          Error.validation_error("Invalid window frame interval", %{
            interval: interval,
            reason: reason,
            expected: "positive numeric value followed by a supported time unit"
          })

        raise Error.normalize(error)
    end
  end

  defp build_frame_boundary(_selecto, boundary) do
    error =
      Error.validation_error("Invalid window frame boundary", %{boundary: inspect(boundary)})

    raise Error.normalize(error)
  end

  # A field a window reads is a field of the query, written as `select/2`
  # writes it: through its selector, so its name and its join's are quoted by
  # the adapter's rule and computed and joined fields resolve. Without a
  # domain there is nothing to resolve against, so each part of the name is
  # quoted, and text that is no name is refused. Caller text is never written
  # as given.
  defp resolve_field_reference(selecto, field) when is_binary(field) or is_atom(field),
    do: resolve_name(selecto, field)

  # A column an adapter's own lowering names, as SQLite's LATERAL does: its
  # table alias and column, each quoted here. It carries Selecto's internal
  # mark, which data reaching the public API cannot carry.
  defp resolve_field_reference(selecto, {:selecto_internal, tag, {:column, table, column}}) do
    unless Provenance.generated_tag?(tag),
      do: raise(ArgumentError, "invalid internal selector provenance")

    {[
       Helpers.force_quote_identifier(selecto, table),
       ".",
       Helpers.force_quote_identifier(selecto, column)
     ], [], []}
  end

  # A number is written as itself, as `SUM(5)`.
  defp resolve_field_reference(_selecto, number) when is_integer(number) or is_float(number),
    do: {to_string(number), [], []}

  # A governed selector expression (`{:computed_value, ...}`, `{:coalesce,
  # [...]}`, `{:case, ...}`), compiled as `select/2` compiles it. Selecto.Window
  # has refused SQL text inside it.
  defp resolve_field_reference(selecto, expression)
       when is_tuple(expression) and tuple_size(expression) > 0 and
              is_atom(elem(expression, 0)) and elem(expression, 0) != :selecto_internal do
    if is_map(selecto.config) and map_size(selecto.config) > 0 do
      {sql, joins, params} = Select.prep_selector(selecto, expression)
      {sql, joins |> List.wrap() |> Enum.reject(&(&1 == :selecto_root)), params}
    else
      raise ArgumentError, "a window expression argument needs a configured domain"
    end
  end

  defp resolve_field_reference(_selecto, field) do
    raise ArgumentError, "a window field must be a field name or a number, got: #{inspect(field)}"
  end

  defp resolve_name(selecto, field) do
    if is_map(selecto.config) and map_size(selecto.config) > 0 do
      {sql, joins, params} = Select.prep_selector(selecto, field)
      {sql, List.wrap(joins), params}
    else
      name = to_string(field)

      sql =
        case String.split(name, ".", parts: 2) do
          [join, column] -> Helpers.build_selector_string(selecto, join, column)
          [column] -> Helpers.build_selector_string(selecto, "selecto_root", column)
        end

      {sql, [], []}
    end
  end

  # Extract joins required for window function fields
  defp extract_required_joins(selecto, %Spec{
         partition_by: partition_by,
         order_by: order_by,
         arguments: arguments
       }) do
    # Collect all field references from the window spec
    all_fields = collect_field_references(partition_by, order_by, arguments)

    # Find which joins are required for each field
    all_fields
    |> Enum.map(&find_join_for_field(selecto, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # Collect all field references from window spec components
  defp collect_field_references(partition_by, order_by, arguments) do
    partition_fields = partition_by || []

    order_fields =
      case order_by do
        nil ->
          []

        specs when is_list(specs) ->
          Enum.map(specs, fn
            {field, _direction} -> field
            field -> field
          end)
      end

    argument_fields =
      case arguments do
        nil ->
          []

        args when is_list(args) ->
          Enum.filter(args, &is_binary/1)
      end

    partition_fields ++ order_fields ++ argument_fields
  end

  # Find the join required for a field reference
  defp find_join_for_field(selecto, field) when is_binary(field) do
    # Check if field is qualified with a join prefix (e.g., "category.name")
    case String.split(field, ".", parts: 2) do
      [prefix, _field_name] ->
        # Check if prefix matches a join
        joins = Selecto.joins(selecto)
        join_key = Enum.find(Map.keys(joins), &(to_string(&1) == prefix))

        if join_key do
          join_key
        else
          # Check columns for this field
          find_join_from_columns(selecto, field)
        end

      [_field_only] ->
        # Unqualified field - check if it needs a join
        find_join_from_columns(selecto, field)
    end
  end

  defp find_join_for_field(_selecto, _field), do: nil

  # Look up join requirement from column configuration
  defp find_join_from_columns(selecto, field) do
    columns = Selecto.columns(selecto)

    case Map.get(columns, field) do
      nil ->
        nil

      column_config ->
        case Map.get(column_config, :requires_join) do
          :selecto_root -> nil
          nil -> nil
          join -> join
        end
    end
  end

  # Check if iodata is effectively empty
  defp is_empty_iodata([]), do: true
  defp is_empty_iodata(""), do: true

  defp is_empty_iodata(iodata) when is_list(iodata) do
    Enum.all?(iodata, &is_empty_iodata/1)
  end

  defp is_empty_iodata(_), do: false

  defp validate_nth_value_support!(selecto) do
    adapter = Map.get(selecto, :adapter, AdapterSupport.default_adapter())

    case Selecto.DialectSupport.validate_window_function(adapter, :nth_value, selecto) do
      :ok ->
        :ok

      {:error, error} ->
        ScopeRefusal.unsupported!(error)

      :not_implemented ->
        :ok
    end
  end

  defp aggregate_function_name(selecto, function)
       when function in [:stddev, :variance, :stddev_samp, :stddev_pop, :var_samp, :var_pop],
       do: selecto |> Statistics.dispersion_name!(function) |> String.upcase()

  defp aggregate_function_name(_selecto, func), do: String.upcase(to_string(func))

  defp adapter_name(selecto),
    do: AdapterSupport.adapter_name(Map.get(selecto, :adapter, AdapterSupport.default_adapter()))

  @spec unsupported!(String.t(), atom()) :: no_return()
  defp unsupported!(message, feature) do
    ScopeRefusal.unsupported!(Error.validation_error(message, %{unsupported_feature: feature}))
  end

  defp quote_alias(selecto, alias_name) do
    adapter = Map.get(selecto, :adapter, AdapterSupport.default_adapter())

    if AdapterSupport.callback_available?(adapter, :quote_identifier, 1) do
      Selecto.SqlName.name(adapter, alias_name)
    else
      Provenance.reference(alias_name)
    end
  end
end
