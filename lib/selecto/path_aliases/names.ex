defmodule Selecto.PathAliases.Names do
  @moduledoc false

  # Writes the names of a query in full where the query takes them, before
  # anything is decided on them. What looks a field up (Selecto.FieldResolver)
  # knows full paths only, so an alias that got past here would be refused, not
  # misread. A query of a domain without aliases is returned as it came.
  #
  # This follows the grammar of Selecto.QueryValidator: a text in the place of a
  # field is a name, and values, output names, formats and SQL text are not. What
  # the condition of `related_exists` names is relative to the association, and a
  # nested query has been built with the aliases of its own domain.

  require Selecto.Builder.FunctionHeads

  alias Selecto.Advanced.ArrayOperations.Spec, as: ArraySpec
  alias Selecto.Advanced.CaseExpression.Spec, as: CaseSpec
  alias Selecto.Advanced.JsonOperations.Spec, as: JsonSpec
  alias Selecto.Builder.FunctionHeads
  alias Selecto.PathAliases
  alias Selecto.SQL.Functions
  alias Selecto.Window

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+\z/

  @bivariate_windows FunctionHeads.window_bivariates()
  @bivariate FunctionHeads.bivariate()

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  # Terms that hold no name of a field, or that Selecto built itself.
  @closed [
    :literal,
    :literal_position,
    :param,
    :raw_sql,
    :raw_sql_filter,
    :raw,
    :subquery,
    :instant,
    :stored_instant,
    :interval,
    :ratio_of_sums,
    :recursion_depth,
    :related_rows,
    :selecto_internal,
    :selecto_generated,
    :selecto_domain_filter
  ]

  # Both arguments of these are selectors. The third element of another function
  # is a filter, a format or a separator.
  @array_functions [
    :array_cat,
    :array_to_string,
    :string_to_array,
    :array_append,
    :array_prepend,
    :array_fill,
    :array_remove,
    :array_position,
    :array_positions
  ]

  @doc "Selectors, entries of `order_by` or entries of `group_by`: one, or a list."
  @spec selectors(Selecto.Types.t(), term()) :: term()
  def selectors(query, term), do: with_aliases(query, term, &terms/2)

  @doc "The filters of a query, one or a list."
  @spec filters(Selecto.Types.t(), term()) :: term()
  def filters(query, term), do: with_aliases(query, term, &filter/2)

  @doc "The name of a field, or a list of names."
  @spec fields(Selecto.Types.t(), term()) :: term()
  def fields(query, term), do: with_aliases(query, term, &left/2)

  @doc "The path of an association."
  @spec association(Selecto.Types.t(), term()) :: term()
  def association(query, term), do: with_aliases(query, term, &path/2)

  @doc "The names in a window, JSON or array specification, or a list of them."
  @spec specifications(Selecto.Types.t(), term()) :: term()
  def specifications(query, term), do: with_aliases(query, term, &spec/2)

  @doc "The names among the arguments of a table function. Anything else is returned as it came."
  @spec table_function(Selecto.Types.t(), term()) :: term()
  def table_function(query, term) when is_tuple(term), do: with_aliases(query, term, &table/2)
  def table_function(_query, term), do: term

  @doc """
  Refuses a source that a query names like an alias of its domain. SQL compares
  the names of sources without regard to case.
  """
  @spec refuse_source!(Selecto.Types.t(), term()) :: :ok
  def refuse_source!(%{domain: %{path_aliases: aliases}}, source)
      when map_size(aliases) > 0 and (is_binary(source) or is_atom(source)) do
    name = String.downcase(to_string(source))

    if Enum.any?(aliases, fn {declared, _path} -> String.downcase(declared) == name end),
      do:
        raise(ArgumentError, "query source #{source} conflicts with a path alias of the domain"),
      else: :ok
  end

  def refuse_source!(_query, _source), do: :ok

  defp with_aliases(%{domain: %{path_aliases: aliases}} = query, term, expand)
       when map_size(aliases) > 0,
       do: expand.(term, query)

  defp with_aliases(_query, term, _expand), do: term

  defp name(name, query), do: expand(name, query, &PathAliases.expand/2)

  # An alias alone names an association.
  defp path(name, query), do: expand(name, query, &PathAliases.expand_association/2)

  defp expand(name, %{domain: %{path_aliases: aliases}}, expand) when is_binary(name),
    do: expand.(aliases, name)

  defp expand(name, %{domain: %{path_aliases: aliases}}, expand)
       when is_atom(name) and name not in [nil, true, false] do
    text = Atom.to_string(name)

    case expand.(aliases, text) do
      ^text -> name
      path -> path
    end
  end

  defp expand(other, _query, _expand), do: other

  ## Selectors

  defp terms(terms, query) when is_list(terms), do: each(terms, &terms(&1, query))
  defp terms(term, query), do: selector(term, query)

  defp selector(selector, query) when is_binary(selector) or is_atom(selector),
    do: name(selector, query)

  defp selector(selector, query) when FunctionHeads.statistical_selector?(selector),
    do: statistic(selector, query)

  defp selector({:selecto_internal, tag, {:group_spelling, field}}, query),
    do: {:selecto_internal, tag, {:group_spelling, selector(field, query)}}

  defp selector(selector, _query)
       when is_tuple(selector) and tuple_size(selector) > 0 and elem(selector, 0) in @closed,
       do: selector

  defp selector({:ref, reference}, query), do: {:ref, name(reference, query)}
  defp selector({:computed_value, value}, query), do: {:computed_value, value(value, query)}

  defp selector({:computed_predicate, filter}, query),
    do: {:computed_predicate, portable_filter(filter, query)}

  defp selector({:custom_sql, template, fields}, query) when is_map(fields),
    do: {:custom_sql, template, Map.new(fields, fn {key, field} -> {key, name(field, query)} end)}

  defp selector({:count, "*", filter}, query), do: {:count, "*", options(filter, query)}

  defp selector({tag, selector, as}, query) when tag in [:field, :as],
    do: {tag, selector(selector, query), as}

  defp selector({:row, fields, as}, query), do: {:row, arguments(fields, query), as}

  defp selector({:func, function, arguments}, query),
    do: {:func, function, arguments(arguments, query)}

  defp selector({:func, function, arguments, options}, query),
    do: {:func, function, arguments(arguments, query), options(options, query)}

  defp selector({:udf, function, arguments}, query) when is_list(arguments),
    do: {:udf, function, udf_arguments(function, arguments, query)}

  defp selector({:window, call, options}, query) when is_tuple(call) and is_list(options) do
    [function | arguments] = Tuple.to_list(call)
    call = List.to_tuple([function | window_arguments(function, arguments, query)])
    {:window, call, window_options(options, query)}
  end

  defp selector({:date_trunc, unit, selector}, query),
    do: {:date_trunc, unit, selector(selector, query)}

  defp selector({:date_trunc, unit, selector, options}, query),
    do: {:date_trunc, unit, selector(selector, query), options}

  defp selector({tag, %CaseSpec{} = spec}, query) when tag in [:case, :case_when],
    do: {tag, spec(spec, query)}

  defp selector({:case, pairs}, query) when is_list(pairs), do: {:case, pairs(pairs, query)}

  defp selector({:case, pairs, otherwise}, query) when is_list(pairs),
    do: {:case, pairs(pairs, query), result(otherwise, query)}

  # A text on the right of an `iif` condition is a field.
  defp selector({:iif, condition, yes, no}, query) do
    condition = condition |> Functions.condition_filter!() |> filter(query)
    {:iif, condition, argument(yes, query), argument(no, query)}
  end

  defp selector({selector, direction}, query) when direction in @directions,
    do: {selector(selector, query), direction}

  defp selector({function, arguments}, query) when is_list(arguments),
    do: {function, arguments(arguments, query)}

  defp selector({function, selector}, query), do: {function, selector(selector, query)}

  defp selector({function, left, right}, query) when function in @array_functions,
    do: {function, argument(left, query), argument(right, query)}

  defp selector({function, array, second, third}, query)
       when function in [:array_replace, :array_position],
       do: {function, argument(array, query), argument(second, query), argument(third, query)}

  defp selector({function, selector, rest}, query),
    do: {function, selector(selector, query), options(rest, query)}

  # `{:datetime_format, field, format, options}` and the like.
  defp selector(selector, query)
       when is_tuple(selector) and tuple_size(selector) > 3 and is_atom(elem(selector, 0)),
       do: put_elem(selector, 1, selector(elem(selector, 1), query))

  defp selector(other, _query), do: other

  defp arguments(arguments, query) when is_list(arguments),
    do: each(arguments, &argument(&1, query))

  defp arguments(argument, query), do: argument(argument, query)

  # A text among the arguments of a function is a field if it reads as one.
  defp argument(argument, query) when is_binary(argument),
    do: if(Regex.match?(@name, argument), do: name(argument, query), else: argument)

  defp argument(argument, query) when is_list(argument), do: arguments(argument, query)
  defp argument(argument, query), do: selector(argument, query)

  defp table({:unnest, column}, query), do: {:unnest, argument(column, query)}

  defp table({:function, name, args}, query), do: {:function, name, arguments(args, query)}

  defp table({:function, name, args, options}, query),
    do: {:function, name, arguments(args, query), options}

  defp table({:udf_table, function, args}, query) when is_list(args),
    do: {:udf_table, function, udf_arguments(function, args, query)}

  defp table({:json_table, source, path, columns}, query),
    do: {:json_table, argument(source, query), path, columns}

  defp table({function, source, path}, query) when function in [:json_each, :json_tree],
    do: {function, argument(source, query), path}

  defp table(other, _query), do: other

  # The declaration of the function says which arguments are selectors.
  defp udf_arguments(function, arguments, query) do
    signatures =
      case Selecto.UDF.fetch(query, function) do
        {:ok, spec} -> Selecto.FunctionSpec.signatures(spec)
        :error -> []
      end

    arguments
    |> Enum.with_index()
    |> Enum.map(fn {argument, index} ->
      if Enum.any?(signatures, &match?(%{source: :selector}, Enum.at(&1.args, index))),
        do: selector(argument, query),
        else: argument
    end)
  end

  # `filter:` among the options of an aggregate, or its filters themselves.
  defp options(options, query) do
    if is_list(options) and Keyword.keyword?(options) do
      Enum.map(options, fn
        {:filter, filter} -> {:filter, filter(filter, query)}
        {:order_by, orders} -> {:order_by, terms(orders, query)}
        option -> option
      end)
    else
      filter(options, query)
    end
  end

  defp statistic({function, fraction, order}, query)
       when function in [:percentile_cont, :percentile_disc],
       do: {function, fraction, selector(order, query)}

  defp statistic({function, fraction, order, options}, query)
       when function in [:percentile_cont, :percentile_disc],
       do: {function, fraction, selector(order, query), options(options, query)}

  defp statistic({:width_bucket, operand, low, high, count}, query) do
    [operand, low, high] = Enum.map([operand, low, high], &selector(&1, query))
    {:width_bucket, operand, low, high, count}
  end

  defp statistic({:width_bucket, operand, thresholds}, query),
    do: {:width_bucket, selector(operand, query), thresholds}

  defp statistic({function, y, x}, query) when function in @bivariate,
    do: {function, selector(y, query), selector(x, query)}

  defp statistic({function, y, x, options}, query) when function in @bivariate,
    do: {function, selector(y, query), selector(x, query), options(options, query)}

  defp statistic({function, operand}, query), do: {function, selector(operand, query)}

  defp statistic({function, operand, options}, query),
    do: {function, selector(operand, query), options(options, query)}

  defp statistic(malformed, _query), do: malformed

  defp pairs(pairs, query) do
    each(pairs, fn
      {condition, result} -> {filter(condition, query), result(result, query)}
      malformed -> malformed
    end)
  end

  # Selecto.Expr has made a text a literal; any other result is a selector.
  defp result(result, query) when is_tuple(result) or is_atom(result) or is_binary(result),
    do: selector(result, query)

  defp result(result, _query), do: result

  ## Windows

  # The first argument is a field, and both of a bivariate function; the others
  # are offsets and default values.
  defp window_arguments(function, [y, x | rest], query) when function in @bivariate_windows,
    do: [selector(y, query), selector(x, query) | rest]

  defp window_arguments(_function, [field | rest], query), do: [selector(field, query) | rest]
  defp window_arguments(_function, arguments, _query), do: arguments

  defp window_options(options, query) do
    each(options, fn
      {:over, over} when is_list(over) -> {:over, window_options(over, query)}
      {:filter, filter} -> {:filter, filter(filter, query)}
      {key, names} when key in [:partition_by, :order_by] -> {key, terms(names, query)}
      option -> option
    end)
  end

  ## Specifications

  defp spec(specs, query) when is_list(specs), do: each(specs, &spec(&1, query))

  defp spec(%Window.Spec{} = spec, query) do
    %{
      spec
      | arguments: window_arguments(spec.function, spec.arguments, query),
        partition_by: terms(spec.partition_by, query),
        order_by: terms(spec.order_by, query),
        filter: filter(spec.filter, query)
    }
  end

  defp spec(%Window.Named{} = named, query) do
    %{
      named
      | partition_by: terms(named.partition_by, query),
        order_by: terms(named.order_by, query)
    }
  end

  defp spec(%CaseSpec{type: :simple} = spec, query),
    do: %{spec | column: name(spec.column, query)}

  defp spec(%CaseSpec{when_clauses: clauses} = spec, query) when is_list(clauses) do
    clauses =
      each(clauses, fn
        {conditions, result} -> {filter(conditions, query), result}
        malformed -> malformed
      end)

    %{spec | when_clauses: clauses}
  end

  defp spec(%JsonSpec{} = spec, query) do
    %{
      spec
      | column: selector(spec.column, query),
        key_field: selector(spec.key_field, query),
        value_field: selector(spec.value_field, query)
    }
  end

  defp spec(%ArraySpec{} = spec, query),
    do: %{spec | column: selector(spec.column, query), order_by: terms(spec.order_by, query)}

  defp spec(other, _query), do: other

  ## Filters

  defp filter(filters, query) when is_list(filters), do: each(filters, &filter(&1, query))

  defp filter({:related_exists, path}, query), do: {:related_exists, path(path, query)}

  defp filter({:related_exists, path, condition}, query),
    do: {:related_exists, path(path, query), condition}

  defp filter({operator, filters}, query) when operator in [:and, :or, :not],
    do: {operator, filter(filters, query)}

  defp filter(filter, _query)
       when is_tuple(filter) and tuple_size(filter) > 0 and elem(filter, 0) in @closed,
       do: filter

  defp filter({:udf, _function, _arguments} = udf, query), do: selector(udf, query)
  defp filter({:exists, _query} = exists, _outer), do: exists
  defp filter({:exists, _query, _params} = exists, _outer), do: exists

  defp filter({:case, pairs}, query) when is_list(pairs), do: {:case, filter_pairs(pairs, query)}

  defp filter({:case, pairs, otherwise}, query) when is_list(pairs),
    do: {:case, filter_pairs(pairs, query), filter_result(otherwise, query)}

  defp filter({operator, field, values}, query)
       when operator in [
              :array_contains,
              :array_contained,
              :array_overlap,
              :array_eq,
              :json_contains,
              :json_path_exists
            ],
       do: {operator, name(field, query), values}

  defp filter({field, value}, query), do: {left(field, query), operand(value, query)}

  defp filter({field, operator, value}, query),
    do: {left(field, query), operator, operand(value, query)}

  defp filter(other, _query), do: other

  # One field, several (a text search), or an expression.
  defp left(fields, query) when is_list(fields), do: each(fields, &name(&1, query))
  defp left(field, query), do: selector(field, query)

  defp filter_pairs(pairs, query) do
    each(pairs, fn
      {condition, result} -> {filter(condition, query), filter_result(result, query)}
      malformed -> malformed
    end)
  end

  defp filter_result(result, query) when is_tuple(result), do: filter(result, query)
  defp filter_result(result, _query), do: result

  # What a field is compared with is a value, except a reference.
  defp operand({:ref, reference}, query), do: {:ref, name(reference, query)}
  defp operand({tag, _value} = operand, _query) when tag in [:literal, :param], do: operand

  defp operand(operand, query) when is_tuple(operand),
    do: operand |> Tuple.to_list() |> each(&operand(&1, query)) |> List.to_tuple()

  defp operand([_ | _] = operand, query), do: each(operand, &operand(&1, query))
  defp operand(operand, _query), do: operand

  ## Computed values and portable filters

  defp value([operator | rest] = value, query) when is_binary(operator) or is_atom(operator) do
    case {to_string(operator), rest} do
      {name, [path | rest]} when name in ["field", "json_text"] ->
        [operator, name(path, query) | rest]

      {"literal", _rest} ->
        value

      {"case", branches} ->
        [operator | each(branches, &branch(&1, query))]

      {_function, arguments} ->
        [operator | each(arguments, &value(&1, query))]
    end
  end

  defp value(other, _query), do: other

  defp branch([marker, value], query) when marker in ["else", :else],
    do: [marker, value(value, query)]

  defp branch([condition, value], query),
    do: [portable_filter(condition, query), value(value, query)]

  defp branch(malformed, _query), do: malformed

  defp portable_filter([operator | rest] = filter, query)
       when is_binary(operator) or is_atom(operator) do
    case {to_string(operator), rest} do
      {name, [filters]} when name in ["and", "or"] and is_list(filters) ->
        [operator, each(filters, &portable_filter(&1, query))]

      {name, filters} when name in ["and", "or", "not"] ->
        [operator | each(filters, &portable_filter(&1, query))]

      {"exists", [path | condition]} ->
        [operator, path(path, query) | condition]

      {_comparison, [field | values]} ->
        [operator, name(field, query) | each(values, &portable_operand(&1, query))]

      _malformed ->
        filter
    end
  end

  defp portable_filter(filter, query) when is_tuple(filter), do: filter(filter, query)
  defp portable_filter(filter, _query), do: filter

  defp portable_operand([tag, field], query) when tag in ["field", :field],
    do: [tag, name(field, query)]

  defp portable_operand(value, _query), do: value

  defp each(terms, fun), do: if(List.improper?(terms), do: terms, else: Enum.map(terms, fun))
end
