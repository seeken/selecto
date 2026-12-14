defmodule Selecto.Rule.CompiledPlan do
  @moduledoc false

  alias Selecto.Rule.{Budget, Pattern}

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
    1_000_000_000_000_000_000
  }

  defstruct [:binding_count, :by_scope_op, :by_scope_first]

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

    by_scope_op =
      for scope <- @scopes,
          op <- @operations,
          matched = Enum.filter(sorted_bindings, &matches_scope_op?(&1, scope, op)),
          matched != [],
          into: %{} do
        norm_locs = build_norm_locs(matched)
        has_action_filter = scope == "action_input" and Enum.any?(matched, &(&1.action != nil))
        {{scope, op}, {matched, norm_locs, has_action_filter}}
      end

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
    cb.stage == scope and (cb.operations == [] or op in cb.operations)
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
      condition: compiled_cond,
      condition_cost: cond_cost,
      has_pattern?:
        has_pattern?(cdef.test) or (compiled_cond != nil and has_pattern?(compiled_cond)),
      default_msg: cdef.message_default,
      passed_outcome: base_outcome,
      na_outcome: %{base_outcome | disposition: :not_applicable},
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
      if Enum.all?(paths, &match?([_], &1)) do
        Enum.map(paths, fn [k] -> k end)
      else
        nil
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

    cond do
      exp == 0 and coef <= @max_small_int ->
        signed = if sign < 0, do: -coef, else: coef
        {:small_int, signed, d, str, size}

      exp < 0 and -exp <= 18 and coef <= @max_small_int ->
        scale = -exp
        signed = if sign < 0, do: -coef, else: coef
        {:small_dec, signed, scale, elem(@pow10, scale), d, str, size}

      true ->
        {:big_dec, d, str, size}
    end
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
