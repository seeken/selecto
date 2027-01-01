defmodule Selecto.QueryValidator do
  @moduledoc false

  require Selecto.Builder.FunctionHeads

  alias Selecto.Advanced.ArrayOperations.Spec, as: ArraySpec
  alias Selecto.Advanced.CaseExpression.Spec, as: CaseSpec
  alias Selecto.Advanced.JsonOperations.Spec, as: JsonSpec
  alias Selecto.Builder.FilterExpression
  alias Selecto.Builder.FunctionHeads
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.Statistics
  alias Selecto.Dialect.Bucket.Expression, as: BucketExpression
  alias Selecto.Dialect.DateTime.Operation, as: DateTimeOperation
  alias Selecto.Domain.Contract.ComputedValues
  alias Selecto.Domain.Contract.Shared.Core, as: ContractCore
  alias Selecto.Policy.Functions
  alias Selecto.Window.Spec, as: WindowSpec

  @window_bivariate_functions FunctionHeads.window_bivariates()
  @window_field_functions [:lag, :lead, :first_value, :last_value, :nth_value] ++
                            FunctionHeads.window_aggregates()

  @skip_function_args ["*", "DISTINCT", "ALL"]
  @skip_function_arg_atoms [:*, :distinct, :all]
  @group_wrapper_keys [:rollup, :cube, :grouping_sets]
  @bucket_kinds BucketExpression.kinds()
  # Selector forms the builder has a rule of its own for, not a function name.
  @selector_heads [
    :param,
    :instant,
    :stored_instant,
    :interval,
    :window,
    :decode,
    :row,
    :computed_predicate,
    :recursion_depth,
    :host_exact_bytes
  ]
  @order_directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  @spec validate_selectors!(
          Selecto.Types.t(),
          [Selecto.Types.selector()] | Selecto.Types.selector()
        ) ::
          :ok
  def validate_selectors!(selecto, selectors) when is_list(selectors) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, selectors, [:select])
    Enum.each(selectors, &validate_selector!(selecto, &1))
  end

  def validate_selectors!(selecto, selector) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, selector, [:select])
    validate_selector!(selecto, selector)
  end

  @spec validate_filters!(Selecto.Types.t(), [Selecto.Types.filter()] | Selecto.Types.filter()) ::
          :ok
  def validate_filters!(selecto, filters) when is_list(filters) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, filters, [:filter])
    Enum.each(filters, &validate_filter!(selecto, &1))
  end

  def validate_filters!(selecto, filter) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, filter, [:filter])
    validate_filter!(selecto, filter)
  end

  @spec validate_order_specs!(Selecto.Types.t(), [term()] | term()) :: :ok
  def validate_order_specs!(selecto, order_specs) when is_list(order_specs) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, order_specs, [:order_by])
    Enum.each(order_specs, &validate_order_spec!(selecto, &1))
  end

  def validate_order_specs!(selecto, order_spec) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, order_spec, [:order_by])
    validate_order_spec!(selecto, order_spec)
  end

  @spec validate_group_specs!(Selecto.Types.t(), [term()] | term()) :: :ok
  def validate_group_specs!(selecto, group_specs) when is_list(group_specs) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, group_specs, [:group_by])

    if keyword_group_specs?(group_specs) do
      Enum.each(group_specs, fn
        {:rollup, groups} -> validate_group_specs!(selecto, groups)
        {:grouping_sets, sets} -> validate_grouping_sets!(selecto, sets)
        {_key, groups} -> validate_group_specs!(selecto, groups)
      end)
    else
      Enum.each(group_specs, &validate_group_spec!(selecto, &1))
    end
  end

  def validate_group_specs!(selecto, group_spec) do
    Selecto.Policy.ensure_query_term_allowed!(selecto, group_spec, [:group_by])
    validate_group_spec!(selecto, group_spec)
  end

  defp validate_grouping_sets!(selecto, sets) when is_list(sets),
    do: Enum.each(sets, &validate_group_specs!(selecto, List.wrap(&1)))

  defp validate_grouping_sets!(_selecto, _sets), do: :ok

  @spec validate_window_spec!(Selecto.Types.t(), WindowSpec.t()) :: :ok
  def validate_window_spec!(selecto, %WindowSpec{} = window_spec) do
    partition_by = List.wrap(window_spec.partition_by)
    order_by = List.wrap(window_spec.order_by)

    validate_window_arguments!(selecto, window_spec.function, window_spec.arguments)
    Enum.each(partition_by, &validate_window_name!(selecto, &1))

    Enum.each(order_by, fn
      {field, _direction} -> validate_window_name!(selecto, field)
      field -> validate_window_name!(selecto, field)
    end)

    Selecto.Policy.ensure_query_term_allowed!(selecto, partition_by, [:group_by])
    Selecto.Policy.ensure_query_term_allowed!(selecto, order_by, [:order_by])

    Selecto.Policy.ensure_query_term_allowed!(
      selecto,
      List.wrap(window_spec.arguments),
      [:select]
    )

    case window_spec.filter do
      nil -> :ok
      filter -> validate_filters!(selecto, filter)
    end
  end

  @doc false
  # A named window's PARTITION BY and ORDER BY name fields of the query, as a
  # window function's do.
  @spec validate_named_window!(Selecto.Types.t(), Selecto.Window.Named.t()) :: :ok
  def validate_named_window!(selecto, %Selecto.Window.Named{} = named) do
    partition_by = List.wrap(named.partition_by)
    order_by = List.wrap(named.order_by)

    Enum.each(partition_by, &validate_window_name!(selecto, &1))
    Enum.each(order_by, fn {field, _direction} -> validate_window_name!(selecto, field) end)

    Selecto.Policy.ensure_query_term_allowed!(selecto, partition_by, [:group_by])
    Selecto.Policy.ensure_query_term_allowed!(selecto, order_by, [:order_by])
  end

  @spec validate_json_specs!(Selecto.Types.t(), [JsonSpec.t()] | JsonSpec.t()) :: :ok
  def validate_json_specs!(selecto, json_specs) when is_list(json_specs) do
    Enum.each(json_specs, &validate_json_spec!(selecto, &1))
  end

  def validate_json_specs!(selecto, %JsonSpec{} = json_spec) do
    validate_json_spec!(selecto, json_spec)
  end

  @spec validate_array_specs!(Selecto.Types.t(), [ArraySpec.t()] | ArraySpec.t()) :: :ok
  def validate_array_specs!(selecto, array_specs) when is_list(array_specs) do
    Enum.each(array_specs, &validate_array_spec!(selecto, &1))
  end

  def validate_array_specs!(selecto, %ArraySpec{} = array_spec) do
    validate_array_spec!(selecto, array_spec)
  end

  @spec validate_unnest_source!(Selecto.Types.t(), term()) :: :ok
  def validate_unnest_source!(selecto, source) do
    validate_array_column!(selecto, source)
  end

  @spec validate_table_source!(Selecto.Types.t(), atom() | String.t()) :: :ok
  def validate_table_source!(selecto, source) when is_binary(source) or is_atom(source) do
    validate_field_reference!(selecto, source)
  end

  defp validate_selector!(selecto, {:selecto_internal, tag, selector}) do
    unless Provenance.generated_tag?(tag),
      do: raise(ArgumentError, "invalid internal selector provenance")

    case selector do
      {:revision_storage, _field} -> :ok
      {:retarget_key, _join, _field} -> :ok
      {:association_aggregate, _spec, _alias} -> :ok
      {:required_order, _field} -> :ok
      {:association_count, field} -> validate_selector!(selecto, field)
      {:group_spelling, field} -> validate_selector!(selecto, field)
      _ -> raise ArgumentError, "unknown internal selector"
    end
  end

  defp validate_selector!(_selecto, selector)
       when is_tuple(selector) and tuple_size(selector) > 0 and
              elem(selector, 0) in [
                :revision_storage,
                :retarget_key,
                :required_order,
                :association_aggregate,
                :association_count,
                :group_spelling
              ],
       do: raise(ArgumentError, "unmarked internal selector")

  defp validate_selector!(selecto, selector) when is_binary(selector) or is_atom(selector) do
    validate_field_reference!(selecto, selector)
  end

  # A statistical selector's operands, ORDER BY expression and selector bounds
  # are selectors; its filter is a filter. Its shape (fractions, bucket bounds
  # and counts) is checked as it is added.
  defp validate_selector!(selecto, selector) when FunctionHeads.statistical_selector?(selector) do
    normalized = Statistics.normalize!(selector)
    Enum.each(Statistics.selectors(normalized), &validate_selector!(selecto, &1))

    case Map.get(normalized, :filter) do
      nil -> :ok
      filter -> validate_filters!(selecto, filter)
    end
  end

  defp validate_selector!(_selecto, selector)
       when is_integer(selector) or is_float(selector) or is_boolean(selector) or is_nil(selector) do
    :ok
  end

  defp validate_selector!(selecto, {:ref, field_ref}) when is_binary(field_ref) do
    # A lateral aggregate is a derived output, rather than a stored field in
    # the domain. Keep its qualified reference in the core grammar, bounded
    # by a join alias already attached to this query. Other references keep
    # the existing domain-field validation, including root secrecy.
    lateral_aliases =
      selecto.set
      |> Map.get(:lateral_joins, [])
      |> Enum.map(&to_string(Map.get(&1, :alias)))

    case String.split(field_ref, ".") do
      [alias_name, _column] ->
        if alias_name in lateral_aliases and
             alias_name not in ["selecto_root", Selecto.source_table(selecto)] and
             Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*\z/, field_ref) do
          :ok
        else
          validate_field_reference!(selecto, field_ref)
        end

      _ ->
        validate_field_reference!(selecto, field_ref)
    end
  end

  defp validate_selector!(_selecto, {:literal, _value}), do: :ok
  defp validate_selector!(_selecto, {:literal_position, _value}), do: :ok
  defp validate_selector!(_selecto, {:raw_sql, _sql}), do: :ok
  defp validate_selector!(_selecto, {:subquery, _sql, _params}), do: :ok
  defp validate_selector!(_selecto, {:count}), do: :ok
  defp validate_selector!(_selecto, {:count, "*"}), do: :ok

  defp validate_selector!(selecto, {:count, "*", filter}) do
    validate_filter!(selecto, filter)
  end

  defp validate_selector!(selecto, {:field, selector}) do
    validate_field_selector!(selecto, selector)
  end

  defp validate_selector!(selecto, {:field, selector, _as}) do
    validate_field_selector!(selecto, selector)
  end

  defp validate_selector!(selecto, {:date_trunc, unit, field}),
    do: validate_selector!(selecto, {:date_trunc, unit, field, %{}})

  defp validate_selector!(selecto, {:date_trunc, unit, field, options}) when is_map(options) do
    :ok = Selecto.DateTrunc.validate!(unit, options)
    validate_selector!(selecto, field)
  end

  defp validate_selector!(_selecto, {:computed_value, expression}) do
    _normalized = ComputedValues.normalize!(expression)
    :ok
  end

  defp validate_selector!(selecto, {:datetime_format, field, format, options})
       when is_binary(format) and format != "" and is_map(options) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:datetime_extract, field, part, options})
       when is_map(options) do
    case DateTimeOperation.normalize_part(part) do
      {:ok, _part} -> validate_selector!(selecto, field)
      {:error, reason} -> raise ArgumentError, "invalid datetime part: #{inspect(reason)}"
    end
  end

  defp validate_selector!(selecto, {:text_normalize, field, options}) when is_map(options) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:bucket, field, %{kind: kind}})
       when kind in @bucket_kinds do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:extract, field, _format}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:array_length, field}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:cardinality, field}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:array_ndims, field}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:array_dims, field}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:unnest, field}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:array, values}) when is_list(values) do
    Enum.each(values, &validate_function_arg!(selecto, &1))
  end

  defp validate_selector!(selecto, {:array_cat, left, right}) do
    validate_selector!(selecto, left)
    validate_function_arg!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_to_string, value, delimiter}) do
    validate_selector!(selecto, value)
    validate_function_arg!(selecto, delimiter)
  end

  defp validate_selector!(selecto, {:string_to_array, value, delimiter}) do
    validate_function_arg!(selecto, value)
    validate_function_arg!(selecto, delimiter)
  end

  defp validate_selector!(selecto, {:array_append, left, right}) do
    validate_selector!(selecto, left)
    validate_function_arg!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_prepend, left, right}) do
    validate_function_arg!(selecto, left)
    validate_selector!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_fill, value, dims}) do
    validate_function_arg!(selecto, value)
    validate_function_arg!(selecto, dims)
  end

  defp validate_selector!(selecto, {:array_remove, left, right}) do
    validate_selector!(selecto, left)
    validate_function_arg!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_position, left, right}) do
    validate_selector!(selecto, left)
    validate_function_arg!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_positions, left, right}) do
    validate_selector!(selecto, left)
    validate_function_arg!(selecto, right)
  end

  defp validate_selector!(selecto, {:array_replace, array, search, replacement}) do
    validate_selector!(selecto, array)
    validate_function_arg!(selecto, search)
    validate_function_arg!(selecto, replacement)
  end

  defp validate_selector!(selecto, {:array_position, array, search, start}) do
    validate_selector!(selecto, array)
    validate_function_arg!(selecto, search)
    validate_function_arg!(selecto, start)
  end

  defp validate_selector!(selecto, {:count_age_bucket, field, _min, _max}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:count_age_bucket_other, field, bucket_ranges}) do
    validate_selector!(selecto, field)
    Enum.each(List.wrap(bucket_ranges), &validate_function_arg!(selecto, &1))
  end

  defp validate_selector!(selecto, {:count_bucket, field, _min, _max}) do
    validate_selector!(selecto, field)
  end

  defp validate_selector!(selecto, {:count_bucket_other, field, bucket_ranges}) do
    validate_selector!(selecto, field)
    Enum.each(List.wrap(bucket_ranges), &validate_function_arg!(selecto, &1))
  end

  defp validate_selector!(selecto, {:udf, function_id, args}) when is_list(args) do
    validate_udf_call!(selecto, function_id, args, :select)
  end

  defp validate_selector!(selecto, {:func, func_name}),
    do: Functions.ensure_allowed!(selecto, func_name)

  defp validate_selector!(selecto, {:func, func_name, args}) when is_list(args) do
    Functions.ensure_allowed!(selecto, func_name)
    Enum.each(args, &validate_function_arg!(selecto, &1))
  end

  defp validate_selector!(selecto, {:func, func_name, args, opts})
       when is_list(args) and is_list(opts) do
    Functions.ensure_allowed!(selecto, func_name)
    Enum.each(args, &validate_function_arg!(selecto, &1))

    case Keyword.get(opts, :filter) do
      nil -> :ok
      filters -> validate_filters!(selecto, filters)
    end
  end

  defp validate_selector!(selecto, {:case, pairs}) when is_list(pairs) do
    Enum.each(pairs, &validate_case_pair!(selecto, &1))
  end

  defp validate_selector!(selecto, {:case, pairs, else_clause}) when is_list(pairs) do
    Enum.each(pairs, &validate_case_pair!(selecto, &1))
    validate_case_result!(selecto, else_clause)
  end

  defp validate_selector!(selecto, {tag, %CaseSpec{type: :simple, column: column}})
       when tag in [:case, :case_when],
       do: validate_field_reference!(selecto, column)

  # A searched CASE's conditions are lists of filters, and its results values.
  defp validate_selector!(selecto, {tag, %CaseSpec{when_clauses: clauses}})
       when tag in [:case, :case_when] do
    for {conditions, _result} <- List.wrap(clauses),
        condition <- List.wrap(conditions),
        do: validate_filter!(selecto, condition)

    :ok
  end

  defp validate_selector!(selecto, {func, fields})
       when func in [:concat, :coalesce, :greatest, :least, :nullif] and is_list(fields) do
    Enum.each(fields, &validate_function_arg!(selecto, &1))
  end

  defp validate_selector!(selecto, {:custom_sql, _sql_template, field_mappings})
       when is_map(field_mappings) do
    field_mappings
    |> Map.values()
    |> Enum.each(&validate_field_reference!(selecto, &1))
  end

  defp validate_selector!(selecto, {:iif, condition, true_value, false_value}) do
    validate_filter!(selecto, Selecto.SQL.Functions.condition_filter!(condition))
    validate_function_arg!(selecto, true_value)
    validate_function_arg!(selecto, false_value)
  end

  defp validate_selector!(selecto, {func}) when is_atom(func), do: ensure_head!(selecto, func)

  defp validate_selector!(selecto, {:related_rows, association, fields}) do
    _ = Selecto.RelatedRows.config(selecto, association, fields)
    :ok
  end

  defp validate_selector!(selecto, {:ratio_of_sums, name}) do
    definitions = Selecto.RatioMeasures.definitions(selecto)

    definition =
      Enum.find_value(definitions, fn {id, spec} ->
        if to_string(id) == to_string(name), do: spec
      end) || raise ArgumentError, "unknown ratio measure"

    for side <- [:numerator, :denominator] do
      field =
        ContractCore.map_value(
          ContractCore.map_value(definition, side),
          :field
        )

      selecto |> Provenance.declared_body() |> validate_selector!(field)
    end
  end

  defp validate_selector!(selecto, {func, selector}) when is_atom(func) do
    ensure_head!(selecto, func)
    validate_selector!(selecto, selector)
  end

  defp validate_selector!(selecto, {:window, call, options})
       when is_tuple(call) and is_list(options),
       do: validate_window_spec!(selecto, Selecto.Window.expression_spec(call, options))

  defp validate_selector!(selecto, {:json_object_agg = func, key, value}) do
    ensure_head!(selecto, func)
    validate_selector!(selecto, key)
    validate_selector!(selecto, value)
  end

  defp validate_selector!(selecto, {func, selector, filter}) when is_atom(func) do
    ensure_head!(selecto, func)
    validate_selector!(selecto, selector)
    validate_filter!(selecto, filter)
  end

  defp validate_selector!(_selecto, _selector), do: :ok

  # The builder writes any other atom that leads a selector as a function name.
  defp ensure_head!(_selecto, head) when head in @selector_heads, do: :ok
  defp ensure_head!(selecto, head), do: Functions.ensure_allowed!(selecto, head)

  defp validate_filter!(selecto, {:related_exists, _} = filter),
    do: Selecto.RelatedRowFilter.validate!(selecto.domain, filter)

  defp validate_filter!(selecto, {:related_exists, _, _} = filter),
    do: Selecto.RelatedRowFilter.validate!(selecto.domain, filter)

  defp validate_filter!(selecto, {:and, filters}) when is_list(filters) do
    Enum.each(filters, &validate_filter!(selecto, &1))
  end

  defp validate_filter!(selecto, {:or, filters}) when is_list(filters) do
    Enum.each(filters, &validate_filter!(selecto, &1))
  end

  defp validate_filter!(selecto, {:not, filter}) do
    validate_filter!(selecto, filter)
  end

  defp validate_filter!(selecto, {op, field, values})
       when op in [:array_contains, :array_contained, :array_overlap, :array_eq] and
              (is_binary(field) or is_atom(field)) and is_list(values) do
    validate_field_reference!(selecto, field)
  end

  defp validate_filter!(selecto, {:json_path_exists, column, path})
       when (is_binary(column) or is_atom(column)) and is_binary(path) do
    validate_field_reference!(selecto, column)
  end

  defp validate_filter!(selecto, {:exists, query}), do: validate_operand!(selecto, query)
  defp validate_filter!(selecto, {:exists, query, _params}), do: validate_operand!(selecto, query)

  # A CASE filter's conditions and tuple results are filters; its other results
  # are values.
  defp validate_filter!(selecto, {:case, pairs}) when is_list(pairs),
    do: validate_filter!(selecto, {:case, pairs, nil})

  defp validate_filter!(selecto, {:case, pairs, else_clause}) when is_list(pairs) do
    Enum.each(pairs, fn {condition, result} ->
      validate_filter!(selecto, condition)
      if is_tuple(result), do: validate_filter!(selecto, result)
    end)

    if is_tuple(else_clause), do: validate_filter!(selecto, else_clause)
    :ok
  end

  defp validate_filter!(_selecto, {:raw_sql_filter, _filter_iodata}), do: :ok

  defp validate_filter!(_selecto, {:selecto_generated, tag, _filter}) do
    unless Provenance.generated_tag?(tag),
      do: raise(ArgumentError, "selecto_generated is internal to Selecto")

    :ok
  end

  defp validate_filter!(selecto, {:selecto_domain_filter, tag, filter}) do
    unless Provenance.generated_tag?(tag),
      do: raise(ArgumentError, "selecto_domain_filter is internal to Selecto")

    validate_filter!(Provenance.unredacted(selecto), filter)
  end

  defp validate_filter!(selecto, {:udf, function_id, args}) when is_list(args) do
    validate_udf_call!(selecto, function_id, args, :filter)
  end

  defp validate_filter!(selecto, {field, value}) when is_binary(field) or is_atom(field) do
    validate_field_reference!(selecto, field)
    validate_operand!(selecto, value)
  end

  defp validate_filter!(selecto, {field, _operator, value})
       when is_binary(field) or is_atom(field) do
    validate_field_reference!(selecto, field)
    validate_operand!(selecto, value)
  end

  # Text search over several fields.
  defp validate_filter!(selecto, {fields, value}) when is_list(fields) do
    Enum.each(fields, &validate_field_reference!(selecto, &1))
    validate_operand!(selecto, value)
  end

  # A governed selector expression on the left side: `{date_trunc(...), {:gte, at}}`.
  defp validate_filter!(selecto, {expression, value})
       when is_tuple(expression) and tuple_size(expression) > 0 do
    validate_filter_expression!(selecto, expression)
    validate_operand!(selecto, value)
  end

  defp validate_filter!(selecto, {expression, _operator, value})
       when is_tuple(expression) and tuple_size(expression) > 0 do
    validate_filter_expression!(selecto, expression)
    validate_operand!(selecto, value)
  end

  defp validate_filter!(_selecto, _filter), do: :ok

  # What a filter compares its field with. A `{:ref, name}` anywhere in it is
  # written into the SQL as a column, so it is validated as a selected one is;
  # a nested query's references to this one are too. Everything else is bound.
  defp validate_operand!(selecto, {:ref, reference}), do: validate_reference!(selecto, reference)
  defp validate_operand!(_selecto, {tag, _value}) when tag in [:literal, :param], do: :ok

  defp validate_operand!(selecto, %Selecto{} = nested),
    do: validate_correlations!(selecto, nested)

  defp validate_operand!(_selecto, %_{}), do: :ok

  defp validate_operand!(selecto, operand) when is_tuple(operand),
    do: operand |> Tuple.to_list() |> Enum.each(&validate_operand!(selecto, &1))

  defp validate_operand!(selecto, operand) when is_list(operand) do
    if List.improper?(operand),
      do: :ok,
      else: Enum.each(operand, &validate_operand!(selecto, &1))
  end

  defp validate_operand!(_selecto, _operand), do: :ok

  defp validate_reference!(selecto, reference)
       when is_atom(reference) and reference not in [nil, true, false],
       do: validate_reference!(selecto, Atom.to_string(reference))

  defp validate_reference!(selecto, reference) when is_binary(reference) do
    case reference_kind(selecto, reference) do
      # A field of this query, or a name that must be one.
      :own ->
        validate_selector!(selecto, {:ref, reference})

      # The root of the query a LATERAL join puts this one in, which checks it
      # as the join is added (validate_correlations!/2). Outside one it names
      # nothing. A field this query itself withholds is refused at once.
      {:outer_root, field} ->
        if withheld_field?(selecto, field), do: raise_field_error!(selecto, field), else: :ok

      # A relation of some enclosing query. A strict query admits only what it
      # can prove, and correlates through the root.
      :foreign ->
        if Selecto.Policy.strict?(selecto),
          do: raise_field_error!(selecto, reference),
          else: :ok
    end
  end

  defp validate_reference!(_selecto, reference), do: invalid_reference!(reference)

  @spec invalid_reference!(term()) :: no_return()
  defp invalid_reference!(reference),
    do: raise(ArgumentError, "invalid field reference: #{inspect(reference, limit: 5)}")

  # What `reference` names, as Selecto.Builder.Sql.Select writes it. Names are
  # compared without case: SQLite, MySQL and SQL Server resolve an alias so, and
  # another spelling of this query's relation is not a relation elsewhere.
  defp reference_kind(selecto, reference) do
    segments = String.split(reference, ".")

    cond do
      is_map_key(Map.get(Map.get(selecto, :config) || %{}, :columns) || %{}, reference) ->
        :own

      not Enum.all?(segments, &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, &1)) ->
        invalid_reference!(reference)

      true ->
        qualified_kind(selecto, segments)
    end
  end

  defp qualified_kind(_selecto, [_field]), do: :own

  defp qualified_kind(selecto, [prefix | rest]) do
    roots = ["selecto_root" | List.wrap(root_table(selecto))]

    cond do
      prefix in roots and match?([_field], rest) -> {:outer_root, hd(rest)}
      relation_named?(roots, prefix) -> :own
      relation_named?(relation_names(selecto), prefix) -> :own
      true -> :foreign
    end
  end

  defp relation_named?(names, name) do
    name = String.downcase(name)
    Enum.any?(names, &(String.downcase(to_string(&1)) == name))
  end

  defp root_table(selecto), do: Map.get(Map.get(selecto, :config) || %{}, :source_table)

  # The names a query's own FROM clause gives its joined relations.
  defp relation_names(selecto) do
    set = Map.get(selecto, :set) || %{}
    joins = Map.get(Map.get(selecto, :config) || %{}, :joins) || %{}

    derived =
      for key <- [:lateral_joins, :values_clauses, :unnest],
          %{alias: name} when is_binary(name) or is_atom(name) <- List.wrap(Map.get(set, key)),
          do: name

    ctes =
      for %{name: name} when is_binary(name) or is_atom(name) <- List.wrap(Map.get(set, :ctes)),
          do: name

    Map.keys(joins) ++ Map.keys(Map.get(set, :dynamic_joins) || %{}) ++ derived ++ ctes
  end

  @doc false
  # Whether the query's root source withholds `field`, in any spelling of its
  # case.
  @spec withheld_field?(term(), String.t()) :: boolean()
  def withheld_field?(%{config: %{source: source} = config}, field) when is_map(source) do
    not is_map_key(Map.get(config, :columns) || %{}, field) and
      relation_named?(List.wrap(Map.get(source, :redact_fields)), field)
  end

  def withheld_field?(_selecto, _field), do: false

  @doc false
  # Validates the references a nested query makes to `outer`, which encloses it:
  # they read the outer query's columns, so its fields and redaction govern them.
  @spec validate_correlations!(Selecto.t(), term()) :: :ok
  def validate_correlations!(outer, %Selecto{} = nested) do
    nested
    |> outer_references()
    |> Enum.uniq()
    |> Enum.each(&validate_correlation!(outer, &1))
  end

  def validate_correlations!(_outer, _nested), do: :ok

  @doc false
  # The same for one reference written as text (a table function's argument).
  @spec validate_outer_reference!(Selecto.t(), String.t()) :: :ok
  def validate_outer_reference!(outer, reference) do
    case String.split(reference, ".") do
      [field] -> validate_correlation!(outer, {:outer_root, field})
      _path -> validate_correlation!(outer, qualified_correlation(outer, reference))
    end
  end

  defp qualified_correlation(outer, reference) do
    case qualified_kind(outer, String.split(reference, ".")) do
      {:outer_root, field} -> {:outer_root, field}
      _relation -> {:foreign, reference}
    end
  end

  defp validate_correlation!(outer, {:outer_root, field}),
    do: validate_field_reference!(outer, field)

  defp validate_correlation!(outer, {:foreign, reference}) do
    reference = Selecto.PathAliases.full_path(outer, reference)

    case qualified_kind(outer, String.split(reference, ".")) do
      {:outer_root, field} -> validate_field_reference!(outer, field)
      :own -> validate_selector!(outer, {:ref, reference})
      :foreign -> :ok
    end
  end

  # The references of a query to relations it does not have itself, with those
  # its own nested queries leave open.
  defp outer_references(selecto) do
    set = Map.get(selecto, :set) || %{}

    [:selected, :filtered, :required_filters, :host_filtered, :order_by, :group_by]
    |> Enum.map(&Map.get(set, &1))
    |> collect_references([])
    |> Enum.flat_map(fn
      {:nested, query} ->
        query
        |> outer_references()
        |> Enum.filter(fn
          {:foreign, reference} -> reference_kind(selecto, reference) == :foreign
          _root -> false
        end)

      {:ref, reference} ->
        case reference_kind(selecto, reference) do
          :own -> []
          {:outer_root, field} -> [{:outer_root, field}]
          :foreign -> [{:foreign, reference}]
        end
    end)
  end

  defp collect_references({:ref, reference}, found) when is_binary(reference),
    do: [{:ref, reference} | found]

  defp collect_references({tag, _value}, found) when tag in [:literal, :param], do: found
  defp collect_references(%Selecto{} = query, found), do: [{:nested, query} | found]
  defp collect_references(%_{}, found), do: found

  defp collect_references(term, found) when is_tuple(term),
    do: term |> Tuple.to_list() |> collect_references(found)

  defp collect_references([head | tail], found),
    do: collect_references(tail, collect_references(head, found))

  defp collect_references(_term, found), do: found

  defp validate_filter_expression!(selecto, expression) do
    unless FilterExpression.supported?(expression) do
      raise ArgumentError,
            "unsupported expression on the left side of a filter: #{inspect(expression, limit: 5)}"
    end

    validate_selector!(selecto, expression)
  end

  defp validate_order_spec!(selecto, {{:case, _when_clauses, _else_clause} = case_spec, dir})
       when dir in @order_directions do
    validate_selector!(selecto, case_spec)
  end

  defp validate_order_spec!(selecto, {{:case, _when_clauses} = case_spec, dir})
       when dir in @order_directions do
    validate_selector!(selecto, case_spec)
  end

  defp validate_order_spec!(selecto, {{:udf, function_id, args}, dir})
       when dir in @order_directions and is_list(args) do
    validate_udf_call!(selecto, function_id, args, :order_by)
  end

  defp validate_order_spec!(selecto, {dir, order}) when dir in @order_directions do
    validate_selector!(selecto, order)
  end

  defp validate_order_spec!(selecto, {order, dir}) when dir in @order_directions do
    validate_selector!(selecto, order)
  end

  defp validate_order_spec!(selecto, order) do
    case order do
      {:udf, function_id, args} when is_list(args) ->
        validate_udf_call!(selecto, function_id, args, :order_by)

      _ ->
        validate_selector!(selecto, order)
    end
  end

  defp validate_group_spec!(selecto, {:rollup, groups}) do
    validate_group_specs!(selecto, groups)
  end

  defp validate_group_spec!(selecto, {:grouping_set, groups}) do
    validate_group_specs!(selecto, groups)
  end

  defp validate_group_spec!(selecto, {:udf, function_id, args}) when is_list(args) do
    validate_udf_call!(selecto, function_id, args, :group_by)
  end

  defp validate_group_spec!(selecto, group) do
    validate_selector!(selecto, group)
  end

  defp validate_function_arg!(_selecto, arg) when arg in @skip_function_arg_atoms, do: :ok
  defp validate_function_arg!(_selecto, arg) when arg in @skip_function_args, do: :ok

  defp validate_function_arg!(selecto, arg) when is_binary(arg) or is_atom(arg) do
    if field_reference_like?(arg) do
      validate_field_reference!(selecto, arg)
    else
      :ok
    end
  end

  defp validate_function_arg!(selecto, arg) when is_tuple(arg) do
    validate_selector!(selecto, arg)
  end

  defp validate_function_arg!(selecto, arg) when is_list(arg) do
    Enum.each(arg, &validate_function_arg!(selecto, &1))
  end

  defp validate_function_arg!(_selecto, _arg), do: :ok

  defp validate_udf_call!(selecto, function_id, args, call_site) do
    spec = Selecto.FunctionSpec.resolve!(selecto, function_id, args, call_site)
    spec_args = Map.get(spec, :args, [])

    Enum.zip(args, spec_args)
    |> Enum.each(fn {arg, arg_spec} -> validate_udf_arg!(selecto, arg, arg_spec) end)
  end

  defp validate_udf_arg!(selecto, arg, arg_spec) do
    case Map.get(arg_spec, :source) do
      :selector ->
        validate_selector!(selecto, arg)

      :value ->
        validate_udf_value_arg!(arg)

      :literal ->
        validate_udf_literal_arg!(arg)

      other ->
        raise ArgumentError, "Unsupported UDF arg source: #{inspect(other)}"
    end
  end

  defp validate_udf_value_arg!({:param, _value}), do: :ok
  defp validate_udf_value_arg!({:literal, _value}), do: :ok

  defp validate_udf_value_arg!(arg)
       when is_binary(arg) or is_atom(arg) or is_number(arg) or is_boolean(arg) or is_nil(arg) or
              is_list(arg) or is_map(arg),
       do: :ok

  defp validate_udf_value_arg!(arg) do
    raise ArgumentError,
          "UDF value args must be raw values, {:param, value}, or {:literal, value}. Got: #{inspect(arg)}"
  end

  defp validate_udf_literal_arg!({:literal, _value}), do: :ok

  defp validate_udf_literal_arg!(arg)
       when is_binary(arg) or is_atom(arg) or is_number(arg) or is_boolean(arg) or is_nil(arg),
       do: :ok

  defp validate_udf_literal_arg!(arg) do
    raise ArgumentError,
          "UDF literal args must be literal values or {:literal, value}. Got: #{inspect(arg)}"
  end

  defp keyword_group_specs?(group_specs) when is_list(group_specs) do
    Keyword.keyword?(group_specs) and
      Enum.all?(group_specs, fn {key, _value} -> key in @group_wrapper_keys end)
  end

  defp validate_case_pair!(selecto, {condition, result}) do
    validate_filter!(selecto, condition)
    validate_case_result!(selecto, result)
  end

  defp validate_case_pair!(_selecto, _pair), do: :ok

  defp validate_case_result!(selecto, result)
       when is_tuple(result) or is_binary(result) or
              (is_atom(result) and result not in [nil, true, false]) do
    validate_selector!(selecto, result)
  end

  defp validate_case_result!(_selecto, _result), do: :ok

  defp validate_window_arguments!(selecto, function, arguments) do
    case {function, List.wrap(arguments)} do
      {func, _args} when func in [:row_number, :rank, :dense_rank, :percent_rank, :cume_dist] ->
        :ok

      {:ntile, _args} ->
        :ok

      {:count, []} ->
        :ok

      {:count, ["*" | _rest]} ->
        :ok

      {:count, [:* | _rest]} ->
        :ok

      {func, [y, x | _rest]} when func in @window_bivariate_functions ->
        validate_window_field!(selecto, y)
        validate_window_field!(selecto, x)

      {func, _args} when func in @window_bivariate_functions ->
        raise ArgumentError, "#{func} window function requires two arguments (y, x)"

      {func, [field | _rest]} when func in @window_field_functions ->
        validate_window_field!(selecto, field)

      {func, []} when func in @window_field_functions ->
        raise ArgumentError, "#{func} window function requires a field argument"

      {function, _args} ->
        raise ArgumentError, "unsupported window function: #{inspect(function)}"
    end
  end

  # The field a window function reads is written into its SQL as a selected
  # field is, so it must name a field of the query, as in `select`: SQL text,
  # a quoted name and a withheld field are refused. A number is rendered as
  # itself.
  #
  # A governed selector expression (`{:computed_value, ...}`, `{:coalesce,
  # [...]}`, ...) is validated as a selected expression is; Selecto.Window has
  # refused SQL text inside it.
  defp validate_window_field!(selecto, {:computed_value, expression} = field) do
    expression
    |> computed_value_fields([])
    |> Enum.each(&validate_window_name!(selecto, &1))

    validate_selector!(selecto, field)
  end

  defp validate_window_field!(selecto, field) when is_tuple(field),
    do: validate_selector!(selecto, field)

  defp validate_window_field!(selecto, field), do: validate_window_name!(selecto, field)

  # The `["field", path]` nodes of a governed computed value expression.
  defp computed_value_fields([op, path], acc) when op in ["field", :field] and is_binary(path),
    do: [path | acc]

  defp computed_value_fields([op, path], acc) when op in ["field", :field] and is_atom(path),
    do: [Atom.to_string(path) | acc]

  defp computed_value_fields(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &computed_value_fields/2)

  defp computed_value_fields(_term, acc), do: acc

  # A window's field, PARTITION BY and ORDER BY name fields of the query, or
  # are numbers. They cannot name another select's `as:` alias: SQL does not
  # allow one inside OVER, and the builder could only write it as given.
  defp validate_window_name!(selecto, field) when is_binary(field) or is_atom(field),
    do: validate_field_reference!(selecto, field, false)

  defp validate_window_name!(_selecto, number) when is_integer(number) or is_float(number),
    do: :ok

  defp validate_window_name!(_selecto, field) do
    raise ArgumentError,
          "a window field must be a field name or a number, got: #{inspect(field, limit: 5)}"
  end

  @doc false
  # Options a dialect writes into SQL as given: `value_expression` and any
  # `*_sql` option. Selecto sets them only on the fragments it builds itself,
  # so a caller's JSON or collection options cannot carry them.
  @spec refuse_sql_text_options!(term()) :: :ok
  def refuse_sql_text_options!(options) when is_map(options) or is_list(options) do
    Enum.each(options, fn
      {key, _value} ->
        if sql_text_option?(key),
          do: raise(ArgumentError, "option #{inspect(key)} would be written as SQL text")

      _other ->
        :ok
    end)
  end

  def refuse_sql_text_options!(_options), do: :ok

  defp sql_text_option?(key) when is_atom(key) or is_binary(key),
    do: to_string(key) == "value_expression" or String.ends_with?(to_string(key), "_sql")

  defp sql_text_option?(_key), do: false

  defp validate_json_spec!(selecto, %JsonSpec{} = spec) do
    refuse_sql_text_options!(spec.options)
    validate_json_column!(selecto, spec.column)
    validate_json_column!(selecto, spec.key_field)
    validate_json_column!(selecto, spec.value_field)
  end

  defp validate_json_column!(_selecto, nil), do: :ok

  defp validate_json_column!(selecto, column)
       when is_binary(column) or is_atom(column) or is_tuple(column) do
    validate_array_column!(selecto, column)
  end

  defp validate_json_column!(_selecto, _column), do: :ok

  defp validate_array_spec!(selecto, %ArraySpec{} = spec) do
    refuse_sql_text_options!(spec.options)
    validate_array_column!(selecto, spec.column)

    case spec.order_by do
      order_specs when is_list(order_specs) -> validate_order_specs!(selecto, order_specs)
      _ -> :ok
    end
  end

  defp validate_array_column!(_selecto, nil), do: :ok

  defp validate_array_column!(selecto, column) when is_binary(column) or is_atom(column) do
    validate_field_reference!(selecto, column)
  end

  defp validate_array_column!(selecto, column) when is_tuple(column) do
    validate_selector!(selecto, column)
  end

  defp validate_array_column!(_selecto, _column), do: :ok

  defp validate_field_selector!(_selecto, {:raw_sql, _sql}), do: :ok
  defp validate_field_selector!(selecto, selector), do: validate_selector!(selecto, selector)

  # `aliases?` admits the `as:` alias of a JSON, array or window select in
  # the query, where a clause can name one.
  defp validate_field_reference!(selecto, field_ref, aliases? \\ true)

  defp validate_field_reference!(selecto, field_ref, aliases?)
       when is_binary(field_ref) or is_atom(field_ref) do
    case Map.get(selecto, :config) do
      %{} = config when map_size(config) > 0 ->
        columns = Map.get(config, :columns)

        if is_map(columns) and
             (is_map_key(columns, field_ref) or
                (is_atom(field_ref) and is_map_key(columns, Atom.to_string(field_ref)))) do
          :ok
        else
          json_field_ref = if is_atom(field_ref), do: Atom.to_string(field_ref), else: field_ref

          cond do
            dynamic_field?(selecto, field_ref) ->
              :ok

            aliases? and computed_alias?(selecto, field_ref) ->
              :ok

            :binary.match(json_field_ref, ".") != :nomatch and
                match?(
                  {:json_path, _, [_ | _]},
                  Selecto.Json.parse_field_reference(json_field_ref, config)
                ) ->
              :ok

            Selecto.field(selecto, field_ref) != nil ->
              :ok

            true ->
              raise_field_error!(selecto, field_ref)
          end
        end

      _ ->
        :ok
    end
  end

  defp validate_field_reference!(selecto, field_ref, _aliases?) when is_tuple(field_ref) do
    raise_field_error!(selecto, field_ref)
  end

  defp dynamic_field?(selecto, field_ref) do
    dynamic_columns =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:dynamic_columns, %{})

    field_name = to_string(field_ref)

    Map.has_key?(dynamic_columns, field_name) or Map.has_key?(dynamic_columns, field_ref)
  end

  defp field_reference_like?(field_ref) when is_atom(field_ref), do: true

  # Bounded, and each part's characters exclude the separators around it, so the
  # match is linear. Longer text is still a reference when it has the shape's
  # characters only: it is validated, and refused, rather than passed over.
  @max_reference_bytes 1024

  defp field_reference_like?(field_ref) when is_binary(field_ref) do
    byte_size(field_ref) > @max_reference_bytes or
      Regex.match?(
        ~r/^[A-Za-z_][A-Za-z0-9_]*(?::[^.:]+)*(?:\.[A-Za-z_][A-Za-z0-9_]*)?$/,
        field_ref
      )
  end

  defp computed_alias?(selecto, field_ref) do
    field_name = to_string(field_ref)

    json_aliases =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:json_selects, [])
      |> Enum.map(&Map.get(&1, :alias))

    array_aliases =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:array_operations, [])
      |> Enum.map(&Map.get(&1, :alias))

    window_aliases =
      selecto
      |> Map.get(:set, %{})
      |> Map.get(:window_functions, [])
      |> Enum.map(&Map.get(&1, :alias))

    field_name in (json_aliases ++ array_aliases ++ window_aliases)
  end

  defp raise_field_error!(selecto, field_ref) do
    case Selecto.resolve_field(selecto, field_ref) do
      {:ok, _field_info} ->
        :ok

      {:error, %{message: message}} ->
        raise ArgumentError, message
    end
  end
end
