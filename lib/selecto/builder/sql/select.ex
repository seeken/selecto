defmodule Selecto.Builder.Sql.Select do
  @moduledoc """
  SELECT-expression compiler for Selecto query AST values.

  This module normalizes selector terms (fields, literals, functions, CASE,
  subqueries, JSON/array helpers, and custom SQL fragments) into iodata SQL
  fragments alongside required joins and bind parameters.
  """

  import Selecto.Builder.Sql.Helpers
  require Selecto.Builder.FunctionHeads

  alias Selecto.Builder.CaseExpression
  alias Selecto.Builder.Enclosing
  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.FunctionHeads
  alias Selecto.Builder.Instant
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Builder.Sql.Where
  alias Selecto.Builder.Statistics
  alias Selecto.Builder.Subselect
  alias Selecto.Builder.TimeText
  alias Selecto.Builder.Window
  alias Selecto.DateTrunc
  alias Selecto.Temporal
  alias Selecto.Dialect.Bucket.Expression, as: BucketExpression
  alias Selecto.Dialect.Collection.Operation, as: CollectionOperation
  alias Selecto.Dialect.DateTime.Operation, as: DateTimeOperation
  alias Selecto.Dialect.Text.Normalization, as: TextNormalization
  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.Contract.ComputedValues
  alias Selecto.Domain.Contract.Shared.Core, as: ContractCore
  alias Selecto.Error
  alias Selecto.Json
  alias Selecto.Reproducibility.FloatAggregate
  alias Selecto.SQL.Functions

  ### TODO alter prep_selector to return the data type

  @doc """
  Process field selectors with various formats:

  Custom SQL support:

  ```elixir
  {:custom_sql, sql_template, field_mappings}
  ```

  This safely handles custom column SQL with field validation.

  Standard formats:

  ```elixir
  "field"
  {:field, field}
  {:literal, "value"}
  {:literal, 1.0}
  {:literal, 1}
  {:literal, datetime}
  {:func, selector}
  {:count, "*"}
  {:func, selector, selector}
  {:func, selector, selector, selector}
  {:extract, part, selector}
  {:case, [predicate, selector, :else, selector]}
  {:coalese, [selector, selector]}
  {:greatest, [selector, selector]}
  {:least, [selector, selector]}
  {:nullif, [selector, literal_selector]}
  {:subquery, [selector, selector], predicate}
  ```
  """

  ### TODO ability to select distinct on count( field )...

  # Custom SQL clause (Phase 1 safety implementation)
  def prep_selector(selecto, {:custom_sql, sql_template, field_mappings})
      when is_binary(sql_template) or is_list(sql_template) do
    Provenance.mark()
    # Validate that all referenced fields exist
    available_fields = get_available_fields(selecto)
    validate_field_references(selecto, field_mappings, available_fields)

    # Replace field placeholders with actual field references
    safe_sql = substitute_field_references(sql_template, field_mappings, selecto)

    # Return as safe iodata. {:param, value} markers are preserved for finalization.
    {[safe_sql], :selecto_root, []}
  end

  # Phase 4: iodata-based prep_selector/2 functions (now main functions)
  def prep_selector(selecto, val) when is_integer(val) do
    prep_selector(selecto, val, %{})
  end

  def prep_selector(selecto, val) when is_float(val) do
    prep_selector(selecto, val, %{})
  end

  def prep_selector(selecto, val) when is_boolean(val) do
    prep_selector(selecto, val, %{})
  end

  def prep_selector(selecto, {:count}) do
    prep_selector(selecto, {:count}, %{})
  end

  def prep_selector(selecto, {:count, "*"}) do
    prep_selector(selecto, {:count, "*"}, %{})
  end

  def prep_selector(selecto, {:count, "*", filter}) do
    prep_selector(selecto, {:count, "*", filter}, %{})
  end

  def prep_selector(selecto, {:subquery, dynamic, params}) do
    Provenance.mark()
    prep_selector(selecto, {:subquery, dynamic, params}, %{})
  end

  def prep_selector(selecto, {:func, func_name}) do
    prep_selector(selecto, {:func, func_name, []}, %{})
  end

  def prep_selector(selecto, {:func, func_name, args}) do
    prep_selector(selecto, {:func, func_name, args}, %{})
  end

  def prep_selector(selecto, {:func, func_name, args, opts}) when is_list(opts) do
    prep_selector(selecto, {:func, func_name, args, opts}, %{})
  end

  def prep_selector(selecto, {:udf, function_id, args}) when is_list(args) do
    prep_selector(selecto, {:udf, function_id, args}, %{})
  end

  def prep_selector(selecto, {:case, pairs}) when is_list(pairs) do
    prep_selector(selecto, {:case, pairs}, %{})
  end

  def prep_selector(selecto, {:case, pairs, else_clause}) when is_list(pairs) do
    prep_selector(selecto, {:case, pairs, else_clause}, %{})
  end

  # Handle new CASE expression specifications
  def prep_selector(selecto, {:case, case_spec}) do
    prep_selector(selecto, {:case, case_spec}, %{})
  end

  # Handle searched CASE expression specifications
  def prep_selector(selecto, {:case_when, case_spec}) do
    prep_selector(selecto, {:case_when, case_spec}, %{})
  end

  def prep_selector(selecto, {func, fields})
      when func in [:concat, :coalesce, :greatest, :least, :nullif] do
    prep_selector(selecto, {func, fields}, %{})
  end

  def prep_selector(selecto, {:extract, field, format}) do
    prep_selector(selecto, {:extract, field, format}, %{})
  end

  # Handle array_length function (2-tuple)
  def prep_selector(selecto, {:grouping, fields} = selector) when is_list(fields) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_length, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  # Handle other 2-tuple array functions
  def prep_selector(selecto, {:cardinality, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_ndims, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_dims, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:unnest, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  # Handle array functions specifically before generic 3-tuple handler
  # Array construction - build array from values
  def prep_selector(selecto, {:array, values}) when is_list(values) do
    prep_selector(selecto, {:array, values}, %{})
  end

  # These have a third argument that is NOT a filter
  def prep_selector(selecto, {:array_cat, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_to_string, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:string_to_array, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  # Handle 3-tuple array functions before generic handler
  def prep_selector(selecto, {:array_append, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_prepend, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_fill, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_remove, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_position, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_positions, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  # Handle 4-tuple array functions
  def prep_selector(selecto, {:array_replace, _, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:array_position, _, _, _} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:literal, value}) when is_integer(value) do
    prep_selector(selecto, {:literal, value}, %{})
  end

  # Special case for rollup position literals that should not be parameterized
  def prep_selector(selecto, {:literal_position, value}) when is_integer(value) do
    prep_selector(selecto, {:literal_position, value}, %{})
  end

  def prep_selector(selecto, {:literal, value}) when is_bitstring(value) do
    prep_selector(selecto, {:literal, value}, %{})
  end

  def prep_selector(selecto, {:datetime_format, _field, _format, _options} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:datetime_extract, _field, _part, _options} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:text_normalize, _field, _options} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:bucket, _field, _spec} = selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, {:raw_sql, sql}) when is_binary(sql) do
    Provenance.mark()
    prep_selector(selecto, {:raw_sql, sql}, %{})
  end

  # Add 2-argument versions for bucket aggregate types
  def prep_selector(selecto, {:count_age_bucket, field, min, max}) do
    prep_selector(selecto, {:count_age_bucket, field, min, max}, %{})
  end

  def prep_selector(selecto, {:count_age_bucket_other, field, bucket_ranges}) do
    prep_selector(selecto, {:count_age_bucket_other, field, bucket_ranges}, %{})
  end

  def prep_selector(selecto, {:count_bucket, field, min, max}) do
    prep_selector(selecto, {:count_bucket, field, min, max}, %{})
  end

  def prep_selector(selecto, {:count_bucket_other, field, bucket_ranges}) do
    prep_selector(selecto, {:count_bucket_other, field, bucket_ranges}, %{})
  end

  # Generic 3-tuple handler - assumes third element is a filter
  def prep_selector(selecto, {func, field, filter}) when is_atom(func) do
    prep_selector(selecto, {func, field, filter}, %{})
  end

  def prep_selector(selecto, {:field, selector}) do
    prep_selector(selecto, {:field, selector}, %{})
  end

  def prep_selector(selecto, {func}) when is_atom(func) do
    prep_selector(selecto, {func}, %{})
  end

  def prep_selector(selecto, {func, selector}) when is_atom(func) do
    prep_selector(selecto, {func, selector}, %{})
  end

  def prep_selector(selecto, selector) when is_binary(selector) do
    prep_selector(selecto, selector, %{})
  end

  def prep_selector(selecto, selector) when is_atom(selector) do
    prep_selector(selecto, Atom.to_string(selector), %{})
  end

  def prep_selector(selecto, selector) do
    prep_selector(selecto, selector, %{})
  end

  # Phase 4: iodata-based prep_selector/3 functions
  def prep_selector(_selecto, {:param, value}, _retarget_aliases) do
    {{:param, value}, :selecto_root, [value]}
  end

  # Ordered-set aggregates, explicit estimators, bivariate statistics,
  # moments and WIDTH_BUCKET (Selecto.Builder.Statistics). Matched before the
  # generic `{func, field, filter}` shape, which would read a second operand
  # as a filter.
  def prep_selector(selecto, selector, retarget_aliases)
      when FunctionHeads.statistical_selector?(selector) do
    Statistics.prep_selector(selecto, selector, retarget_aliases)
  end

  def prep_selector(selecto, {:custom_sql, sql_template, field_mappings}, _retarget_aliases)
      when is_binary(sql_template) or is_list(sql_template) do
    Provenance.mark()
    prep_selector(selecto, {:custom_sql, sql_template, field_mappings})
  end

  def prep_selector(_selecto, val, _retarget_aliases) when is_integer(val) do
    {{:param, val}, :selecto_root, [val]}
  end

  def prep_selector(_selecto, val, _retarget_aliases) when is_float(val) do
    {{:param, val}, :selecto_root, [val]}
  end

  def prep_selector(_selecto, val, _retarget_aliases) when is_boolean(val) do
    {{:param, val}, :selecto_root, [val]}
  end

  def prep_selector(selecto, %Decimal{} = val, retarget_aliases) do
    prep_selector(selecto, {:literal, val}, retarget_aliases)
  end

  def prep_selector(selecto, {:ref, field_ref}, retarget_aliases) when is_binary(field_ref) do
    # Unqualified references to declared fields belong to this query's source.
    # Rendering them as bare SQL identifiers becomes ambiguous as soon as a
    # joined table has the same column (including RHS refs inside CASE).
    # Qualified references retain the outer/lateral correlation convention.
    # The path of a nested join is no SQL name, so it is always a field.
    if (own_reference?(field_ref) or selecto.set[:related_row_condition] == true) and
         Map.has_key?(Selecto.columns(selecto), field_ref) do
      prep_selector(selecto, field_ref, retarget_aliases)
    else
      {[normalize_ref_field(selecto, field_ref)], :selecto_root, []}
    end
  end

  def prep_selector(selecto, {:ref, field_ref}, retarget_aliases)
      when is_atom(field_ref) and not is_nil(field_ref),
      do: prep_selector(selecto, {:ref, Atom.to_string(field_ref)}, retarget_aliases)

  def prep_selector(_selecto, {:ref, field_ref}, _retarget_aliases),
    do: raise(ArgumentError, "Invalid field reference #{inspect(field_ref, limit: 5)}")

  def prep_selector(_selecto, {:count}, _retarget_aliases) do
    {["count(*)"], :selecto_root, []}
  end

  def prep_selector(_selecto, {:count, "*"}, _retarget_aliases) do
    {["count(*)"], :selecto_root, []}
  end

  def prep_selector(selecto, {:count, "*", filter}, retarget_aliases) do
    prep_selector(selecto, {:count, {:literal, "*"}, filter}, retarget_aliases)
  end

  def prep_selector(_selecto, {:subquery, dynamic, params}, _retarget_aliases) do
    Provenance.mark()
    # Dynamic subquery is already in the right format
    {[dynamic], [], params}
  end

  def prep_selector(selecto, {:case, pairs}, retarget_aliases) when is_list(pairs) do
    prep_selector(selecto, {:case, pairs, nil}, retarget_aliases)
  end

  def prep_selector(selecto, {:case, pairs, else_clause}, retarget_aliases) when is_list(pairs) do
    results = Instant.operands(selecto, Instant.results(pairs, else_clause))
    {results, [else_clause]} = Enum.split(results, -1)
    instants? = Instant.mixed?(selecto, [else_clause | results])
    pairs = Enum.zip_with(pairs, results, fn {filter, _result}, result -> {filter, result} end)

    result = fn selector ->
      {sql, join, param} = prep_selector(selecto, selector, retarget_aliases)
      {if(instants?, do: Instant.read(selecto, selector, sql), else: sql), join, param}
    end

    {sel_parts, join, par} =
      Enum.reduce(
        pairs,
        {[], [], []},
        fn {filter, selector}, {s, j, p} ->
          {join_w, filters_iodata, param_w} =
            Where.build(selecto, {:and, List.wrap(filter)})

          {sel_iodata, join_s, param_s} = result.(selector)

          when_clause = ["when ", filters_iodata, " then ", sel_iodata]

          {[when_clause | s], Enum.reverse(List.wrap(join_w), Enum.reverse(List.wrap(join_s), j)),
           Enum.reverse(param_s, Enum.reverse(param_w, p))}
        end
      )

    sel_parts = Enum.reverse(sel_parts)
    join = Enum.reverse(join)
    par = Enum.reverse(par)

    case else_clause do
      nil ->
        case_iodata = ["case ", Enum.intersperse(sel_parts, " "), " end"]
        {case_iodata, join, par}

      _ ->
        {sel_else_iodata, join_s, param_s} = result.(else_clause)

        case_iodata = [
          "case ",
          Enum.intersperse(sel_parts, " "),
          " else ",
          sel_else_iodata,
          " end"
        ]

        {case_iodata, join ++ List.wrap(join_s), par ++ param_s}
    end
  end

  def prep_selector(selecto, {tag, case_spec}, retarget_aliases) when tag in [:case, :case_when],
    do: CaseExpression.build_selector(case_spec, selecto, retarget_aliases)

  def prep_selector(selecto, {func, fields}, retarget_aliases)
      when func in [:concat, :coalesce, :greatest, :least, :nullif] do
    fields = List.wrap(fields)
    processed_fields = if func == :concat, do: fields, else: Instant.operands(selecto, fields)
    processed_fields = naive_operands(selecto, func, processed_fields)
    instants? = Instant.mixed?(selecto, processed_fields)

    {sel_parts, join, param} =
      Enum.reduce(processed_fields, {[], [], []}, fn f, {select, join, param} ->
        {s_iodata, j, p} = prep_selector(selecto, f, retarget_aliases)

        {s_iodata, p} =
          cond do
            func == :concat and Instant.kind(selecto, f) != nil ->
              offset = instant_offset(selecto, f, retarget_aliases)
              text = Instant.text(selecto, Instant.read(selecto, f, s_iodata), offset)
              {text, bound_values(text)}

            instants? ->
              {Instant.read(selecto, f, s_iodata), p}

            true ->
              {s_iodata, p}
          end

        {[s_iodata | select], Enum.reverse(List.wrap(j), join), Enum.reverse(p, param)}
      end)

    sel_parts = Enum.reverse(sel_parts)
    join = Enum.reverse(join)
    param = Enum.reverse(param)

    if times = func == :nullif && TimeText.nullif(selecto, processed_fields, sel_parts) do
      {times, join, bound_values(times)}
    else
      {sel_parts, wrap} = TimeText.extreme(selecto, func, processed_fields, sel_parts)
      {wrap.(function_call(selecto, func, sel_parts)), join, param}
    end
  end

  def prep_selector(selecto, {:extract, field, format}, retarget_aliases) do
    Selecto.ReadClock.require_clock!()
    {sel_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    check_string(format)
    extract_iodata = ["extract( ", format, " from  ", sel_iodata, ")"]
    {extract_iodata, join, param}
  end

  # GROUPING(a, b, ...) over several grouped fields: the ROLLUP/CUBE level
  # marker that tells a subtotal row from a row whose real key is NULL.
  def prep_selector(selecto, {:grouping, fields} = selector, _retarget_aliases)
      when is_list(fields) and fields != [] do
    Functions.prep_advanced_selector(selecto, selector)
  end

  def prep_selector(selecto, {:array_length, _} = selector, _retarget_aliases) do
    # Delegate to Functions module
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_length function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:cardinality, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "cardinality function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_ndims, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_ndims function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_dims, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_dims function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:unnest, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "unnest function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array, values}, _retarget_aliases) when is_list(values) do
    # Build a portable array-constructor fragment for the configured dialect.
    {values_iodata, values_params} =
      values
      |> Enum.map(fn value ->
        case value do
          v when is_binary(v) or is_number(v) or is_boolean(v) ->
            {{:param, v}, [v]}

          nil ->
            {"NULL", []}

          expr when is_tuple(expr) ->
            # Complex expression
            {sel, _join, param} = prep_selector(selecto, expr)
            {sel, param}
        end
      end)
      |> Enum.reduce({[], []}, fn {io, p}, {acc_io, acc_p} ->
        {[io | acc_io], Enum.reverse(p, acc_p)}
      end)

    values_iodata = Enum.reverse(values_iodata)
    values_params = Enum.reverse(values_params)

    fragment = %CollectionOperation{
      operation: :array_constructor,
      clause: :select,
      value: Enum.intersperse(values_iodata, ", "),
      order_by: [],
      options: %{}
    }

    case Selecto.DialectSupport.render_collection_operation(selecto.adapter, fragment, selecto) do
      {:ok, {iodata, dialect_params}} -> {iodata, [], values_params ++ dialect_params}
      {:ok, iodata} -> {iodata, [], values_params}
      {:error, %Error{} = error} -> ScopeRefusal.unsupported!(error)
      {:error, reason} -> raise ArgumentError, "unsupported array constructor: #{inspect(reason)}"
    end
  end

  def prep_selector(selecto, {:array_cat, _, _} = selector, _retarget_aliases) do
    # Delegate to Functions module
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_cat function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_to_string, _, _} = selector, _retarget_aliases) do
    # Delegate to Functions module
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_to_string function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:string_to_array, _, _} = selector, _retarget_aliases) do
    # Delegate to Functions module
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "string_to_array function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_append, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_append function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_prepend, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_prepend function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_fill, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_fill function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_remove, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_remove function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_position, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_position function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_positions, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_positions function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_replace, _, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_replace function not properly implemented"
      result -> result
    end
  end

  def prep_selector(selecto, {:array_position, _, _, _} = selector, _retarget_aliases) do
    case Functions.prep_advanced_selector(selecto, selector) do
      nil -> raise "array_position with start function not properly implemented"
      result -> result
    end
  end

  # Handle count_age_bucket_other BEFORE the generic 3-element tuple handler
  # The third element is bucket_ranges configuration, not a filter
  def prep_selector(selecto, {:count_age_bucket_other, field, bucket_ranges}, retarget_aliases) do
    {field_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    age_days = elapsed_days_expression!(selecto, field_iodata, field)

    # Parse ranges to build the "Other" condition
    ranges = parse_bucket_ranges_simple(bucket_ranges)

    conditions =
      Enum.map(ranges, fn
        {min, max, _} when is_integer(min) and is_integer(max) ->
          if min == max do
            [age_days, " != ", Integer.to_string(min)]
          else
            [
              "NOT (",
              age_days,
              " >= ",
              Integer.to_string(min),
              " AND ",
              age_days,
              " <= ",
              Integer.to_string(max),
              ")"
            ]
          end

        {min, :infinity, _} ->
          [age_days, " < ", Integer.to_string(min)]

        {:negative_infinity, max, _} ->
          [age_days, " > ", Integer.to_string(max)]

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    case_sql =
      if Enum.empty?(conditions) do
        ["COUNT(*)"]
      else
        ["COUNT(CASE WHEN ", Enum.intersperse(conditions, " AND "), " THEN 1 END)"]
      end

    {case_sql, join, param}
  end

  # Handle count_bucket_other BEFORE the generic 3-element tuple handler
  # The third element is bucket_ranges configuration, not a filter
  def prep_selector(selecto, {:count_bucket_other, field, bucket_ranges}, retarget_aliases) do
    {field_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)

    # Parse ranges to build the "Other" condition
    ranges = parse_bucket_ranges_simple(bucket_ranges)

    conditions =
      Enum.map(ranges, fn
        {min, max, _} when is_integer(min) and is_integer(max) ->
          if min == max do
            [field_iodata, " != ", Integer.to_string(min)]
          else
            [
              "NOT (",
              field_iodata,
              " >= ",
              Integer.to_string(min),
              " AND ",
              field_iodata,
              " <= ",
              Integer.to_string(max),
              ")"
            ]
          end

        {min, :infinity, _} ->
          [field_iodata, " < ", Integer.to_string(min)]

        {:negative_infinity, max, _} ->
          [field_iodata, " > ", Integer.to_string(max)]

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    case_sql =
      if Enum.empty?(conditions) do
        ["COUNT(*)"]
      else
        ["COUNT(CASE WHEN ", Enum.intersperse(conditions, " AND "), " THEN 1 END)"]
      end

    {case_sql, join, param}
  end

  def prep_selector(selecto, {:udf, function_id, args}, retarget_aliases) when is_list(args) do
    build_udf(selecto, function_id, args, :select, retarget_aliases)
  end

  def prep_selector(selecto, {:func, func_name}, retarget_aliases) do
    prep_selector(selecto, {:func, func_name, []}, retarget_aliases)
  end

  def prep_selector(selecto, {:func, func_name, args}, retarget_aliases) do
    {distinct, normalized_args} = normalize_function_args(args, false)

    build_function_selector(
      selecto,
      func_name,
      normalized_args,
      distinct,
      nil,
      retarget_aliases
    )
  end

  def prep_selector(selecto, {:func, func_name, args, opts}, retarget_aliases)
      when is_list(opts) do
    distinct_opt = Keyword.get(opts, :distinct, false)
    filter = Keyword.get(opts, :filter)

    {distinct, normalized_args} = normalize_function_args(args, distinct_opt)

    build_function_selector(
      selecto,
      func_name,
      normalized_args,
      distinct,
      filter,
      retarget_aliases
    )
  end

  def prep_selector(selecto, {:instant, value}, _retarget_aliases),
    do: {Instant.operand_sql(selecto, value), :selecto_root, []}

  def prep_selector(selecto, {:stored_instant, value}, _retarget_aliases),
    do: {Instant.stored_operand_sql(selecto, value), :selecto_root, []}

  # {:literal, value} should NOT be parameterized - render as SQL literal
  # Special case for "*" used in COUNT(*) and similar functions
  def prep_selector(_selecto, {:literal, "*"}, _retarget_aliases) do
    {["*"], :selecto_root, []}
  end

  # Integer literals - render as raw numbers in SQL
  def prep_selector(_selecto, {:literal, value}, _retarget_aliases) when is_integer(value) do
    {[Integer.to_string(value)], :selecto_root, []}
  end

  # String literals - render as SQL-escaped string literals with quotes
  def prep_selector(selecto, {:literal, value}, _retarget_aliases) when is_bitstring(value) do
    case Selecto.AdapterSQL.text_literal(Map.get(selecto, :adapter), value) do
      {:param, _value} = param -> {param, :selecto_root, [value]}
      literal -> {literal, :selecto_root, []}
    end
  end

  # Float literals - render as raw floats in SQL
  def prep_selector(_selecto, {:literal, value}, _retarget_aliases) when is_float(value) do
    {[Float.to_string(value)], :selecto_root, []}
  end

  # Decimal literals - typed, for a whole number alone would be an integer
  def prep_selector(selecto, {:literal, %Decimal{} = value}, retarget_aliases) do
    literal = ["literal", Decimal.to_string(value, :normal), "decimal"]
    prep_selector(selecto, {:computed_value, literal}, retarget_aliases)
  end

  # Boolean literals - render as SQL boolean literals
  def prep_selector(_selecto, {:literal, true}, _retarget_aliases) do
    {["TRUE"], :selecto_root, []}
  end

  def prep_selector(_selecto, {:literal, false}, _retarget_aliases) do
    {["FALSE"], :selecto_root, []}
  end

  # NULL literal
  def prep_selector(_selecto, {:literal, nil}, _retarget_aliases) do
    {["NULL"], :selecto_root, []}
  end

  # {:literal_position, value} is for positional numbers (e.g., ORDER BY 1)
  def prep_selector(_selecto, {:literal_position, value}, _retarget_aliases)
      when is_integer(value) do
    {[Integer.to_string(value)], :selecto_root, []}
  end

  def prep_selector(selecto, {:date_trunc, unit, value}, retarget_aliases),
    do: prep_selector(selecto, {:date_trunc, unit, value, %{}}, retarget_aliases)

  def prep_selector(selecto, {:date_trunc, unit, value, options}, retarget_aliases)
      when is_map(options) do
    {expression, joins, params} = prep_selector(selecto, value, retarget_aliases)
    fragment = DateTrunc.fragment!(selecto, unit, value, options, expression)

    render_selector_fragment!(
      Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto),
      joins,
      params,
      :date_trunc
    )
  end

  def prep_selector(selecto, {:datetime_format, field, format, options}, retarget_aliases)
      when is_binary(format) and is_map(options) do
    {expression, joins, params} = prep_selector(selecto, field, retarget_aliases)
    options = read_clock_format_options(selecto, field, options)

    fragment = %DateTimeOperation{
      operation: :format,
      clause: :select,
      expression: expression,
      options: Map.put(options, :format, format)
    }

    render_selector_fragment!(
      Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto),
      joins,
      params,
      :datetime_format
    )
  end

  def prep_selector(selecto, {:datetime_extract, field, part, options}, retarget_aliases)
      when is_map(options) do
    Selecto.ReadClock.require_clock!()
    {expression, joins, params} = prep_selector(selecto, field, retarget_aliases)

    normalized_part =
      case DateTimeOperation.normalize_part(part) do
        {:ok, value} -> value
        {:error, reason} -> raise ArgumentError, "invalid datetime part: #{inspect(reason)}"
      end

    fragment = %DateTimeOperation{
      operation: :extract_part,
      clause: :select,
      expression: expression,
      part: normalized_part,
      options: options
    }

    render_selector_fragment!(
      Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto),
      joins,
      params,
      :datetime_extract
    )
  end

  def prep_selector(selecto, {:text_normalize, field, options}, retarget_aliases)
      when is_map(options) do
    {expression, joins, params} = prep_selector(selecto, field, retarget_aliases)

    fragment = %TextNormalization{
      expression: expression,
      exclude_articles: Map.get(options, :exclude_articles, []),
      ignore_case: Map.get(options, :ignore_case, true)
    }

    render_selector_fragment!(
      Selecto.DialectSupport.render_text_normalization(selecto.adapter, fragment, selecto),
      joins,
      params,
      :text_normalization
    )
  end

  def prep_selector(selecto, {:bucket, field, spec}, retarget_aliases) when is_map(spec) do
    {expression, joins, params} = prep_selector(selecto, field, retarget_aliases)
    kind = Map.fetch!(spec, :kind)

    unless kind in BucketExpression.kinds() do
      raise ArgumentError, "unsupported bucket kind: #{inspect(kind)}"
    end

    expression =
      if kind in [:elapsed_days_ranges, :date_relative_ranges, :month_ranges],
        do: calendar_field_sql(selecto, field, expression),
        else: expression

    {kind, expression, temporal_options} =
      bound_bucket(selecto, kind, expression, Map.get(spec, :temporal_options, %{}))

    fragment = %BucketExpression{
      kind: kind,
      expression: expression,
      increment: Map.get(spec, :increment),
      ranges: bound_ranges(selecto, Map.fetch!(spec, :kind), Map.get(spec, :ranges, [])),
      prefix_length: Map.get(spec, :prefix_length, 2),
      exclude_articles: Map.get(spec, :exclude_articles, []),
      ignore_case: Map.get(spec, :ignore_case, true),
      temporal_options: temporal_options
    }

    render_selector_fragment!(
      Selecto.DialectSupport.render_bucket(selecto.adapter, fragment, selecto),
      joins,
      params,
      :bucket_expression
    )
  end

  def prep_selector(selecto, {:selecto_internal, tag, selector}, aliases) do
    unless Provenance.generated_tag?(tag),
      do: raise(ArgumentError, "invalid internal selector provenance")

    prep_internal_selector(selecto, selector, aliases)
  end

  def prep_selector(_selecto, selector, _aliases)
      when is_tuple(selector) and tuple_size(selector) > 0 and
             elem(selector, 0) in [
               :revision_storage,
               :retarget_key,
               :association_aggregate,
               :association_count,
               :group_spelling
             ],
      do: raise(ArgumentError, "unmarked internal selector")

  def prep_selector(selecto, {:related_rows, association, fields}, _aliases) do
    config = Selecto.RelatedRows.config(selecto, association, fields)
    {sql, params} = Subselect.build_collection_value(selecto, config)
    {sql, [:selecto_root], params}
  end

  def prep_selector(selecto, {:window, call, options}, _retarget_aliases)
      when is_tuple(call) and is_list(options),
      do: Window.expression(selecto, Selecto.Window.expression_spec(call, options))

  # A string in the third place is a delimiter, not a filter.
  def prep_selector(selecto, {:string_agg, _field, delimiter} = selector, _retarget_aliases)
      when is_binary(delimiter) do
    :ok = Selecto.Policy.Functions.ensure_allowed!(selecto, "string_agg")
    Functions.prep_advanced_selector(selecto, selector)
  end

  # A key and a value, not a field and a filter.
  def prep_selector(selecto, {:json_object_agg, _key, _value} = selector, _retarget_aliases) do
    _name = sql_function_name(selecto, :json_object_agg)
    Functions.prep_advanced_selector(selecto, selector)
  end

  def prep_selector(selecto, {func, field, filter}, retarget_aliases) when is_atom(func) do
    {sel_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)

    # Selecto.reproducibility/2: an ordered or NUMERIC float accumulation.
    {args, wrap, order_joins, order_params} =
      aggregate_plan(selecto, func, field, sel_iodata, retarget_aliases)

    {join_w, filters_iodata, param_w} =
      Where.build(selecto, {:and, List.wrap(filter)})

    func_name = sql_function_name(selecto, func)

    filter_iodata =
      build_filtered_aggregate_iodata(selecto, func_name, [args], false, filters_iodata)

    {wrap.(filter_iodata), List.wrap(join) ++ order_joins ++ List.wrap(join_w),
     param ++ order_params ++ param_w}
  end

  def prep_selector(selecto, {:field, selector}, retarget_aliases) do
    prep_selector(selecto, selector, retarget_aliases)
  end

  def prep_selector(selecto, {func}, _retarget_aliases) when is_atom(func) do
    func_name = sql_function_name(selecto, func)
    {[func_name, "()"], :selecto_root, []}
  end

  def prep_selector(_selecto, {:raw_sql, sql}, _retarget_aliases) when is_binary(sql) do
    Provenance.mark()
    # Trusted escape hatch for application-authored expressions. Never pass user input here.
    {[sql], :selecto_root, []}
  end

  # Level column of a depth-bounded recursive CTE (see Selecto.Builder.CteSql):
  # 1 in the anchor, the joined previous level + 1 in the step.
  def prep_selector(_selecto, {:recursion_depth, :seed}, _retarget_aliases) do
    {["1 AS selecto_depth"], :selecto_root, []}
  end

  def prep_selector(selecto, {:recursion_depth, {:step, join_id}}, _retarget_aliases)
      when is_atom(join_id) or is_binary(join_id) do
    {[build_join_string(selecto, join_id), ".selecto_depth + 1"], join_id, []}
  end

  # Handle count_age_bucket for age-based buckets
  def prep_selector(selecto, {:count_age_bucket, field, min, max}, retarget_aliases) do
    {field_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    age_days = elapsed_days_expression!(selecto, field_iodata, field)

    case_sql =
      cond do
        min == max ->
          [
            "COUNT(CASE WHEN ",
            age_days,
            " = ",
            Integer.to_string(min),
            " THEN 1 END)"
          ]

        max == :infinity ->
          [
            "COUNT(CASE WHEN ",
            age_days,
            " >= ",
            Integer.to_string(min),
            " THEN 1 END)"
          ]

        min == :negative_infinity ->
          [
            "COUNT(CASE WHEN ",
            age_days,
            " <= ",
            Integer.to_string(max),
            " THEN 1 END)"
          ]

        true ->
          [
            "COUNT(CASE WHEN ",
            age_days,
            " >= ",
            Integer.to_string(min),
            " AND ",
            age_days,
            " <= ",
            Integer.to_string(max),
            " THEN 1 END)"
          ]
      end

    {case_sql, join, param}
  end

  # DUPLICATE REMOVED - This handler is now placed BEFORE the generic 3-element tuple handler
  # to ensure it matches before the generic handler tries to treat bucket_ranges as a filter

  # Handle count_bucket for numeric buckets
  def prep_selector(selecto, {:count_bucket, field, min, max}, retarget_aliases) do
    {field_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)

    case_sql =
      cond do
        min == max ->
          ["COUNT(CASE WHEN ", field_iodata, " = ", Integer.to_string(min), " THEN 1 END)"]

        max == :infinity ->
          ["COUNT(CASE WHEN ", field_iodata, " >= ", Integer.to_string(min), " THEN 1 END)"]

        min == :negative_infinity ->
          ["COUNT(CASE WHEN ", field_iodata, " <= ", Integer.to_string(max), " THEN 1 END)"]

        true ->
          [
            "COUNT(CASE WHEN ",
            field_iodata,
            " >= ",
            Integer.to_string(min),
            " AND ",
            field_iodata,
            " <= ",
            Integer.to_string(max),
            " THEN 1 END)"
          ]
      end

    {case_sql, join, param}
  end

  # DUPLICATE REMOVED - This handler is now placed BEFORE the generic 3-element tuple handler
  # to ensure it matches before the generic handler tries to treat bucket_ranges as a filter

  # Special handling for count_distinct - generates COUNT(DISTINCT column) not count_distinct(column)
  def prep_selector(selecto, {:count_distinct, selector}, retarget_aliases) do
    {sel_iodata, join, param} = prep_selector(selecto, selector, retarget_aliases)
    func_call_iodata = ["COUNT(DISTINCT ", TimeText.key(selecto, selector, sel_iodata), ")"]
    {func_call_iodata, join, param}
  end

  # Governed computed values (computed.kind: :expression). The AST is closed and
  # typed; literals and JSON path segments are bound, never interpolated.
  def prep_selector(selecto, {:ratio_of_sums, name}, aliases) do
    definition =
      Enum.find_value(Selecto.RatioMeasures.definitions(selecto), fn {id, spec} ->
        if to_string(id) == to_string(name), do: spec
      end) || raise ArgumentError, "unknown ratio measure"

    get = &ContractCore.map_value/2
    numerator = get.(get.(definition, :numerator), :field)
    denominator = get.(get.(definition, :denominator), :field)
    selecto = Provenance.declared_body(selecto)
    {n, nj, np} = prep_selector(selecto, {:sum, numerator}, aliases)
    {d, dj, dp} = prep_selector(selecto, {:sum, denominator}, aliases)
    safe = ["NULLIF(", d, ", 0)"]

    value =
      if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
        render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
          operation: :divide,
          expression: [n, safe],
          type: "decimal"
        })
      else
        ["(", computed_cast!(selecto, n, "decimal"), " / ", safe, ")"]
      end

    {value, List.wrap(nj) ++ List.wrap(dj), np ++ dp}
  end

  def prep_selector(selecto, {:computed_value, expression}, retarget_aliases) do
    normalized = ComputedValues.normalize!(expression)
    {iodata, joins, params} = compile_value(selecto, normalized, retarget_aliases)
    # A value without a field still needs the root to select from.
    joins = if List.flatten(List.wrap(joins)) == [], do: :selecto_root, else: joins
    {["(", iodata, ")"], joins, params}
  end

  # The utf8mb4 byte image of a host-exact key (a member GROUP BY on its
  # join, correlation or scope key; Selecto.QueryMembers.Data), by the
  # field's declared type: known non-text keeps the plain value.
  def prep_selector(selecto, {:host_exact_bytes, field}, retarget_aliases) do
    {sel, join, params} = prep_selector(selecto, field, retarget_aliases)

    mode =
      case host_exact_field(selecto, field) do
        %{type: type} -> ExactCompare.type_mode(type)
        _ -> :server
      end

    mode = ExactCompare.dialect_mode(selecto, mode)

    if mode,
      do: {ExactCompare.bytes(sel, mode), join, params},
      else: {sel, join, params}
  end

  def prep_selector(selecto, {:computed_predicate, expression}, _retarget_aliases) do
    filter = ComputedPredicates.to_filter(expression)
    {joins, predicate, params} = Where.build(selecto, filter)

    fragment = %Selecto.Dialect.Query.Predicate{expression: predicate, params: params}

    case Selecto.DialectSupport.render_scalar_predicate(selecto.adapter, fragment, selecto) do
      {:ok, {scalar, bound_params}} ->
        {scalar, joins, bound_params}

      {:error, error} ->
        ScopeRefusal.unsupported!(error)

      :not_implemented ->
        {["(", predicate, ")"], joins, params}
    end
  end

  def prep_selector(selecto, {func, selector}, retarget_aliases) when is_atom(func) do
    {sel_iodata, join, param} = prep_selector(selecto, selector, retarget_aliases)
    func_name = sql_function_name(selecto, func)

    # Selecto.reproducibility/2: an ordered or NUMERIC float accumulation.
    case aggregate_plan(selecto, func, selector, sel_iodata, retarget_aliases) do
      {^sel_iodata, _wrap, [], []} when func == :json_agg ->
        {Functions.json_agg(selecto, selector, sel_iodata), join, param}

      {^sel_iodata, _wrap, [], []} ->
        {[func_name, "(", sel_iodata, ")"], join, param}

      {args, wrap, order_joins, order_params} ->
        {wrap.([func_name, "(", args, ")"]), List.wrap(join) ++ order_joins,
         param ++ order_params}
    end
  end

  def prep_selector(selecto, selector, retarget_aliases)
      when is_binary(selector) or is_atom(selector) do
    selector = if is_atom(selector), do: Atom.to_string(selector), else: selector

    if :binary.match(selector, ".") == :nomatch or regular_selector?(selector, selecto.config) do
      prep_regular_selector(selecto, selector, retarget_aliases)
    else
      case Json.parse_field_reference(selector, selecto.config) do
        {:json_path, column, path} ->
          prep_json_selector(selecto, column, path, retarget_aliases)

        {:regular, _} ->
          prep_regular_selector(selecto, selector, retarget_aliases)
      end
    end
  end

  def prep_selector(selecto, selector, _retarget_aliases) do
    # Try advanced SQL functions first
    case Functions.prep_advanced_selector(selecto, selector) do
      nil ->
        # Not an advanced function, fall back to error
        raise "Unsupported selector type: #{inspect(selector)}. Supported types: atoms, tuples with functions, strings, and literals."

      result ->
        result
    end
  end

  defp prep_internal_selector(selecto, {:retarget_key, join, field}, aliases) do
    {[build_selector_string(selecto, Map.get(aliases, join, join), field)], join, []}
  end

  defp prep_internal_selector(selecto, {:revision_storage, field}, _aliases) do
    {[
       Selecto.SqlName.name(selecto.adapter, "selecto_root"),
       ".",
       Selecto.SqlName.name(selecto.adapter, field)
     ], [:selecto_root], []}
  end

  defp prep_internal_selector(selecto, {:association_aggregate, spec, owner_alias}, _aliases),
    do: Selecto.AssociationAggregate.compile(selecto, spec, owner_alias)

  defp prep_internal_selector(selecto, {:association_count, field}, aliases) do
    {value, joins, params} = prep_selector(selecto, field, aliases)
    {["CASE WHEN COUNT(*) = 0 THEN NULL ELSE COUNT(", value, ") END"], joins, params}
  end

  # The least of the spellings of a group, by its bytes: a name for it in every query over the same
  # rows, also where the collation of the column takes several as equal. A bound
  # value is not recognized as the one in GROUP BY, but MIN gives a value of the
  # same group. SQLite's MIN has no collation and needs none.
  defp prep_internal_selector(selecto, {:group_spelling, field}, aliases) do
    {value, joins, params} = prep_selector(selecto, field, aliases)
    name = Selecto.AdapterSupport.adapter_name(selecto.adapter)

    group =
      if params == [] or name == :sqlite, do: value, else: ["MIN(", value, ")"]

    least = ["MIN(MIN(", ExactCompare.spelling(value, name), ")) OVER (PARTITION BY ", group, ")"]
    {ExactCompare.spelled(least, name), joins, params ++ params}
  end

  defp prep_internal_selector(_, _, _), do: raise(ArgumentError, "unknown internal selector")

  defp elapsed_days_expression!(selecto, field_iodata, field) do
    field_iodata = calendar_field_sql(selecto, field, field_iodata)

    if Selecto.ReadClock.calendar_context?(selecto) do
      render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
        operation: :days_between,
        expression: [field_iodata, Selecto.ReadClock.date_sql(selecto)],
        type: "integer"
      })
    else
      unbound_elapsed_days_expression!(selecto, field_iodata)
    end
  end

  defp unbound_elapsed_days_expression!(selecto, field_iodata) do
    fragment = %DateTimeOperation{
      operation: :elapsed_days,
      clause: :select,
      expression: field_iodata
    }

    case Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto) do
      {:ok, expression} ->
        expression

      {:error, %Error{} = error} ->
        ScopeRefusal.unsupported!(error)

      {:error, reason} ->
        raise ArgumentError, "unsupported elapsed-days operation: #{inspect(reason)}"
    end
  end

  defp render_selector_fragment!({:ok, {iodata, dialect_params}}, joins, params, _feature),
    do: {iodata, joins, params ++ List.wrap(dialect_params)}

  defp render_selector_fragment!({:ok, iodata}, joins, params, _feature),
    do: {iodata, joins, params}

  defp render_selector_fragment!({:error, %Error{} = error}, _joins, _params, _feature),
    do: ScopeRefusal.unsupported!(error)

  defp render_selector_fragment!({:error, reason}, _joins, _params, feature),
    do: raise(ArgumentError, "unsupported #{feature}: #{inspect(reason)}")

  def build_udf(selecto, function_id, args, call_site, retarget_aliases \\ %{})

  def build_udf(selecto, function_id, args, call_site, retarget_aliases) when is_list(args) do
    Selecto.ReadClock.require_clock!()
    spec = Selecto.FunctionSpec.resolve!(selecto, function_id, args, call_site)

    sql_name =
      case Selecto.Tenant.Prefix.table_function(selecto, spec) do
        {:ok, name} -> name
        {:error, error} -> Selecto.Builder.ScopeRefusal.unsupported!(error)
      end

    spec_args = Map.get(spec, :args, [])

    {arg_iodata_parts, join, param} =
      Enum.zip(args, spec_args)
      |> Enum.reduce({[], [], []}, fn {arg, arg_spec}, {select_acc, join_acc, param_acc} ->
        {s_iodata, j, p} = prep_udf_arg(selecto, arg, arg_spec, retarget_aliases)

        {
          [s_iodata | select_acc],
          Enum.reverse(List.wrap(j), join_acc),
          Enum.reverse(p, param_acc)
        }
      end)

    arg_iodata_parts = Enum.reverse(arg_iodata_parts)
    join = Enum.reverse(join)
    param = Enum.reverse(param)

    args_iodata =
      case arg_iodata_parts do
        [] -> []
        parts -> Enum.intersperse(parts, ", ")
      end

    {[Provenance.reference(sql_name), "(", args_iodata, ")"], join, param}
  end

  # Handle structured JSON path selectors.
  defp prep_json_selector(selecto, column, path, retarget_aliases) do
    domain = selecto.config

    # Get schema info for type casting
    cast = domain |> Json.path_type(column, path) |> Json.cast_for_type()

    # Get the table alias
    conf = Selecto.field(selecto, column)

    join_alias =
      if conf do
        Map.get(retarget_aliases, conf.requires_join, conf.requires_join)
      else
        :selecto_root
      end

    # Build the extraction expression
    table_alias_str = get_table_alias_string(selecto, join_alias)

    extraction =
      Json.build_extraction(column, path,
        as_text: true,
        table_alias: table_alias_str,
        cast: cast,
        adapter: Map.fetch!(selecto, :adapter)
      )

    requires_join = if conf, do: conf.requires_join, else: :selecto_root
    {[extraction], requires_join, []}
  end

  # Standard field resolution for non-JSON paths.
  defp prep_regular_selector(selecto, selector, retarget_aliases) do
    # First check if it's a dynamic column (from UNNEST, CTE, etc.)
    set = Map.get(selecto, :set)
    dynamic_columns = if is_map(set), do: Map.get(set, :dynamic_columns, %{}), else: %{}

    if map_size(dynamic_columns) > 0 and Map.has_key?(dynamic_columns, selector) do
      {[Provenance.reference(selector)], :selecto_root, []}
    else
      conf =
        case lookup_config_column(selecto, selector) do
          nil -> Selecto.field(selecto, selector)
          found -> found
        end

      if conf == nil do
        raise build_missing_field_error(selecto, selector, dynamic_columns)
      end

      prep_configured_selector(selecto, selector, retarget_aliases, conf)
    end
  end

  defp display_fallback_sql(_selecto, :selecto_root, _join_alias, _field, _retarget_aliases),
    do: nil

  defp display_fallback_sql(selecto, join_id, join_alias, field, retarget_aliases) do
    joins = selecto.config.joins || %{}
    join = Map.get(joins, join_id) || Map.get(joins, to_string(join_id))

    if is_map(join) and Map.get(join, :join_type) == :star_dimension and
         Map.get(join, :display_fallback) in [:dimension_key, "dimension_key"] and
         to_string(field) == to_string(Map.get(join, :display_field, :name)) do
      owner_alias = Map.get(retarget_aliases, join.requires_join, join.requires_join)
      key_sql = build_selector_string(selecto, owner_alias, join.owner_key)
      display_sql = build_selector_string(selecto, join_alias, field)
      ["COALESCE(", display_sql, ", ", normalize_fallback_key(selecto, join, key_sql), ")"]
    end
  end

  defp normalize_fallback_key(selecto, join, key_sql) do
    columns =
      if join.requires_join == :selecto_root,
        do: get_in(selecto.domain, [:source, :columns]) || %{},
        else: get_in(selecto.config.joins, [join.requires_join, :fields]) || %{}

    column =
      Map.get(columns, join.owner_key) || Map.get(columns, to_string(join.owner_key)) || %{}

    case Map.get(column, :text_case) || Map.get(column, "text_case") do
      value when value in [:uppercase, "uppercase"] -> ["UPPER(", key_sql, ")"]
      value when value in [:lowercase, "lowercase"] -> ["LOWER(", key_sql, ")"]
      _ -> key_sql
    end
  end

  defp lookup_config_column(selecto, selector) do
    columns = Map.get(selecto.config, :columns, %{})

    case Map.get(columns, selector) do
      nil ->
        case safe_existing_atom(selector) do
          nil -> nil
          atom_key -> Map.get(columns, atom_key)
        end

      conf ->
        conf
    end
  end

  defp safe_existing_atom(selector) when is_binary(selector) do
    String.to_existing_atom(selector)
  rescue
    ArgumentError -> nil
  end

  defp build_missing_field_error(selecto, selector, dynamic_columns) do
    selecto = Provenance.outside_body(selecto)
    selector_str = to_string(selector)

    available_fields =
      (Map.keys(selecto.config.columns || %{}) ++ Map.keys(dynamic_columns))
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> Enum.sort()

    suggestions =
      case Selecto.field_suggestions(selecto, selector_str) do
        [] -> fuzzy_suggestions(selector_str, available_fields, 5)
        list -> list
      end

    computed_aliases = computed_aliases(selecto)
    computed_alias_hint? = selector_str in computed_aliases

    suggestion_text =
      case suggestions do
        [] -> "No close field suggestions found."
        list -> "Did you mean: #{Enum.join(list, ", ")}"
      end

    computed_hint_text =
      if computed_alias_hint? do
        "\nHint: '#{selector_str}' matches a computed alias. In selectors/shapes use explicit source expressions (for example {:field, \"metadata.some_path\", \"#{selector_str}\"})."
      else
        ""
      end

    "Field '#{selector_str}' not found in selecto configuration. " <>
      suggestion_text <>
      computed_hint_text <>
      "\nAvailable fields: #{inspect(available_fields)}"
  end

  defp fuzzy_suggestions(term, candidates, limit) do
    candidates
    |> Enum.map(fn candidate ->
      {candidate, String.jaro_distance(String.downcase(candidate), String.downcase(term))}
    end)
    |> Enum.sort_by(fn {_candidate, score} -> score end, :desc)
    |> Enum.filter(fn {_candidate, score} -> score >= 0.72 end)
    |> Enum.take(limit)
    |> Enum.map(fn {candidate, _score} -> candidate end)
  end

  defp computed_aliases(selecto) do
    json_aliases =
      selecto.set
      |> Map.get(:json_selects, [])
      |> Enum.map(&Map.get(&1, :alias))

    array_aliases =
      selecto.set
      |> Map.get(:array_operations, [])
      |> Enum.map(&Map.get(&1, :alias))

    window_aliases =
      selecto.set
      |> Map.get(:window_functions, [])
      |> Enum.map(&Map.get(&1, :alias))

    (json_aliases ++ array_aliases ++ window_aliases)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # Get the table alias used for structured JSON extraction.
  defp get_table_alias_string(_selecto, nil), do: nil
  defp get_table_alias_string(_selecto, :selecto_root), do: "selecto_root"
  defp get_table_alias_string(_selecto, alias) when is_binary(alias), do: alias
  defp get_table_alias_string(_selecto, alias) when is_atom(alias), do: Atom.to_string(alias)

  ### make the builder build the dynamic so we can use same parts for SQL

  # Future feature: subquery and array operations
  # See advanced SQL functions library for current implementation

  # # CASE ... {:case, %{{...filter...}}=>val, cond2=>val, :else=>val}}
  # def build(selecto, {:case, _field, _case_map}) do
  #   {query, aliases}
  # end

  # TODO - other data types- float, decimal

  # Case for func call with field as arg
  ## Check for SQL INJ TODO
  ## TODO allow for func call args
  ## TODO variant for multi-argument aggregates and grouping.
  ## ^^ and mixed lit/field args - field as list?

  # Phase 4: iodata-based build functions (now main functions)

  # build/2 functions
  def build(selecto, {:row, fields, as}) do
    build(selecto, {:row, fields, as}, %{})
  end

  def build(selecto, {:field, field, as}) do
    build(selecto, {:field, field, as}, %{})
  end

  def build(selecto, field) do
    build(selecto, field, %{})
  end

  # build/3 functions
  def build(selecto, {:row, fields, as}, retarget_aliases) do
    {select_parts, join, param} =
      Enum.reduce(List.wrap(fields), {[], [], []}, fn f, {select, join, param} ->
        {s_iodata, j, p} = prep_selector(selecto, f, retarget_aliases)
        {[s_iodata | select], Enum.reverse(List.wrap(j), join), Enum.reverse(p, param)}
      end)

    select_parts = Enum.reverse(select_parts)
    join = Enum.reverse(join)
    param = Enum.reverse(param)

    row_iodata = ["row( ", Enum.intersperse(select_parts, ", "), " )"]
    {row_iodata, join, param, as}
  end

  def build(selecto, {:field, field, as}, retarget_aliases) do
    {select_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    {select_iodata, join, param, as}
  end

  def build(selecto, {:window, call, opts} = window, retarget_aliases)
      when is_tuple(call) and is_list(opts) do
    {select_iodata, join, param} = prep_selector(selecto, window, retarget_aliases)
    {select_iodata, join, param, Keyword.get(opts, :as) || generated_alias()}
  end

  def build(selecto, {:func, func_name, args, opts}, retarget_aliases) when is_list(opts) do
    as = Keyword.get(opts, :as, generated_alias())

    {select_iodata, join, param} =
      prep_selector(selecto, {:func, func_name, args, opts}, retarget_aliases)

    {select_iodata, join, param, as}
  end

  def build(selecto, field, retarget_aliases) when is_binary(field) or is_atom(field) do
    {select_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    {select_iodata, join, param, alias_from_selector(field)}
  end

  def build(selecto, field, retarget_aliases) do
    {select_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    {select_iodata, join, param, generated_alias()}
  end

  # build/4 functions
  def build(selecto, field, as, retarget_aliases) do
    {select_iodata, join, param} = prep_selector(selecto, field, retarget_aliases)
    {select_iodata, join, param, as}
  end

  # Phase 1: Custom Column Safety Helper Functions

  defp get_available_fields(selecto) do
    # Get all available fields from source and joins
    source_fields = Map.keys(selecto.config.columns || %{})
    join_fields = get_join_fields(selecto.config.joins || %{})
    # New: CTE field availability
    cte_fields = get_cte_fields(selecto)

    source_fields ++ join_fields ++ cte_fields
  end

  defp normalize_function_args(args, distinct_opt) do
    args_list = List.wrap(args)

    {distinct, normalized} =
      case args_list do
        [head | tail] when is_binary(head) ->
          if String.upcase(head) == "DISTINCT" do
            {true, tail}
          else
            {to_boolean(distinct_opt), args_list}
          end

        _ ->
          {to_boolean(distinct_opt), args_list}
      end

    normalized_args =
      Enum.map(normalized, fn
        "*" -> {:literal, "*"}
        arg -> arg
      end)

    {distinct, normalized_args}
  end

  # The least and greatest time of a column that keeps times as text.
  defp aggregate_plan(selecto, func, selector, sql, _retarget_aliases)
       when func in [:min, :max] do
    {[sql], wrap} = TimeText.extreme(selecto, func, [selector], [sql])
    {sql, wrap, [], []}
  end

  defp aggregate_plan(selecto, func, selector, sql, retarget_aliases),
    do: FloatAggregate.plan(selecto, func, selector, sql, retarget_aliases)

  defp build_function_selector(selecto, func_name, args, distinct, filter, retarget_aliases) do
    {arg_iodata_parts, join, param} =
      Enum.reduce(args, {[], [], []}, fn arg, {select_acc, join_acc, param_acc} ->
        {s_iodata, j, p} = prep_selector(selecto, arg, retarget_aliases)

        {
          [s_iodata | select_acc],
          Enum.reverse(List.wrap(j), join_acc),
          Enum.reverse(p, param_acc)
        }
      end)

    join = Enum.reverse(join)
    param = Enum.reverse(param)

    {arg_iodata_parts, wrap} =
      function_times(selecto, func_name, args, Enum.reverse(arg_iodata_parts), distinct)

    function_name = sql_function_name(selecto, func_name)

    args_iodata =
      case arg_iodata_parts do
        [] -> []
        parts -> Enum.intersperse(parts, ", ")
      end

    function_args =
      if distinct and arg_iodata_parts != [] do
        ["DISTINCT ", args_iodata]
      else
        args_iodata
      end

    function_call_iodata = [function_name, "(", function_args, ")"]

    if is_nil(filter) do
      {wrap.(function_call_iodata), join, param}
    else
      {join_w, filters_iodata, param_w} =
        Where.build(selecto, {:and, List.wrap(filter)})

      filter_iodata =
        build_filtered_aggregate_iodata(
          selecto,
          function_name,
          arg_iodata_parts,
          distinct,
          filters_iodata,
          function_call_iodata
        )

      {wrap.(filter_iodata), List.wrap(join) ++ List.wrap(join_w), param ++ param_w}
    end
  end

  defp function_times(selecto, func_name, [selector] = args, [sql] = parts, distinct) do
    case String.downcase(to_string(func_name)) do
      "min" ->
        TimeText.extreme(selecto, :min, args, parts)

      "max" ->
        TimeText.extreme(selecto, :max, args, parts)

      "count" when distinct == true ->
        {[TimeText.key(selecto, selector, sql)], &Function.identity/1}

      _other when distinct == true ->
        {[TimeText.canonical(selecto, selector, sql)], &Function.identity/1}

      _other ->
        {parts, &Function.identity/1}
    end
  end

  defp function_times(_selecto, _func_name, _args, parts, _distinct),
    do: {parts, &Function.identity/1}

  defp prep_udf_arg(selecto, arg, arg_spec, retarget_aliases) do
    case Map.get(arg_spec, :source) || Map.get(arg_spec, "source") do
      :selector ->
        prep_selector(selecto, arg, retarget_aliases)

      :value ->
        prep_udf_value_arg(selecto, arg, retarget_aliases)

      :literal ->
        prep_udf_literal_arg(selecto, arg, retarget_aliases)

      other ->
        raise ArgumentError, "Unsupported UDF arg source: #{inspect(other)}"
    end
  end

  defp prep_udf_value_arg(_selecto, {:param, value}, _retarget_aliases) do
    {{:param, value}, :selecto_root, [value]}
  end

  defp prep_udf_value_arg(selecto, {:literal, value}, retarget_aliases) do
    prep_selector(selecto, {:literal, value}, retarget_aliases)
  end

  defp prep_udf_value_arg(_selecto, arg, _retarget_aliases)
       when is_binary(arg) or is_atom(arg) or is_number(arg) or is_boolean(arg) or is_nil(arg) or
              is_list(arg) or is_map(arg) do
    {{:param, arg}, :selecto_root, [arg]}
  end

  defp prep_udf_value_arg(_selecto, arg, _retarget_aliases) do
    raise ArgumentError,
          "UDF value args must be raw values, {:param, value}, or {:literal, value}. Got: #{inspect(arg)}"
  end

  defp prep_udf_literal_arg(selecto, {:literal, value}, retarget_aliases) do
    prep_selector(selecto, {:literal, value}, retarget_aliases)
  end

  defp prep_udf_literal_arg(selecto, arg, retarget_aliases)
       when is_binary(arg) or is_atom(arg) or is_number(arg) or is_boolean(arg) or is_nil(arg) do
    prep_selector(selecto, {:literal, arg}, retarget_aliases)
  end

  defp prep_udf_literal_arg(_selecto, arg, _retarget_aliases) do
    raise ArgumentError,
          "UDF literal args must be literal values or {:literal, value}. Got: #{inspect(arg)}"
  end

  defp build_filtered_aggregate_iodata(
         selecto,
         function_name,
         args,
         distinct,
         filters,
         fallback \\ nil
       ) do
    fragment = %Selecto.Dialect.Query.Aggregate{
      function: function_name,
      arguments: args,
      distinct: distinct,
      filter: filters,
      fallback: fallback
    }

    case Selecto.DialectSupport.render_filtered_aggregate(selecto.adapter, fragment, selecto) do
      {:ok, sql} ->
        sql

      {:error, error} ->
        ScopeRefusal.unsupported!(error)

      :not_implemented ->
        standard_filtered_aggregate_iodata(
          selecto,
          function_name,
          args,
          distinct,
          filters,
          fallback
        )
    end
  end

  defp standard_filtered_aggregate_iodata(
         _selecto,
         function_name,
         arg_iodata_parts,
         _distinct,
         filters_iodata,
         fallback_iodata
       ) do
    function_call_iodata = fallback_iodata || [function_name, "(", arg_iodata_parts, ")"]
    [function_call_iodata, " FILTER (where ", filters_iodata, ")"]
  end

  defp to_boolean(value) when value in [true, false], do: value
  defp to_boolean(_value), do: false

  # Their results cannot depend on the session's zone or date. Any other name is
  # the host's, and may (`current_date`, `date_trunc`): that read keeps its sample.
  @clock_free_functions ~w(count sum avg min max upper lower trim ltrim rtrim length
                           abs ceil floor round sqrt power mod)

  defp sql_function_name(selecto, func_name) do
    name = func_name |> to_string() |> check_string()
    :ok = Selecto.Policy.Functions.ensure_allowed!(selecto, name)

    cond do
      function = Statistics.dispersion_function(name) ->
        dispersion_name(selecto, function, name)

      String.downcase(name) in @clock_free_functions ->
        name

      true ->
        Selecto.ReadClock.require_clock!()
        name
    end
  end

  # As written, unless the adapter needs another name for that estimator.
  defp dispersion_name(selecto, function, written) do
    name = Statistics.dispersion_name!(selecto, function)
    if name == String.downcase(written), do: written, else: check_string(name)
  end

  defp regular_selector?(selector, domain) when is_binary(selector) do
    case :binary.match(selector, ".") do
      :nomatch ->
        true

      {dot_index, 1} ->
        first = binary_part(selector, 0, dot_index)

        case Map.get(Map.get(domain, :columns, %{}), first) do
          %{type: type} when type in [:json, :jsonb] -> false
          _ -> true
        end
    end
  end

  defp generated_alias do
    UUID.uuid4()
  end

  defp alias_from_selector(field) when is_atom(field),
    do: alias_from_selector(Atom.to_string(field))

  defp alias_from_selector(field) when is_binary(field) do
    field
    |> String.split(".")
    |> List.last()
  end

  defp get_join_fields(joins) do
    Enum.flat_map(joins, fn {join_id, join_config} ->
      case Map.get(join_config, :fields, %{}) do
        fields when is_map(fields) -> Map.keys(fields)
        _ -> []
      end
      |> Enum.map(&"#{join_id}.#{&1}")
    end)
  end

  defp get_cte_fields(selecto) do
    selecto
    |> Map.get(:set, %{})
    |> Map.get(:ctes, [])
    |> Enum.flat_map(fn cte_spec ->
      cte_fields(cte_spec)
    end)
  end

  defp validate_field_references(selecto, field_mappings, available_fields) do
    # Ensure all field references in mappings exist
    Enum.each(field_mappings, fn {_placeholder, field_ref} ->
      case validate_field_exists(selecto, field_ref, available_fields) do
        :ok ->
          :ok

        {:error, reason} ->
          raise ArgumentError, "Invalid field reference '#{field_ref}' in custom SQL: #{reason}"
      end
    end)
  end

  defp validate_field_exists(selecto, field_ref, available_fields) do
    cond do
      field_ref in available_fields ->
        :ok

      is_binary(field_ref) and String.contains?(field_ref, ".") ->
        # Check if it's a valid qualified field reference, including permissive CTE fields
        validate_qualified_field(selecto, field_ref, available_fields)

      true ->
        {:error, "field not found in source columns"}
    end
  end

  defp cte_exists?(selecto, cte_name) do
    selecto
    |> Map.get(:set, %{})
    |> Map.get(:ctes, [])
    |> Enum.any?(fn cte -> Map.get(cte, :name) == cte_name end)
  end

  defp cte_field_allowed?(selecto, cte_name, field_name) do
    cte_spec =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:ctes, [])
      |> Enum.find(fn cte -> Map.get(cte, :name) == cte_name end)

    case cte_spec do
      nil ->
        false

      spec ->
        case Map.get(spec, :columns) do
          nil -> false
          [] -> false
          cols when is_list(cols) -> field_name in Enum.map(cols, &to_string/1)
          _ -> false
        end
    end
  end

  defp substitute_field_references(sql_template, field_mappings, selecto)
       when is_binary(sql_template) do
    # Safely replace {{field}} placeholders with actual field references
    Enum.reduce(field_mappings, sql_template, fn {placeholder, field_ref}, acc_sql ->
      safe_field_reference = build_safe_field_reference(field_ref, selecto)
      String.replace(acc_sql, "{{#{placeholder}}}", safe_field_reference)
    end)
  end

  defp substitute_field_references(sql_template, field_mappings, selecto)
       when is_list(sql_template) do
    Enum.map(sql_template, &substitute_field_references(&1, field_mappings, selecto))
  end

  defp substitute_field_references({:param, _value} = marker, _field_mappings, _selecto),
    do: marker

  defp substitute_field_references(other, _field_mappings, _selecto), do: other

  defp build_safe_field_reference(field_ref, selecto) do
    case String.split(to_string(field_ref), ".", parts: 2) do
      [field] ->
        [
          Helpers.quote_identifier(selecto, "selecto_root"),
          ".",
          Helpers.quote_identifier(selecto, field)
        ]
        |> IO.iodata_to_binary()

      [source, field] ->
        [
          Helpers.quote_identifier(selecto, source),
          ".",
          Helpers.quote_identifier(selecto, field)
        ]
        |> IO.iodata_to_binary()

      _ ->
        raise ArgumentError, "Invalid field reference '#{inspect(field_ref)}' in custom SQL"
    end
  end

  # Simple bucket range parser for use in SQL generation
  defp parse_bucket_ranges_simple(ranges_string) when is_binary(ranges_string) do
    ranges_string
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&parse_single_range_simple/1)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_bucket_ranges_simple(_), do: []

  defp parse_single_range_simple(range) do
    cond do
      # Single value like "1"
      String.match?(range, ~r/^\d+$/) ->
        val = String.to_integer(range)
        {val, val, "#{val}"}

      # Range like "2-5"
      String.match?(range, ~r/^\d+-\d+$/) ->
        [min_str, max_str] = String.split(range, "-")
        min = String.to_integer(min_str)
        max = String.to_integer(max_str)
        {min, max, "#{min}-#{max}"}

      # Open-ended range like "15+"
      String.match?(range, ~r/^\d+\+$/) ->
        min = range |> String.replace("+", "") |> String.to_integer()
        {min, :infinity, "#{min}+"}

      # Open-ended range like "-5" (up to 5)
      String.match?(range, ~r/^-\d+$/) ->
        max = range |> String.replace("-", "") |> String.to_integer()
        {:negative_infinity, max, "≤#{max}"}

      true ->
        nil
    end
  end

  defp own_reference?(field_ref),
    do: not match?([_relation, _column], String.split(field_ref, "."))

  # A reference is written into the SQL, so each part must be a plain name and
  # is quoted as one. `__selecto_outer__.` is the marker a LATERAL join replaces
  # with the enclosing query's root alias, so it stays as written.
  defp normalize_ref_field(selecto, field_ref) do
    segments = String.split(field_ref, ".")

    unless Enum.all?(segments, &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, &1)),
      do: raise(ArgumentError, "Invalid field reference #{inspect(field_ref, limit: 5)}")

    source_table = Selecto.source_table(selecto)

    case segments do
      [field_name] ->
        refuse_withheld_reference!(selecto, field_name)
        ref_name(selecto, field_name)

      segments ->
        {relation, [field_name]} = Enum.split(segments, -1)

        if Enum.join(relation, ".") in ["selecto_root", source_table] do
          ["__selecto_outer__.", ref_name(selecto, field_name)]
        else
          segments
          |> relation_and_column(field_ref)
          |> Enum.map(&ref_name(selecto, &1))
          |> Enum.intersperse(".")
        end
    end
  end

  # A field of a query around this one, joined there over several associations.
  # Any other name is that of a relation in the SQL and a column.
  defp relation_and_column(segments, path) do
    case Enclosing.column(path) do
      {relation, column} -> [relation, column]
      nil -> segments
    end
  end

  defp ref_name(selecto, name), do: Selecto.SqlName.name(Map.get(selecto, :adapter), name)

  # The query API has refused this already; a filter placed in the query's
  # state directly has not been validated.
  defp refuse_withheld_reference!(selecto, field_name) do
    if Selecto.QueryValidator.withheld_field?(selecto, field_name),
      do: raise(ArgumentError, "Field '#{field_name}' not found")
  end

  defp compile_value(selecto, ["field", path], retarget_aliases),
    do: prep_selector(selecto, path, retarget_aliases) |> wrap_joins()

  defp compile_value(selecto, ["literal", value, type], retarget_aliases)
       when is_binary(value) and type in ["utc_datetime", "stored_instant"] do
    literal = Instant.literal(selecto, value, type == "stored_instant")
    {sql, _join, params} = prep_selector(selecto, literal, retarget_aliases)

    if Instant.zones?(selecto) and not match?({:param, _value}, literal),
      do: {sql, [], params},
      else: {computed_cast!(selecto, sql, "utc_datetime"), [], params}
  end

  defp compile_value(selecto, ["literal", value, type], retarget_aliases) do
    {param, _join, params} = prep_selector(selecto, {:param, value}, retarget_aliases)

    {computed_cast!(selecto, param, type), [], params}
  end

  defp compile_value(selecto, ["coalesce" | values] = coalesce, retarget_aliases) do
    values = Instant.value_operands(selecto, values)
    {parts, joins, params} = compile_values(selecto, values, retarget_aliases)
    parts = read_instants(selecto, coalesce, values, parts)
    {["COALESCE(", Enum.intersperse(parts, ", "), ")"], joins, params}
  end

  defp compile_value(selecto, ["nullif" | values], retarget_aliases) do
    values = Instant.value_operands(selecto, values)
    values = if collates?(selecto), do: Enum.map(values, &uncast_text/1), else: values
    {parts, joins, params} = compile_values(selecto, values, retarget_aliases)

    if times = TimeText.nullif(selecto, Enum.map(values, &{:computed_value, &1}), parts) do
      {times, joins, bound_values(times)}
    else
      [value, null] = read_instants(selecto, ["nullif" | values], values, parts)
      {["NULLIF(", value, ", ", null, ")"], joins, params}
    end
  end

  defp compile_value(selecto, ["text", value], retarget_aliases) do
    {param, _join, params} = prep_selector(selecto, {:param, value}, retarget_aliases)
    {param, [], params}
  end

  defp compile_value(selecto, ["concat" | values], retarget_aliases) do
    {parts, joins, params} =
      values
      |> Enum.map(&["cast", &1, "string"])
      |> then(&compile_values(selecto, &1, retarget_aliases))

    {["CONCAT(", Enum.intersperse(parts, ", "), ")"], joins, params}
  end

  defp compile_value(selecto, ["divide", left, right], retarget_aliases) do
    {[l, r], joins, params} = compile_values(selecto, [left, right], retarget_aliases)

    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
      {render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
         operation: :divide,
         expression: [l, r],
         type: "decimal"
       }), joins, params}
    else
      {[
         "(",
         computed_cast!(selecto, l, "decimal"),
         " / ",
         computed_cast!(selecto, r, "decimal"),
         ")"
       ], joins, params}
    end
  end

  defp compile_value(selecto, ["round", value, places], retarget_aliases)
       when is_integer(places) do
    {[compiled], joins, params} = compile_values(selecto, [value], retarget_aliases)

    {[
       "ROUND(",
       computed_cast!(selecto, compiled, "decimal"),
       ", ",
       Integer.to_string(places),
       ")"
     ], joins, params}
  end

  defp compile_value(selecto, [op, left, right], retarget_aliases)
       when op in ["add", "subtract", "multiply"] do
    symbol = %{"add" => " + ", "subtract" => " - ", "multiply" => " * "}[op]
    {[l, r], joins, params} = compile_values(selecto, [left, right], retarget_aliases)
    {["(", l, symbol, r, ")"], joins, params}
  end

  # Whole calendar days from the first operand to the second; the date
  # arithmetic is the dialect's.
  defp compile_value(selecto, ["now"], _retarget_aliases) do
    {Selecto.ReadClock.now_sql(selecto), [], []}
  end

  defp compile_value(selecto, ["clamp_zero", value], aliases) do
    {sql, joins, params} = compile_value(selecto, value, aliases)
    {["CASE WHEN ", sql, " < 0 THEN 0 ELSE ", sql, " END"], joins, params ++ params}
  end

  defp compile_value(selecto, ["temporal_coalesce" | operands], aliases) do
    compile_temporal_value(selecto, ["temporal_coalesce" | operands], aliases, :local)
  end

  defp compile_value(selecto, [op, start, finish], aliases)
       when op in ~w(days_between hours_between fractional_days_between) do
    mode =
      cond do
        op == "days_between" -> :calendar
        Enum.any?([start, finish], &names_day?(selecto, &1)) -> :day_start
        true -> :elapsed
      end

    {operands, joins, params} =
      compile_temporal_values(selecto, [start, finish], aliases, mode)

    operands =
      if op == "days_between",
        do: align_instants(selecto, [start, finish], operands, :calendar),
        else: operands

    operation =
      %{
        "days_between" => :days_between,
        "hours_between" => :hours_between,
        "fractional_days_between" => :fractional_days_between
      }[op]

    {render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
       operation: operation,
       expression: operands,
       type: if(op == "days_between", do: "integer", else: "decimal")
     }), joins, params}
  end

  defp compile_value(selecto, [op, value], retarget_aliases) when op in ["lower", "upper"] do
    {sql, joins, params} = compile_value(selecto, value, retarget_aliases)
    {[String.upcase(op), "(", sql, ")"], joins, params}
  end

  defp compile_value(selecto, ["cast", ["literal", value | _type], "utc_datetime"], aliases)
       when is_binary(value),
       do: compile_value(selecto, ["literal", value, "utc_datetime"], aliases)

  # A string literal whose type was inferred, directly under a cast: a dialect
  # that converts literals from text goes straight to the target; the others
  # keep their cast of the inferred type, whose conversion is their dialect's.
  defp compile_value(
         selecto,
         ["cast", ["literal", value, inferred, "inferred"], type],
         retarget_aliases
       ) do
    {param, _join, params} = prep_selector(selecto, {:param, value}, retarget_aliases)

    expression =
      if Selecto.DialectSupport.literal_casts_from_text?(selecto.adapter),
        do: param,
        else: computed_cast!(selecto, param, inferred)

    {computed_cast!(selecto, expression, type), [], params}
  end

  defp compile_value(selecto, ["cast", value, type], retarget_aliases) do
    {sql, joins, params} = compile_value(selecto, value, retarget_aliases)
    sql = Instant.read(selecto, {:computed_value, value}, sql)

    cond do
      type == "utc_datetime" ->
        sql = Instant.cast(selecto, value, sql)
        {sql, joins, bound_values(sql)}

      type == "date" and Instant.instant_value?(selecto, value) ->
        {Instant.date(selecto, sql), joins, params}

      type == "string" and Instant.instant_value?(selecto, value) ->
        offset = instant_offset(selecto, {:computed_value, value}, retarget_aliases)
        sql = Instant.text(selecto, sql, offset)
        {sql, joins, bound_values(sql)}

      true ->
        {computed_cast!(selecto, sql, type), joins, params}
    end
  end

  defp compile_value(selecto, ["json_text", path, segments], retarget_aliases) do
    {field, joins, params} = compile_value(selecto, ["field", path], retarget_aliases)

    {markers, segment_params} =
      Enum.reduce(segments, {[], []}, fn segment, {markers, acc} ->
        {marker, _join, param} = prep_selector(selecto, {:param, segment}, retarget_aliases)
        {markers ++ [marker], acc ++ param}
      end)

    fragment = %Selecto.Dialect.ComputedValue{
      operation: :json_text,
      expression: field,
      path: markers
    }

    {render_computed_value!(selecto, fragment), joins, params ++ segment_params}
  end

  defp compile_value(selecto, ["case" | branches] = expression, retarget_aliases) do
    results = Instant.value_operands(selecto, Enum.map(branches, &List.last/1))

    branches =
      Enum.zip_with(branches, results, fn [when_or_else, _value], value ->
        [when_or_else, value]
      end)

    result = fn value ->
      {sql, joins, params} = compile_value(selecto, value, retarget_aliases)
      [sql] = read_instants(selecto, expression, [value], [sql])
      {sql, joins, params}
    end

    {parts, joins, params} =
      Enum.reduce(branches, {[], [], []}, fn
        ["else", value], {parts, joins, params} ->
          {sql, j, p} = result.(value)
          {parts ++ [["ELSE ", sql]], joins ++ j, params ++ p}

        [condition, value], {parts, joins, params} ->
          filter = ComputedPredicates.to_filter(condition)
          {join_w, predicate, param_w} = Where.build(selecto, filter)
          {sql, j, p} = result.(value)

          {parts ++ [["WHEN ", predicate, " THEN ", sql]], joins ++ List.wrap(join_w) ++ j,
           params ++ param_w ++ p}
      end)

    {["CASE ", Enum.intersperse(parts, " "), " END"], joins, params}
  end

  # Whether the text of an instant has an offset: it does unless everything that
  # it is made of is stored without a zone. DuckDB can look at a column whose
  # storage the domain does not declare.
  defp instant_offset(selecto, selector, aliases) do
    parts = Instant.parts(selecto, selector)

    cond do
      true in parts ->
        true

      fields = Enum.filter(parts, &is_binary/1) |> Enum.uniq() |> non_empty() ->
        keys = group_keys(selecto.set.group_by)
        grouped? = Enum.any?(keys, &holds?(computed_form(selector), &1))

        types =
          Enum.map(fields, fn field ->
            {sql, _joins, _params} = prep_selector(selecto, field, aliases)

            # Beside a key made of several columns, the columns are not grouped.
            if grouped? and ["field", field] not in keys,
              do: ["any_value(typeof(", sql, "))"],
              else: ["typeof(", sql, ")"]
          end)

        ["'TIMESTAMP WITH TIME ZONE' IN (", Enum.intersperse(types, ", "), ")"]

      true ->
        false
    end
  end

  # The group keys of the query, as the operands of a computed value.
  defp group_keys(keys) when is_list(keys), do: Enum.flat_map(keys, &group_keys/1)

  defp group_keys({sets, keys}) when sets in [:rollup, :cube, :grouping_sets, :grouping_set],
    do: group_keys(keys)

  defp group_keys(key), do: [computed_form(key)]

  defp computed_form(selector) do
    {:computed_value, ["cast", value, "string"]} = Selecto.Expr.cast(selector, :string)
    value
  rescue
    ArgumentError -> selector
  end

  defp holds?(value, value), do: true
  defp holds?(values, value) when is_list(values), do: Enum.any?(values, &holds?(&1, value))
  defp holds?(_value, _key), do: false

  defp non_empty([]), do: nil
  defp non_empty(list), do: list

  # The parts of an expression that comes out with a zone are read as instants.
  defp read_instants(selecto, expression, values, parts) do
    if Instant.value_kind(selecto, expression) == :zoned,
      do: Enum.zip_with(values, parts, &Instant.read(selecto, {:computed_value, &1}, &2)),
      else: parts
  end

  defp compile_values(selecto, values, retarget_aliases) do
    Enum.reduce(values, {[], [], []}, fn value, {parts, joins, params} ->
      {sql, j, p} = compile_value(selecto, value, retarget_aliases)
      {parts ++ [sql], joins ++ j, params ++ p}
    end)
  end

  # A cast may name its operand more than once, and then binds its values again.
  @doc false
  @spec bound_values(Selecto.SQL.Params.fragment()) :: [term()]
  def bound_values({:param, value}), do: [value]
  def bound_values(sql) when is_list(sql), do: Enum.flat_map(sql, &bound_values/1)
  def bound_values(_sql), do: []

  # A cast gives text a binary collation on MySQL and MariaDB. Compared without
  # one, it goes by the collation of the column, as in a filter.
  defp collates?(selecto),
    do: Selecto.AdapterSupport.adapter_name(selecto.adapter) in [:mysql, :mariadb]

  defp uncast_text(["literal", value, "string"]), do: ["text", value]
  defp uncast_text(["coalesce" | values]), do: ["coalesce" | Enum.map(values, &uncast_text/1)]
  defp uncast_text(value), do: value

  defp calendar_field_sql(selecto, field, expression) when is_binary(field) do
    conf = Selecto.field(selecto, field)
    zone = Selecto.ReadClock.context(selecto)[:timezone]

    if is_binary(zone) and
         conf[:type] in [:utc_datetime, :utc_datetime_usec, :epoch_datetime] do
      if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :duckdb do
        # Formatting yields text and its public formatting SPI need not support
        # zone conversion.
        instant = Instant.read(selecto, field, expression)

        local =
          render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
            operation: :local_clock,
            expression: instant,
            path: [Selecto.ReadClock.zone_literal(zone)]
          })

        Selecto.ReadClock.render!(selecto, :cast, local, "date")
      else
        options = read_clock_format_options(selecto, field, %{}) |> Map.put(:format, "YYYY-MM-DD")

        fragment = %DateTimeOperation{
          operation: :format,
          clause: :select,
          expression: expression,
          options: options
        }

        case Selecto.DialectSupport.render_datetime_operation(selecto.adapter, fragment, selecto) do
          {:ok, {sql, []}} -> sql
          {:ok, sql} -> sql
          {:error, error} -> ScopeRefusal.unsupported!(error)
        end
      end
    else
      expression
    end
  end

  defp calendar_field_sql(_selecto, _field, expression), do: expression

  defp read_clock_format_options(selecto, field, options) when is_binary(field) do
    zone = Selecto.ReadClock.context(selecto)[:timezone]
    type = Selecto.field(selecto, field)[:type]
    backend = Selecto.AdapterSupport.adapter_name(selecto.adapter)

    if is_binary(zone) and type in [:utc_datetime, :utc_datetime_usec] and
         (backend == :postgresql or zone not in ["UTC", "Etc/UTC"]) do
      source_type =
        if Selecto.field(selecto, field)[:storage] in [:naive_utc, "naive_utc"],
          do: :naive_datetime,
          else: :utc_datetime

      options |> Map.put_new(:timezone, zone) |> Map.put_new(:source_type, source_type)
    else
      options
    end
  end

  defp read_clock_format_options(_selecto, _field, options), do: options

  defp computed_cast!(selecto, expression, type) do
    render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
      operation: :cast,
      expression: expression,
      type: type
    })
  end

  defp bound_ranges(selecto, :date_relative_ranges, ranges) do
    if Selecto.ReadClock.calendar_context?(selecto) do
      Enum.map(ranges, fn
        {"today", "today", _} -> {0, 0, "Today"}
        {"yesterday", "yesterday", _} -> {1, 1, "Yesterday"}
        {"tomorrow", "tomorrow", _} -> {-1, -1, "Tomorrow"}
        range -> range
      end)
    else
      ranges
    end
  end

  defp bound_ranges(_, _, ranges), do: ranges

  defp bound_bucket(selecto, kind, expression, options) do
    if kind in [:elapsed_days_ranges, :date_relative_ranges, :month_ranges] and
         Selecto.ReadClock.calendar_context?(selecto) do
      if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :duckdb,
        do: Selecto.ReadClock.invalid!("DuckDB does not support relative bucket kinds")

      operation = if kind == :month_ranges, do: :months_between, else: :days_between

      value =
        render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
          operation: operation,
          expression: [expression, Selecto.ReadClock.date_sql(selecto)],
          type: "integer"
        })

      {:numeric_ranges, value, %{}}
    else
      {kind, expression, options}
    end
  end

  defp compile_temporal_values(selecto, values, aliases, mode) do
    Enum.reduce(values, {[], [], []}, fn value, {parts, joins, params} ->
      {sql, dependencies, binds} =
        compile_temporal_value(selecto, value, aliases, mode)

      sql =
        normalize_temporal_sql(selecto, value, sql, mode)

      {sql, binds} =
        if mode == :day_start,
          do: Instant.local_start(selecto, value, sql, binds),
          else: {sql, binds}

      {parts ++ [sql], joins ++ List.wrap(dependencies), params ++ binds}
    end)
  end

  # Whether elapsed time is counted from or to a date. Every value without a
  # zone beside it is then a reading in the effective zone, as the date is.
  defp names_day?(selecto, ["temporal_coalesce" | operands]),
    do: Enum.any?(operands, &names_day?(selecto, &1))

  # MySQL and MariaDB ask no server about zones, so there a local time is refused
  # in a zone other than UTC, as a date is.
  defp names_day?(selecto, value) do
    case Instant.local_kind(selecto, value) do
      :date -> true
      :time -> Selecto.AdapterSupport.adapter_name(selecto.adapter) in [:mysql, :mariadb]
      nil -> false
    end
  end

  defp render_computed_value!(selecto, fragment) do
    case Selecto.DialectSupport.render_computed_value(selecto.adapter, fragment, selecto) do
      {:ok, expression} -> expression
      {:error, %Error{} = error} -> ScopeRefusal.unsupported!(error)
      {:error, reason} -> raise ArgumentError, "unsupported computed value: #{inspect(reason)}"
    end
  end

  defp wrap_joins({sql, joins, params}), do: {sql, List.wrap(joins), params}

  @doc """
  The 1-based SELECT position for a grouping or ordering term, when that term is
  also selected and compiles with bound parameters.

  Parameters are numbered per clause, so separately bound CASE expressions in
  SELECT and GROUP BY are different expressions to the database.
  Referring to the selected output by position keeps them identical. SQL Server
  does not accept positional GROUP BY, so it keeps the expression.
  """
  def selected_position(selecto, selector, params) do
    with [_ | _] <- params,
         false <- expression_grouping?(selecto),
         index when is_integer(index) <-
           Enum.find_index(
             List.wrap(get_in(selecto, [Access.key(:set), :selected])),
             &(&1 == selector)
           ) do
      index + 1
    else
      _ -> nil
    end
  end

  defp expression_grouping?(selecto) do
    case Selecto.DialectSupport.query_strategy(selecto.adapter, :group_by_position, selecto) do
      :expression -> true
      _ -> false
    end
  end

  defp host_exact_field(selecto, field) when is_binary(field) or is_atom(field) do
    Selecto.field(selecto, to_string(field))
  rescue
    _ -> nil
  end

  defp host_exact_field(_selecto, _field), do: nil

  defp prep_configured_selector(selecto, selector, retarget_aliases, conf) do
    case Map.get(conf, :select) do
      nil ->
        requires_join = Map.get(conf, :requires_join, :selecto_root)

        if map_size(retarget_aliases) == 0 and
             is_binary(Map.get(conf, :quoted_selector)) and
             selecto.adapter == Map.get(selecto.config, :precomputed_adapter) do
          {[conf.quoted_selector], requires_join, []}
        else
          # Use the database field name (field property) instead of display name (name property)
          field_name = Map.get(conf, :field) || Map.get(conf, :name, selector)

          join_alias =
            if map_size(retarget_aliases) == 0,
              do: requires_join,
              else: Map.get(retarget_aliases, requires_join, requires_join)

          field_iodata =
            display_fallback_sql(
              selecto,
              requires_join,
              join_alias,
              field_name,
              retarget_aliases
            ) ||
              [build_selector_string(selecto, join_alias, field_name)]

          {field_iodata, requires_join, []}
        end

      sub when is_binary(sub) ->
        # If the select value is a string, treat it as literal SQL
        # This handles cases like "string_agg(tags[name], ', ')" from tagging configurations
        unless Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*\z/, sub),
          do: Provenance.mark()

        {[sub], Map.get(conf, :requires_join) || :selecto_root, []}

      sub ->
        # For other selector types, process recursively
        # A column that the query defined (`Selecto.join/3`, `:fields`) has no
        # more rights than the query.
        selecto = Selecto.Policy.Functions.trusted_domain_select(selecto)

        selecto =
          if Map.get(conf, :defined_by_query),
            do: selecto,
            else: Provenance.declared_body(selecto)

        prep_selector(selecto, sub, retarget_aliases)
    end
  end

  defp cte_fields(cte_spec) do
    cte_name = Map.get(cte_spec, :name)
    cte_columns = Map.get(cte_spec, :columns, [])

    if is_binary(cte_name) and is_list(cte_columns) do
      Enum.map(cte_columns, fn col -> "#{cte_name}.#{col}" end)
    else
      []
    end
  end

  defp validate_qualified_field(selecto, field_ref, available_fields) do
    case String.split(field_ref, ".", parts: 2) do
      [prefix, field_name] ->
        cond do
          Enum.any?(available_fields, &(&1 == field_ref)) ->
            :ok

          cte_exists?(selecto, prefix) and cte_field_allowed?(selecto, prefix, field_name) ->
            :ok

          true ->
            {:error, "field not found in available joins/ctes"}
        end

      _ ->
        {:error, "invalid qualified field format"}
    end
  end

  defp compile_temporal_value(selecto, value, aliases, mode) do
    case value do
      ["now"] ->
        clock =
          case mode do
            :calendar ->
              Selecto.ReadClock.date_sql(selecto)

            elapsed when elapsed in [:elapsed, :day_start] ->
              Selecto.ReadClock.now_sql(selecto, false)

            :local ->
              Selecto.ReadClock.now_sql(selecto)
          end

        {clock, [], []}

      ["temporal_coalesce" | operands] ->
        # Beside instants, the current time is one too, not a local clock.
        instants? = Enum.any?(operands, &(&1 != ["now"] and Instant.instant_value?(selecto, &1)))
        mode = if instants? and mode == :local, do: :elapsed, else: mode

        {parts, joins, params} = compile_temporal_values(selecto, operands, aliases, mode)

        parts =
          if mode == :day_start or Instant.value_kind(selecto, value) == :zoned,
            do: align_instants(selecto, operands, parts, mode),
            else: parts

        {["COALESCE(", Enum.intersperse(parts, ", "), ")"], joins, params}

      ["field", _path] ->
        compile_value(selecto, value, aliases)

      _ ->
        {sql, joins, params} = compile_value(selecto, value, aliases)

        if mode == :calendar and Selecto.ReadClock.calendar_context?(selecto) and
             Instant.instant_value?(selecto, value),
           do: {calendar_date(selecto, value, sql), joins, params},
           else: {sql, joins, params}
    end
  end

  defp calendar_date(selecto, value, sql),
    do: Instant.date(selecto, Instant.read(selecto, {:computed_value, value}, sql))

  # In a calendar of a named zone the operands are local dates already.
  defp align_instants(selecto, operands, parts, mode) do
    kinds = Enum.map(operands, &temporal_kind(selecto, &1, mode))

    if mode == :elapsed or
         (:zoned in kinds and
            (mode == :day_start or not Selecto.ReadClock.calendar_context?(selecto))) do
      Enum.zip_with(kinds, parts, fn
        :zoneless, sql -> Instant.convert(selecto, sql, :zoneless, :zoned)
        _kind, sql -> sql
      end)
    else
      parts
    end
  end

  defp temporal_kind(_selecto, ["now"], :calendar), do: nil

  defp temporal_kind(selecto, ["now"], _mode),
    do: if(Selecto.ReadClock.now_zoned?(selecto), do: :zoned, else: :zoneless)

  defp temporal_kind(selecto, ["field", path] = value, :day_start) do
    if Instant.epoch?(Selecto.field(selecto, path)),
      do: :zoneless,
      else: Instant.kind(selecto, path) || Instant.local_start_kind(selecto, value)
  end

  defp temporal_kind(selecto, value, :day_start),
    do: Instant.value_kind(selecto, value) || Instant.local_start_kind(selecto, value)

  defp temporal_kind(selecto, ["field", path], _mode), do: Instant.kind(selecto, path)

  defp temporal_kind(selecto, value, _mode),
    do: Instant.kind(selecto, {:computed_value, value})

  defp normalize_temporal_sql(selecto, value, sql, mode) do
    case value do
      ["field", path] ->
        conf = Selecto.field(selecto, path)
        storage = Selecto.Temporal.epoch_storage(conf)

        sql =
          if to_string(Map.get(conf, :type)) == "epoch_datetime" or not is_nil(storage) do
            render_computed_value!(selecto, %Selecto.Dialect.ComputedValue{
              operation: :epoch_datetime,
              expression: sql,
              type: if(storage == :unix_milliseconds, do: "milliseconds", else: "seconds")
            })
          else
            sql
          end

        if mode == :calendar, do: calendar_field_sql(selecto, path, sql), else: sql

      _ ->
        sql
    end
  end

  # SQLite has no GREATEST or LEAST: its max and min of two or more arguments are
  # the scalar forms, and one argument, which would make them aggregates, is its
  # own greatest and least.
  defp function_call(selecto, func, [part | rest] = parts) when func in [:greatest, :least] do
    cond do
      Selecto.AdapterSupport.adapter_name(selecto.adapter) != :sqlite ->
        [Atom.to_string(func), "( ", Enum.intersperse(parts, ", "), " )"]

      rest == [] ->
        ["( ", part, " )"]

      true ->
        [%{greatest: "max", least: "min"}[func], "( ", Enum.intersperse(parts, ", "), " )"]
    end
  end

  defp function_call(_selecto, func, parts),
    do: [Atom.to_string(func), "( ", Enum.intersperse(parts, ", "), " )"]

  # SQLite's max and min compare text, and it stores a naive datetime as ISO 8601
  # text: a literal beside a naive operand, an expression included, is written in
  # that form, as a filter takes it. Where no operand's type is known, text that
  # names a time could only be compared as text, so it is refused.
  defp naive_operands(selecto, func, fields)
       when func in [:greatest, :least, :coalesce, :nullif] do
    if Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite do
      types = for field <- fields, not match?({:literal, _value}, field), do: type(selecto, field)

      cond do
        Enum.any?(fields, &naive?(selecto, &1)) ->
          Enum.map(fields, &naive_literal/1)

        func in [:greatest, :least] and Enum.all?(types, &(&1 == :unknown)) and
            Enum.any?(fields, &time_text?/1) ->
          ScopeRefusal.unsupported!(
            Selecto.Error.validation_error(
              "#{func} cannot tell the type of a date or time given as text here; " <>
                "give it typed, as ~N, ~U or ~D in Selecto.Expr.lit/1",
              %{unsupported_feature: func}
            ),
            :untyped_time_literal
          )

        true ->
          fields
      end
    else
      fields
    end
  end

  defp naive_operands(_selecto, _func, fields), do: fields

  @doc false
  # Whether a selector holds SQLite's stored text of a naive datetime.
  def sqlite_naive?(selecto, selector),
    do:
      Selecto.AdapterSupport.adapter_name(selecto.adapter) == :sqlite and
        naive?(selecto, selector)

  @doc false
  # A value as SQLite stores a naive datetime, read as a filter reads it.
  def naive_value(value) do
    {:literal, value} = naive_literal({:literal, value})
    value
  end

  defp naive?(selecto, {:field, field}), do: naive?(selecto, field)

  defp naive?(selecto, {func, selectors})
       when func in [:coalesce, :greatest, :least] and is_list(selectors),
       do: Enum.any?(selectors, &naive?(selecto, &1))

  defp naive?(selecto, {:nullif, [value | _rest]}), do: naive?(selecto, value)

  defp naive?(selecto, field) when is_binary(field) or (is_atom(field) and field != nil) do
    match?(
      %{type: type} when type in [:naive_datetime, :naive_datetime_usec],
      Selecto.field(selecto, field)
    )
  end

  defp naive?(_selecto, _selector), do: false

  defp type(selecto, field) do
    case Selecto.TypeSystem.infer_type(selecto, field) do
      {:ok, type} -> type
      {:error, _reason} -> :unknown
    end
  end

  defp time_text?({:literal, value}) when is_binary(value), do: Temporal.time(value) != :error
  defp time_text?(_selector), do: false

  defp naive_literal({:literal, value} = literal)
       when is_binary(value) or is_struct(value, DateTime) or is_struct(value, NaiveDateTime) or
              is_struct(value, Date) do
    case Temporal.time(value) do
      {:instant, instant} ->
        {:literal, instant |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()}

      {:local, local} ->
        {:literal, NaiveDateTime.to_iso8601(local)}

      :error ->
        invalid_time!(literal)
    end
  end

  defp naive_literal(selector), do: selector

  @spec invalid_time!({:literal, term()}) :: no_return()
  defp invalid_time!({:literal, value}) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error("Filter value is not a valid date or datetime", %{
        type: :naive_datetime,
        value: value,
        unsupported_feature: :filter_value
      }),
      :invalid_filter_value
    )
  end
end
