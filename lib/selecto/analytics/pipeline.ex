defmodule Selecto.Analytics.Pipeline do
  @moduledoc "Applies unit-aware analytical transforms after aggregate execution."

  alias Selecto.Analytics.{Native, TransformRegistry, Unit}

  @op_codes %{
    percent_of_total: 1,
    percent_change: 2,
    percentage_point_change: 3,
    index_to_first: 4,
    cumulative: 5,
    moving_average: 6,
    exponential_moving_average: 7,
    min_max: 8,
    z_score: 9
  }

  @spec apply(list(), list(), map(), atom() | String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def apply(values, transforms, unit, behavior) do
    case apply_series(values, transforms, unit, behavior) do
      {:ok, %{unit: final_unit, transforms: derivation, raw_values: raw, values: current}} ->
        points = zip_points(raw, current, derivation, [])
        {:ok, %{unit: final_unit, transforms: derivation, points: points}}

      error ->
        error
    end
  end

  @doc """
  Applies up to 8 ordered analytical transforms and returns a compact series map
  (`%{unit, transforms, raw_values, values}`) without allocating per-point maps.
  """
  @spec apply_series(list(), list(), map(), atom() | String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def apply_series(values, transforms, unit, behavior)
      when is_list(values) and is_list(transforms) and length(transforms) <= 8 do
    with {:ok, unit} <- normalize_input_unit(unit, transforms),
         {:ok, planned, final_unit, derivation} <- plan_transforms(transforms, unit, behavior) do
      case Native.apply_series(values, planned) do
        {:ok, raw_values, out_values} ->
          {:ok,
           %{
             unit: final_unit,
             transforms: derivation,
             raw_values: raw_values,
             values: out_values
           }}

        :fallback ->
          with {:ok, raw} <- cast_values(values),
               {:ok, current} <- run_planned(planned, raw) do
            {:ok,
             %{
               unit: final_unit,
               transforms: derivation,
               raw_values: raw,
               values: current
             }}
          end
      end
    end
  end

  def apply_series(values, _transforms, _unit, _behavior) when not is_list(values),
    do: {:error, "analytical values must be a list"}

  def apply_series(_values, transforms, _unit, _behavior) when not is_list(transforms),
    do: {:error, "analytical transforms must be a list"}

  def apply_series(_values, _transforms, _unit, _behavior),
    do: {:error, "too many analytical transforms"}

  @doc """
  Applies up to 8 ordered analytical transforms directly to column `index` of a
  row list (`[[...], ...]`) in a single cast pass.
  """
  @spec apply_column(list(), non_neg_integer(), list(), map(), atom() | String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def apply_column(rows, index, transforms, unit, behavior)
      when is_list(rows) and is_integer(index) and index >= 0 and is_list(transforms) and
             length(transforms) <= 8 do
    with {:ok, unit} <- normalize_input_unit(unit, transforms),
         {:ok, planned, final_unit, derivation} <- plan_transforms(transforms, unit, behavior) do
      case Native.apply_column(rows, index, planned) do
        {:ok, raw_values, out_values} ->
          {:ok,
           %{
             unit: final_unit,
             transforms: derivation,
             raw_values: raw_values,
             values: out_values
           }}

        :fallback ->
          with {:ok, raw} <- cast_column(rows, index, []),
               {:ok, current} <- run_planned(planned, raw) do
            {:ok,
             %{
               unit: final_unit,
               transforms: derivation,
               raw_values: raw,
               values: current
             }}
          end
      end
    end
  end

  def apply_column(rows, _index, _transforms, _unit, _behavior) when not is_list(rows),
    do: {:error, "analytical values must be a list"}

  def apply_column(_rows, _index, transforms, _unit, _behavior) when not is_list(transforms),
    do: {:error, "analytical transforms must be a list"}

  def apply_column(_rows, _index, _transforms, _unit, _behavior),
    do: {:error, "too many analytical transforms"}

  defp plan_transforms(transforms, unit, behavior),
    do: plan_transforms_loop(transforms, unit, behavior, [], [])

  defp plan_transforms_loop([], current_unit, _current_behavior, rev_ops, rev_derivation) do
    {:ok, :lists.reverse(rev_ops), current_unit, :lists.reverse(rev_derivation)}
  end

  defp plan_transforms_loop(
         [requested | rest],
         current_unit,
         current_behavior,
         rev_ops,
         rev_derivation
       ) do
    with {:ok, transform} <- normalize_transform(requested),
         {:ok, output_unit} <-
           TransformRegistry.result_unit(
             transform.type,
             current_unit,
             current_behavior
           ),
         {:ok, param} <- extract_op_param(transform) do
      entry = %{
        type: transform.type,
        parameters: transform.parameters,
        input_unit: current_unit,
        output_unit: output_unit
      }

      next_behavior =
        if transform.type in [:moving_average, :exponential_moving_average],
          do: current_behavior,
          else: nil

      op = {Map.fetch!(@op_codes, transform.type), param}

      plan_transforms_loop(
        rest,
        output_unit,
        next_behavior,
        [op | rev_ops],
        [entry | rev_derivation]
      )
    end
  end

  defp extract_op_param(%{type: :moving_average, parameters: parameters}),
    do: integer_parameter(parameters, :window, 2, 365)

  defp extract_op_param(%{type: :exponential_moving_average, parameters: parameters}),
    do: decimal_parameter(parameters, :alpha)

  defp extract_op_param(_transform), do: {:ok, 0}

  defp run_planned([], current), do: {:ok, current}

  defp run_planned([{code, param} | rest], current) do
    {:ok, output} = execute_op(code, param, current)
    run_planned(rest, output)
  end

  defp execute_op(1, _param, values), do: execute(%{type: :percent_of_total}, values)
  defp execute_op(2, _param, values), do: execute(%{type: :percent_change}, values)
  defp execute_op(3, _param, values), do: execute(%{type: :percentage_point_change}, values)
  defp execute_op(4, _param, values), do: execute(%{type: :index_to_first}, values)
  defp execute_op(5, _param, values), do: execute(%{type: :cumulative}, values)

  defp execute_op(6, window, values) do
    if all_integers_or_nil?(values) do
      {:ok, moving_average_van_herk_int(values, window, nil, [])}
    else
      {:ok, moving_average_exact_tuple(values, window)}
    end
  end

  defp execute_op(7, alpha, values), do: {:ok, ema_loop(values, alpha, 1.0 - alpha, nil, [])}
  defp execute_op(8, _param, values), do: execute(%{type: :min_max}, values)
  defp execute_op(9, _param, values), do: execute(%{type: :z_score}, values)

  defp zip_points([], [], _derivation, acc), do: :lists.reverse(acc)

  defp zip_points([raw_value | raw_rest], [value | val_rest], derivation, acc) do
    zip_points(raw_rest, val_rest, derivation, [
      %{raw_value: raw_value, value: value, derivation: derivation} | acc
    ])
  end

  defp normalize_input_unit(nil, []), do: {:ok, nil}
  defp normalize_input_unit(unit, _transforms), do: Unit.normalize_unit(unit)

  defp normalize_transform(requested) when is_atom(requested) or is_binary(requested),
    do: normalize_transform(%{type: requested})

  defp normalize_transform(requested) when is_map(requested) do
    type = Map.get(requested, :type, Map.get(requested, "type"))
    parameters = Map.get(requested, :parameters, Map.get(requested, "parameters", %{}))

    case TransformRegistry.definition(type) do
      nil -> {:error, "analytical transform is not available"}
      %{id: id} when is_map(parameters) -> {:ok, %{type: id, parameters: parameters}}
      _ -> {:error, "analytical transform parameters must be a map"}
    end
  end

  defp normalize_transform(_), do: {:error, "analytical transform must be a map or name"}

  defp cast_values(values), do: cast_values_loop(values, [])

  defp cast_values_loop([], acc), do: {:ok, :lists.reverse(acc)}

  defp cast_values_loop([value | rest], acc) when is_integer(value) or is_float(value),
    do: cast_values_loop(rest, [value | acc])

  defp cast_values_loop([nil | rest], acc),
    do: cast_values_loop(rest, [nil | acc])

  defp cast_values_loop([%Decimal{} = value | rest], acc),
    do: cast_values_loop(rest, [Decimal.to_float(value) | acc])

  defp cast_values_loop([value | rest], acc) do
    case number(value) do
      {:ok, numeric} -> cast_values_loop(rest, [numeric | acc])
      error -> error
    end
  end

  defp cast_column([], _index, acc), do: {:ok, :lists.reverse(acc)}

  defp cast_column([row | rest], index, acc) do
    value = list_nth(row, index)

    cond do
      is_integer(value) or is_float(value) ->
        cast_column(rest, index, [value | acc])

      is_nil(value) ->
        cast_column(rest, index, [nil | acc])

      match?(%Decimal{}, value) ->
        cast_column(rest, index, [Decimal.to_float(value) | acc])

      true ->
        case number(value) do
          {:ok, numeric} -> cast_column(rest, index, [numeric | acc])
          error -> error
        end
    end
  end

  defp list_nth([h | _], 0), do: h
  defp list_nth([_, h | _], 1), do: h
  defp list_nth([_, _, h | _], 2), do: h
  defp list_nth([_, _, _, h | _], 3), do: h
  defp list_nth([_ | t], n), do: list_nth(t, n - 1)
  defp list_nth([], _), do: nil

  defp number(nil), do: {:ok, nil}
  # Keep native integers intact. Coercing them to float here loses raw values
  # above 2^53 even when no transform is requested.
  defp number(value) when is_integer(value) or is_float(value), do: {:ok, value}
  defp number(%Decimal{} = value), do: {:ok, Decimal.to_float(value)}

  defp number(value) when is_binary(value) do
    if Regex.match?(~r/^-?(?:\d+(?:\.\d*)?|\.\d+)$/, value) do
      parseable =
        value
        |> String.replace_prefix("-.", "-0.")
        |> String.replace_prefix(".", "0.")
        |> then(fn text -> if String.ends_with?(text, "."), do: text <> "0", else: text end)

      case Float.parse(parseable) do
        {number, ""} -> {:ok, number}
        _ -> {:error, "analytical series contains a non-numeric value"}
      end
    else
      {:error, "analytical series contains a non-numeric value"}
    end
  end

  defp number(_), do: {:error, "analytical series contains a non-numeric value"}

  defp execute(%{type: :percent_of_total}, values) do
    total = sum_non_nil(values, 0.0)

    if total == 0.0 do
      {:ok, map_nils(values, [])}
    else
      inv = 100.0 / total
      {:ok, scale_values(values, inv, [])}
    end
  end

  defp execute(%{type: :percent_change}, values), do: {:ok, percent_change_loop(values, nil, [])}

  defp execute(%{type: :percentage_point_change}, values),
    do: {:ok, pct_point_change_loop(values, nil, [])}

  defp execute(%{type: :index_to_first}, values) do
    case find_baseline(values) do
      nil -> {:ok, map_nils(values, [])}
      baseline -> {:ok, scale_values(values, 100.0 / baseline, [])}
    end
  end

  defp execute(%{type: :cumulative}, values), do: {:ok, cumulative_loop(values, 0.0, [])}

  defp execute(%{type: :min_max}, values) do
    case min_max_bounds(values, nil, nil) do
      {nil, nil} ->
        {:ok, map_nils(values, [])}

      {min_val, max_val} when max_val == min_val ->
        {:ok, map_nils(values, [])}

      {min_val, max_val} ->
        inv = 100.0 / (max_val - min_val)
        {:ok, min_max_loop(values, min_val, inv, [])}
    end
  end

  defp execute(%{type: :z_score}, values) do
    case sum_and_count(values, 0.0, 0) do
      {_, 0} ->
        {:ok, map_nils(values, [])}

      {total, count} ->
        mean = total / count
        variance = sum_sq_diff(values, mean, 0.0) / count
        deviation = :math.sqrt(variance)

        if deviation == 0.0 do
          {:ok, map_nils(values, [])}
        else
          inv = 1.0 / deviation
          {:ok, z_score_loop(values, mean, inv, [])}
        end
    end
  end

  # Exact arbitrary-precision integer van Herk / Gil-Werman O(N) sliding window.
  # Integer addition is strictly associative and exact, so results are bit-for-bit
  # identical to left-to-right Enum.sum(sample) / length(sample) in O(N) time.
  defp all_integers_or_nil?([]), do: true
  defp all_integers_or_nil?([nil | rest]), do: all_integers_or_nil?(rest)
  defp all_integers_or_nil?([v | rest]) when is_integer(v), do: all_integers_or_nil?(rest)
  defp all_integers_or_nil?(_), do: false

  defp moving_average_van_herk_int([], _window, _prev_suff_tail, acc), do: :lists.reverse(acc)

  defp moving_average_van_herk_int(values, window, prev_suff_tail, acc) do
    {rev_block, rest} = take_block(values, window, [])
    {fwd_block, suff_list} = build_suffixes_int(rev_block, 0, 0, [], [])

    acc =
      case prev_suff_tail do
        nil -> emit_first_block_int(fwd_block, 0, 0, acc)
        tail -> emit_block_int(fwd_block, tail, 0, 0, acc)
      end

    next_suff_tail =
      case suff_list do
        [_ | tail] -> tail
        [] -> []
      end

    moving_average_van_herk_int(rest, window, next_suff_tail, acc)
  end

  defp take_block([], _n, acc), do: {acc, []}
  defp take_block(rest, 0, acc), do: {acc, rest}
  defp take_block([h | t], n, acc), do: take_block(t, n - 1, [h | acc])

  defp build_suffixes_int([], _sum, _cnt, fwd_acc, suff_acc), do: {fwd_acc, suff_acc}

  defp build_suffixes_int([nil | rest], sum, cnt, fwd_acc, suff_acc) do
    build_suffixes_int(rest, sum, cnt, [nil | fwd_acc], [{sum, cnt} | suff_acc])
  end

  defp build_suffixes_int([v | rest], sum, cnt, fwd_acc, suff_acc) do
    sum2 = sum + v
    cnt2 = cnt + 1
    build_suffixes_int(rest, sum2, cnt2, [v | fwd_acc], [{sum2, cnt2} | suff_acc])
  end

  defp emit_first_block_int([], _p_sum, _p_cnt, acc), do: acc

  defp emit_first_block_int([nil | rest], p_sum, p_cnt, acc) do
    emit_first_block_int(rest, p_sum, p_cnt, [nil | acc])
  end

  defp emit_first_block_int([v | rest], p_sum, p_cnt, acc) do
    p_sum2 = p_sum + v
    p_cnt2 = p_cnt + 1
    emit_first_block_int(rest, p_sum2, p_cnt2, [p_sum2 / p_cnt2 | acc])
  end

  defp emit_block_int([], _suff_tail, _p_sum, _p_cnt, acc), do: acc

  defp emit_block_int([nil | rest], [_ | suff_rest], p_sum, p_cnt, acc) do
    emit_block_int(rest, suff_rest, p_sum, p_cnt, [nil | acc])
  end

  defp emit_block_int([v | rest], [{s_sum, s_cnt} | suff_rest], p_sum, p_cnt, acc) do
    p_sum2 = p_sum + v
    p_cnt2 = p_cnt + 1
    emit_block_int(rest, suff_rest, p_sum2, p_cnt2, [(s_sum + p_sum2) / (s_cnt + p_cnt2) | acc])
  end

  defp emit_block_int([nil | rest], [], p_sum, p_cnt, acc) do
    emit_block_int(rest, [], p_sum, p_cnt, [nil | acc])
  end

  defp emit_block_int([v | rest], [], p_sum, p_cnt, acc) do
    p_sum2 = p_sum + v
    p_cnt2 = p_cnt + 1
    emit_block_int(rest, [], p_sum2, p_cnt2, [p_sum2 / p_cnt2 | acc])
  end

  # Zero-allocation left-to-right sliding sum over a tuple for float series,
  # preserving bit-exact IEEE-754 summation order without list comprehensions.
  defp moving_average_exact_tuple(values, window) do
    indexed = List.to_tuple(values)
    moving_average_tuple_loop(values, indexed, 0, window, [])
  end

  defp moving_average_tuple_loop([], _indexed, _index, _window, acc), do: :lists.reverse(acc)

  defp moving_average_tuple_loop([nil | rest], indexed, index, window, acc) do
    moving_average_tuple_loop(rest, indexed, index + 1, window, [nil | acc])
  end

  defp moving_average_tuple_loop([_ | rest], indexed, index, window, acc) do
    start = if index + 1 >= window, do: index + 1 - window, else: 0
    avg = sum_tuple_range(indexed, start, index, 0, 0)
    moving_average_tuple_loop(rest, indexed, index + 1, window, [avg | acc])
  end

  defp sum_tuple_range(indexed, pos, last, sum, cnt) when pos <= last do
    case elem(indexed, pos) do
      nil -> sum_tuple_range(indexed, pos + 1, last, sum, cnt)
      v -> sum_tuple_range(indexed, pos + 1, last, sum + v, cnt + 1)
    end
  end

  defp sum_tuple_range(_indexed, _pos, _last, sum, cnt), do: sum / cnt

  defp percent_change_loop([], _prev, acc), do: :lists.reverse(acc)

  defp percent_change_loop([nil | rest], _prev, acc),
    do: percent_change_loop(rest, nil, [nil | acc])

  defp percent_change_loop([value | rest], nil, acc),
    do: percent_change_loop(rest, value, [nil | acc])

  defp percent_change_loop([value | rest], prev, acc) when prev == 0,
    do: percent_change_loop(rest, value, [nil | acc])

  defp percent_change_loop([value | rest], prev, acc),
    do: percent_change_loop(rest, value, [(value - prev) / prev * 100.0 | acc])

  defp pct_point_change_loop([], _prev, acc), do: :lists.reverse(acc)

  defp pct_point_change_loop([nil | rest], _prev, acc),
    do: pct_point_change_loop(rest, nil, [nil | acc])

  defp pct_point_change_loop([value | rest], nil, acc),
    do: pct_point_change_loop(rest, value, [nil | acc])

  defp pct_point_change_loop([value | rest], prev, acc),
    do: pct_point_change_loop(rest, value, [value - prev | acc])

  defp sum_non_nil([], sum), do: sum
  defp sum_non_nil([nil | rest], sum), do: sum_non_nil(rest, sum)
  defp sum_non_nil([v | rest], sum), do: sum_non_nil(rest, sum + v)

  defp sum_and_count([], sum, cnt), do: {sum, cnt}
  defp sum_and_count([nil | rest], sum, cnt), do: sum_and_count(rest, sum, cnt)
  defp sum_and_count([v | rest], sum, cnt), do: sum_and_count(rest, sum + v, cnt + 1)

  defp sum_sq_diff([], _mean, sum), do: sum
  defp sum_sq_diff([nil | rest], mean, sum), do: sum_sq_diff(rest, mean, sum)

  defp sum_sq_diff([v | rest], mean, sum) do
    d = v - mean
    sum_sq_diff(rest, mean, sum + d * d)
  end

  defp map_nils([], acc), do: :lists.reverse(acc)
  defp map_nils([_ | rest], acc), do: map_nils(rest, [nil | acc])

  defp scale_values([], _factor, acc), do: :lists.reverse(acc)
  defp scale_values([nil | rest], factor, acc), do: scale_values(rest, factor, [nil | acc])
  defp scale_values([v | rest], factor, acc), do: scale_values(rest, factor, [v * factor | acc])

  defp find_baseline([]), do: nil
  defp find_baseline([nil | rest]), do: find_baseline(rest)
  defp find_baseline([v | rest]) when v == 0, do: find_baseline(rest)
  defp find_baseline([v | _]), do: v

  defp cumulative_loop([], _running, acc), do: :lists.reverse(acc)

  defp cumulative_loop([nil | rest], running, acc),
    do: cumulative_loop(rest, running, [nil | acc])

  defp cumulative_loop([v | rest], running, acc) do
    next = running + v
    cumulative_loop(rest, next, [next | acc])
  end

  defp ema_loop([], _alpha, _keep, _prev, acc), do: :lists.reverse(acc)

  defp ema_loop([nil | rest], alpha, keep, prev, acc),
    do: ema_loop(rest, alpha, keep, prev, [nil | acc])

  defp ema_loop([v | rest], alpha, keep, nil, acc),
    do: ema_loop(rest, alpha, keep, v, [v | acc])

  defp ema_loop([v | rest], alpha, keep, prev, acc) do
    next = alpha * v + keep * prev
    ema_loop(rest, alpha, keep, next, [next | acc])
  end

  defp min_max_bounds([], min_v, max_v), do: {min_v, max_v}
  defp min_max_bounds([nil | rest], min_v, max_v), do: min_max_bounds(rest, min_v, max_v)
  defp min_max_bounds([v | rest], nil, nil), do: min_max_bounds(rest, v, v)

  defp min_max_bounds([v | rest], min_v, max_v) do
    min2 = if v < min_v, do: v, else: min_v
    max2 = if v > max_v, do: v, else: max_v
    min_max_bounds(rest, min2, max2)
  end

  defp min_max_loop([], _min_v, _inv, acc), do: :lists.reverse(acc)

  defp min_max_loop([nil | rest], min_v, inv, acc),
    do: min_max_loop(rest, min_v, inv, [nil | acc])

  defp min_max_loop([v | rest], min_v, inv, acc),
    do: min_max_loop(rest, min_v, inv, [(v - min_v) * inv | acc])

  defp z_score_loop([], _mean, _inv, acc), do: :lists.reverse(acc)
  defp z_score_loop([nil | rest], mean, inv, acc), do: z_score_loop(rest, mean, inv, [nil | acc])

  defp z_score_loop([v | rest], mean, inv, acc),
    do: z_score_loop(rest, mean, inv, [(v - mean) * inv | acc])

  defp integer_parameter(parameters, key, minimum, maximum) do
    value = Map.get(parameters, key, Map.get(parameters, Atom.to_string(key)))
    parsed = if is_integer(value), do: {value, ""}, else: Integer.parse(to_string(value || ""))

    case parsed do
      {number, ""} when number >= minimum and number <= maximum -> {:ok, number}
      _ -> {:error, "#{key} must be an integer from #{minimum} through #{maximum}"}
    end
  end

  defp decimal_parameter(parameters, key) do
    value = Map.get(parameters, key, Map.get(parameters, Atom.to_string(key)))

    with {:ok, number} <- number(value),
         true <- number > 0 and number <= 1,
         do: {:ok, number},
         else: (_ -> {:error, "#{key} must be a number greater than 0 and at most 1"})
  end
end
