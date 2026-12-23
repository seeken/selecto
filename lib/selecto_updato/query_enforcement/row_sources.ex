defmodule SelectoUpdato.QueryEnforcement.RowSources do
  @moduledoc false
  # What decides, beside its filters, which rows a query returns. A write repeats
  # the query's filters on the root table alone, so under any of these it would
  # change other rows than the query shows.

  alias Selecto.Advanced.ArrayOperations
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.TypeSystem

  # Each is a list in the query's set.
  @parts [
    set_operations: "a set operation",
    qualify: "a QUALIFY filter",
    json_filters: "a JSON filter",
    array_filters: "an array filter",
    unnest: "an UNNEST join"
  ]

  # Beside those of Selecto.TypeSystem.
  @aggregates ~w(count_distinct count_bucket count_bucket_other count_age_bucket
                 count_age_bucket_other ratio_of_sums group_concat jsonb_agg jsonb_object_agg
                 json_group_array json_group_object json_arrayagg json_objectagg any_value total)
  @scalars ~w(date time datetime julianday strftime unixepoch date_format to_char to_timestamp
              isfinite if iif decode ifnull instr hex md5 printf typeof interval json_extract
              json_object json_array json_type jsonb_typeof jsonb_array_length
              jsonb_build_object jsonb_build_array to_jsonb btrim split_part
              regexp_replace)

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]
  # A window function keeps the rows, a subquery reads its own, and computed
  # values have no aggregates. Raw SQL is not read.
  @closed [
    :window,
    :over,
    :subquery,
    :literal,
    :literal_position,
    :param,
    :ref,
    :raw_sql,
    :custom_sql,
    :computed_value,
    :computed_predicate,
    :related_rows,
    :recursion_depth,
    :grouping,
    :selecto_internal
  ]
  @structural [
    :array_length,
    :cardinality,
    :array_ndims,
    :array_dims,
    :array,
    :array_cat,
    :array_to_string,
    :string_to_array,
    :array_append,
    :array_prepend,
    :array_fill,
    :array_remove,
    :array_position,
    :array_positions,
    :array_replace,
    :datetime_format,
    :datetime_extract,
    :text_normalize,
    :bucket,
    :host_exact_bytes
  ]

  @tenant_codes [:missing_tenant_scope, :tenant_scope_mismatch]

  # The parts that limit the rows of a read, with the joins that its columns need.
  # A query that a read refuses for its tenants gives that refusal instead.
  @spec read(Selecto.t()) :: [String.t() | {:refused, atom(), String.t()}]
  def read(%Selecto{} = selecto) do
    parts = parts(selecto)

    # Those that its columns and order need are known once it is compiled.
    if parts == [] and (configured(selecto) != %{} or nests?(selecto)),
      do: read_joins(selecto),
      else: parts ++ joined(selecto, active_joins(selecto))
  end

  # The parts that were added to an engine.
  @spec added(Selecto.t()) :: [String.t()]
  def added(%Selecto{} = selecto),
    do: parts(without_projection(selecto)) ++ joined(selecto, active_joins(selecto))

  # An engine without its columns and order, and without its domain's grouping:
  # they shape what is read from it, not what is written to it.
  @spec without_projection(Selecto.t()) :: Selecto.t()
  def without_projection(%Selecto{set: set} = selecto) do
    own = List.wrap(domain_value(selecto, :required_group_by))
    grouped = List.wrap(set[:group_by]) -- own
    columns = %{selected: [], json_selects: [], array_operations: [], order_by: []}
    %{selecto | set: set |> Map.merge(columns) |> Map.put(:group_by, grouped)}
  end

  defp parts(%Selecto{set: set} = selecto) do
    retargeted = if Selecto.Retarget.has_retarget?(selecto), do: ["a retarget"], else: []
    sampled = if set[:tablesample], do: ["a sample"], else: []

    lateral =
      for %{join_type: type, alias: name} <- List.wrap(set[:lateral_joins]),
          type != :left,
          do: "the #{type} lateral join #{inspect(to_string(name))}"

    listed = for {key, name} <- @parts, List.wrap(set[key]) != [], do: name
    retargeted ++ listed ++ grouped(selecto) ++ lateral ++ sampled
  end

  # Grouped by its whole primary key, a query returns each row, unless one of its
  # columns returns more or fewer.
  defp grouped(%Selecto{set: set} = selecto) do
    groups = List.wrap(set[:group_by])

    if groups == [] or by_primary_key?(selecto, groups),
      do: projected(selecto, groups),
      else: ["its grouping"]
  end

  defp by_primary_key?(selecto, fields) do
    source = domain_value(selecto, :source) || %{}
    key = Map.get(source, :primary_key, Map.get(source, "primary_key"))

    key not in [nil, []] and Enum.all?(fields, &field?/1) and
      Enum.map(List.wrap(key), &to_string/1) -- Enum.map(fields, &to_string/1) == []
  end

  defp field?(field), do: is_binary(field) or is_atom(field)

  defp projected(%Selecto{set: set} = selecto, groups) do
    selectors = List.wrap(set[:selected]) ++ List.wrap(set[:order_by]) ++ groups

    operations =
      for %{operation: operation} = spec <-
            List.wrap(set[:json_selects]) ++ List.wrap(set[:array_operations]),
          operation == :unnest or aggregate?(to_string(operation)) or
            (is_struct(spec, ArrayOperations.Spec) and ArrayOperations.is_aggregate?(spec)),
          do: if(operation == :unnest, do: {:function, "unnest"}, else: :aggregate)

    for part <- Enum.uniq(operations ++ selectors(selectors, selecto)),
        part != :aggregate or groups == [],
        do: part_name(part)
  end

  defp part_name(:aggregate), do: "an aggregate without a grouping"
  defp part_name({:function, name}), do: "the function #{inspect(name)}"

  defp selectors(selectors, selecto),
    do: selectors |> List.wrap() |> Enum.flat_map(&selector(&1, selecto))

  # Only a function that is known to return one value for each row passes.
  defp selector({direction, selector}, selecto) when direction in @directions,
    do: selector(selector, selecto)

  defp selector({selector, direction}, selecto) when direction in @directions,
    do: selector(selector, selecto)

  defp selector({:row, selectors, _alias}, selecto), do: selectors(selectors, selecto)
  defp selector({:udf, _function, arguments}, selecto), do: selectors(arguments, selecto)

  defp selector({head, whens}, selecto) when head in [:case, :case_when] and is_list(whens),
    do: selector({head, whens, nil}, selecto)

  defp selector({head, whens, otherwise}, selecto)
       when head in [:case, :case_when] and is_list(whens) do
    Enum.flat_map(whens, fn
      {condition, result} -> operands(condition, selecto) ++ selector(result, selecto)
      other -> operands(other, selecto)
    end) ++ selector(otherwise, selecto)
  end

  defp selector(selector, selecto) when is_tuple(selector) and tuple_size(selector) > 0 do
    [head | operands] = Tuple.to_list(selector)

    cond do
      head in @closed ->
        []

      head in [:field, :as] ->
        selector(hd(operands), selecto)

      head in @structural ->
        operands(operands, selecto)

      head == :func ->
        function(hd(operands), tl(operands), selecto)

      field?(head) ->
        function(head, operands, selecto)

      true ->
        operands([head | operands], selecto)
    end
  end

  # A column may be declared as an expression.
  defp selector(field, selecto) when is_binary(field) do
    case get_in(selecto.config || %{}, [:columns, field]) do
      %{select: expression} when expression != field -> selector(expression, selecto)
      _column -> []
    end
  end

  defp selector(_value, _selecto), do: []

  defp function(name, arguments, selecto) do
    name = name |> to_string() |> String.downcase()

    cond do
      name in @scalars or TypeSystem.scalar_function?(name) ->
        case arguments do
          [] -> []
          [first | rest] -> selectors(first, selecto) ++ operands(rest, selecto)
        end

      aggregate?(name) ->
        [:aggregate]

      true ->
        [{:function, name}]
    end
  end

  defp aggregate?(name), do: name in @aggregates or TypeSystem.aggregate_function?(name)

  # Conditions, options and other operands hold more than selectors, so only
  # what is a function for sure counts.
  defp operands(operands, selecto) when is_list(operands),
    do: Enum.flat_map(operands, &operands(&1, selecto))

  defp operands(operand, selecto) when is_tuple(operand) and tuple_size(operand) > 0 do
    [head | operands] = Tuple.to_list(operand)

    cond do
      head in @closed -> []
      head in [:func, :unnest] -> selector(operand, selecto)
      is_atom(head) and aggregate?(to_string(head)) -> [:aggregate]
      true -> operands([head | operands], selecto)
    end
  end

  defp operands(field, selecto) when is_binary(field), do: selector(field, selecto)
  defp operands(_value, _selecto), do: []

  # The queries that it nests limit no row, but each reads for a tenant.
  defp nests?(%Selecto{set: set}) do
    Enum.any?([:ctes, :lateral_joins], &(List.wrap(set[&1]) != [])) or
      Enum.any?([:selected, :filtered, :required_filters, :order_by], &query?(set[&1]))
  end

  defp query?(%Selecto{}), do: true
  defp query?(%_{}), do: false
  defp query?(%{} = map), do: map |> Map.values() |> query?()
  defp query?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> query?()
  defp query?([head | tail]), do: query?(head) or query?(tail)
  defp query?(_value), do: false

  defp read_joins(selecto) do
    {_iodata, _aliases, joins} = Selecto.Builder.Sql.build_iodata_with_joins(selecto, [])
    joined(selecto, joins)
  rescue
    error in Selecto.PolicyViolation ->
      [{:refused, error.type, error.message}]

    error in ScopeRefusal ->
      if error.reason in @tenant_codes,
        do: [{:refused, error.reason, error.message}],
        else: uncompiled(error)

    error in [Selecto.Error, ArgumentError, RuntimeError] ->
      uncompiled(error)
  end

  defp uncompiled(error),
    do: ["a part that can't be compiled (#{Exception.message(error)})"]

  defp joined(selecto, joins) do
    configured = configured(selecto)

    for join <-
          joins |> List.wrap() |> Enum.flat_map(&with_parents(&1, configured)) |> Enum.uniq(),
        config = configured[join],
        type = Map.get(config, :type) || :left,
        to_string(type) != "left",
        do: "the #{type} join #{inspect(to_string(join))}"
  end

  # A join brings those that it hangs on.
  defp with_parents(join, configured) do
    case configured[join] do
      %{requires_join: parent} when parent != join -> with_parents(parent, configured) ++ [join]
      nil -> []
      _join -> [join]
    end
  end

  defp configured(selecto), do: Map.get(selecto.config || %{}, :joins, %{})
  defp active_joins(selecto), do: List.wrap(selecto.set[:active_joins])

  defp domain_value(selecto, key) do
    domain = selecto.domain || %{}
    Map.get(domain, key, Map.get(domain, Atom.to_string(key)))
  end
end
