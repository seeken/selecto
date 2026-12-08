defmodule Selecto.Builder.Window do
  @moduledoc """
  Builds SQL for window functions.

  This module handles the generation of SQL for window functions including:
  - Ranking functions (ROW_NUMBER, RANK, DENSE_RANK)
  - Offset functions (LAG, LEAD, FIRST_VALUE, LAST_VALUE)  
  - Aggregate functions with OVER clause
  - Window frame specifications
  """

  alias Selecto.AdapterSupport
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.{Helpers, Select}
  alias Selecto.Dialect.Window.FrameBoundary
  alias Selecto.Error
  alias Selecto.Window.{Frame, Spec}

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
    {function_iodata, function_joins, function_params} = build_function_call(selecto, window_spec)
    {over_iodata, over_joins, over_params} = build_over_clause(selecto, window_spec)

    alias_part =
      if window_spec.alias do
        [" AS ", quote_alias(selecto, window_spec.alias)]
      else
        []
      end

    iodata = [function_iodata, " OVER (", over_iodata, ")", alias_part]
    params = function_params ++ over_params

    # The joins the fields' selectors need, and any a related field names
    joins =
      Enum.uniq(function_joins ++ over_joins ++ extract_required_joins(selecto, window_spec))

    {joins, iodata, params}
  end

  # Build the function call part (e.g., "ROW_NUMBER()", "SUM(sales_amount)")
  defp build_function_call(selecto, %Spec{function: function, arguments: arguments}) do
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

      # Aggregate functions - field argument
      func when func in [:sum, :avg, :count, :min, :max, :stddev, :variance] ->
        build_aggregate_function(selecto, func, arguments)
    end
  end

  # Build NTILE function - get bucket count from arguments
  # Default to quartiles
  defp get_ntile_bucket_count(nil), do: 4
  defp get_ntile_bucket_count([]), do: 4
  defp get_ntile_bucket_count([count | _]) when is_integer(count), do: count
  defp get_ntile_bucket_count(_), do: 4

  # Build offset functions (LAG, LEAD)
  defp build_offset_function(selecto, function, arguments) do
    {field, offset} = parse_offset_arguments(arguments)
    {resolved_field, joins, params} = resolve_field_reference(selecto, field)

    func_name = String.upcase(to_string(function))

    case offset do
      1 ->
        {[func_name, "(", resolved_field, ")"], joins, params}

      offset when is_integer(offset) ->
        {[func_name, "(", resolved_field, ", ", {:param, offset}, ")"], joins, params ++ [offset]}
    end
  end

  # Parse arguments for LAG/LEAD functions  
  defp parse_offset_arguments([field]), do: {field, 1}
  defp parse_offset_arguments([field, offset]) when is_integer(offset), do: {field, offset}
  defp parse_offset_arguments([field | _]), do: {field, 1}
  defp parse_offset_arguments(_), do: {nil, 1}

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
  defp build_aggregate_function(selecto, function, arguments) do
    field = get_first_argument(arguments)

    case {function, field} do
      {:count, "*"} ->
        {["COUNT(*)"], [], []}

      {:count, nil} ->
        {["COUNT(*)"], [], []}

      {func, field} when not is_nil(field) ->
        {resolved_field, joins, params} = resolve_field_reference(selecto, field)
        func_name = aggregate_function_name(selecto, func)
        {[func_name, "(", resolved_field, ")"], joins, params}
    end
  end

  # Get first argument from arguments list
  defp get_first_argument(nil), do: nil
  defp get_first_argument([]), do: nil
  defp get_first_argument([first | _]), do: first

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
    resolved = Enum.map(fields, &resolve_field_reference(selecto, &1))
    resolved_fields = resolved |> Enum.map(&elem(&1, 0)) |> Enum.intersperse(", ")

    {["PARTITION BY ", resolved_fields], Enum.flat_map(resolved, &elem(&1, 1)),
     Enum.flat_map(resolved, &elem(&1, 2))}
  end

  # Build ORDER BY clause for window
  defp build_order_by(_selecto, nil), do: {[], [], []}
  defp build_order_by(_selecto, []), do: {[], [], []}

  defp build_order_by(selecto, order_specs) do
    postgresql_nulls? =
      Selecto.AdapterSupport.supports_feature?(selecto.adapter, :postgresql_null_order)

    resolved =
      Enum.map(order_specs, fn {field, direction} ->
        {resolved_field, joins, params} = resolve_field_reference(selecto, field)

        item =
          cond do
            AdapterSupport.adapter_name(selecto.adapter) == :sqlite ->
              null_placed_order(resolved_field, sqlite_order_direction(direction))

            postgresql_nulls? ->
              null_placed_order(resolved_field, direction)

            true ->
              [resolved_field, " ", String.upcase(to_string(direction))]
          end

        {item, joins, params}
      end)

    order_items = resolved |> Enum.map(&elem(&1, 0)) |> Enum.intersperse(", ")

    {["ORDER BY ", order_items], Enum.flat_map(resolved, &elem(&1, 1)),
     Enum.flat_map(resolved, &elem(&1, 2))}
  end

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

  defp build_frame_clause(selecto, %Frame{type: type, start: start_bound, end: end_bound}) do
    type_str = String.upcase(to_string(type))
    start_str = build_frame_boundary(selecto, start_bound)
    end_str = build_frame_boundary(selecto, end_bound)

    iodata = [type_str, " BETWEEN ", start_str, " AND ", end_str]

    {iodata, []}
  end

  # Build individual frame boundary
  defp build_frame_boundary(_selecto, :unbounded_preceding), do: "UNBOUNDED PRECEDING"
  defp build_frame_boundary(_selecto, :current_row), do: "CURRENT ROW"
  defp build_frame_boundary(_selecto, :unbounded_following), do: "UNBOUNDED FOLLOWING"

  defp build_frame_boundary(_selecto, {:preceding, n}) when is_integer(n) and n >= 0,
    do: "#{n} PRECEDING"

  defp build_frame_boundary(_selecto, {:following, n}) when is_integer(n) and n >= 0,
    do: "#{n} FOLLOWING"

  defp build_frame_boundary(selecto, {:interval, interval}) do
    with {:ok, boundary} <- FrameBoundary.new(interval, :preceding),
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
  #
  # An adapter that builds a window itself, as SQLite's LATERAL lowering does,
  # may give a reference it has already quoted, such as
  # `"selecto_root"."person_id"`. That is written as it is when every part is
  # exactly the adapter's own quoting of a name. The public check refuses a
  # quoted name, so no caller reaches this.
  defp resolve_field_reference(selecto, field) when is_binary(field) or is_atom(field) do
    if is_binary(field) and adapter_quoted_reference?(selecto, field) do
      {field, [], []}
    else
      resolve_name(selecto, field)
    end
  end

  # A number is written as itself, as `SUM(5)`.
  defp resolve_field_reference(_selecto, number) when is_integer(number) or is_float(number),
    do: {to_string(number), [], []}

  defp resolve_field_reference(_selecto, field) do
    raise ArgumentError, "a window field must be a field name or a number, got: #{inspect(field)}"
  end

  @quoted_part ~r/\A"(?:[^"]|"")+"(?:\.|\z)/

  defp adapter_quoted_reference?(selecto, field) do
    adapter = Map.get(selecto, :adapter) || AdapterSupport.default_adapter()

    String.starts_with?(field, "\"") and
      AdapterSupport.callback_available?(adapter, :quote_identifier, 1) and
      quoted_parts(field, []) |> adapter_quoted_parts?(adapter)
  end

  # Splits `"a"."b"` into `["\"a\"", "\"b\""]`, or :error if it is not only
  # quoted names joined by dots.
  defp quoted_parts("", parts), do: Enum.reverse(parts)

  defp quoted_parts(text, parts) do
    case Regex.run(@quoted_part, text) do
      [match] ->
        part = String.trim_trailing(match, ".")
        rest = binary_part(text, byte_size(match), byte_size(text) - byte_size(match))

        if String.ends_with?(match, ".") and rest == "",
          do: :error,
          else: quoted_parts(rest, [part | parts])

      nil ->
        :error
    end
  end

  defp adapter_quoted_parts?(:error, _adapter), do: false

  defp adapter_quoted_parts?(parts, adapter) do
    Enum.all?(parts, fn part ->
      name = part |> binary_part(1, byte_size(part) - 2) |> String.replace(~s|""|, ~s|"|)
      adapter.quote_identifier(name) == part
    end)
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

  defp aggregate_function_name(selecto, :stddev) do
    adapter = Map.get(selecto, :adapter, AdapterSupport.default_adapter())

    case Selecto.DialectSupport.aggregate_function_name(adapter, :stddev, selecto) do
      name when is_binary(name) ->
        name

      :not_implemented ->
        "STDDEV"
    end
  end

  defp aggregate_function_name(selecto, :variance) do
    adapter = Map.get(selecto, :adapter, AdapterSupport.default_adapter())

    case Selecto.DialectSupport.aggregate_function_name(adapter, :variance, selecto) do
      name when is_binary(name) ->
        name

      :not_implemented ->
        "VARIANCE"
    end
  end

  defp aggregate_function_name(_selecto, func), do: String.upcase(to_string(func))

  defp quote_alias(selecto, alias_name) do
    adapter = Map.get(selecto, :adapter, AdapterSupport.default_adapter())

    if AdapterSupport.callback_available?(adapter, :quote_identifier, 1) do
      Selecto.SqlName.name(adapter, alias_name)
    else
      Provenance.reference(alias_name)
    end
  end
end
