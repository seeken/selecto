defmodule Selecto.Rule.FastEvaluator do
  @moduledoc false

  alias Selecto.Analytics.Native
  alias Selecto.Rule.{Budget, CompiledPlan, Pattern, Result}

  @missing :__selecto_rule_missing__
  @work 2_000_000
  @bytes 4096
  @text_bytes 16_384
  @items 1000
  @max_small_int 9_999_999_999_999_999
  @max_integer String.duplicate("9", @bytes) |> String.to_integer()
  @scope_key {Budget, :native_scope}

  @pow10 {
    1,
    10,
    100,
    1_000,
    10_000,
    100_000,
    1_000_000,
    10_000_000,
    100_000_000,
    1_000_000_000,
    10_000_000_000,
    100_000_000_000,
    1_000_000_000_000,
    10_000_000_000_000,
    100_000_000_000_000,
    1_000_000_000_000_000,
    10_000_000_000_000_000,
    100_000_000_000_000_000,
    1_000_000_000_000_000_000,
    10_000_000_000_000_000_000,
    100_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000_000_000_000_000,
    1_000_000_000_000_000_000_000_000_000_000_000_000,
    10_000_000_000_000_000_000_000_000_000_000_000_000,
    100_000_000_000_000_000_000_000_000_000_000_000_000
  }

  @messages %{
    required: "value is required",
    null: "value must not be null",
    forbidden: "value must be absent",
    invalid_type: "value has the wrong type",
    blank: "text must not be blank",
    invalid_text_length: "text length is outside its declared bounds",
    pattern_mismatch: "text does not match its declared pattern",
    text_mismatch: "text does not contain the declared text",
    numeric_bound: "number violates its declared bound",
    numeric_range: "number is outside its declared range",
    not_integer: "number must be an integer",
    not_multiple: "number is not a declared multiple",
    not_included: "value is not included",
    excluded: "value is excluded",
    not_equal: "value is not equal",
    equal_to_excluded: "value equals its excluded value",
    invalid_collection_count: "collection count is outside its declared bounds",
    invalid_collection_sum: "collection sum is outside its declared bounds",
    missing_sum_field: "collection item is missing the sum field",
    missing_unique_field: "collection item is missing a unique field",
    invalid_collection_item: "collection item must be an object",
    duplicate_collection_value: "collection values must be unique",
    missing_related_value: "related value is missing",
    invalid_related_value_type: "related values cannot be ordered",
    related_value_comparison: "value does not satisfy its related comparison",
    no_rule_matched: "no rule matched",
    negated_rule_matched: "negated rule matched",
    normalization_error: "value could not be normalized",
    evaluation_limit: "rule evaluation exceeds its finite resource budget"
  }

  for {code, msg} <- @messages do
    defp message_for_code(unquote(code), _fallback), do: unquote(msg)
  end

  defp message_for_code(_code, fallback), do: fallback

  def evaluate(%CompiledPlan{} = plan, scope, values, opts) do
    scope_str = to_str(scope)

    {op_str, action_str, auth_stage, skip_norm?} =
      case opts do
        [] -> {nil, nil, nil, false}
        [{:operation, v}] -> {maybe_str(v), nil, nil, false}
        [{:operation, v}, {:authoritative_stage, a}] -> {maybe_str(v), nil, a, false}
        [{:authoritative_stage, a}, {:operation, v}] -> {maybe_str(v), nil, a, false}
        _ -> parse_opts(opts, nil, nil, nil, false)
      end

    entry =
      case Map.get(plan.by_scope_op, {scope_str, op_str}) do
        nil ->
          nil

        {:direct, e} ->
          e

        {:by_action, action_map, fallback_entry} ->
          Map.get(action_map, action_str, fallback_entry)
      end

    case entry do
      nil ->
        %Result{values: values, disposition: :passed, outcomes: [], obligations: []}

      {bindings, norm_locs, batch_meta, native_ref, all_passed, all_pending, all_pending_disp} ->
        if native_ref != nil do
          eval_native_or_fallback(
            native_ref,
            bindings,
            norm_locs,
            batch_meta,
            all_passed,
            all_pending,
            all_pending_disp,
            values,
            auth_stage,
            skip_norm?
          )
        else
          run_with_budget(bindings, norm_locs, batch_meta, values, auth_stage, skip_norm?)
        end
    end
  end

  defp eval_native_or_fallback(
         native_ref,
         bindings,
         norm_locs,
         batch_meta,
         all_passed,
         all_pending,
         all_pending_disp,
         values,
         auth_stage,
         skip_norm?
       ) do
    scope_counter = Process.get(@scope_key)
    start_rem = if scope_counter, do: :atomics.get(scope_counter, 1), else: @work
    auth_id = auth_stage_to_id(auth_stage)
    skip_int = if skip_norm?, do: 1, else: 0

    case Native.eval_rules_group_nif(native_ref, values, auth_id, skip_int, start_rem, nil) do
      {:all_passed, final_values, spent} ->
        if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          :atomics.put(scope_counter, 1, -1)
          limit_result(bindings)
        else
          %Result{
            values: final_values,
            disposition: :passed,
            outcomes: all_passed,
            obligations: []
          }
        end

      {:all_pending, spent} ->
        if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          :atomics.put(scope_counter, 1, -1)
          limit_result(bindings)
        else
          %Result{
            values: values,
            disposition: all_pending_disp,
            outcomes: [],
            obligations: all_pending
          }
        end

      {:s_na, final_values, spent} ->
        if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          :atomics.put(scope_counter, 1, -1)
          limit_result(bindings)
        else
          [cb] = bindings

          %Result{
            values: final_values,
            disposition: :not_applicable,
            outcomes: cb.na_outcomes_list,
            obligations: []
          }
        end

      {:s_f, disp, final_values, code, spent} ->
        if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          :atomics.put(scope_counter, 1, -1)
          limit_result(bindings)
        else
          [cb] = bindings

          outcomes =
            case cb.fail_outcomes_by_code do
              %{^code => list} -> list
              _ -> [elem(build_single_outcome(cb, {:failed, code, ""}), 0)]
            end

          %Result{
            values: final_values,
            disposition: disp,
            outcomes: outcomes,
            obligations: []
          }
        end

      {:outcomes, disp, final_values, statuses, spent} ->
        if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          :atomics.put(scope_counter, 1, -1)
          limit_result(bindings)
        else
          {outcomes, obligations} = materialize_outcomes_fast(bindings, statuses)

          %Result{
            values: final_values,
            disposition: disp,
            outcomes: outcomes,
            obligations: obligations
          }
        end

      {:need_nfc, nfc_inputs} ->
        nfc_cache =
          case nfc_inputs do
            [bin] ->
              val =
                case :unicode.characters_to_nfc_binary(bin) do
                  out when is_binary(out) -> out
                  _ -> :error
                end

              {bin, val}

            list ->
              compute_nfc_map(list, %{})
          end

        handle_native_result(
          Native.eval_rules_group_nif(
            native_ref,
            values,
            auth_id,
            skip_int,
            start_rem,
            nfc_cache
          ),
          scope_counter,
          bindings,
          norm_locs,
          batch_meta,
          all_passed,
          all_pending,
          all_pending_disp,
          values,
          auth_stage,
          skip_norm?
        )

      :limit_exceeded ->
        if scope_counter, do: :atomics.put(scope_counter, 1, -1)
        limit_result(bindings)

      :fallback ->
        run_with_budget(bindings, norm_locs, batch_meta, values, auth_stage, skip_norm?)
    end
  end

  defp handle_native_result(
         {:all_passed, final_values, spent},
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         all_passed,
         _all_pending,
         _all_pending_disp,
         _values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
      :atomics.put(scope_counter, 1, -1)
      limit_result(bindings)
    else
      %Result{values: final_values, disposition: :passed, outcomes: all_passed, obligations: []}
    end
  end

  defp handle_native_result(
         {:all_pending, spent},
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         _all_passed,
         all_pending,
         all_pending_disp,
         values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
      :atomics.put(scope_counter, 1, -1)
      limit_result(bindings)
    else
      %Result{
        values: values,
        disposition: all_pending_disp,
        outcomes: [],
        obligations: all_pending
      }
    end
  end

  defp handle_native_result(
         {:s_na, final_values, spent},
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         _all_passed,
         _all_pending,
         _all_pending_disp,
         _values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
      :atomics.put(scope_counter, 1, -1)
      limit_result(bindings)
    else
      [cb] = bindings

      %Result{
        values: final_values,
        disposition: :not_applicable,
        outcomes: cb.na_outcomes_list,
        obligations: []
      }
    end
  end

  defp handle_native_result(
         {:s_f, disp, final_values, code, spent},
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         _all_passed,
         _all_pending,
         _all_pending_disp,
         _values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
      :atomics.put(scope_counter, 1, -1)
      limit_result(bindings)
    else
      [cb] = bindings

      outcomes =
        case cb.fail_outcomes_by_code do
          %{^code => list} -> list
          _ -> [elem(build_single_outcome(cb, {:failed, code, ""}), 0)]
        end

      %Result{
        values: final_values,
        disposition: disp,
        outcomes: outcomes,
        obligations: []
      }
    end
  end

  defp handle_native_result(
         {:outcomes, disp, final_values, statuses, spent},
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         _all_passed,
         _all_pending,
         _all_pending_disp,
         _values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter != nil and spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
      :atomics.put(scope_counter, 1, -1)
      limit_result(bindings)
    else
      {outcomes, obligations} = materialize_outcomes_fast(bindings, statuses)

      %Result{
        values: final_values,
        disposition: disp,
        outcomes: outcomes,
        obligations: obligations
      }
    end
  end

  defp handle_native_result(
         :limit_exceeded,
         scope_counter,
         bindings,
         _norm_locs,
         _batch_meta,
         _all_passed,
         _all_pending,
         _all_pending_disp,
         _values,
         _auth_stage,
         _skip_norm?
       ) do
    if scope_counter, do: :atomics.put(scope_counter, 1, -1)
    limit_result(bindings)
  end

  defp handle_native_result(
         _fallback_or_need_nfc,
         _scope_counter,
         bindings,
         norm_locs,
         batch_meta,
         _all_passed,
         _all_pending,
         _all_pending_disp,
         values,
         auth_stage,
         skip_norm?
       ) do
    run_with_budget(bindings, norm_locs, batch_meta, values, auth_stage, skip_norm?)
  end

  defp materialize_outcomes_fast([cb], [st]) do
    case st do
      :p -> {[cb.passed_outcome], []}
      :na -> {[cb.na_outcome], []}
      :pend -> {[], [cb.pending_obligation]}
      {:f, code} -> {[elem(build_single_outcome(cb, {:failed, code, ""}), 0)], []}
      {:f, code, msg} -> {[elem(build_single_outcome(cb, {:failed, code, msg}), 0)], []}
      {:e, code} -> {[elem(build_single_outcome(cb, {:error, code, ""}), 0)], []}
    end
  end

  defp materialize_outcomes_fast(bindings, statuses) do
    materialize_outcomes(bindings, statuses, [], [])
  end

  defp compute_nfc_map([], acc), do: acc

  defp compute_nfc_map([bin | rest], acc) do
    val =
      case :unicode.characters_to_nfc_binary(bin) do
        out when is_binary(out) -> out
        _ -> :error
      end

    compute_nfc_map(rest, Map.put(acc, bin, val))
  end

  defp materialize_outcomes([], [], outcomes_rev, obls_rev) do
    {:lists.reverse(outcomes_rev), :lists.reverse(obls_rev)}
  end

  defp materialize_outcomes([cb | bs], [st | ss], outcomes_rev, obls_rev) do
    case st do
      :p ->
        materialize_outcomes(bs, ss, [cb.passed_outcome | outcomes_rev], obls_rev)

      :na ->
        materialize_outcomes(bs, ss, [cb.na_outcome | outcomes_rev], obls_rev)

      :pend ->
        materialize_outcomes(bs, ss, outcomes_rev, [cb.pending_obligation | obls_rev])

      {:f, code} ->
        {outcome, _} = build_single_outcome(cb, {:failed, code, ""})
        materialize_outcomes(bs, ss, [outcome | outcomes_rev], obls_rev)

      {:f, code, msg} ->
        {outcome, _} = build_single_outcome(cb, {:failed, code, msg})
        materialize_outcomes(bs, ss, [outcome | outcomes_rev], obls_rev)

      {:e, code} ->
        {outcome, _} = build_single_outcome(cb, {:error, code, ""})
        materialize_outcomes(bs, ss, [outcome | outcomes_rev], obls_rev)
    end
  end

  defp limit_result([first | _]) do
    %Result{
      disposition: :error,
      values: %{},
      outcomes: [first.limit_outcome],
      obligations: []
    }
  end

  defp auth_stage_to_id("input"), do: 0
  defp auth_stage_to_id("action_input"), do: 1
  defp auth_stage_to_id("candidate"), do: 2
  defp auth_stage_to_id("transaction"), do: 3
  defp auth_stage_to_id("evidence"), do: 4
  defp auth_stage_to_id(_), do: -1

  defp run_with_budget(bindings, norm_locs, batch_meta, values, auth_stage, skip_norm?) do
    scope_counter = Process.get(@scope_key)
    start_rem = if scope_counter, do: :atomics.get(scope_counter, 1), else: @work

    try do
      {result, final_rem} =
        execute_bindings(
          bindings,
          norm_locs,
          batch_meta,
          values,
          auth_stage,
          skip_norm?,
          start_rem
        )

      if scope_counter do
        spent = start_rem - final_rem

        if spent > 0 and :atomics.sub_get(scope_counter, 1, spent) < 0 do
          Budget.refuse()
        end
      end

      result
    rescue
      Budget.Limit ->
        if scope_counter, do: :atomics.put(scope_counter, 1, -1)
        first = hd(bindings)

        %Result{
          disposition: :error,
          values: %{},
          outcomes: [first.limit_outcome],
          obligations: []
        }
    end
  end

  # Single-binding fast path (common case: 1 matching binding)
  defp execute_bindings([cb], norm_locs, _batch_meta, values, auth_stage, skip_norm?, rem) do
    rem = check_value_budget(values, rem, 0, 32)

    if cb.test_cost == :limit_exceeded or cb.condition_cost == :limit_exceeded do
      Budget.refuse()
    end

    rem = spend(rem, cb.test_cost + cb.condition_cost)
    {orig_val, rem} = fetch_binding_value(values, cb, rem)
    text_cost = compute_consumed_text_cost(orig_val, 0)
    rem = preflight_with_meta(cb.test, cb.test_pf, orig_val, text_cost, values, rem)

    rem =
      if cb.condition,
        do: preflight_with_meta(cb.condition, cb.cond_pf, orig_val, text_cost, values, rem),
        else: rem

    if cb.requires_authority? and auth_stage != cb.stage do
      disp = if cb.required?, do: :pending, else: :passed

      {%Result{
         values: values,
         outcomes: [],
         obligations: [cb.pending_obligation],
         disposition: disp
       }, rem}
    else
      case maybe_normalize_single(norm_locs, values, orig_val, auth_stage, skip_norm?, rem) do
        {:ok, values, val, rem} ->
          eval_single_binding(cb, values, val, rem)

        {:norm_error, values, err_outcome_info, rem} ->
          {outcome, disp} = build_single_outcome(cb, err_outcome_info)
          {%Result{values: values, outcomes: [outcome], obligations: [], disposition: disp}, rem}
      end
    end
  end

  # Multi-binding path
  defp execute_bindings(bindings, norm_locs, batch_meta, values, auth_stage, skip_norm?, rem) do
    rem_before_val = rem
    {rem, top_tc} = check_root_budget_with_top(values, rem)
    val_cost = rem_before_val - rem

    rem =
      case batch_meta do
        {_count, _cost_sum, true} ->
          Budget.refuse()

        {count, cost_sum, false} ->
          spend(rem, count * val_cost + cost_sum)

        nil ->
          charge_dynamic_batch_costs(bindings, val_cost, rem)
      end

    {rem, path_cache} = preflight_bindings_loop(bindings, values, top_tc, rem, %{})

    {values, norm_errors, rem, val_cache} =
      if norm_locs == [] or skip_norm? do
        {values, nil, rem, path_cache}
      else
        {new_values, errs, rem, updated_cache} =
          normalize_all_locations(norm_locs, values, auth_stage, rem, %{}, path_cache)

        {new_values, errs, rem, updated_cache}
      end

    {outcomes_rev, obligations_rev, has_err?, has_fail?, has_req_obl?, all_na?, rem} =
      eval_multi_bindings(
        bindings,
        values,
        val_cache,
        norm_errors,
        auth_stage,
        rem,
        [],
        [],
        false,
        false,
        false,
        true
      )

    outcomes = :lists.reverse(outcomes_rev)
    obligations = :lists.reverse(obligations_rev)

    disp =
      cond do
        has_err? -> :error
        has_fail? -> :failed
        has_req_obl? -> :pending
        obligations == [] and outcomes != [] and all_na? -> :not_applicable
        true -> :passed
      end

    {%Result{values: values, outcomes: outcomes, obligations: obligations, disposition: disp},
     rem}
  end

  defp charge_dynamic_batch_costs([], _val_cost, rem), do: rem

  defp charge_dynamic_batch_costs([cb | rest], val_cost, rem) do
    if cb.test_cost == :limit_exceeded or cb.condition_cost == :limit_exceeded do
      Budget.refuse()
    end

    charge_dynamic_batch_costs(
      rest,
      val_cost,
      spend(rem, val_cost + cb.test_cost + cb.condition_cost)
    )
  end

  defp preflight_bindings_loop([], _values, _top_tc, rem, cache), do: {rem, cache}

  defp preflight_bindings_loop([cb | rest], values, top_tc, rem, cache) do
    path = cb.path

    {orig_val, text_cost, rem, cache} =
      case Map.fetch(cache, path) do
        {:ok, {cached_val, fetch_cost, cached_tc}} ->
          {cached_val, cached_tc, spend(rem, fetch_cost), cache}

        :error ->
          rem_before = rem
          {fetched_val, rem_after} = fetch_binding_value(values, cb, rem)
          fetch_cost = rem_before - rem_after

          tc =
            case top_tc do
              %{^path => {tc_val, max_bin}} ->
                if max_bin > @bytes, do: Budget.refuse()
                tc_val

              _ ->
                compute_consumed_text_cost(fetched_val, 0)
            end

          {fetched_val, tc, rem_after, Map.put(cache, path, {fetched_val, fetch_cost, tc})}
      end

    rem = preflight_with_meta(cb.test, cb.test_pf, orig_val, text_cost, values, rem)

    rem =
      if cb.condition,
        do: preflight_with_meta(cb.condition, cb.cond_pf, orig_val, text_cost, values, rem),
        else: rem

    preflight_bindings_loop(rest, values, top_tc, rem, cache)
  end

  defp maybe_normalize_single([], values, orig_val, _auth_stage, _skip_norm?, rem) do
    {:ok, values, orig_val, rem}
  end

  defp maybe_normalize_single(_norm_locs, values, orig_val, _auth_stage, true, rem) do
    {:ok, values, orig_val, rem}
  end

  defp maybe_normalize_single([loc], values, orig_val, auth_stage, false, rem) do
    if loc.requires_authority? and auth_stage != loc.stage do
      {:ok, values, orig_val, rem}
    else
      if orig_val == @missing or is_nil(orig_val) do
        {:ok, values, orig_val, rem}
      else
        case run_normalizer(loc.normalizer, orig_val, rem) do
          {:ok, normalized, rem} ->
            if normalized === orig_val do
              rem = spend(rem, if(is_map(values), do: map_size(values) + 1, else: 0))
              {:ok, values, normalized, rem}
            else
              {updated, rem} = put_binding_value(values, loc, normalized, rem)
              {:ok, updated, normalized, rem}
            end

          {:error, :evaluation_limit, rem} ->
            {:norm_error, values,
             {:error, :evaluation_limit, "portable rule evaluation limit exceeded"}, rem}

          {:failed, msg, rem} ->
            {:norm_error, values, {:failed, :normalization_error, msg}, rem}
        end
      end
    end
  end

  defp eval_single_binding(cb, values, val, rem) do
    case eval_condition(cb, val, values, rem) do
      {:passed, rem} ->
        rem = spend(rem, cb.test_cost)

        case safe_eval_test(cb.test, val, values, rem) do
          {:passed, rem} ->
            {%Result{
               values: values,
               outcomes: [cb.passed_outcome],
               obligations: [],
               disposition: :passed
             }, rem}

          {other, rem} ->
            {outcome, disp} = build_single_outcome(cb, other)

            {%Result{values: values, outcomes: [outcome], obligations: [], disposition: disp},
             rem}
        end

      {:not_applicable, rem} ->
        {%Result{
           values: values,
           outcomes: [cb.na_outcome],
           obligations: [],
           disposition: :not_applicable
         }, rem}

      {{:error, _, _} = err, rem} ->
        {outcome, disp} = build_single_outcome(cb, err)
        {%Result{values: values, outcomes: [outcome], obligations: [], disposition: disp}, rem}
    end
  end

  defp build_single_outcome(cb, {:failed, code, fallback_msg}) do
    msg = cb.default_msg || message_for_code(code, fallback_msg)
    outcome = %{cb.outcome_base | disposition: :failed, code: code, message: msg}
    disp = if cb.required?, do: :failed, else: :passed
    {outcome, disp}
  end

  defp build_single_outcome(cb, {:error, code, fallback_msg}) do
    msg = message_for_code(code, fallback_msg)
    outcome = %{cb.outcome_base | disposition: :error, code: code, message: msg}
    {outcome, :error}
  end

  defp normalize_all_locations([], values, _auth_stage, rem, errors, path_cache) do
    {values, if(map_size(errors) == 0, do: nil, else: errors), rem, path_cache}
  end

  defp normalize_all_locations([loc | rest], values, auth_stage, rem, errors, path_cache) do
    if loc.requires_authority? and auth_stage != loc.stage do
      normalize_all_locations(rest, values, auth_stage, rem, errors, path_cache)
    else
      loc_path = loc.path

      {val, rem} =
        case path_cache do
          %{^loc_path => {cached_val, fetch_cost, _tc}} ->
            {cached_val, spend(rem, fetch_cost)}

          _ ->
            fetch_binding_value(values, loc, rem)
        end

      if val == @missing or is_nil(val) do
        normalize_all_locations(rest, values, auth_stage, rem, errors, path_cache)
      else
        case run_normalizer(loc.normalizer, val, rem) do
          {:ok, normalized, rem} ->
            if normalized === val do
              rem = spend(rem, if(is_map(values), do: map_size(values) + 1, else: 0))
              normalize_all_locations(rest, values, auth_stage, rem, errors, path_cache)
            else
              {updated, rem} = put_binding_value(values, loc, normalized, rem)

              next_cache =
                if path_cache != nil and loc.single_key != nil and is_map(updated) and
                     map_size(updated) == map_size(values) and
                     not has_nested_key?(path_cache, loc.single_key) do
                  case Map.fetch(path_cache, loc_path) do
                    {:ok, {_old, fetch_cost, tc}} ->
                      Map.put(path_cache, loc_path, {normalized, fetch_cost, tc})

                    :error ->
                      nil
                  end
                else
                  nil
                end

              normalize_all_locations(rest, updated, auth_stage, rem, errors, next_cache)
            end

          {:error, :evaluation_limit, rem} ->
            err = {:error, :evaluation_limit, "portable rule evaluation limit exceeded"}

            normalize_all_locations(
              rest,
              values,
              auth_stage,
              rem,
              Map.put(errors, loc.location, err),
              path_cache
            )

          {:failed, msg, rem} ->
            err = {:failed, :normalization_error, msg}

            normalize_all_locations(
              rest,
              values,
              auth_stage,
              rem,
              Map.put(errors, loc.location, err),
              path_cache
            )
        end
      end
    end
  end

  defp has_nested_key?(path_cache, key) do
    check_nested_iter(:maps.next(:maps.iterator(path_cache)), key)
  end

  defp check_nested_iter(:none, _key), do: false
  defp check_nested_iter({[k, _ | _], _v, _iter}, k), do: true
  defp check_nested_iter({_, _, iter}, key), do: check_nested_iter(:maps.next(iter), key)

  defp eval_multi_bindings(
         [],
         _values,
         _val_cache,
         _norm_errors,
         _auth_stage,
         rem,
         outcomes,
         obls,
         e,
         f,
         r,
         na
       ) do
    {outcomes, obls, e, f, r, na, rem}
  end

  defp eval_multi_bindings(
         [cb | rest],
         values,
         val_cache,
         norm_errors,
         auth_stage,
         rem,
         outcomes,
         obls,
         e,
         f,
         r,
         na
       ) do
    cond do
      cb.requires_authority? and auth_stage != cb.stage ->
        eval_multi_bindings(
          rest,
          values,
          val_cache,
          norm_errors,
          auth_stage,
          rem,
          outcomes,
          [cb.pending_obligation | obls],
          e,
          f,
          r or cb.required?,
          false
        )

      norm_errors != nil and Map.has_key?(norm_errors, cb.location) ->
        err = Map.fetch!(norm_errors, cb.location)
        {outcome, disp} = build_single_outcome(cb, err)

        eval_multi_bindings(
          rest,
          values,
          val_cache,
          norm_errors,
          auth_stage,
          rem,
          [outcome | outcomes],
          obls,
          e or disp == :error,
          f or disp == :failed,
          r,
          false
        )

      true ->
        {val, rem} =
          if val_cache != nil do
            {cached_val, fetch_cost, _tc} = Map.fetch!(val_cache, cb.path)
            {cached_val, spend(rem, fetch_cost)}
          else
            fetch_binding_value(values, cb, rem)
          end

        case eval_condition(cb, val, values, rem) do
          {:not_applicable, rem} ->
            eval_multi_bindings(
              rest,
              values,
              val_cache,
              norm_errors,
              auth_stage,
              rem,
              [cb.na_outcome | outcomes],
              obls,
              e,
              f,
              r,
              na
            )

          {{:error, _, _} = err, rem} ->
            {outcome, _} = build_single_outcome(cb, err)

            eval_multi_bindings(
              rest,
              values,
              val_cache,
              norm_errors,
              auth_stage,
              rem,
              [outcome | outcomes],
              obls,
              true,
              f,
              r,
              false
            )

          {:passed, rem} ->
            rem = spend(rem, cb.test_cost)

            case safe_eval_test(cb.test, val, values, rem) do
              {:passed, rem} ->
                eval_multi_bindings(
                  rest,
                  values,
                  val_cache,
                  norm_errors,
                  auth_stage,
                  rem,
                  [cb.passed_outcome | outcomes],
                  obls,
                  e,
                  f,
                  r,
                  false
                )

              {other, rem} ->
                {outcome, disp} = build_single_outcome(cb, other)

                eval_multi_bindings(
                  rest,
                  values,
                  val_cache,
                  norm_errors,
                  auth_stage,
                  rem,
                  [outcome | outcomes],
                  obls,
                  e or disp == :error,
                  f or disp == :failed,
                  r,
                  false
                )
            end
        end
    end
  end

  defp eval_condition(%{condition: nil}, _val, _values, rem), do: {:passed, rem}

  defp eval_condition(cb, val, values, rem) do
    rem = spend(rem, cb.condition_cost)

    case safe_eval_test(cb.condition, val, values, rem) do
      {:passed, rem} -> {:passed, rem}
      {{:failed, _, _}, rem} -> {:not_applicable, rem}
      {{:error, _, _} = err, rem} -> {err, rem}
    end
  end

  defp safe_eval_test(test, val, root, rem) do
    eval_node(test, val, root, spend(rem, 1))
  end

  # ---- Preflight ------------------------------------------------------------

  defp preflight_with_meta(test, {nodes, decs, pats, deep?}, val, text_cost, root, rem) do
    rem = spend(rem, nodes + text_cost * nodes)

    rem =
      if pats > 0 and is_binary(val) do
        spend(rem, byte_size(val) * pats)
      else
        rem
      end

    rem =
      if decs > 0 do
        rem_before = rem
        rem_after = preflight_decimal_value(val, rem)

        if decs > 1 do
          dec_cost = rem_before - rem_after
          spend(rem_after, dec_cost * (decs - 1))
        else
          rem_after
        end
      else
        rem
      end

    if deep? do
      preflight_deep(test, val, root, rem)
    else
      rem
    end
  end

  defp preflight_deep({:all, kids}, val, root, rem) do
    Enum.reduce(kids, rem, &preflight_deep(&1, val, root, &2))
  end

  defp preflight_deep({:any, kids}, val, root, rem) do
    Enum.reduce(kids, rem, &preflight_deep(&1, val, root, &2))
  end

  defp preflight_deep({:not, kid}, val, root, rem) do
    preflight_deep(kid, val, root, rem)
  end

  defp preflight_deep({:path_test, path, sk, nested}, _val, root, rem) do
    {rel, rem} = fetch_path_opt(root, sk, path, rem)
    preflight_compiled(nested, rel, root, rem)
  end

  defp preflight_deep({:object_shape, _req, props, _prop_keys, _add}, val, root, rem)
       when is_map(val) do
    Enum.reduce(props, rem, fn {k, child}, acc ->
      {cv, acc} = fetch_single_key(val, k, acc)
      preflight_compiled(child, cv, root, acc)
    end)
  end

  defp preflight_deep({:coll_sum, path, sk, _ex, _mn, _mx}, val, _root, rem) when is_list(val) do
    preflight_coll_sum_loop(val, path, sk, rem)
  end

  defp preflight_deep({:compare_path, path, sk, cmp}, val, root, rem) do
    {rel, rem} = fetch_path_opt(root, sk, path, rem)
    rel_tc = compute_consumed_text_cost(rel, 0)
    rem = spend(rem, rel_tc)

    if cmp in [:gt, :gte, :lt, :lte] and exact_numeric?(val) and exact_numeric?(rel) do
      rem = preflight_decimal_value(val, rem)
      preflight_decimal_value(rel, rem)
    else
      rem
    end
  end

  defp preflight_deep(_test, _val, _root, rem), do: rem

  defp preflight_coll_sum_loop([], _path, _sk, rem), do: rem

  defp preflight_coll_sum_loop([row | rest], path, sk, rem) do
    {rv, rem} = fetch_path_opt(row, sk, path, rem)
    rem = preflight_decimal_value(rv, rem)
    preflight_coll_sum_loop(rest, path, sk, rem)
  end

  defp preflight_compiled(test, val, root, rem) do
    rem = spend(rem, 1)
    tc = compute_consumed_text_cost(val, 0)
    rem = spend(rem, tc)

    case test do
      {:all, kids} ->
        Enum.reduce(kids, rem, &preflight_compiled(&1, val, root, &2))

      {:any, kids} ->
        Enum.reduce(kids, rem, &preflight_compiled(&1, val, root, &2))

      {:not, kid} ->
        preflight_compiled(kid, val, root, rem)

      {:path_test, path, sk, nested} ->
        {rel, rem} = fetch_path_opt(root, sk, path, rem)
        preflight_compiled(nested, rel, root, rem)

      {:object_shape, _req, props, _prop_keys, _add} when is_map(val) ->
        Enum.reduce(props, rem, fn {k, child}, acc ->
          {cv, acc} = fetch_single_key(val, k, acc)
          preflight_compiled(child, cv, root, acc)
        end)

      {:coll_sum, path, sk, _ex, _mn, _mx} when is_list(val) ->
        preflight_coll_sum_loop(val, path, sk, rem)

      {:compare_path, path, sk, cmp} ->
        {rel, rem} = fetch_path_opt(root, sk, path, rem)
        rel_tc = compute_consumed_text_cost(rel, 0)
        rem = spend(rem, rel_tc)

        if cmp in [:gt, :gte, :lt, :lte] and exact_numeric?(val) and exact_numeric?(rel) do
          rem = preflight_decimal_value(val, rem)
          preflight_decimal_value(rel, rem)
        else
          rem
        end

      {:num_cmp, _, _} ->
        preflight_decimal_value(val, rem)

      {:num_range, _, _, _, _} ->
        preflight_decimal_value(val, rem)

      {:num_integer} ->
        preflight_decimal_value(val, rem)

      {:num_multiple_of, _} ->
        preflight_decimal_value(val, rem)

      {:type_is, :decimal} ->
        preflight_decimal_value(val, rem)

      {:text_pattern, _, _} when is_binary(val) ->
        if byte_size(val) > @bytes, do: Budget.refuse()
        spend(rem, byte_size(val))

      _ ->
        rem
    end
  end

  defp compute_consumed_text_cost(val, acc) when is_binary(val) do
    sz = byte_size(val)
    if sz > @bytes, do: Budget.refuse()
    acc + sz
  end

  defp compute_consumed_text_cost(val, acc) when is_list(val) do
    consumed_text_list(val, acc)
  end

  defp compute_consumed_text_cost(val, acc) when is_map(val) and not is_struct(val) do
    consumed_text_map(:maps.next(:maps.iterator(val)), acc)
  end

  defp compute_consumed_text_cost(_val, acc), do: acc

  defp consumed_text_list([], acc), do: acc

  defp consumed_text_list([h | t], acc) do
    consumed_text_list(t, compute_consumed_text_cost(h, acc))
  end

  defp consumed_text_map(:none, acc), do: acc

  defp consumed_text_map({k, v, iter}, acc) do
    acc =
      if is_binary(k) do
        sz = byte_size(k)
        if sz > @bytes, do: Budget.refuse()
        acc + sz
      else
        acc
      end

    consumed_text_map(:maps.next(iter), compute_consumed_text_cost(v, acc))
  end

  defp preflight_decimal_value(val, rem) when is_integer(val) do
    if val >= -@max_small_int and val <= @max_small_int do
      spend(rem, 1 + small_int_digits(val))
    else
      check_int_budget(val, spend(rem, 1))
    end
  end

  defp preflight_decimal_value(%Decimal{} = d, rem) do
    {_sz, rem} = check_decimal_budget(d, rem)
    rem
  end

  defp preflight_decimal_value(val, rem) when is_binary(val) do
    sz = byte_size(val)
    if sz > @bytes, do: Budget.refuse()
    rem = spend(rem, sz)

    case scan_decimal_syntax(val) do
      {:ok, total_digits, sig_digits, scale, neg?} ->
        if total_digits > 1024, do: Budget.refuse()
        dec_size = if scale > 0, do: max(sig_digits, 1 + scale) + 2, else: sig_digits
        if dec_size + if(neg?, do: 1, else: 0) > @bytes, do: Budget.refuse()
        spend(rem, sig_digits + dec_size)

      :error ->
        rem
    end
  end

  defp preflight_decimal_value(_val, rem), do: rem

  # ---- Normalizers ----------------------------------------------------------

  defp run_normalizer(%{artifact_cost: :limit_exceeded}, _val, rem) do
    {:error, :evaluation_limit, rem}
  end

  defp run_normalizer(%{steps: steps, artifact_cost: cost}, val, rem) do
    rem = spend(rem, cost)
    run_norm_steps(steps, val, rem)
  rescue
    Budget.Limit -> {:error, :evaluation_limit, -1}
  end

  defp run_norm_steps([], val, rem), do: {:ok, val, rem}
  defp run_norm_steps(_steps, nil, rem), do: {:ok, nil, rem}

  defp run_norm_steps([step | rest], val, rem) do
    rem = spend(rem, 1)

    case apply_norm_step(step, val) do
      {:ok, nil} ->
        rem = spend(rem, 1)
        {:ok, nil, rem}

      {:ok, normalized} when is_binary(normalized) ->
        if byte_size(normalized) > @text_bytes, do: Budget.refuse()
        rem = spend(rem, 1 + byte_size(normalized))
        run_norm_steps(rest, normalized, rem)

      {:error, msg} ->
        {:failed, msg, rem}
    end
  end

  defp apply_norm_step(:trim, val) when is_binary(val), do: {:ok, ascii_trim(val)}
  defp apply_norm_step(:uppercase, val) when is_binary(val), do: ascii_upcase(val)
  defp apply_norm_step(:lowercase, val) when is_binary(val), do: ascii_downcase(val)

  defp apply_norm_step(:nfc, val) when is_binary(val) do
    if nfc_trivial_binary?(val) do
      {:ok, val}
    else
      case :unicode.characters_to_nfc_binary(val) do
        bin when is_binary(bin) -> {:ok, bin}
        _ -> {:error, "normalizer failed safely"}
      end
    end
  end

  defp apply_norm_step(:line_endings, val) when is_binary(val) do
    if :binary.match(val, "\r") == :nomatch do
      {:ok, val}
    else
      {:ok, val |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")}
    end
  end

  defp apply_norm_step(:empty_to_null, ""), do: {:ok, nil}
  defp apply_norm_step(:empty_to_null, val) when is_binary(val), do: {:ok, val}
  defp apply_norm_step(_, _), do: {:error, "text normalizer requires text"}

  # Fast ASCII whitespace trim using binary pattern matching (no :binary.at/2)
  defp ascii_trim(bin) do
    left = trim_left_bytes(bin, 0)
    sz = byte_size(bin)

    if left == sz do
      ""
    else
      right = trim_right_idx(bin, sz - 1, left)

      if left == 0 and right == sz - 1 do
        bin
      else
        :binary.part(bin, left, right - left + 1)
      end
    end
  end

  defp trim_left_bytes(<<b, rest::binary>>, n) when b == ?\s or (b >= ?\t and b <= ?\r),
    do: trim_left_bytes(rest, n + 1)

  defp trim_left_bytes(_bin, n), do: n

  defp trim_right_idx(_bin, idx, left) when idx <= left, do: left

  defp trim_right_idx(bin, idx, left) do
    b = :binary.at(bin, idx)

    if b == ?\s or (b >= ?\t and b <= ?\r) do
      trim_right_idx(bin, idx - 1, left)
    else
      idx
    end
  end

  defp nfc_trivial_binary?(<<>>), do: true

  defp nfc_trivial_binary?(<<a, b, c, d, rest::binary>>)
       when a < 128 and b < 128 and c < 128 and d < 128,
       do: nfc_trivial_binary?(rest)

  defp nfc_trivial_binary?(<<b, rest::binary>>) when b < 128, do: nfc_trivial_binary?(rest)

  defp nfc_trivial_binary?(<<b1, b2, rest::binary>>)
       when b1 >= 0xC2 and b1 <= 0xCB and b2 >= 0x80 and b2 <= 0xBF,
       do: nfc_trivial_binary?(rest)

  defp nfc_trivial_binary?(_), do: false

  defp ascii_upcase(bin) do
    case scan_upcase(bin) do
      :clean -> {:ok, bin}
      :convert -> ascii_upcase(bin, <<>>)
      :error -> {:error, "ascii_v1 normalizer requires ASCII text"}
    end
  end

  defp scan_upcase(<<>>), do: :clean
  defp scan_upcase(<<b, _::binary>>) when b >= ?a and b <= ?z, do: :convert
  defp scan_upcase(<<b, rest::binary>>) when b < 128, do: scan_upcase(rest)
  defp scan_upcase(_), do: :error

  defp ascii_upcase(<<>>, acc), do: {:ok, acc}

  defp ascii_upcase(<<b, rest::binary>>, acc) when b >= ?a and b <= ?z do
    ascii_upcase(rest, <<acc::binary, b - 32>>)
  end

  defp ascii_upcase(<<b, rest::binary>>, acc) when b < 128 do
    ascii_upcase(rest, <<acc::binary, b>>)
  end

  defp ascii_upcase(_, _acc), do: {:error, "ascii_v1 normalizer requires ASCII text"}

  defp ascii_downcase(bin) do
    case scan_downcase(bin) do
      :clean -> {:ok, bin}
      :convert -> ascii_downcase(bin, <<>>)
      :error -> {:error, "ascii_v1 normalizer requires ASCII text"}
    end
  end

  defp scan_downcase(<<>>), do: :clean
  defp scan_downcase(<<b, _::binary>>) when b >= ?A and b <= ?Z, do: :convert
  defp scan_downcase(<<b, rest::binary>>) when b < 128, do: scan_downcase(rest)
  defp scan_downcase(_), do: :error

  defp ascii_downcase(<<>>, acc), do: {:ok, acc}

  defp ascii_downcase(<<b, rest::binary>>, acc) when b >= ?A and b <= ?Z do
    ascii_downcase(rest, <<acc::binary, b + 32>>)
  end

  defp ascii_downcase(<<b, rest::binary>>, acc) when b < 128 do
    ascii_downcase(rest, <<acc::binary, b>>)
  end

  defp ascii_downcase(_, _acc), do: {:error, "ascii_v1 normalizer requires ASCII text"}

  # ---- Test Node Evaluation -------------------------------------------------

  defp eval_node({:presence_required}, @missing, _root, rem),
    do: {{:failed, :required, "value is required"}, rem}

  defp eval_node({:presence_required}, _val, _root, rem), do: {:passed, rem}

  defp eval_node({:presence_non_null}, val, _root, rem) when val in [@missing, nil],
    do: {{:failed, :null, "value must not be null"}, rem}

  defp eval_node({:presence_non_null}, _val, _root, rem), do: {:passed, rem}

  defp eval_node({:presence_absent}, @missing, _root, rem), do: {:passed, rem}

  defp eval_node({:presence_absent}, _val, _root, rem),
    do: {{:failed, :forbidden, "value must be absent"}, rem}

  defp eval_node({:all, rules}, val, root, rem) do
    eval_all(rules, val, root, rem, nil, nil)
  end

  defp eval_node({:any, rules}, val, root, rem) do
    eval_any(rules, val, root, rem, false, nil)
  end

  defp eval_node({:not, rule}, val, root, rem) do
    case eval_node(rule, val, root, spend(rem, 1)) do
      {:passed, rem} -> {{:failed, :negated_rule_matched, "negated rule matched"}, rem}
      {{:failed, _, _}, rem} -> {:passed, rem}
      {{:error, _, _} = err, rem} -> {err, rem}
    end
  end

  defp eval_node({:path_test, path, sk, nested}, _val, root, rem) do
    {rel, rem} = fetch_path_opt(root, sk, path, rem)
    eval_node(nested, rel, root, spend(rem, 1))
  end

  defp eval_node(_test, @missing, _root, rem),
    do: {{:failed, :invalid_type, "value is missing"}, rem}

  defp eval_node({:type_is, kind}, val, _root, rem) do
    {valid?, rem} =
      case kind do
        :text ->
          {is_binary(val), rem}

        :integer ->
          {is_integer(val), rem}

        :boolean ->
          {is_boolean(val), rem}

        :collection ->
          {is_list(val), rem}

        :object ->
          {is_map(val) and not is_struct(val), rem}

        :decimal ->
          case decode_fast_num(val, rem) do
            {:ok, _num, rem} -> {true, rem}
            {:error, rem} -> {false, rem}
          end
      end

    if valid?,
      do: {:passed, rem},
      else: {{:failed, :invalid_type, "value has the wrong portable type"}, rem}
  end

  defp eval_node({:text_nonblank}, val, _root, rem) when is_binary(val) do
    if nonblank_binary?(val),
      do: {:passed, rem},
      else: {{:failed, :blank, "text must not be blank"}, rem}
  end

  defp eval_node({:text_nonblank}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_length, exact, min, max}, val, _root, rem) when is_binary(val) do
    len = count_unicode_scalars(val, 0)

    check_int_bounds(
      len,
      exact,
      min,
      max,
      :invalid_text_length,
      "text length is outside its declared bounds",
      rem
    )
  end

  defp eval_node({:text_length, _, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_pattern, pat, mode}, val, _root, rem) when is_binary(val) do
    sz = byte_size(val)
    if sz > @bytes, do: Budget.refuse()
    rem = spend(rem, sz + pat.state_count * (sz + 1))

    if Pattern.match_unchecked?(pat, val, mode),
      do: {:passed, rem},
      else: {{:failed, :pattern_mismatch, "text does not match its declared pattern"}, rem}
  end

  defp eval_node({:text_pattern, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_pattern_error, :evaluation_limit}, val, _root, _rem) when is_binary(val),
    do: Budget.refuse()

  defp eval_node({:text_pattern_error, _}, val, _root, rem) when is_binary(val),
    do: {{:error, :invalid_pattern, "compiled text pattern is invalid"}, rem}

  defp eval_node({:text_pattern_error, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_prefix, expected}, val, _root, rem) when is_binary(val) do
    if String.starts_with?(val, expected),
      do: {:passed, rem},
      else: {{:failed, :text_mismatch, "text does not satisfy its declared content rule"}, rem}
  end

  defp eval_node({:text_prefix, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_suffix, expected}, val, _root, rem) when is_binary(val) do
    if String.ends_with?(val, expected),
      do: {:passed, rem},
      else: {{:failed, :text_mismatch, "text does not satisfy its declared content rule"}, rem}
  end

  defp eval_node({:text_suffix, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  defp eval_node({:text_contains, expected}, val, _root, rem) when is_binary(val) do
    if String.contains?(val, expected),
      do: {:passed, rem},
      else: {{:failed, :text_mismatch, "text does not satisfy its declared content rule"}, rem}
  end

  defp eval_node({:text_contains, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be text"}, rem}

  # Fast integer vs small_int / small_dec path
  defp eval_node({:num_cmp, op, {:small_int, b_int, _, _, b_cost}}, val, _root, rem)
       when is_integer(val) and val >= -@max_small_int and val <= @max_small_int do
    d = small_int_digits(val)
    rem = spend(rem, 1 + d + b_cost + d + b_cost)

    valid? =
      case op do
        :gt -> val > b_int
        :gte -> val >= b_int
        :lt -> val < b_int
        :lte -> val <= b_int
      end

    if valid?,
      do: {:passed, rem},
      else: {{:failed, :numeric_bound, "number violates its declared bound"}, rem}
  end

  defp eval_node({:num_cmp, op, bound}, val, _root, rem) do
    case decode_fast_num(val, rem) do
      {:ok, num, rem} ->
        {ord, rem} = cmp_fast_num(num, bound, rem)

        valid? =
          case op do
            :gt -> ord == :gt
            :gte -> ord != :lt
            :lt -> ord == :lt
            :lte -> ord != :gt
          end

        if valid?,
          do: {:passed, rem},
          else: {{:failed, :numeric_bound, "number violates its declared bound"}, rem}

      {:error, rem} ->
        {{:failed, :invalid_type, "value must be an exact number"}, rem}
    end
  end

  defp eval_node({:num_range, min_b, max_b, inc_min?, inc_max?}, val, _root, rem) do
    case decode_fast_num(val, rem) do
      {:ok, num, rem} ->
        {lo, rem} = cmp_fast_num(num, min_b, rem)
        {hi, rem} = cmp_fast_num(num, max_b, rem)

        ok_min = if inc_min?, do: lo != :lt, else: lo == :gt
        ok_max = if inc_max?, do: hi != :gt, else: hi == :lt

        if ok_min and ok_max,
          do: {:passed, rem},
          else: {{:failed, :numeric_range, "number is outside its declared range"}, rem}

      {:error, rem} ->
        {{:failed, :invalid_type, "value must be an exact number"}, rem}
    end
  end

  defp eval_node({:num_integer}, val, _root, rem)
       when is_integer(val) and val >= -@max_small_int and val <= @max_small_int do
    d = small_int_digits(val)
    rem = spend(rem, 1 + d + d)
    {:passed, rem}
  end

  defp eval_node({:num_integer}, val, _root, rem) do
    case decode_fast_num(val, rem) do
      {:ok, {:small_int, _, d}, rem} ->
        {:passed, spend(rem, d)}

      {:ok, {:int_dec, _coef, 0, cost}, rem} ->
        {:passed, spend(rem, cost)}

      {:ok, {:int_dec, coef, scale, cost}, rem} ->
        rem = spend(rem, cost)

        if rem(coef, pow10(scale)) == 0,
          do: {:passed, rem},
          else: {{:failed, :not_integer, "number must be an integer"}, rem}

      {:error, rem} ->
        {{:failed, :invalid_type, "value must be an exact number"}, rem}
    end
  end

  defp eval_node({:num_multiple_of, factor}, val, _root, rem) do
    case decode_fast_num(val, rem) do
      {:ok, num, rem} ->
        {ok?, rem} = multiple_of_fast_num(num, factor, rem)

        if ok?,
          do: {:passed, rem},
          else: {{:failed, :not_multiple, "number is not a declared multiple"}, rem}

      {:error, rem} ->
        {{:failed, :invalid_type, "value must be an exact number"}, rem}
    end
  end

  defp eval_node({:value_eq, expected, exp_cost}, val, _root, rem) do
    if exp_cost == :limit_exceeded, do: Budget.refuse()
    rem = check_value_budget(val, rem, 0, 32)
    rem = spend(rem, exp_cost)

    if json_equal?(val, expected),
      do: {:passed, rem},
      else: {{:failed, :not_equal, "value does not equal its declared value"}, rem}
  end

  defp eval_node({:value_neq, expected, exp_cost}, val, _root, rem) do
    if exp_cost == :limit_exceeded, do: Budget.refuse()
    rem = check_value_budget(val, rem, 0, 32)
    rem = spend(rem, exp_cost)

    if json_equal?(val, expected),
      do: {{:failed, :equal_to_excluded, "value equals its excluded value"}, rem},
      else: {:passed, rem}
  end

  defp eval_node({:membership_in, values, cost, fast_set}, val, _root, rem) do
    if cost == :limit_exceeded, do: Budget.refuse()
    rem = spend(rem, cost)

    found? =
      if fast_set != nil and primitive_scalar?(val) do
        Map.has_key?(fast_set, val)
      else
        Enum.any?(values, &json_equal?(val, &1))
      end

    if found?,
      do: {:passed, rem},
      else: {{:failed, :not_included, "value is not in the declared set"}, rem}
  end

  defp eval_node({:membership_not_in, values, cost, fast_set}, val, _root, rem) do
    if cost == :limit_exceeded, do: Budget.refuse()
    rem = spend(rem, cost)

    found? =
      if fast_set != nil and primitive_scalar?(val) do
        Map.has_key?(fast_set, val)
      else
        Enum.any?(values, &json_equal?(val, &1))
      end

    if found?,
      do: {{:failed, :excluded, "value is in the excluded set"}, rem},
      else: {:passed, rem}
  end

  defp eval_node({:coll_count, exact, min, max}, val, _root, rem) when is_list(val) do
    check_int_bounds(
      length(val),
      exact,
      min,
      max,
      :invalid_collection_count,
      "collection count is outside its declared bounds",
      rem
    )
  end

  defp eval_node({:coll_count, _, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be a collection"}, rem}

  defp eval_node({:coll_sum, path, sk, exact_b, min_b, max_b}, val, _root, rem)
       when is_list(val) do
    case eval_coll_sum(val, path, sk, {:small_int, 0, 1}, rem) do
      {:ok, total, rem} ->
        {ok?, rem} = check_num_bounds(total, exact_b, min_b, max_b, rem)

        if ok?,
          do: {:passed, rem},
          else:
            {{:failed, :invalid_collection_sum, "collection sum is outside its declared bounds"},
             rem}

      {:error, :missing, rem} ->
        {{:failed, :missing_sum_field, "collection sum field is missing"}, rem}

      {:error, :invalid, rem} ->
        {{:failed, :invalid_sum_value, "collection sum values must be exact numbers"}, rem}
    end
  end

  defp eval_node({:coll_sum, _, _, _, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be a collection"}, rem}

  defp eval_node({:coll_unique_by, paths, fast_keys, paths_cost}, val, _root, rem)
       when is_list(val) do
    if paths_cost == :limit_exceeded, do: Budget.refuse()

    case fast_keys do
      {:k1, k1} ->
        eval_unique_1(val, k1, paths_cost, rem)

      {:k2, k1, k2} ->
        eval_unique_2(val, k1, k2, paths_cost, rem)

      {:k1_k2, k1, k2a, k2b} ->
        eval_unique_1_2(val, k1, k2a, k2b, paths_cost, rem)

      {:k2_k1, k1a, k1b, k2} ->
        eval_unique_1_2(val, k2, k1a, k1b, paths_cost, rem)

      {:p2, p1, p2} ->
        eval_unique_p2(val, p1, p2, paths_cost, rem)

      _ ->
        eval_unique_general(val, paths, paths_cost, rem)
    end
  end

  defp eval_node({:coll_unique_by, _, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be a collection"}, rem}

  defp eval_node({:object_shape, required, props_sorted, prop_keys, additional?}, val, root, rem)
       when is_map(val) do
    keys = Enum.map(Map.keys(val), &to_str/1)

    cond do
      Enum.any?(required, &(&1 not in keys)) ->
        {{:failed, :missing_object_key, "object is missing a required key"}, rem}

      not additional? and Enum.any?(keys, &(not Map.has_key?(prop_keys, &1))) ->
        {{:failed, :unknown_object_key, "object contains an undeclared key"}, rem}

      true ->
        eval_object_props(props_sorted, val, root, rem)
    end
  end

  defp eval_node({:object_shape, _, _, _, _}, _val, _root, rem),
    do: {{:failed, :invalid_type, "value must be an object"}, rem}

  defp eval_node({:compare_path, path, sk, cmp}, val, root, rem) do
    {related, rem} = fetch_path_opt(root, sk, path, rem)

    cond do
      related == @missing ->
        {{:failed, :missing_related_value, "related comparison value is missing"}, rem}

      cmp in [:eq, :neq] ->
        rem = check_value_budget(val, rem, 0, 32)
        rem = check_value_budget(related, rem, 0, 32)
        same? = json_equal?(val, related)
        valid? = if cmp == :eq, do: same?, else: not same?

        if valid?,
          do: {:passed, rem},
          else:
            {{:failed, :related_value_comparison, "value violates its related-field comparison"},
             rem}

      exact_numeric?(val) and exact_numeric?(related) ->
        {:ok, a, rem} = decode_fast_num(val, rem)
        {:ok, b, rem} = decode_fast_num(related, rem)
        {ord, rem} = cmp_two_fast_nums(a, b, rem)

        valid? =
          case cmp do
            :gt -> ord == :gt
            :gte -> ord != :lt
            :lt -> ord == :lt
            :lte -> ord != :gt
          end

        if valid?,
          do: {:passed, rem},
          else:
            {{:failed, :related_value_comparison, "value violates its related-field comparison"},
             rem}

      is_binary(val) and is_binary(related) ->
        if byte_size(val) > @bytes or byte_size(related) > @bytes, do: Budget.refuse()
        rem = spend(rem, byte_size(val) + byte_size(related))

        valid? =
          case cmp do
            :gt -> val > related
            :gte -> val >= related
            :lt -> val < related
            :lte -> val <= related
          end

        if valid?,
          do: {:passed, rem},
          else:
            {{:failed, :related_value_comparison, "value violates its related-field comparison"},
             rem}

      true ->
        {{:failed, :invalid_related_value_type,
          "related comparison requires exact numbers or text"}, rem}
    end
  end

  defp eval_node({:temporal_is, kind}, val, _root, rem) do
    case parse_temporal(val, kind) do
      {:ok, _} -> {:passed, rem}
      :error -> {{:failed, :invalid_temporal_value, "value is not a valid #{kind}"}, rem}
    end
  end

  defp eval_node({:temporal_compare_path, kind, cmp, path, sk}, val, root, rem) do
    {related, rem} = fetch_path_opt(root, sk, path, rem)

    with {:ok, a} <- parse_temporal(val, kind),
         {:ok, b} <- parse_temporal(related, kind) do
      ord = compare_temporal(a, b)

      valid? =
        case cmp do
          "gt" -> ord == :gt
          "gte" -> ord != :lt
          "lt" -> ord == :lt
          "lte" -> ord != :gt
          "eq" -> ord == :eq
          "neq" -> ord != :eq
        end

      if valid?,
        do: {:passed, rem},
        else: {{:failed, :temporal_comparison, "value violates its temporal comparison"}, rem}
    else
      :error ->
        {{:failed, :invalid_temporal_value, "temporal comparison requires matching valid values"},
         rem}
    end
  end

  defp eval_node({:unsupported, _}, _val, _root, rem),
    do: {{:error, :unsupported_rule, "compiled rule is unsupported"}, rem}

  defp eval_all([], _val, _root, rem, nil, nil), do: {:passed, rem}

  defp eval_all([], _val, _root, rem, first_err, _first_fail) when first_err != nil,
    do: {first_err, rem}

  defp eval_all([], _val, _root, rem, nil, first_fail), do: {first_fail, rem}

  defp eval_all([rule | rest], val, root, rem, first_err, first_fail) do
    case eval_node(rule, val, root, spend(rem, 1)) do
      {:passed, rem} ->
        eval_all(rest, val, root, rem, first_err, first_fail)

      {{:failed, _, _} = fail, rem} ->
        eval_all(rest, val, root, rem, first_err, first_fail || fail)

      {{:error, _, _} = err, rem} ->
        eval_all(rest, val, root, rem, first_err || err, first_fail)
    end
  end

  defp eval_any([], _val, _root, rem, _passed?, first_err) when first_err != nil,
    do: {first_err, rem}

  defp eval_any([], _val, _root, rem, true, nil), do: {:passed, rem}

  defp eval_any([], _val, _root, rem, false, nil),
    do: {{:failed, :no_rule_matched, "no rule matched"}, rem}

  defp eval_any([rule | rest], val, root, rem, passed?, first_err) do
    case eval_node(rule, val, root, spend(rem, 1)) do
      {:passed, rem} ->
        eval_any(rest, val, root, rem, true, first_err)

      {{:failed, _, _}, rem} ->
        eval_any(rest, val, root, rem, passed?, first_err)

      {{:error, _, _} = err, rem} ->
        eval_any(rest, val, root, rem, passed?, first_err || err)
    end
  end

  defp eval_object_props([], _val, _root, rem), do: {:passed, rem}

  defp eval_object_props([{k, prop_test} | rest], val, root, rem) do
    case fetch_single_key(val, k, rem) do
      {@missing, rem} ->
        eval_object_props(rest, val, root, rem)

      {pv, rem} ->
        case eval_node(prop_test, pv, root, spend(rem, 1)) do
          {:passed, rem} -> eval_object_props(rest, val, root, rem)
          {other, rem} -> {other, rem}
        end
    end
  end

  # ---- Collection unique_by fast paths --------------------------------------

  defp eval_unique_1(items, k1, paths_cost, rem) do
    if non_object_item?(items) do
      {{:failed, :invalid_collection_item, "collection item must be an object"}, rem}
    else
      rem = spend(rem, paths_cost)
      eval_unique_1_loop(items, k1, %{}, false, rem)
    end
  end

  defp eval_unique_1_loop([], _k1, _seen, true, rem),
    do: {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem}

  defp eval_unique_1_loop([], _k1, _seen, false, rem), do: {:passed, rem}

  defp eval_unique_1_loop([item | rest], k1, seen, dup?, rem) do
    {v1, rem} = fetch_single_key(item, k1, rem)

    if v1 == @missing do
      {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
    else
      key = if primitive_scalar?(v1), do: v1, else: json_key(v1)

      if Map.has_key?(seen, key) do
        eval_unique_1_loop(rest, k1, seen, true, rem)
      else
        eval_unique_1_loop(rest, k1, Map.put(seen, key, true), dup?, rem)
      end
    end
  end

  defp eval_unique_2([item1, item2], k1, k2, paths_cost, rem)
       when is_map(item1) and not is_struct(item1) and is_map(item2) and not is_struct(item2) do
    rem = spend(rem, paths_cost)
    {a1, rem} = fetch_single_key(item1, k1, rem)
    {a2, rem} = fetch_single_key(item1, k2, rem)

    if a1 == @missing or a2 == @missing do
      {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
    else
      {b1, rem} = fetch_single_key(item2, k1, rem)
      {b2, rem} = fetch_single_key(item2, k2, rem)

      if b1 == @missing or b2 == @missing do
        {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
      else
        dup? =
          if primitive_scalar?(a1) and primitive_scalar?(a2) and primitive_scalar?(b1) and
               primitive_scalar?(b2) do
            a1 === b1 and a2 === b2
          else
            json_key(a1) == json_key(b1) and json_key(a2) == json_key(b2)
          end

        if dup?,
          do:
            {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem},
          else: {:passed, rem}
      end
    end
  end

  defp eval_unique_2(items, k1, k2, paths_cost, rem) do
    if non_object_item?(items) do
      {{:failed, :invalid_collection_item, "collection item must be an object"}, rem}
    else
      rem = spend(rem, paths_cost)
      eval_unique_2_loop(items, k1, k2, %{}, false, rem)
    end
  end

  defp eval_unique_2_loop([], _k1, _k2, _seen, true, rem),
    do: {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem}

  defp eval_unique_2_loop([], _k1, _k2, _seen, false, rem), do: {:passed, rem}

  defp eval_unique_2_loop([item | rest], k1, k2, seen, dup?, rem) do
    {v1, rem} = fetch_single_key(item, k1, rem)
    {v2, rem} = fetch_single_key(item, k2, rem)

    if v1 == @missing or v2 == @missing do
      {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
    else
      key =
        if primitive_scalar?(v1) and primitive_scalar?(v2) do
          {v1, v2}
        else
          {json_key(v1), json_key(v2)}
        end

      if Map.has_key?(seen, key) do
        eval_unique_2_loop(rest, k1, k2, seen, true, rem)
      else
        eval_unique_2_loop(rest, k1, k2, Map.put(seen, key, true), dup?, rem)
      end
    end
  end

  defp eval_unique_1_2(items, k1, k2a, k2b, paths_cost, rem) do
    if non_object_item?(items) do
      {{:failed, :invalid_collection_item, "collection item must be an object"}, rem}
    else
      rem = spend(rem, paths_cost)
      eval_unique_1_2_loop(items, k1, k2a, k2b, %{}, false, rem)
    end
  end

  defp eval_unique_1_2_loop([], _k1, _k2a, _k2b, _seen, true, rem),
    do: {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem}

  defp eval_unique_1_2_loop([], _k1, _k2a, _k2b, _seen, false, rem), do: {:passed, rem}

  defp eval_unique_1_2_loop([item | rest], k1, k2a, k2b, seen, dup?, rem) do
    {v1, rem} = fetch_single_key(item, k1, rem)

    {v2, rem} =
      case fetch_single_key(item, k2a, rem) do
        {@missing, rem} -> {@missing, rem}
        {sub, rem} -> fetch_single_key(sub, k2b, rem)
      end

    if v1 == @missing or v2 == @missing do
      {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
    else
      if dup? do
        eval_unique_1_2_loop(rest, k1, k2a, k2b, seen, true, rem)
      else
        key =
          if primitive_scalar?(v1) and primitive_scalar?(v2) do
            {v1, v2}
          else
            {json_key(v1), json_key(v2)}
          end

        if Map.has_key?(seen, key) do
          eval_unique_1_2_loop(rest, k1, k2a, k2b, seen, true, rem)
        else
          eval_unique_1_2_loop(rest, k1, k2a, k2b, Map.put(seen, key, true), false, rem)
        end
      end
    end
  end

  defp eval_unique_p2(items, p1, p2, paths_cost, rem) do
    if non_object_item?(items) do
      {{:failed, :invalid_collection_item, "collection item must be an object"}, rem}
    else
      rem = spend(rem, paths_cost)
      eval_unique_p2_loop(items, p1, p2, %{}, false, rem)
    end
  end

  defp eval_unique_p2_loop([], _p1, _p2, _seen, true, rem),
    do: {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem}

  defp eval_unique_p2_loop([], _p1, _p2, _seen, false, rem), do: {:passed, rem}

  defp eval_unique_p2_loop([item | rest], p1, p2, seen, dup?, rem) do
    {v1, rem} = fetch_path(item, p1, rem)
    {v2, rem} = fetch_path(item, p2, rem)

    if v1 == @missing or v2 == @missing do
      {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}
    else
      key =
        if primitive_scalar?(v1) and primitive_scalar?(v2) do
          {v1, v2}
        else
          {json_key(v1), json_key(v2)}
        end

      if Map.has_key?(seen, key) do
        eval_unique_p2_loop(rest, p1, p2, seen, true, rem)
      else
        eval_unique_p2_loop(rest, p1, p2, Map.put(seen, key, true), dup?, rem)
      end
    end
  end

  defp eval_unique_general(items, paths, paths_cost, rem) do
    if non_object_item?(items) do
      {{:failed, :invalid_collection_item, "collection item must be an object"}, rem}
    else
      rem = spend(rem, paths_cost)
      eval_unique_general_loop(items, paths, %{}, false, rem)
    end
  end

  defp eval_unique_general_loop([], _paths, _seen, true, rem),
    do: {{:failed, :duplicate_collection_value, "collection contains duplicate values"}, rem}

  defp eval_unique_general_loop([], _paths, _seen, false, rem), do: {:passed, rem}

  defp eval_unique_general_loop([item | rest], paths, seen, dup?, rem) do
    case extract_unique_tuple(paths, item, [], rem) do
      {:missing, rem} ->
        {{:failed, :missing_unique_field, "collection uniqueness fields are missing"}, rem}

      {:ok, key, rem} ->
        if Map.has_key?(seen, key) do
          eval_unique_general_loop(rest, paths, seen, true, rem)
        else
          eval_unique_general_loop(rest, paths, Map.put(seen, key, true), dup?, rem)
        end
    end
  end

  defp extract_unique_tuple([], _item, acc, rem), do: {:ok, acc, rem}

  defp extract_unique_tuple([path | rest], item, acc, rem) do
    {v, rem} = fetch_path(item, path, rem)

    if v == @missing do
      {:missing, rem}
    else
      k = if primitive_scalar?(v), do: v, else: json_key(v)
      extract_unique_tuple(rest, item, [k | acc], rem)
    end
  end

  defp non_object_item?([]), do: false

  defp non_object_item?([item | rest]) do
    if is_map(item) and not is_struct(item), do: non_object_item?(rest), else: true
  end

  # ---- Collection sum -------------------------------------------------------

  defp eval_coll_sum([], _path, _sk, total, rem), do: {:ok, total, rem}

  defp eval_coll_sum([item | rest], path, sk, total, rem) do
    case fetch_path_opt(item, sk, path, rem) do
      {@missing, rem} ->
        {:error, :missing, rem}

      {val, rem} ->
        case decode_fast_num(val, rem) do
          {:ok, num, rem} ->
            {next_total, rem} = add_fast_nums(total, num, rem)
            eval_coll_sum(rest, path, sk, next_total, rem)

          {:error, rem} ->
            {:error, :invalid, rem}
        end
    end
  end

  defp add_fast_nums({:small_int, a, ca}, {:small_int, b, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb)
    s = a + b

    if s >= -@max_small_int and s <= @max_small_int do
      d = small_int_digits(s)
      {{:small_int, s, d}, spend(rem, d)}
    else
      sz = exact_int_dec_size(s, 0)
      if sz > @bytes, do: Budget.refuse()
      {{:int_dec, s, 0, sz}, spend(rem, sz)}
    end
  end

  defp add_fast_nums({:int_dec, a, sa, ca}, {:int_dec, b, sb, cb}, rem) do
    diff = abs(sa - sb)
    rem = spend(rem, ca + cb + ca + cb + diff)

    {sum, scale} =
      cond do
        sa == sb -> {a + b, sa}
        sa < sb -> {a * pow10(sb - sa) + b, sb}
        true -> {a + b * pow10(sa - sb), sa}
      end

    est = max(ca, cb) + diff + 1

    sz =
      if est <= @bytes - 8 do
        est
      else
        exact = exact_int_dec_size(sum, scale)
        if exact > @bytes, do: Budget.refuse()
        exact
      end

    {{:int_dec, sum, scale, sz}, spend(rem, sz)}
  end

  defp add_fast_nums({:small_int, a, ca}, {:int_dec, b, sb, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + sb)
    sum = if sb == 0, do: a + b, else: a * pow10(sb) + b
    est = max(ca + sb, cb) + 1

    sz =
      if est <= @bytes - 8 do
        est
      else
        exact = exact_int_dec_size(sum, sb)
        if exact > @bytes, do: Budget.refuse()
        exact
      end

    {{:int_dec, sum, sb, sz}, spend(rem, sz)}
  end

  defp add_fast_nums({:int_dec, a, sa, ca}, {:small_int, b, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + sa)
    sum = if sa == 0, do: a + b, else: a + b * pow10(sa)
    est = max(ca, cb + sa) + 1

    sz =
      if est <= @bytes - 8 do
        est
      else
        exact = exact_int_dec_size(sum, sa)
        if exact > @bytes, do: Budget.refuse()
        exact
      end

    {{:int_dec, sum, sa, sz}, spend(rem, sz)}
  end

  defp check_num_bounds(total, exact_b, min_b, max_b, rem) do
    cond do
      exact_b != nil ->
        {ord, rem} = cmp_fast_num(total, exact_b, rem)
        {ord == :eq, rem}

      min_b != nil ->
        {lo, rem} = cmp_fast_num(total, min_b, rem)

        if lo != :lt do
          if max_b != nil do
            {hi, rem} = cmp_fast_num(total, max_b, rem)
            {hi != :gt, rem}
          else
            {true, rem}
          end
        else
          {false, rem}
        end

      max_b != nil ->
        {hi, rem} = cmp_fast_num(total, max_b, rem)
        {hi != :gt, rem}

      true ->
        {true, rem}
    end
  end

  # ---- Exact numeric helpers ------------------------------------------------

  defp decode_fast_num(val, rem)
       when is_integer(val) and val >= -@max_small_int and val <= @max_small_int do
    d = small_int_digits(val)
    {:ok, {:small_int, val, d}, spend(rem, 1 + d)}
  end

  defp decode_fast_num(val, rem) when is_integer(val) do
    rem = check_int_budget(val, spend(rem, 1))
    sz = exact_int_dec_size(val, 0)
    if sz > @bytes, do: Budget.refuse()
    {:ok, {:int_dec, val, 0, sz}, spend(rem, sz)}
  end

  defp decode_fast_num(%Decimal{coef: coef, exp: exp, sign: sign} = d, rem) do
    {sz, rem} = check_decimal_budget(d, rem)
    signed = if sign < 0, do: -coef, else: coef

    if exp <= 0 do
      {:ok, {:int_dec, signed, -exp, sz}, rem}
    else
      {:ok, {:int_dec, signed * pow10(exp), 0, sz}, rem}
    end
  end

  defp decode_fast_num(val, rem) when is_binary(val) do
    sz = byte_size(val)
    if sz > @bytes, do: Budget.refuse()
    rem = spend(rem, sz)

    case parse_exact_decimal(val) do
      {:small_int, coef, digits} ->
        if digits > 1024, do: Budget.refuse()
        {:ok, {:small_int, coef, digits}, spend(rem, digits)}

      {:int_dec, coef, scale, total_digits, sig_digits, neg?} ->
        if total_digits > 1024, do: Budget.refuse()
        cost = if scale > 0, do: max(sig_digits, 1 + scale) + 2, else: sig_digits
        if cost + if(neg?, do: 1, else: 0) > @bytes, do: Budget.refuse()
        {:ok, {:int_dec, coef, scale, cost}, spend(rem, sig_digits + cost)}

      :error ->
        {:error, rem}
    end
  end

  defp decode_fast_num(_val, rem), do: {:error, rem}

  defp cmp_fast_num({:small_int, a, ca}, {:small_int, b, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb)
    {cmp_ints(a, b), rem}
  end

  defp cmp_fast_num({:small_int, a, ca}, {:int_dec, b_coef, scale, pow, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + scale)
    scaled_a = if scale == 0, do: a, else: a * (pow || pow10(scale))
    {cmp_ints(scaled_a, b_coef), rem}
  end

  defp cmp_fast_num({:int_dec, a_coef, scale, ca}, {:small_int, b, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + scale)
    scaled_b = if scale == 0, do: b, else: b * pow10(scale)
    {cmp_ints(a_coef, scaled_b), rem}
  end

  defp cmp_fast_num({:int_dec, a_coef, sa, ca}, {:int_dec, b_coef, sb, _, _, _, cb}, rem) do
    diff = abs(sa - sb)
    rem = spend(rem, ca + cb + ca + cb + diff)

    ord =
      cond do
        sa == sb -> cmp_ints(a_coef, b_coef)
        sa < sb -> cmp_ints(a_coef * pow10(sb - sa), b_coef)
        true -> cmp_ints(a_coef, b_coef * pow10(sa - sb))
      end

    {ord, rem}
  end

  defp cmp_two_fast_nums({:small_int, a, ca}, {:small_int, b, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb)
    {cmp_ints(a, b), rem}
  end

  defp cmp_two_fast_nums({:int_dec, a_coef, sa, ca}, {:int_dec, b_coef, sb, cb}, rem) do
    diff = abs(sa - sb)
    rem = spend(rem, ca + cb + ca + cb + diff)

    ord =
      cond do
        sa == sb -> cmp_ints(a_coef, b_coef)
        sa < sb -> cmp_ints(a_coef * pow10(sb - sa), b_coef)
        true -> cmp_ints(a_coef, b_coef * pow10(sa - sb))
      end

    {ord, rem}
  end

  defp cmp_two_fast_nums({:small_int, a, ca}, {:int_dec, b_coef, sb, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + sb)
    scaled_a = if sb == 0, do: a, else: a * pow10(sb)
    {cmp_ints(scaled_a, b_coef), rem}
  end

  defp cmp_two_fast_nums({:int_dec, a_coef, sa, ca}, {:small_int, b, cb}, rem) do
    rem = spend(rem, ca + cb + ca + cb + sa)
    scaled_b = if sa == 0, do: b, else: b * pow10(sa)
    {cmp_ints(a_coef, scaled_b), rem}
  end

  defp multiple_of_fast_num({:small_int, a, ca}, {:small_int, b, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca * cb)
    {b != 0 and rem(a, b) == 0, rem}
  end

  defp multiple_of_fast_num({:small_int, a, ca}, {:int_dec, b_coef, sb, pow, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca * cb)
    num = if sb == 0, do: a, else: a * (pow || pow10(sb))
    {b_coef != 0 and rem(num, b_coef) == 0, rem}
  end

  defp multiple_of_fast_num({:int_dec, a_coef, sa, ca}, {:small_int, b, _, _, cb}, rem) do
    rem = spend(rem, ca + cb + ca * cb)
    denom = if sa == 0, do: b, else: b * pow10(sa)
    {denom != 0 and rem(a_coef, denom) == 0, rem}
  end

  defp multiple_of_fast_num(
         {:int_dec, a_coef, sa, ca},
         {:int_dec, b_coef, sb, _, _, _, cb},
         rem
       ) do
    rem = spend(rem, ca + cb + ca * cb)

    ok? =
      cond do
        b_coef == 0 -> false
        sa == sb -> rem(a_coef, b_coef) == 0
        sa < sb -> rem(a_coef * pow10(sb - sa), b_coef) == 0
        true -> rem(a_coef, b_coef * pow10(sa - sb)) == 0
      end

    {ok?, rem}
  end

  defp pow10(n) when n <= 38, do: elem(@pow10, n)
  defp pow10(n), do: Integer.pow(10, n)

  defp exact_int_dec_size(coef, scale) do
    abs_c = abs(coef)

    digits =
      if abs_c <= @max_small_int,
        do: small_pos_digits(abs_c),
        else: byte_size(Integer.to_string(abs_c))

    size = if scale > 0, do: max(digits, 1 + scale) + 2, else: digits
    if coef < 0, do: size + 1, else: size
  end

  defp cmp_ints(a, b) when a > b, do: :gt
  defp cmp_ints(a, b) when a < b, do: :lt
  defp cmp_ints(_, _), do: :eq

  # Zero-allocation syntax + digit scanner for preflight: -?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?
  defp scan_decimal_syntax(<<>>), do: :error
  defp scan_decimal_syntax(<<"-", rest::binary>>), do: scan_dec_int_start(rest, true)
  defp scan_decimal_syntax(bin), do: scan_dec_int_start(bin, false)

  defp scan_dec_int_start(<<"0">>, neg?), do: {:ok, 1, 1, 0, neg?}

  defp scan_dec_int_start(<<"0.", frac::binary>>, neg?),
    do: scan_dec_frac_z_start(frac, 1, 0, neg?)

  defp scan_dec_int_start(<<"0", _::binary>>, _neg?), do: :error

  defp scan_dec_int_start(<<d, rest::binary>>, neg?) when d >= ?1 and d <= ?9 do
    scan_dec_int(rest, 1, neg?)
  end

  defp scan_dec_int_start(_, _neg?), do: :error

  defp scan_dec_int(<<>>, digits, neg?), do: {:ok, digits, digits, 0, neg?}

  defp scan_dec_int(<<".", frac::binary>>, digits, neg?) do
    scan_dec_frac_nz_start(frac, digits, 0, neg?)
  end

  defp scan_dec_int(<<d, rest::binary>>, digits, neg?) when d >= ?0 and d <= ?9 do
    scan_dec_int(rest, digits + 1, neg?)
  end

  defp scan_dec_int(_, _digits, _neg?), do: :error

  defp scan_dec_frac_nz_start(<<d, rest::binary>>, int_digits, _scale, neg?)
       when d >= ?0 and d <= ?9 do
    scan_dec_frac_nz(rest, int_digits + 1, 1, neg?)
  end

  defp scan_dec_frac_nz_start(_, _int_digits, _scale, _neg?), do: :error

  defp scan_dec_frac_nz(<<>>, total, scale, neg?), do: {:ok, total, total, scale, neg?}

  defp scan_dec_frac_nz(<<d, rest::binary>>, total, scale, neg?) when d >= ?0 and d <= ?9 do
    scan_dec_frac_nz(rest, total + 1, scale + 1, neg?)
  end

  defp scan_dec_frac_nz(_, _total, _scale, _neg?), do: :error

  # Fraction after "0." — track significant digits starting from first non-zero
  defp scan_dec_frac_z_start(<<"0", rest::binary>>, total, _scale, neg?) do
    scan_dec_frac_z_leading(rest, total + 1, 1, neg?)
  end

  defp scan_dec_frac_z_start(<<d, rest::binary>>, total, _scale, neg?) when d >= ?1 and d <= ?9 do
    scan_dec_frac_z_sig(rest, total + 1, 1, 1, neg?)
  end

  defp scan_dec_frac_z_start(_, _total, _scale, _neg?), do: :error

  defp scan_dec_frac_z_leading(<<>>, total, scale, neg?), do: {:ok, total, 1, scale, neg?}

  defp scan_dec_frac_z_leading(<<"0", rest::binary>>, total, scale, neg?) do
    scan_dec_frac_z_leading(rest, total + 1, scale + 1, neg?)
  end

  defp scan_dec_frac_z_leading(<<d, rest::binary>>, total, scale, neg?)
       when d >= ?1 and d <= ?9 do
    scan_dec_frac_z_sig(rest, total + 1, 1, scale + 1, neg?)
  end

  defp scan_dec_frac_z_leading(_, _total, _scale, _neg?), do: :error

  defp scan_dec_frac_z_sig(<<>>, total, sig, scale, neg?), do: {:ok, total, sig, scale, neg?}

  defp scan_dec_frac_z_sig(<<d, rest::binary>>, total, sig, scale, neg?)
       when d >= ?0 and d <= ?9 do
    scan_dec_frac_z_sig(rest, total + 1, sig + 1, scale + 1, neg?)
  end

  defp scan_dec_frac_z_sig(_, _total, _sig, _scale, _neg?), do: :error

  # Strict exact decimal parser directly into native BEAM integer:
  # -?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?
  defp parse_exact_decimal(<<>>), do: :error

  defp parse_exact_decimal(<<"-", rest::binary>> = full) do
    parse_dec_int_start(rest, -1, full, 1)
  end

  defp parse_exact_decimal(bin) do
    parse_dec_int_start(bin, 1, bin, 0)
  end

  defp parse_dec_int_start(<<"0">>, _sign, _full, _int_off), do: {:small_int, 0, 1}

  defp parse_dec_int_start(<<"0.", frac::binary>>, sign, full, int_off) do
    parse_dec_frac_zero_start(frac, sign, full, int_off + 2)
  end

  defp parse_dec_int_start(<<"0", _::binary>>, _sign, _full, _int_off), do: :error

  defp parse_dec_int_start(<<d, rest::binary>>, sign, full, int_off) when d >= ?1 and d <= ?9 do
    parse_dec_int(rest, sign, d - ?0, 1, full, int_off)
  end

  defp parse_dec_int_start(_, _sign, _full, _int_off), do: :error

  defp parse_dec_int(<<>>, sign, acc, digits, _full, _int_off) do
    {:small_int, sign * acc, digits}
  end

  defp parse_dec_int(<<".", frac::binary>>, sign, acc, digits, full, int_off) do
    parse_dec_frac_start(frac, sign, acc, digits, full, int_off, digits)
  end

  defp parse_dec_int(<<d, rest::binary>>, sign, acc, digits, full, int_off)
       when d >= ?0 and d <= ?9 do
    if digits < 16 do
      parse_dec_int(rest, sign, acc * 10 + (d - ?0), digits + 1, full, int_off)
    else
      parse_dec_int_big(rest, sign, digits + 1, full, int_off)
    end
  end

  defp parse_dec_int(_, _sign, _acc, _digits, _full, _int_off), do: :error

  defp parse_dec_int_big(<<>>, sign, digits, full, int_off) do
    if digits > 1024, do: Budget.refuse()
    int_val = :erlang.binary_to_integer(:binary.part(full, int_off, digits))
    {:int_dec, sign * int_val, 0, digits, digits, sign < 0}
  end

  defp parse_dec_int_big(<<".", frac::binary>>, sign, int_digits, full, int_off) do
    parse_dec_frac_big_start(frac, sign, int_digits, full, int_off)
  end

  defp parse_dec_int_big(<<d, rest::binary>>, sign, digits, full, int_off)
       when d >= ?0 and d <= ?9 do
    parse_dec_int_big(rest, sign, digits + 1, full, int_off)
  end

  defp parse_dec_int_big(_, _sign, _digits, _full, _int_off), do: :error

  defp parse_dec_frac_start(<<d, rest::binary>>, sign, acc, digits, full, int_off, int_len)
       when d >= ?0 and d <= ?9 do
    if digits < 16 do
      parse_dec_frac(rest, sign, acc * 10 + (d - ?0), digits + 1, 1, full, int_off, int_len)
    else
      parse_dec_frac_big(rest, sign, int_len, 1, full, int_off)
    end
  end

  defp parse_dec_frac_start(_, _sign, _acc, _digits, _full, _int_off, _int_len), do: :error

  defp parse_dec_frac(<<>>, sign, acc, digits, scale, _full, _int_off, _int_len) do
    {:int_dec, sign * acc, scale, digits, digits, sign < 0}
  end

  defp parse_dec_frac(<<d, rest::binary>>, sign, acc, digits, scale, full, int_off, int_len)
       when d >= ?0 and d <= ?9 do
    if digits < 16 do
      parse_dec_frac(
        rest,
        sign,
        acc * 10 + (d - ?0),
        digits + 1,
        scale + 1,
        full,
        int_off,
        int_len
      )
    else
      parse_dec_frac_big(rest, sign, int_len, scale + 1, full, int_off)
    end
  end

  defp parse_dec_frac(_, _sign, _acc, _digits, _scale, _full, _int_off, _int_len), do: :error

  defp parse_dec_frac_big_start(<<d, rest::binary>>, sign, int_len, full, int_off)
       when d >= ?0 and d <= ?9 do
    parse_dec_frac_big(rest, sign, int_len, 1, full, int_off)
  end

  defp parse_dec_frac_big_start(_, _sign, _int_len, _full, _int_off), do: :error

  defp parse_dec_frac_big(<<>>, sign, int_len, frac_len, full, int_off) do
    total = int_len + frac_len
    if total > 1024, do: Budget.refuse()
    int_val = :erlang.binary_to_integer(:binary.part(full, int_off, int_len))
    frac_val = :erlang.binary_to_integer(:binary.part(full, int_off + int_len + 1, frac_len))
    coef = sign * (int_val * pow10(frac_len) + frac_val)
    {:int_dec, coef, frac_len, total, total, sign < 0}
  end

  defp parse_dec_frac_big(<<d, rest::binary>>, sign, int_len, frac_len, full, int_off)
       when d >= ?0 and d <= ?9 do
    parse_dec_frac_big(rest, sign, int_len, frac_len + 1, full, int_off)
  end

  defp parse_dec_frac_big(_, _sign, _int_len, _frac_len, _full, _int_off), do: :error

  # Fraction after "0." (sign may be -1 or 1)
  defp parse_dec_frac_zero_start(<<"0", rest::binary>>, sign, full, frac_off) do
    parse_dec_frac_zero_lead(rest, sign, 1, full, frac_off)
  end

  defp parse_dec_frac_zero_start(<<d, rest::binary>>, sign, full, frac_off)
       when d >= ?1 and d <= ?9 do
    parse_dec_frac_zero_sig(rest, sign, d - ?0, 1, 1, full, frac_off)
  end

  defp parse_dec_frac_zero_start(_, _sign, _full, _frac_off), do: :error

  defp parse_dec_frac_zero_lead(<<>>, sign, scale, _full, _frac_off) do
    {:int_dec, 0, scale, 1 + scale, 1, sign < 0}
  end

  defp parse_dec_frac_zero_lead(<<"0", rest::binary>>, sign, scale, full, frac_off) do
    parse_dec_frac_zero_lead(rest, sign, scale + 1, full, frac_off)
  end

  defp parse_dec_frac_zero_lead(<<d, rest::binary>>, sign, scale, full, frac_off)
       when d >= ?1 and d <= ?9 do
    parse_dec_frac_zero_sig(rest, sign, d - ?0, 1, scale + 1, full, frac_off)
  end

  defp parse_dec_frac_zero_lead(_, _sign, _scale, _full, _frac_off), do: :error

  defp parse_dec_frac_zero_sig(<<>>, sign, acc, sig, scale, _full, _frac_off) do
    {:int_dec, sign * acc, scale, 1 + scale, sig, sign < 0}
  end

  defp parse_dec_frac_zero_sig(<<d, rest::binary>>, sign, acc, sig, scale, full, frac_off)
       when d >= ?0 and d <= ?9 do
    if sig < 16 do
      parse_dec_frac_zero_sig(rest, sign, acc * 10 + (d - ?0), sig + 1, scale + 1, full, frac_off)
    else
      parse_dec_frac_zero_big(rest, sign, sig + 1, scale + 1, full, frac_off)
    end
  end

  defp parse_dec_frac_zero_sig(_, _sign, _acc, _sig, _scale, _full, _frac_off), do: :error

  defp parse_dec_frac_zero_big(<<>>, sign, sig, scale, full, frac_off) do
    total = 1 + scale
    if total > 1024, do: Budget.refuse()
    sig_off = frac_off + (scale - sig)
    frac_val = :erlang.binary_to_integer(:binary.part(full, sig_off, sig))
    {:int_dec, sign * frac_val, scale, total, sig, sign < 0}
  end

  defp parse_dec_frac_zero_big(<<d, rest::binary>>, sign, sig, scale, full, frac_off)
       when d >= ?0 and d <= ?9 do
    parse_dec_frac_zero_big(rest, sign, sig + 1, scale + 1, full, frac_off)
  end

  defp parse_dec_frac_zero_big(_, _sign, _sig, _scale, _full, _frac_off), do: :error

  defp exact_numeric?(v) when is_integer(v), do: true
  defp exact_numeric?(%Decimal{}), do: true
  defp exact_numeric?(v) when is_binary(v), do: scan_decimal_syntax(v) != :error
  defp exact_numeric?(_), do: false

  # ---- Path lookup & update (O(1) fast path for string & existing atom keys) ----

  defp fetch_binding_value(values, %{single_key: k}, rem) when k != nil do
    fetch_single_key(values, k, rem)
  end

  defp fetch_binding_value(values, %{path: path}, rem) do
    fetch_path(values, path, rem)
  end

  defp fetch_path_opt(values, k, _path, rem) when k != nil do
    fetch_single_key(values, k, rem)
  end

  defp fetch_path_opt(values, nil, path, rem) do
    fetch_path(values, path, rem)
  end

  defp fetch_single_key(map, seg, rem) when is_map(map) do
    rem = spend(rem, map_size(map) + 1)

    case Map.fetch(map, seg) do
      {:ok, val} ->
        {val, rem}

      :error ->
        {fetch_atom_key(map, seg), rem}
    end
  end

  defp fetch_single_key(_other, _seg, rem), do: {@missing, spend(rem, 1)}

  defp fetch_path(val, [], rem), do: {val, rem}

  defp fetch_path(map, [seg | rest], rem) when is_map(map) do
    rem = spend(rem, map_size(map) + 1)

    case Map.fetch(map, seg) do
      {:ok, val} ->
        fetch_path(val, rest, rem)

      :error ->
        case fetch_atom_key(map, seg) do
          @missing -> {@missing, rem}
          val -> fetch_path(val, rest, rem)
        end
    end
  end

  defp fetch_path(_other, _path, rem), do: {@missing, spend(rem, 1)}

  defp fetch_atom_key(map, seg) do
    atom = String.to_existing_atom(seg)
    Map.get(map, atom, @missing)
  rescue
    ArgumentError -> @missing
  end

  defp put_binding_value(map, %{single_key: k}, val, rem) when k != nil and is_map(map) do
    rem = spend(rem, map_size(map) + 1)

    if Map.has_key?(map, k) do
      {Map.put(map, k, val), rem}
    else
      {put_atom_or_string_key(map, k, val), rem}
    end
  end

  defp put_binding_value(map, %{path: path}, val, rem) do
    put_path(map, path, val, rem)
  end

  defp put_path(map, [seg], val, rem) when is_map(map) do
    rem = spend(rem, map_size(map) + 1)

    if Map.has_key?(map, seg) do
      {Map.put(map, seg, val), rem}
    else
      {put_atom_or_string_key(map, seg, val), rem}
    end
  end

  defp put_path(map, [seg | rest], val, rem) when is_map(map) do
    rem = spend(rem, map_size(map) + 1)
    key = resolve_put_key(map, seg)
    child = Map.get(map, key, %{})
    {updated_child, rem} = put_path(child, rest, val, rem)
    {Map.put(map, key, updated_child), rem}
  end

  defp put_path(other, _path, _val, rem), do: {other, rem}

  defp put_atom_or_string_key(map, seg, val) do
    atom = String.to_existing_atom(seg)

    if Map.has_key?(map, atom) do
      Map.put(map, atom, val)
    else
      Map.put(map, seg, val)
    end
  rescue
    ArgumentError -> Map.put(map, seg, val)
  end

  defp resolve_put_key(map, seg) do
    if Map.has_key?(map, seg) do
      seg
    else
      try do
        atom = String.to_existing_atom(seg)
        if Map.has_key?(map, atom), do: atom, else: seg
      rescue
        ArgumentError -> seg
      end
    end
  end

  # ---- Budget checks (pure integer, zero atomics) ---------------------------

  defp spend(rem, amount) when amount >= 0 do
    next = rem - amount
    if amount > @work or next < 0, do: Budget.refuse()
    next
  end

  # Combined root budget + top-level consumed-text single-pass traversal.
  defp check_root_budget_with_top(val, rem) when is_map(val) and not is_struct(val) do
    if map_size(val) > @items, do: Budget.refuse()
    check_root_map_budget(:maps.next(:maps.iterator(val)), spend(rem, 1), %{})
  end

  defp check_root_budget_with_top(val, rem) do
    {check_value_budget(val, rem, 0, 32), %{}}
  end

  defp check_root_map_budget(:none, rem, top_tc), do: {rem, top_tc}

  defp check_root_map_budget({key, child, iter}, rem, top_tc) do
    {key_str, rem} =
      cond do
        is_binary(key) ->
          sz = byte_size(key)
          if sz > @text_bytes or not String.valid?(key), do: Budget.refuse()
          {key, spend(rem, sz)}

        is_atom(key) ->
          {Atom.to_string(key), rem}

        true ->
          Budget.refuse()
      end

    if is_list(child) or (is_map(child) and not is_struct(child)) do
      {rem, tc, mb} = check_value_budget_fused(child, rem, 1, 32, 0, 0)
      top_tc = Map.put(top_tc, [key_str], {tc, mb})
      check_root_map_budget(:maps.next(iter), rem, top_tc)
    else
      rem = check_value_budget(child, rem, 1, 32)
      check_root_map_budget(:maps.next(iter), rem, top_tc)
    end
  end

  defp check_value_budget_fused(_val, _rem, depth, max_depth, _tc, _mb) when depth > max_depth,
    do: Budget.refuse()

  defp check_value_budget_fused(val, rem, _depth, _max_depth, tc, mb) when is_binary(val) do
    sz = byte_size(val)
    if sz > @text_bytes or not String.valid?(val), do: Budget.refuse()
    {spend(rem, 1 + sz), tc + sz, max(mb, sz)}
  end

  defp check_value_budget_fused(val, rem, _depth, _max_depth, tc, mb)
       when is_integer(val) and val >= -@max_small_int and val <= @max_small_int do
    {spend(rem, 1 + small_int_digits(val)), tc, mb}
  end

  defp check_value_budget_fused(val, rem, _depth, _max_depth, tc, mb) when is_integer(val) do
    {check_int_budget(val, spend(rem, 1)), tc, mb}
  end

  defp check_value_budget_fused(%Decimal{} = d, rem, _depth, _max_depth, tc, mb) do
    {_sz, rem} = check_decimal_budget(d, spend(rem, 1))
    {rem, tc, mb}
  end

  defp check_value_budget_fused(val, rem, depth, max_depth, tc, mb) when is_list(val) do
    check_list_budget_fused(val, spend(rem, 1), depth, max_depth, 0, tc, mb)
  end

  defp check_value_budget_fused(val, rem, depth, max_depth, tc, mb) when is_map(val) do
    if map_size(val) > @items, do: Budget.refuse()

    if is_struct(val) do
      {check_map_budget(:maps.next(:maps.iterator(val)), spend(rem, 1), depth + 1, max_depth), tc,
       mb}
    else
      check_map_budget_fused(
        :maps.next(:maps.iterator(val)),
        spend(rem, 1),
        depth + 1,
        max_depth,
        tc,
        mb
      )
    end
  end

  defp check_value_budget_fused(_val, rem, _depth, _max_depth, tc, mb),
    do: {spend(rem, 1), tc, mb}

  defp check_list_budget_fused([], rem, _depth, _max_depth, _count, tc, mb), do: {rem, tc, mb}

  defp check_list_budget_fused([_ | _], _rem, _depth, _max_depth, @items, _tc, _mb),
    do: Budget.refuse()

  defp check_list_budget_fused([head | tail], rem, depth, max_depth, count, tc, mb) do
    {rem, tc, mb} = check_value_budget_fused(head, rem, depth + 1, max_depth, tc, mb)
    check_list_budget_fused(tail, rem, depth, max_depth, count + 1, tc, mb)
  end

  defp check_map_budget_fused(:none, rem, _next_depth, _max_depth, tc, mb), do: {rem, tc, mb}

  defp check_map_budget_fused({key, child, iter}, rem, next_depth, max_depth, tc, mb) do
    {rem, tc, mb} =
      cond do
        is_binary(key) ->
          sz = byte_size(key)
          if sz > @text_bytes or not String.valid?(key), do: Budget.refuse()
          {spend(rem, sz), tc + sz, max(mb, sz)}

        is_atom(key) ->
          {rem, tc, mb}

        true ->
          Budget.refuse()
      end

    {rem, tc, mb} = check_value_budget_fused(child, rem, next_depth, max_depth, tc, mb)
    check_map_budget_fused(:maps.next(iter), rem, next_depth, max_depth, tc, mb)
  end

  defp check_value_budget(_val, _rem, depth, max_depth) when depth > max_depth do
    Budget.refuse()
  end

  defp check_value_budget(val, rem, _depth, _max_depth) when is_binary(val) do
    sz = byte_size(val)
    if sz > @text_bytes or not String.valid?(val), do: Budget.refuse()
    spend(rem, 1 + sz)
  end

  defp check_value_budget(val, rem, _depth, _max_depth)
       when is_integer(val) and val >= -@max_small_int and val <= @max_small_int do
    spend(rem, 1 + small_int_digits(val))
  end

  defp check_value_budget(val, rem, _depth, _max_depth) when is_integer(val) do
    check_int_budget(val, spend(rem, 1))
  end

  defp check_value_budget(%Decimal{} = d, rem, _depth, _max_depth) do
    {_sz, rem} = check_decimal_budget(d, spend(rem, 1))
    rem
  end

  defp check_value_budget(val, rem, depth, max_depth) when is_list(val) do
    check_list_budget(val, spend(rem, 1), depth, max_depth, 0)
  end

  defp check_value_budget(val, rem, depth, max_depth) when is_map(val) do
    if map_size(val) > @items, do: Budget.refuse()
    check_map_budget(:maps.next(:maps.iterator(val)), spend(rem, 1), depth + 1, max_depth)
  end

  defp check_value_budget(_val, rem, _depth, _max_depth), do: spend(rem, 1)

  defp check_map_budget(:none, rem, _next_depth, _max_depth), do: rem

  defp check_map_budget({key, child, iter}, rem, next_depth, max_depth) do
    rem =
      cond do
        is_binary(key) ->
          sz = byte_size(key)
          if sz > @text_bytes or not String.valid?(key), do: Budget.refuse()
          spend(rem, sz)

        is_atom(key) ->
          rem

        true ->
          Budget.refuse()
      end

    rem = check_value_budget(child, rem, next_depth, max_depth)
    check_map_budget(:maps.next(iter), rem, next_depth, max_depth)
  end

  defp check_list_budget([], rem, _depth, _max_depth, _count), do: rem

  defp check_list_budget([_ | _], _rem, _depth, _max_depth, @items), do: Budget.refuse()

  defp check_list_budget([head | tail], rem, depth, max_depth, count) do
    rem = check_value_budget(head, rem, depth + 1, max_depth)
    check_list_budget(tail, rem, depth, max_depth, count + 1)
  end

  defp check_int_budget(val, rem) do
    if val > @max_integer or val < -@max_integer, do: Budget.refuse()
    spend(rem, byte_size(Integer.to_string(val)))
  end

  defp check_decimal_budget(%Decimal{coef: coef, exp: exp, sign: sign}, rem)
       when is_integer(coef) and coef >= 0 and is_integer(exp) and sign in [-1, 1] do
    rem = check_int_budget(coef, rem)
    if abs(exp) > @bytes, do: Budget.refuse()

    digits =
      if coef <= @max_small_int,
        do: small_int_digits(coef),
        else: byte_size(Integer.to_string(coef))

    size = if exp < 0, do: max(digits, 1 - exp) + 2, else: digits + exp
    if size + if(sign < 0, do: 1, else: 0) > @bytes, do: Budget.refuse()
    {size, spend(rem, size)}
  end

  defp check_decimal_budget(_, _rem), do: Budget.refuse()

  defp small_int_digits(n) when n < 0, do: 1 + small_pos_digits(-n)
  defp small_int_digits(n), do: small_pos_digits(n)

  defp small_pos_digits(n) when n < 10, do: 1
  defp small_pos_digits(n) when n < 100, do: 2
  defp small_pos_digits(n) when n < 1_000, do: 3
  defp small_pos_digits(n) when n < 10_000, do: 4
  defp small_pos_digits(n) when n < 100_000, do: 5
  defp small_pos_digits(n) when n < 1_000_000, do: 6
  defp small_pos_digits(n) when n < 10_000_000, do: 7
  defp small_pos_digits(n) when n < 100_000_000, do: 8
  defp small_pos_digits(n) when n < 1_000_000_000, do: 9
  defp small_pos_digits(n), do: byte_size(Integer.to_string(n))

  # ---- Misc helpers ---------------------------------------------------------

  defp check_int_bounds(actual, exact, min, max, code, msg, rem) do
    valid? =
      if is_integer(exact) do
        actual == exact
      else
        (is_nil(min) or actual >= min) and (is_nil(max) or actual <= max)
      end

    if valid?, do: {:passed, rem}, else: {{:failed, code, msg}, rem}
  end

  defp count_unicode_scalars(<<>>, n), do: n

  defp count_unicode_scalars(<<a, b, c, d, rest::binary>>, n)
       when a < 128 and b < 128 and c < 128 and d < 128,
       do: count_unicode_scalars(rest, n + 4)

  defp count_unicode_scalars(<<b, rest::binary>>, n) when b < 128,
    do: count_unicode_scalars(rest, n + 1)

  defp count_unicode_scalars(<<_::utf8, rest::binary>>, n), do: count_unicode_scalars(rest, n + 1)

  defp nonblank_binary?(<<>>), do: false

  defp nonblank_binary?(<<b, rest::binary>>) when b == ?\s or (b >= ?\t and b <= ?\r),
    do: nonblank_binary?(rest)

  defp nonblank_binary?(<<b, _::binary>>) when b < 128, do: true
  defp nonblank_binary?(bin), do: String.trim(bin) != ""

  defp primitive_scalar?(v)
       when is_binary(v) or is_integer(v) or is_boolean(v) or is_nil(v),
       do: true

  defp primitive_scalar?(_), do: false

  # The budget admits no number that has no key.
  defp json_key(%Decimal{} = v) do
    {:ok, key} = Selecto.DecimalText.key(v)
    {:decimal, key}
  end

  defp json_key(v) when is_map(v) and not is_struct(v),
    do: Map.new(v, fn {k, v} -> {to_str(k), json_key(v)} end)

  defp json_key(v) when is_list(v), do: Enum.map(v, &json_key/1)
  defp json_key(v), do: v

  defp json_equal?(a, b) when is_map(a) and is_map(b) and not is_struct(a) and not is_struct(b) do
    a = Map.new(a, fn {k, v} -> {to_str(k), v} end)
    b = Map.new(b, fn {k, v} -> {to_str(k), v} end)

    map_size(a) == map_size(b) and
      Enum.all?(a, fn {k, v} -> Map.has_key?(b, k) and json_equal?(v, b[k]) end)
  end

  defp json_equal?([a | as], [b | bs]), do: json_equal?(a, b) and json_equal?(as, bs)
  defp json_equal?(a, b), do: a === b

  defp parse_temporal(%Date{} = v, :date), do: {:ok, v}
  defp parse_temporal(v, :date) when is_binary(v), do: Date.from_iso8601(v)
  defp parse_temporal(%Time{} = v, :time), do: {:ok, v}
  defp parse_temporal(v, :time) when is_binary(v), do: Time.from_iso8601(v)
  defp parse_temporal(%DateTime{} = v, :instant), do: {:ok, v}

  defp parse_temporal(v, :instant) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_temporal(_, _), do: :error

  defp compare_temporal(%Date{} = a, %Date{} = b), do: Date.compare(a, b)
  defp compare_temporal(%Time{} = a, %Time{} = b), do: Time.compare(a, b)
  defp compare_temporal(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b)

  defp parse_opts([], op, action, auth, skip), do: {op, action, auth, skip}

  defp parse_opts([{:operation, v} | rest], _op, action, auth, skip),
    do: parse_opts(rest, maybe_str(v), action, auth, skip)

  defp parse_opts([{:action, v} | rest], op, _action, auth, skip),
    do: parse_opts(rest, op, maybe_str(v), auth, skip)

  defp parse_opts([{:authoritative_stage, v} | rest], op, action, _auth, skip),
    do: parse_opts(rest, op, action, v, skip)

  defp parse_opts([{:skip_normalization, v} | rest], op, action, auth, _skip),
    do: parse_opts(rest, op, action, auth, v == true)

  defp parse_opts([_ | rest], op, action, auth, skip),
    do: parse_opts(rest, op, action, auth, skip)

  defp maybe_str(nil), do: nil
  defp maybe_str(v) when is_binary(v), do: v
  defp maybe_str(v) when is_atom(v), do: Atom.to_string(v)
  defp maybe_str(v), do: to_string(v)

  defp to_str(v) when is_binary(v), do: v
  defp to_str(v) when is_atom(v), do: Atom.to_string(v)
  defp to_str(v), do: to_string(v)
end
