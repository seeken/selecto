defmodule Selecto.Rule.CompiledPlan do
  @moduledoc false

  alias Selecto.Analytics.Native
  alias Selecto.Rule.{Budget, Pattern, Selection}

  @scopes ~w(input action_input candidate transaction evidence)
  @operations [nil, "insert", "update", "delete", "upsert"]
  @max_small_int 9_999_999_999_999_999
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
    equal_to_excluded: "value equals the excluded value",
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

  defstruct [:binding_count, :by_scope_op, :by_scope_first, :native_ref]

  def build(%{bindings: bindings}) when map_size(bindings) == 0 or map_size(bindings) > 1000,
    do: nil

  def build(%{bindings: bindings, definitions: definitions, normalizers: normalizers}) do
    compiled_defs =
      Map.new(definitions, fn {id, defn} ->
        {id, compile_definition(defn)}
      end)

    compiled_norms =
      Map.new(normalizers, fn {id, norm} ->
        {id, compile_normalizer(norm)}
      end)

    sorted_bindings =
      bindings
      |> Enum.sort()
      |> Enum.map(fn {_id, binding} ->
        compile_binding(binding, compiled_defs, compiled_norms)
      end)

    {by_scope_op, _entry_cache} =
      Enum.reduce(@scopes, {%{}, %{}}, fn scope, acc ->
        Enum.reduce(@operations, acc, fn op, {map_acc, cache_acc} ->
          matched = Enum.filter(sorted_bindings, &matches_scope_op?(&1, scope, op))

          if matched == [] do
            {map_acc, cache_acc}
          else
            has_action_filter =
              scope == "action_input" and Enum.any?(matched, &(&1.action != nil))

            if has_action_filter do
              actions =
                matched
                |> Enum.map(& &1.action)
                |> Enum.reject(&is_nil/1)
                |> Enum.uniq()

              {action_map, cache_acc} =
                Enum.reduce(actions, {%{}, cache_acc}, fn act, {amap, c_acc} ->
                  bs = Enum.filter(matched, &(&1.action == nil or &1.action == act))
                  {entry, c_acc} = cached_group_entry(bs, c_acc)
                  {Map.put(amap, act, entry), c_acc}
                end)

              nil_bs = Enum.filter(matched, &(&1.action == nil))

              {fallback_entry, cache_acc} =
                if nil_bs == [],
                  do: {nil, cache_acc},
                  else: cached_group_entry(nil_bs, cache_acc)

              {Map.put(map_acc, {scope, op}, {:by_action, action_map, fallback_entry}), cache_acc}
            else
              {entry, cache_acc} = cached_group_entry(matched, cache_acc)
              {Map.put(map_acc, {scope, op}, {:direct, entry}), cache_acc}
            end
          end
        end)
      end)

    by_scope_first =
      for scope <- @scopes,
          matched = Enum.filter(sorted_bindings, &(&1.stage == scope)),
          matched != [],
          into: %{} do
        {scope, matched}
      end

    %__MODULE__{
      binding_count: map_size(bindings),
      by_scope_op: by_scope_op,
      by_scope_first: by_scope_first
    }
  end

  defp matches_scope_op?(cb, scope, op) do
    cb.stage == scope and Selection.applies?(cb, op)
  end

  defp build_norm_locs(compiled_bindings) do
    compiled_bindings
    |> Enum.group_by(& &1.location)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {location, bs} ->
      case Enum.find(bs, &(&1.normalizer != nil)) do
        nil ->
          []

        cb ->
          [
            %{
              location: location,
              path: cb.path,
              single_key: cb.single_key,
              stage: cb.stage,
              action: cb.action,
              requires_authority?: cb.requires_authority?,
              normalizer: cb.normalizer
            }
          ]
      end
    end)
  end

  defp compile_definition(defn) do
    %{
      id: defn.id,
      version: defn.version,
      message_default: defn.message[:default],
      message_key: defn.message[:key],
      test: compile_test(defn.test),
      artifact_cost: measure_artifact_cost(defn.test)
    }
  end

  defp compile_normalizer(norm) do
    steps =
      Enum.map(norm.steps, fn
        %{"op" => "text.trim"} -> :trim
        %{"op" => "text.uppercase"} -> :uppercase
        %{"op" => "text.lowercase"} -> :lowercase
        %{"op" => "text.nfc"} -> :nfc
        %{"op" => "text.line_endings"} -> :line_endings
        %{"op" => "text.empty_to_null"} -> :empty_to_null
        other -> {:unknown, other}
      end)

    %{
      steps: steps,
      artifact_cost: measure_artifact_cost(norm.steps)
    }
  end

  defp compile_binding(binding, compiled_defs, compiled_norms) do
    cdef = Map.fetch!(compiled_defs, binding.rule.id)
    cnorm = binding.normalizer && Map.fetch!(compiled_norms, binding.normalizer.id)
    path = binding.subject.path

    single_key =
      case path do
        [k] -> k
        _ -> nil
      end

    action = binding.subject[:action]
    stage = binding.stage
    location = {stage, action, path}
    compiled_cond = if binding.condition, do: compile_test(binding.condition), else: nil
    cond_cost = if binding.condition, do: measure_artifact_cost(binding.condition), else: 1

    base_outcome = %{
      binding_id: binding.id,
      rule_id: cdef.id,
      rule_version: cdef.version,
      path: path,
      enforcement: binding.enforcement,
      disposition: :passed,
      code: nil,
      message: nil,
      message_key: cdef.message_key,
      details: %{}
    }

    %{
      id: binding.id,
      stage: stage,
      operations: binding.operations,
      action: action,
      path: path,
      single_key: single_key,
      location: location,
      enforcement: binding.enforcement,
      required?: binding.enforcement == "required",
      requires_authority?: stage in ["transaction", "evidence"],
      normalizer: cnorm,
      test: cdef.test,
      test_cost: cdef.artifact_cost,
      test_pf: compile_preflight_meta(cdef.test),
      condition: compiled_cond,
      condition_cost: cond_cost,
      cond_pf: if(compiled_cond, do: compile_preflight_meta(compiled_cond), else: nil),
      has_pattern?:
        has_pattern?(cdef.test) or (compiled_cond != nil and has_pattern?(compiled_cond)),
      default_msg: cdef.message_default,
      passed_outcome: base_outcome,
      na_outcome: %{base_outcome | disposition: :not_applicable},
      na_outcomes_list: [%{base_outcome | disposition: :not_applicable}],
      fail_outcomes_by_code:
        build_fail_outcomes_map(cdef.test, base_outcome, cdef.message_default),
      limit_outcome: %{
        base_outcome
        | disposition: :error,
          code: :evaluation_limit,
          message: "rule evaluation exceeds its finite resource budget"
      },
      outcome_base: base_outcome,
      pending_obligation: %{
        binding_id: binding.id,
        stage: stage,
        rule: binding.rule,
        enforcement: binding.enforcement
      }
    }
  end

  @doc false
  def compile_test(%{"op" => "presence.required"}), do: {:presence_required}
  def compile_test(%{"op" => "presence.non_null"}), do: {:presence_non_null}
  def compile_test(%{"op" => "presence.absent"}), do: {:presence_absent}

  def compile_test(%{"op" => "type.is", "type" => type}) do
    kind =
      case type do
        t when t in ["text", "string"] -> :text
        "integer" -> :integer
        "decimal" -> :decimal
        "boolean" -> :boolean
        "collection" -> :collection
        "object" -> :object
      end

    {:type_is, kind}
  end

  def compile_test(%{"op" => "text.nonblank"}), do: {:text_nonblank}

  def compile_test(%{"op" => "text.length"} = test) do
    {:text_length, test["exact"], test["min"], test["max"]}
  end

  def compile_test(%{"op" => "text.pattern", "pattern" => source, "match" => mode}) do
    case Pattern.compile(source, mode) do
      {:ok, pat} -> {:text_pattern, pat, mode}
      {:error, :evaluation_limit} -> {:text_pattern_error, :evaluation_limit}
      {:error, _} -> {:text_pattern_error, :invalid_pattern}
    end
  end

  def compile_test(%{"op" => "text.prefix", "text" => expected}), do: {:text_prefix, expected}
  def compile_test(%{"op" => "text.suffix", "text" => expected}), do: {:text_suffix, expected}
  def compile_test(%{"op" => "text.contains", "text" => expected}), do: {:text_contains, expected}

  def compile_test(%{"op" => "number.gt", "bound" => b}), do: {:num_cmp, :gt, compile_num(b)}
  def compile_test(%{"op" => "number.gte", "bound" => b}), do: {:num_cmp, :gte, compile_num(b)}
  def compile_test(%{"op" => "number.lt", "bound" => b}), do: {:num_cmp, :lt, compile_num(b)}
  def compile_test(%{"op" => "number.lte", "bound" => b}), do: {:num_cmp, :lte, compile_num(b)}

  def compile_test(%{"op" => "number.range"} = test) do
    {:num_range, compile_num(test["min"]), compile_num(test["max"]), test["include_min"],
     test["include_max"]}
  end

  def compile_test(%{"op" => "number.integer"}), do: {:num_integer}

  def compile_test(%{"op" => "number.multiple_of", "factor" => factor}) do
    {:num_multiple_of, compile_num(factor)}
  end

  def compile_test(%{"op" => "value.eq", "value" => expected}) do
    {:value_eq, expected, measure_value_cost(expected)}
  end

  def compile_test(%{"op" => "value.neq", "value" => expected}) do
    {:value_neq, expected, measure_value_cost(expected)}
  end

  def compile_test(%{"op" => op, "values" => values})
      when op in ["membership.in", "membership.not_in"] do
    tag = if op == "membership.in", do: :membership_in, else: :membership_not_in
    cost = measure_value_cost(values)

    fast_set =
      if cost != :limit_exceeded and Enum.all?(values, &primitive_scalar?/1) do
        Map.new(values, &{&1, true})
      else
        nil
      end

    {tag, values, cost, fast_set}
  end

  def compile_test(%{"op" => "collection.count"} = test) do
    {:coll_count, test["exact"], test["min"], test["max"]}
  end

  def compile_test(%{"op" => "collection.sum", "path" => path} = test) do
    single_key =
      case path do
        [k] -> k
        _ -> nil
      end

    {:coll_sum, path, single_key, test["exact"] && compile_num(test["exact"]),
     test["min"] && compile_num(test["min"]), test["max"] && compile_num(test["max"])}
  end

  def compile_test(%{"op" => "collection.unique_by", "paths" => paths}) do
    cost = measure_value_cost(paths)

    fast_keys =
      case paths do
        [[k1]] -> {:k1, k1}
        [[k1], [k2]] -> {:k2, k1, k2}
        [[k1], [k2a, k2b]] -> {:k1_k2, k1, k2a, k2b}
        [[k1a, k1b], [k2]] -> {:k2_k1, k1a, k1b, k2}
        [p1, p2] -> {:p2, p1, p2}
        _ -> nil
      end

    {:coll_unique_by, paths, fast_keys, cost}
  end

  def compile_test(%{"op" => "object.shape"} = test) do
    props_sorted =
      test["properties"]
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, child} -> {k, compile_test(child)} end)

    prop_keys = Map.new(test["properties"], fn {k, _} -> {k, true} end)
    {:object_shape, test["required"], props_sorted, prop_keys, test["additional"]}
  end

  def compile_test(%{"op" => "path.test", "path" => path, "test" => nested}) do
    single_key =
      case path do
        [k] -> k
        _ -> nil
      end

    {:path_test, path, single_key, compile_test(nested)}
  end

  def compile_test(%{"op" => "value.compare_path", "comparison" => cmp, "path" => path}) do
    single_key =
      case path do
        [k] -> k
        _ -> nil
      end

    cmp_atom =
      case cmp do
        "eq" -> :eq
        "neq" -> :neq
        "gt" -> :gt
        "gte" -> :gte
        "lt" -> :lt
        "lte" -> :lte
      end

    {:compare_path, path, single_key, cmp_atom}
  end

  def compile_test(%{"op" => "temporal.date"}), do: {:temporal_is, :date}
  def compile_test(%{"op" => "temporal.time"}), do: {:temporal_is, :time}
  def compile_test(%{"op" => "temporal.instant"}), do: {:temporal_is, :instant}

  def compile_test(%{
        "op" => "temporal.compare_path",
        "kind" => kind,
        "comparison" => cmp,
        "path" => path
      }) do
    single_key =
      case path do
        [k] -> k
        _ -> nil
      end

    kind_atom =
      case kind do
        "date" -> :date
        "time" -> :time
        "instant" -> :instant
      end

    {:temporal_compare_path, kind_atom, cmp, path, single_key}
  end

  def compile_test(%{"op" => "all", "rules" => rules}) do
    {:all, Enum.map(rules, &compile_test/1)}
  end

  def compile_test(%{"op" => "any", "rules" => rules}) do
    {:any, Enum.map(rules, &compile_test/1)}
  end

  def compile_test(%{"op" => "not", "rule" => rule}) do
    {:not, compile_test(rule)}
  end

  def compile_test(other), do: {:unsupported, other}

  defp compile_num(%{decimal: %Decimal{coef: coef, exp: exp, sign: sign} = d, value: str}) do
    digits = digit_count(coef)
    size = if exp < 0, do: max(digits, 1 - exp) + 2, else: digits + exp
    signed = if sign < 0, do: -coef, else: coef

    cond do
      exp == 0 and coef <= @max_small_int ->
        {:small_int, signed, d, str, size}

      exp <= 0 ->
        scale = -exp
        pow = if scale <= 38, do: elem(@pow10, scale), else: nil
        {:int_dec, signed, scale, pow, d, str, size}

      true ->
        scaled = signed * pow10(exp)
        {:int_dec, scaled, 0, 1, d, str, size}
    end
  end

  defp pow10(n) when n <= 38, do: elem(@pow10, n)
  defp pow10(n), do: Integer.pow(10, n)

  defp build_fail_outcomes_map(test, base_outcome, default_msg) do
    test
    |> possible_failure_codes([])
    |> Enum.uniq()
    |> Map.new(fn code ->
      msg = default_msg || Map.get(@messages, code, "")
      {code, [%{base_outcome | disposition: :failed, code: code, message: msg}]}
    end)
  end

  defp possible_failure_codes({:presence_required}, acc), do: [:required | acc]
  defp possible_failure_codes({:presence_non_null}, acc), do: [:null | acc]
  defp possible_failure_codes({:presence_absent}, acc), do: [:forbidden | acc]
  defp possible_failure_codes({:type_is, _}, acc), do: [:invalid_type | acc]
  defp possible_failure_codes({:text_nonblank}, acc), do: [:blank, :invalid_type | acc]

  defp possible_failure_codes({:text_length, _, _, _}, acc),
    do: [:invalid_text_length, :invalid_type | acc]

  defp possible_failure_codes({:text_pattern, _, _}, acc),
    do: [:pattern_mismatch, :invalid_type | acc]

  defp possible_failure_codes({op, _}, acc)
       when op in [:text_prefix, :text_suffix, :text_contains],
       do: [:text_mismatch, :invalid_type | acc]

  defp possible_failure_codes({:num_cmp, _, _}, acc), do: [:numeric_bound, :invalid_type | acc]

  defp possible_failure_codes({:num_range, _, _, _, _}, acc),
    do: [:numeric_range, :invalid_type | acc]

  defp possible_failure_codes({:num_integer}, acc), do: [:not_integer, :invalid_type | acc]

  defp possible_failure_codes({:num_multiple_of, _}, acc),
    do: [:not_multiple, :invalid_type | acc]

  defp possible_failure_codes({:value_eq, _, _}, acc), do: [:not_equal, :invalid_type | acc]

  defp possible_failure_codes({:value_neq, _, _}, acc),
    do: [:equal_to_excluded, :invalid_type | acc]

  defp possible_failure_codes({:membership_in, _, _, _}, acc),
    do: [:not_included, :invalid_type | acc]

  defp possible_failure_codes({:membership_not_in, _, _, _}, acc),
    do: [:excluded, :invalid_type | acc]

  defp possible_failure_codes({:coll_count, _, _, _}, acc),
    do: [:invalid_collection_count, :invalid_type | acc]

  defp possible_failure_codes({:coll_sum, _, _, _, _, _}, acc),
    do: [:invalid_collection_sum, :missing_sum_field, :invalid_sum_value, :invalid_type | acc]

  defp possible_failure_codes({:coll_unique_by, _, _, _}, acc),
    do: [
      :duplicate_collection_value,
      :missing_unique_field,
      :invalid_collection_item,
      :invalid_type | acc
    ]

  defp possible_failure_codes({:compare_path, _, _, _}, acc),
    do: [
      :related_value_comparison,
      :missing_related_value,
      :invalid_related_value_type,
      :invalid_type | acc
    ]

  defp possible_failure_codes({:path_test, _, _, nested}, acc),
    do: possible_failure_codes(nested, acc)

  defp possible_failure_codes({:all, kids}, acc),
    do: Enum.reduce(kids, acc, &possible_failure_codes/2)

  defp possible_failure_codes({:any, _kids}, acc), do: [:no_rule_matched | acc]
  defp possible_failure_codes({:not, _kid}, acc), do: [:negated_rule_matched | acc]
  defp possible_failure_codes(_, acc), do: [:invalid_type | acc]

  defp cached_group_entry(bindings, cache) do
    key = Enum.map(bindings, & &1.id)

    case Map.fetch(cache, key) do
      {:ok, entry} ->
        {entry, cache}

      :error ->
        entry = build_group_entry(bindings)
        {entry, Map.put(cache, key, entry)}
    end
  end

  defp build_group_entry(bindings) do
    norm_locs = build_norm_locs(bindings)
    batch_meta = build_batch_meta(bindings)
    all_passed = Enum.map(bindings, & &1.passed_outcome)
    all_pending = Enum.map(bindings, & &1.pending_obligation)
    all_pending_disp = if Enum.any?(bindings, & &1.required?), do: :pending, else: :passed
    native_ref = compile_native_group(bindings, norm_locs, batch_meta)
    {bindings, norm_locs, batch_meta, native_ref, all_passed, all_pending, all_pending_disp}
  end

  defp compile_native_group(bindings, norm_locs, {_count, _sum, any_lim?}) do
    if Native.loaded?() do
      try do
        {path_ids, unique_count} =
          Enum.reduce(bindings, {%{}, 0}, fn cb, {acc, idx} ->
            if Map.has_key?(acc, cb.path) do
              {acc, idx}
            else
              {Map.put(acc, cb.path, idx), idx + 1}
            end
          end)

        loc_ids =
          norm_locs
          |> Enum.with_index()
          |> Map.new(fn {loc, idx} -> {loc.location, idx} end)

        norm_specs =
          Enum.map(norm_locs, fn loc ->
            step_codes =
              Enum.map(loc.normalizer.steps, fn
                :trim -> 1
                :uppercase -> 2
                :lowercase -> 3
                :nfc -> 4
                :line_endings -> 5
                :empty_to_null -> 6
                _ -> throw(:unsupported)
              end)

            {loc.path, stage_id!(loc.stage), bool_int(loc.requires_authority?),
             cost_int(loc.normalizer.artifact_cost), step_codes}
          end)

        binding_specs =
          Enum.map(bindings, fn cb ->
            pgid = Map.fetch!(path_ids, cb.path)
            nl_idx = Map.get(loc_ids, cb.location, -1)

            {cb.path, pgid, nl_idx, stage_id!(cb.stage), bool_int(cb.required?),
             bool_int(cb.requires_authority?), cost_int(cb.test_cost),
             cost_int(cb.condition_cost), encode_pf(cb.test_pf),
             cb.cond_pf && encode_pf(cb.cond_pf), encode_ast!(cb.test),
             cb.condition && encode_ast!(cb.condition)}
          end)

        spec = {binding_specs, norm_specs, unique_count, bool_int(any_lim?)}

        case Native.compile_rules_group(spec) do
          {:ok, ref} -> ref
          _ -> nil
        end
      catch
        :unsupported -> nil
      end
    else
      nil
    end
  end

  defp stage_id!("input"), do: 0
  defp stage_id!("action_input"), do: 1
  defp stage_id!("candidate"), do: 2
  defp stage_id!("transaction"), do: 3
  defp stage_id!("evidence"), do: 4
  defp stage_id!(_), do: throw(:unsupported)

  defp bool_int(true), do: 1
  defp bool_int(_), do: 0

  defp cost_int(:limit_exceeded), do: -1
  defp cost_int(n) when is_integer(n), do: n

  defp encode_pf({n, d, p, deep?}), do: {n, d, p, bool_int(deep?)}

  defp encode_num!({:small_int, _signed, _d, str, size}), do: {str, size}
  defp encode_num!({:int_dec, _signed, _scale, _pow, _d, str, size}), do: {str, size}
  defp encode_num!(_), do: throw(:unsupported)

  defp encode_ast!({:presence_required}), do: {:presence_required}
  defp encode_ast!({:presence_non_null}), do: {:presence_non_null}
  defp encode_ast!({:presence_absent}), do: {:presence_absent}

  defp encode_ast!({:type_is, kind}) do
    code =
      case kind do
        :text -> 0
        :integer -> 1
        :decimal -> 2
        :boolean -> 3
        :collection -> 4
        :object -> 5
        _ -> throw(:unsupported)
      end

    {:type_is, code}
  end

  defp encode_ast!({:text_nonblank}), do: {:text_nonblank}
  defp encode_ast!({:text_length, ex, mn, mx}), do: {:text_length, ex, mn, mx}

  defp encode_ast!({:text_pattern, %Pattern{} = pat, "full"}) when is_binary(pat.dfa_full) do
    {:text_pattern, pat.dfa_full, pat.accept_full, pat.state_count, 0}
  end

  defp encode_ast!({:text_pattern, %Pattern{} = pat, "search"}) when is_binary(pat.dfa_search) do
    {:text_pattern, pat.dfa_search, pat.accept_search, pat.state_count, 1}
  end

  defp encode_ast!({:text_prefix, s}), do: {:text_prefix, s}
  defp encode_ast!({:text_suffix, s}), do: {:text_suffix, s}
  defp encode_ast!({:text_contains, s}), do: {:text_contains, s}

  defp encode_ast!({:num_cmp, op, bound}) do
    code =
      case op do
        :gt -> 0
        :gte -> 1
        :lt -> 2
        :lte -> 3
      end

    {:num_cmp, code, encode_num!(bound)}
  end

  defp encode_ast!({:num_range, mn, mx, inc_mn, inc_mx}) do
    {:num_range, encode_num!(mn), encode_num!(mx), bool_int(inc_mn), bool_int(inc_mx)}
  end

  defp encode_ast!({:num_integer}), do: {:num_integer}
  defp encode_ast!({:num_multiple_of, factor}), do: {:num_multiple_of, encode_num!(factor)}

  defp encode_ast!({:value_eq, expected, cost}) do
    if not nif_scalar?(expected), do: throw(:unsupported)
    {:value_eq, expected, cost_int(cost)}
  end

  defp encode_ast!({:value_neq, expected, cost}) do
    if not nif_scalar?(expected), do: throw(:unsupported)
    {:value_neq, expected, cost_int(cost)}
  end

  defp encode_ast!({:membership_in, values, cost, _fast_set}) do
    if not Enum.all?(values, &nif_scalar?/1), do: throw(:unsupported)
    {:membership_in, values, cost_int(cost)}
  end

  defp encode_ast!({:membership_not_in, values, cost, _fast_set}) do
    if not Enum.all?(values, &nif_scalar?/1), do: throw(:unsupported)
    {:membership_not_in, values, cost_int(cost)}
  end

  defp encode_ast!({:coll_count, ex, mn, mx}), do: {:coll_count, ex, mn, mx}

  defp encode_ast!({:coll_sum, path, _sk, ex, mn, mx}) do
    {:coll_sum, path, ex && encode_num!(ex), mn && encode_num!(mn), mx && encode_num!(mx)}
  end

  defp encode_ast!({:coll_unique_by, paths, _fk, cost}) do
    {:coll_unique_by, paths, cost_int(cost)}
  end

  defp encode_ast!({:compare_path, path, _sk, cmp}) do
    code =
      case cmp do
        :eq -> 0
        :neq -> 1
        :gt -> 2
        :gte -> 3
        :lt -> 4
        :lte -> 5
      end

    {:compare_path, path, code}
  end

  defp encode_ast!({:path_test, path, _sk, nested}) do
    {:path_test, path, encode_ast!(nested)}
  end

  defp encode_ast!({:all, kids}), do: {:all, Enum.map(kids, &encode_ast!/1)}
  defp encode_ast!({:any, kids}), do: {:any, Enum.map(kids, &encode_ast!/1)}
  defp encode_ast!({:not, kid}), do: {:not, encode_ast!(kid)}
  defp encode_ast!(_), do: throw(:unsupported)

  defp nif_scalar?(v) when is_binary(v) or is_boolean(v) or is_nil(v), do: true

  defp nif_scalar?(v) when is_integer(v),
    do: v >= -9_223_372_036_854_775_808 and v <= 9_223_372_036_854_775_807

  defp nif_scalar?(_), do: false

  defp build_batch_meta(bindings) do
    {count, cost_sum, limit?} =
      Enum.reduce(bindings, {0, 0, false}, fn cb, {c, s, lim} ->
        if lim or cb.test_cost == :limit_exceeded or cb.condition_cost == :limit_exceeded do
          {c + 1, s, true}
        else
          {c + 1, s + cb.test_cost + cb.condition_cost, false}
        end
      end)

    {count, cost_sum, limit?}
  end

  defp compile_preflight_meta(test) do
    {nodes, decs, pats, deep?} = preflight_stats(test)
    {nodes, decs, pats, deep?}
  end

  defp preflight_stats({:all, kids}), do: sum_preflight_stats(kids, {1, 0, 0, false})
  defp preflight_stats({:any, kids}), do: sum_preflight_stats(kids, {1, 0, 0, false})

  defp preflight_stats({:not, kid}) do
    {n, d, p, deep?} = preflight_stats(kid)
    {n + 1, d, p, deep?}
  end

  defp preflight_stats({:path_test, _, _, _}), do: {1, 0, 0, true}
  defp preflight_stats({:object_shape, _, _, _, _}), do: {1, 0, 0, true}
  defp preflight_stats({:coll_sum, _, _, _, _, _}), do: {1, 0, 0, true}
  defp preflight_stats({:compare_path, _, _, _}), do: {1, 0, 0, true}
  defp preflight_stats({:num_cmp, _, _}), do: {1, 1, 0, false}
  defp preflight_stats({:num_range, _, _, _, _}), do: {1, 1, 0, false}
  defp preflight_stats({:num_integer}), do: {1, 1, 0, false}
  defp preflight_stats({:num_multiple_of, _}), do: {1, 1, 0, false}
  defp preflight_stats({:type_is, :decimal}), do: {1, 1, 0, false}
  defp preflight_stats({:text_pattern, _, _}), do: {1, 0, 1, false}
  defp preflight_stats(_), do: {1, 0, 0, false}

  defp sum_preflight_stats([], acc), do: acc

  defp sum_preflight_stats([kid | rest], {n, d, p, deep?}) do
    {kn, kd, kp, kdeep?} = preflight_stats(kid)
    sum_preflight_stats(rest, {n + kn, d + kd, p + kp, deep? or kdeep?})
  end

  defp digit_count(0), do: 1
  defp digit_count(n) when n < 10, do: 1
  defp digit_count(n) when n < 100, do: 2
  defp digit_count(n) when n < 1_000, do: 3
  defp digit_count(n) when n < 10_000, do: 4
  defp digit_count(n) when n < 100_000, do: 5
  defp digit_count(n) when n < 1_000_000, do: 6
  defp digit_count(n), do: byte_size(Integer.to_string(n))

  defp primitive_scalar?(v)
       when is_binary(v) or is_integer(v) or is_boolean(v) or is_nil(v),
       do: true

  defp primitive_scalar?(_), do: false

  defp has_pattern?({:text_pattern, _, _}), do: true
  defp has_pattern?({:text_pattern_error, _}), do: true
  defp has_pattern?({:all, kids}), do: Enum.any?(kids, &has_pattern?/1)
  defp has_pattern?({:any, kids}), do: Enum.any?(kids, &has_pattern?/1)
  defp has_pattern?({:not, kid}), do: has_pattern?(kid)
  defp has_pattern?({:path_test, _, _, kid}), do: has_pattern?(kid)

  defp has_pattern?({:object_shape, _, props, _, _}),
    do: Enum.any?(props, fn {_, t} -> has_pattern?(t) end)

  defp has_pattern?(_), do: false

  defp measure_artifact_cost(value) do
    counter = Budget.new()
    Budget.artifact(value, counter)
    2_000_000 - :atomics.get(counter, 1)
  rescue
    Budget.Limit -> :limit_exceeded
  end

  defp measure_value_cost(value) do
    counter = Budget.new()
    Budget.value(value, counter)
    2_000_000 - :atomics.get(counter, 1)
  rescue
    Budget.Limit -> :limit_exceeded
  end
end
