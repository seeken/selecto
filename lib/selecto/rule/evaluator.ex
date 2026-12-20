defmodule Selecto.Rule.Evaluator do
  @moduledoc """
  Pure evaluator for compiled Selecto data rules.

  Evaluation never performs IO. Transaction and evidence bindings are returned
  as obligations until a host supplies the corresponding authoritative stage.
  """

  alias Selecto.Rule.{Budget, CompiledPlan, Contract, FastEvaluator, Pattern, Result}

  @missing :__selecto_rule_missing__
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

  @spec evaluate(Contract.t(), atom() | String.t(), term(), keyword()) :: Result.t()
  def evaluate(contract, scope, values, opts \\ [])

  def evaluate(%Contract{bindings: bindings}, _scope, values, _opts)
      when map_size(bindings) == 0 do
    %Result{values: values, disposition: :passed, outcomes: [], obligations: []}
  end

  def evaluate(%Contract{bindings: bindings} = contract, scope, _values, opts)
      when map_size(bindings) > 1000 do
    binding =
      bindings
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
      |> Enum.find(&applies?(&1, to_string(scope), opts))

    outcomes =
      if binding,
        do: [
          outcome(binding, Map.fetch!(contract.definitions, binding.rule.id), evaluation_limit())
        ],
        else: []

    %Result{values: %{}, disposition: :error, outcomes: outcomes}
  end

  def evaluate(
        %Contract{bindings: bindings, compiled: %CompiledPlan{} = plan},
        scope,
        values,
        opts
      )
      when map_size(bindings) == plan.binding_count do
    FastEvaluator.evaluate(plan, scope, values, opts)
  end

  def evaluate(%Contract{} = contract, scope, values, opts) do
    scope = to_string(scope)

    opts =
      opts
      |> Keyword.put(:rule_budget, Budget.invocation())
      |> Keyword.put(:rule_original_values, values)
      |> Keyword.put(:portable_subject, true)

    bindings =
      contract.bindings
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(&applies?(&1, scope, opts))

    if bindings != [] do
      Budget.value(values, Keyword.fetch!(opts, :rule_budget))
    end

    errors =
      Map.new(bindings, fn binding ->
        definition = Map.fetch!(contract.definitions, binding.rule.id)
        result = preflight_binding(definition, binding, values, opts)
        {binding.id, result}
      end)

    if Enum.any?(errors, fn {_, r} -> match?({:error, %{code: :evaluation_limit}}, r) end),
      do: Budget.refuse()

    {values, normalization_errors} = normalize_locations(contract, bindings, values, opts)

    {outcomes, obligations} =
      Enum.reduce(bindings, {[], []}, fn binding, {outcomes, obligations} ->
        definition = Map.fetch!(contract.definitions, binding.rule.id)
        location = {binding.stage, binding.subject[:action], binding.subject.path}

        result =
          cond do
            errors[binding.id] != :ok ->
              errors[binding.id]

            unavailable?(binding, opts) ->
              :pending

            normalization_errors[location] ->
              normalization_errors[location]

            true ->
              value = fetch_path(values, binding.subject.path, opts)

              evaluation_opts =
                opts |> Keyword.put(:values, values) |> Keyword.put(:condition_values, values)

              evaluate_normalized_condition(binding, value, evaluation_opts, values, definition)
          end

        obligation = %{
          binding_id: binding.id,
          stage: binding.stage,
          rule: binding.rule,
          enforcement: binding.enforcement
        }

        {if(result == :pending,
           do: outcomes,
           else: outcomes ++ [outcome(binding, definition, result)]
         ), if(result == :pending, do: obligations ++ [obligation], else: obligations)}
      end)

    %Result{
      values: values,
      outcomes: outcomes,
      obligations: obligations,
      disposition: overall_disposition(outcomes, obligations)
    }
  rescue
    Budget.Limit ->
      binding =
        contract.bindings
        |> Enum.sort()
        |> Enum.map(&elem(&1, 1))
        |> Enum.find(&applies?(&1, to_string(scope), opts))

      outcomes =
        if binding,
          do: [
            outcome(
              binding,
              Map.fetch!(contract.definitions, binding.rule.id),
              evaluation_limit()
            )
          ],
          else: []

      %Result{disposition: :error, values: %{}, outcomes: outcomes}
  end

  @doc "Evaluates one compiled test against one value."
  @spec evaluate_test(map(), term(), keyword()) :: :passed | {:failed, map()} | {:error, map()}
  def evaluate_test(test, value, opts \\ []) when is_map(test) do
    opts =
      opts |> Keyword.put(:rule_budget, Budget.invocation()) |> Keyword.put_new(:values, value)

    opts = Keyword.put_new(opts, :condition_values, Keyword.fetch!(opts, :values))

    with :ok <- guarded_values(value, opts),
         :ok <- guarded_values(Keyword.get(opts, :values, %{}), opts),
         :ok <- guarded_values(Keyword.get(opts, :condition_values, %{}), opts) do
      Budget.artifact(test, Keyword.fetch!(opts, :rule_budget))
      preflight_test!(test, value, Keyword.fetch!(opts, :condition_values), opts)
      safe_evaluate(test, value, opts)
    end
  rescue
    Budget.Limit -> evaluation_limit()
  end

  @doc "Applies a compiled normalizer pipeline to one value."
  @spec normalize([map()], term()) :: {:ok, term()} | {:error, map()}
  def normalize(steps, value) when is_list(steps) do
    opts = [rule_budget: Budget.invocation()]
    with :ok <- guarded_values(value, opts), do: normalize_steps(steps, value, opts)
  end

  defp normalize_steps(steps, value, opts) do
    Budget.artifact(steps, Keyword.fetch!(opts, :rule_budget))

    Enum.reduce_while(steps, {:ok, value}, fn
      _step, {:ok, nil} ->
        {:halt, {:ok, nil}}

      step, {:ok, current} ->
        case safe_normalize_step(step, current, opts) do
          {:ok, normalized} -> {:cont, {:ok, normalized}}
          {:error, error} -> {:halt, {:error, error}}
        end
    end)
  rescue
    Budget.Limit -> evaluation_limit()
  end

  defp applies?(binding, scope, opts) do
    operation = opts |> Keyword.get(:operation) |> maybe_string()
    action = opts |> Keyword.get(:action) |> maybe_string()

    binding.stage == scope and
      (binding.operations == [] or operation in binding.operations) and
      (is_nil(binding.subject[:action]) or binding.subject.action == action)
  end

  defp unavailable?(binding, opts),
    do:
      binding.stage in ["transaction", "evidence"] and
        Keyword.get(opts, :authoritative_stage) != binding.stage

  defp preflight_binding(definition, binding, values, opts) do
    with :ok <- guarded_values(values, opts),
         :ok <- guarded_original_patterns(definition.test, binding, opts) do
      value = fetch_path(values, binding.subject.path, opts)
      opts = opts |> Keyword.put(:values, values) |> Keyword.put(:condition_values, values)

      preflight_test!(definition.test, value, values, opts)
      if binding.condition, do: preflight_test!(binding.condition, value, values, opts)
      :ok
    end
  rescue
    Budget.Limit -> evaluation_limit()
  end

  defp preflight_test!(%{"op" => op} = test, value, root, opts) do
    budget = Keyword.fetch!(opts, :rule_budget)
    Budget.spend(budget)
    if Keyword.get(opts, :portable_subject, false), do: preflight_consumed_text!(value, budget)

    cond do
      op in ["all", "any"] ->
        Enum.each(test["rules"], &preflight_test!(&1, value, root, opts))

      op == "not" ->
        preflight_test!(test["rule"], value, root, opts)

      op == "path.test" ->
        preflight_test!(test["test"], fetch_path(root, test["path"], opts), root, opts)

      op == "object.shape" and is_map(value) ->
        Enum.each(test["properties"], fn {key, child} ->
          preflight_test!(child, fetch_path(value, [key], opts), root, opts)
        end)

      op == "collection.sum" and is_list(value) ->
        Enum.each(value, fn row -> decimal(fetch_path(row, test["path"], opts), opts) end)

      op == "value.compare_path" ->
        related = fetch_path(root, test["path"], opts)

        if Keyword.get(opts, :portable_subject, false),
          do: preflight_consumed_text!(related, budget)

        if test["comparison"] in ["gt", "gte", "lt", "lte"] do
          # Standalone tests need the same admission before missing/type diagnostics.
          # Portable bindings already checked both consumed operands above.
          unless Keyword.get(opts, :portable_subject, false) do
            for operand <- [value, related], is_binary(operand) do
              Budget.pattern_text(operand, budget)
            end
          end

          if exact_numeric?(value) and exact_numeric?(related) do
            decimal(value, opts)
            decimal(related, opts)
          end
        end

      String.starts_with?(op, "number.") or (op == "type.is" and test["type"] == "decimal") ->
        decimal(value, opts)

      op == "text.pattern" and is_binary(value) ->
        Budget.pattern_text(value, Keyword.fetch!(opts, :rule_budget))

      true ->
        :ok
    end
  end

  # The subject envelope permits unrelated long text. Values consumed by a rule,
  # including deferred/advisory checks, retain the portable text ceiling.
  defp preflight_consumed_text!(value, budget) when is_binary(value),
    do: Budget.pattern_text(value, budget)

  defp preflight_consumed_text!(value, budget) when is_list(value),
    do: Enum.each(value, &preflight_consumed_text!(&1, budget))

  defp preflight_consumed_text!(value, budget) when is_map(value) and not is_struct(value),
    do:
      Enum.each(value, fn {key, child} ->
        preflight_consumed_text!(key, budget)
        preflight_consumed_text!(child, budget)
      end)

  defp preflight_consumed_text!(_value, _budget), do: :ok

  defp normalize_locations(contract, bindings, values, opts) do
    bindings
    |> Enum.group_by(fn b -> {b.stage, b.subject[:action], b.subject.path} end)
    |> Enum.sort()
    |> Enum.reduce({values, %{}}, fn {location, bs}, {values, errors} ->
      binding = Enum.find(bs, & &1.normalizer)

      if binding && not unavailable?(binding, opts) &&
           not Keyword.get(opts, :skip_normalization, false) do
        normalizer = Map.fetch!(contract.normalizers, binding.normalizer.id)

        try do
          value = fetch_path(values, binding.subject.path, opts)

          case apply_normalizer(normalizer, value, opts) do
            {:ok, normalized} ->
              {if(value == @missing,
                 do: values,
                 else: put_path(values, binding.subject.path, normalized, opts)
               ), errors}

            {:error, %{code: :evaluation_limit}} = error ->
              {values, Map.put(errors, location, error)}

            {:error, error} ->
              {values,
               Map.put(
                 errors,
                 location,
                 {:failed, %{code: :normalization_error, message: error.message}}
               )}
          end
        rescue
          Budget.Limit -> {values, Map.put(errors, location, evaluation_limit())}
        end
      else
        {values, errors}
      end
    end)
  end

  defp evaluate_condition(nil, _values, _opts), do: :passed

  defp evaluate_condition(condition, values, opts) do
    case safe_evaluate(condition, values, opts) do
      :passed -> :passed
      {:failed, _} -> :not_applicable
      {:error, error} -> {:error, error}
    end
  end

  defp apply_normalizer(nil, value, _opts), do: {:ok, value}
  defp apply_normalizer(_normalizer, @missing, _opts), do: {:ok, @missing}
  defp apply_normalizer(_normalizer, nil, _opts), do: {:ok, nil}

  defp apply_normalizer(normalizer, value, opts),
    do: normalize_steps(normalizer.steps, value, opts)

  defp guarded_original_patterns(test, binding, opts) do
    record = Keyword.fetch!(opts, :rule_original_values)
    original = fetch_path(record, binding.subject.path, opts)
    Budget.artifact(test, Keyword.fetch!(opts, :rule_budget))
    Budget.artifact(binding.condition, Keyword.fetch!(opts, :rule_budget))
    original_patterns(test, original, record, opts)
    original_patterns(binding.condition, original, record, opts)
    :ok
  end

  defp original_patterns(%{"op" => "text.pattern"}, value, _record, opts) when is_binary(value),
    do: Budget.pattern_text(value, Keyword.fetch!(opts, :rule_budget))

  defp original_patterns(%{"op" => op, "rules" => rules}, value, record, opts)
       when op in ["all", "any"],
       do: Enum.each(rules, &original_patterns(&1, value, record, opts))

  defp original_patterns(%{"op" => "not", "rule" => rule}, value, record, opts),
    do: original_patterns(rule, value, record, opts)

  defp original_patterns(
         %{"op" => "path.test", "path" => path, "test" => test},
         _value,
         record,
         opts
       ),
       do: original_patterns(test, fetch_path(record, path, opts), record, opts)

  defp original_patterns(
         %{"op" => "object.shape", "properties" => properties},
         value,
         record,
         opts
       ),
       do:
         Enum.each(properties, fn {key, test} ->
           original_patterns(test, fetch_path(value, [key], opts), record, opts)
         end)

  defp original_patterns(_test, _value, _record, _opts), do: :ok

  defp outcome(binding, definition, result) do
    {disposition, diagnostic} =
      case result do
        :passed -> {:passed, %{}}
        :not_applicable -> {:not_applicable, %{}}
        :pending -> {:pending, %{}}
        {:failed, details} -> {:failed, details}
        {:error, details} -> {:error, details}
      end

    %{
      binding_id: binding.id,
      rule_id: definition.id,
      rule_version: definition.version,
      path: binding.subject.path,
      enforcement: binding.enforcement,
      disposition: disposition,
      code: Map.get(diagnostic, :code),
      message:
        if(disposition in [:passed, :not_applicable],
          do: nil,
          else:
            if(disposition == :failed, do: definition.message[:default]) ||
              Map.get(@messages, Map.get(diagnostic, :code), Map.get(diagnostic, :message))
        ),
      message_key: definition.message[:key],
      details: %{}
    }
  end

  defp overall_disposition(outcomes, obligations) do
    blocking = Enum.filter(outcomes, &Result.blocking_outcome?/1)
    required_obligations = Enum.filter(obligations, &(&1.enforcement == "required"))

    cond do
      Enum.any?(blocking, &(&1.disposition == :error)) ->
        :error

      Enum.any?(blocking, &(&1.disposition == :failed)) ->
        :failed

      required_obligations != [] ->
        :pending

      obligations == [] and outcomes != [] and
          Enum.all?(outcomes, &(&1.disposition == :not_applicable)) ->
        :not_applicable

      true ->
        :passed
    end
  end

  defp evaluate_node(%{"op" => "presence.required"}, value, _opts) do
    if value == @missing, do: failed(:required, "value is required"), else: :passed
  end

  defp evaluate_node(%{"op" => "presence.non_null"}, value, _opts) do
    if value in [@missing, nil], do: failed(:null, "value must not be null"), else: :passed
  end

  defp evaluate_node(%{"op" => "presence.absent"}, value, _opts) do
    if value == @missing, do: :passed, else: failed(:forbidden, "value must be absent")
  end

  defp evaluate_node(%{"op" => op}, @missing, _opts)
       when op not in ["all", "any", "not", "path.test"],
       do: failed(:invalid_type, "value is missing")

  defp evaluate_node(%{"op" => "type.is", "type" => type}, value, opts) do
    valid =
      portable_type?(type, value, opts)

    if valid, do: :passed, else: failed(:invalid_type, "value has the wrong portable type")
  end

  defp evaluate_node(%{"op" => "text.nonblank"}, value, _opts) when is_binary(value) do
    if String.trim(value) == "", do: failed(:blank, "text must not be blank"), else: :passed
  end

  defp evaluate_node(%{"op" => "text.nonblank"}, _value, _opts),
    do: failed(:invalid_type, "value must be text")

  defp evaluate_node(%{"op" => "text.length"} = test, value, _opts) when is_binary(value) do
    check_bounds(
      count_unicode_scalars(value, 0),
      test,
      :invalid_text_length,
      "text length is outside its declared bounds"
    )
  end

  defp evaluate_node(%{"op" => "text.length"}, _value, _opts),
    do: failed(:invalid_type, "value must be text")

  defp evaluate_node(%{"op" => "text.pattern"} = test, value, opts) when is_binary(value) do
    case Pattern.compile(test["pattern"]) do
      {:ok, automaton} ->
        if Pattern.matches?(automaton, value, test["match"], Keyword.fetch!(opts, :rule_budget)),
          do: :passed,
          else: failed(:pattern_mismatch, "text does not match its declared pattern")

      {:error, :evaluation_limit} ->
        evaluation_limit()

      {:error, _reason} ->
        errored(:invalid_pattern, "compiled text pattern is invalid")
    end
  end

  defp evaluate_node(%{"op" => "text.pattern"}, _value, _opts),
    do: failed(:invalid_type, "value must be text")

  for {op, function} <- [
        {"text.prefix", :starts_with?},
        {"text.suffix", :ends_with?},
        {"text.contains", :contains?}
      ] do
    defp evaluate_node(%{"op" => unquote(op), "text" => expected}, value, _opts)
         when is_binary(value) do
      if apply(String, unquote(function), [value, expected]),
        do: :passed,
        else: failed(:text_mismatch, "text does not satisfy its declared content rule")
    end

    defp evaluate_node(%{"op" => unquote(op)}, _value, _opts),
      do: failed(:invalid_type, "value must be text")
  end

  for {op, comparison} <- [
        {"number.gt", :gt},
        {"number.gte", :gte},
        {"number.lt", :lt},
        {"number.lte", :lte}
      ] do
    defp evaluate_node(%{"op" => unquote(op), "bound" => bound}, value, opts) do
      case decimal(value, opts) do
        {:ok, number} ->
          valid = compare(number, bound.decimal, unquote(comparison), opts)

          if valid,
            do: :passed,
            else:
              failed(:numeric_bound, "number violates its declared bound",
                actual: display_number(number),
                bound: bound.value
              )

        :error ->
          failed(:invalid_type, "value must be an exact number")
      end
    end
  end

  defp evaluate_node(%{"op" => "number.range"} = test, value, opts) do
    case decimal(value, opts) do
      {:ok, number} ->
        minimum =
          if test["include_min"],
            do: compare(number, test["min"].decimal, :gte, opts),
            else: compare(number, test["min"].decimal, :gt, opts)

        maximum =
          if test["include_max"],
            do: compare(number, test["max"].decimal, :lte, opts),
            else: compare(number, test["max"].decimal, :lt, opts)

        if minimum and maximum,
          do: :passed,
          else: failed(:numeric_range, "number is outside its declared range")

      :error ->
        failed(:invalid_type, "value must be an exact number")
    end
  end

  defp evaluate_node(%{"op" => "number.integer"}, value, opts) do
    case decimal(value, opts) do
      {:ok, number} ->
        Budget.spend(
          Keyword.fetch!(opts, :rule_budget),
          Budget.number(number, Keyword.fetch!(opts, :rule_budget))
        )

        if Decimal.integer?(number),
          do: :passed,
          else: failed(:not_integer, "number must be an integer")

      :error ->
        failed(:invalid_type, "value must be an exact number")
    end
  end

  defp evaluate_node(%{"op" => "number.multiple_of", "factor" => factor}, value, opts) do
    case decimal(value, opts) do
      {:ok, number} ->
        Budget.arithmetic(number, factor.decimal, Keyword.fetch!(opts, :rule_budget), :remainder)

        remainder = Budget.exact(fn -> Decimal.rem(number, factor.decimal) end)

        if Decimal.equal?(remainder, Decimal.new(0)),
          do: :passed,
          else: failed(:not_multiple, "number is not a declared multiple")

      :error ->
        failed(:invalid_type, "value must be an exact number")
    end
  end

  defp evaluate_node(%{"op" => "membership.in", "values" => allowed}, value, opts) do
    Budget.value(allowed, Keyword.fetch!(opts, :rule_budget))

    if Enum.any?(allowed, &equal?(value, &1, opts)),
      do: :passed,
      else: failed(:not_included, "value is not in the declared set")
  end

  defp evaluate_node(%{"op" => "membership.not_in", "values" => denied}, value, opts) do
    Budget.value(denied, Keyword.fetch!(opts, :rule_budget))

    if Enum.any?(denied, &equal?(value, &1, opts)),
      do: failed(:excluded, "value is in the excluded set"),
      else: :passed
  end

  defp evaluate_node(%{"op" => "collection.count"} = test, value, _opts) when is_list(value),
    do:
      check_bounds(
        length(value),
        test,
        :invalid_collection_count,
        "collection count is outside its declared bounds"
      )

  defp evaluate_node(%{"op" => "collection.count"}, _value, _opts),
    do: failed(:invalid_type, "value must be a collection")

  defp evaluate_node(%{"op" => "collection.sum", "path" => path} = test, value, opts)
       when is_list(value) do
    case collection_sum(value, path, opts) do
      {:ok, total} ->
        case check_numeric_bounds(total, test, opts) do
          :ok ->
            :passed

          {:error, direction} ->
            failed(:invalid_collection_sum, "collection sum is outside its declared bounds",
              actual: display_number(total),
              direction: direction,
              min: test["min"] && test["min"].value,
              max: test["max"] && test["max"].value,
              exact: test["exact"] && test["exact"].value
            )
        end

      {:error, :missing} ->
        failed(:missing_sum_field, "collection sum field is missing")

      {:error, :invalid} ->
        failed(:invalid_sum_value, "collection sum values must be exact numbers")
    end
  end

  defp evaluate_node(%{"op" => "collection.sum"}, _value, _opts),
    do: failed(:invalid_type, "value must be a collection")

  defp evaluate_node(%{"op" => "collection.unique_by", "paths" => paths}, value, opts)
       when is_list(value) do
    if Enum.any?(value, &(not is_map(&1) or is_struct(&1))) do
      failed(:invalid_collection_item, "collection item must be an object")
    else
      Budget.value(paths, Keyword.fetch!(opts, :rule_budget))
      keys = Enum.map(value, fn item -> Enum.map(paths, &fetch_path(item, &1, opts)) end)
      Budget.value(keys, Keyword.fetch!(opts, :rule_budget))

      if Enum.any?(keys, fn key -> Enum.any?(key, &(&1 == @missing)) end) do
        failed(:missing_unique_field, "collection uniqueness fields are missing")
      else
        if unique_json_keys?(keys, MapSet.new()),
          do: :passed,
          else: failed(:duplicate_collection_value, "collection contains duplicate values")
      end
    end
  end

  defp evaluate_node(%{"op" => "collection.unique_by"}, _value, _opts),
    do: failed(:invalid_type, "value must be a collection")

  defp evaluate_node(%{"op" => "object.shape"} = test, value, opts) when is_map(value) do
    keys = Map.keys(value) |> Enum.map(&to_string/1)
    required = test["required"]
    properties = test["properties"]

    cond do
      Enum.any?(required, &(&1 not in keys)) ->
        failed(:missing_object_key, "object is missing a required key")

      not test["additional"] and Enum.any?(keys, &(not Map.has_key?(properties, &1))) ->
        failed(:unknown_object_key, "object contains an undeclared key")

      true ->
        evaluate_object_properties(properties, value, opts)
    end
  end

  defp evaluate_node(%{"op" => "object.shape"}, _value, _opts),
    do: failed(:invalid_type, "value must be an object")

  defp evaluate_node(%{"op" => "path.test", "path" => path, "test" => nested_test}, value, opts) do
    do_evaluate(
      nested_test,
      fetch_path(
        Keyword.get(opts, :condition_values, Keyword.get(opts, :values, value)),
        path,
        opts
      ),
      opts
    )
  end

  defp evaluate_node(%{"op" => "value.eq", "value" => expected}, value, opts),
    do:
      if(equal?(value, expected, opts),
        do: :passed,
        else: failed(:not_equal, "value does not equal its declared value")
      )

  defp evaluate_node(%{"op" => "value.neq", "value" => expected}, value, opts),
    do:
      if(equal?(value, expected, opts),
        do: failed(:equal_to_excluded, "value equals its excluded value"),
        else: :passed
      )

  defp evaluate_node(
         %{"op" => "value.compare_path", "comparison" => comparison, "path" => path},
         value,
         opts
       ) do
    related = fetch_path(Keyword.get(opts, :values, %{}), path, opts)

    case compare_related(value, related, comparison, opts) do
      :passed -> :passed
      {:failed, _details} = failed -> failed
    end
  end

  for {op, kind} <- [
        {"temporal.date", :date},
        {"temporal.time", :time},
        {"temporal.instant", :instant}
      ] do
    defp evaluate_node(%{"op" => unquote(op)}, value, _opts) do
      case temporal(value, unquote(kind)) do
        {:ok, _value} -> :passed
        :error -> failed(:invalid_temporal_value, "value is not a valid #{unquote(kind)}")
      end
    end
  end

  defp evaluate_node(
         %{
           "op" => "temporal.compare_path",
           "kind" => kind,
           "comparison" => comparison,
           "path" => path
         },
         value,
         opts
       ) do
    related = fetch_path(Keyword.get(opts, :values, %{}), path, opts)

    with {:ok, value} <- temporal(value, temporal_kind(kind)),
         {:ok, related} <- temporal(related, temporal_kind(kind)) do
      temporal_comparison(value, related, comparison)
    else
      :error ->
        failed(:invalid_temporal_value, "temporal comparison requires matching valid values")
    end
  end

  defp evaluate_node(%{"op" => "all", "rules" => rules}, value, opts) do
    results = Enum.map(rules, &do_evaluate(&1, value, opts))

    cond do
      Enum.any?(results, &match?({:error, _}, &1)) ->
        Enum.find(results, &match?({:error, _}, &1))

      Enum.any?(results, &match?({:failed, _}, &1)) ->
        Enum.find(results, &match?({:failed, _}, &1))

      true ->
        :passed
    end
  end

  defp evaluate_node(%{"op" => "any", "rules" => rules}, value, opts) do
    results = Enum.map(rules, &do_evaluate(&1, value, opts))

    cond do
      Enum.any?(results, &match?({:error, _}, &1)) -> Enum.find(results, &match?({:error, _}, &1))
      Enum.any?(results, &(&1 == :passed)) -> :passed
      true -> failed(:no_rule_matched, "no rule matched")
    end
  end

  defp evaluate_node(%{"op" => "not", "rule" => rule}, value, opts) do
    case do_evaluate(rule, value, opts) do
      :passed -> failed(:negated_rule_matched, "negated rule matched")
      {:failed, _details} -> :passed
      {:error, _details} = error -> error
    end
  end

  defp evaluate_node(_test, _value, _opts),
    do: errored(:unsupported_rule, "compiled rule is unsupported")

  defp do_evaluate(test, value, opts) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget))
    evaluate_node(test, value, opts)
  end

  defp safe_evaluate(test, value, opts) do
    Budget.artifact(test, Keyword.fetch!(opts, :rule_budget))
    do_evaluate(test, value, opts)
  rescue
    Budget.Limit ->
      evaluation_limit()

    error ->
      errored(:rule_evaluation_error, "rule evaluation failed safely",
        exception: Exception.message(error)
      )
  end

  defp evaluate_object_properties(properties, value, opts) do
    properties
    |> Enum.sort_by(fn {key, _test} -> key end)
    |> Enum.reduce_while(:passed, fn {key, property_test}, :passed ->
      case fetch_path(value, [key], opts) do
        @missing ->
          {:cont, :passed}

        property_value ->
          evaluate_property(property_test, property_value, opts, key)
      end
    end)
  end

  defp safe_normalize_step(step, value, opts) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget))

    with {:ok, normalized} <- normalize_step(step, value),
         :ok <- guarded_values(normalized, opts),
         do: {:ok, normalized}
  rescue
    Budget.Limit ->
      evaluation_limit()

    error ->
      {:error,
       %{
         code: :normalizer_error,
         message: "normalizer failed safely",
         exception: Exception.message(error)
       }}
  end

  defp normalize_step(%{"op" => "text.trim"}, value) when is_binary(value),
    do: {:ok, ascii_trim(value)}

  defp normalize_step(%{"op" => "text.uppercase"}, value) when is_binary(value),
    do: ascii_case(value, :upcase)

  defp normalize_step(%{"op" => "text.lowercase"}, value) when is_binary(value),
    do: ascii_case(value, :downcase)

  defp normalize_step(%{"op" => "text.nfc"}, value) when is_binary(value),
    do: {:ok, :unicode.characters_to_nfc_binary(value)}

  defp normalize_step(%{"op" => "text.line_endings"}, value) when is_binary(value) do
    if :binary.match(value, "\r") == :nomatch,
      do: {:ok, value},
      else: {:ok, value |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")}
  end

  defp normalize_step(%{"op" => "text.empty_to_null"}, ""), do: {:ok, nil}

  defp normalize_step(%{"op" => "text.empty_to_null"}, value) when is_binary(value),
    do: {:ok, value}

  defp normalize_step(_step, _value),
    do: {:error, %{code: :normalizer_type, message: "text normalizer requires text"}}

  defp ascii_trim(bin) do
    sz = byte_size(bin)
    left = trim_left_idx(bin, 0, sz)

    if left == sz do
      ""
    else
      right = trim_right_idx(bin, sz - 1, left)
      if left == 0 and right == sz - 1, do: bin, else: :binary.part(bin, left, right - left + 1)
    end
  end

  defp trim_left_idx(_bin, idx, sz) when idx >= sz, do: sz

  defp trim_left_idx(bin, idx, sz) do
    b = :binary.at(bin, idx)
    if b == ?\s or (b >= ?\t and b <= ?\r), do: trim_left_idx(bin, idx + 1, sz), else: idx
  end

  defp trim_right_idx(_bin, idx, left) when idx <= left, do: left

  defp trim_right_idx(bin, idx, left) do
    b = :binary.at(bin, idx)
    if b == ?\s or (b >= ?\t and b <= ?\r), do: trim_right_idx(bin, idx - 1, left), else: idx
  end

  defp ascii_case(value, :upcase), do: ascii_upcase(value, <<>>)
  defp ascii_case(value, :downcase), do: ascii_downcase(value, <<>>)

  defp ascii_upcase(<<>>, acc), do: {:ok, acc}

  defp ascii_upcase(<<b, rest::binary>>, acc) when b >= ?a and b <= ?z,
    do: ascii_upcase(rest, <<acc::binary, b - 32>>)

  defp ascii_upcase(<<b, rest::binary>>, acc) when b < 128,
    do: ascii_upcase(rest, <<acc::binary, b>>)

  defp ascii_upcase(_, _acc),
    do: {:error, %{code: :normalizer_profile, message: "ascii_v1 normalizer requires ASCII text"}}

  defp ascii_downcase(<<>>, acc), do: {:ok, acc}

  defp ascii_downcase(<<b, rest::binary>>, acc) when b >= ?A and b <= ?Z,
    do: ascii_downcase(rest, <<acc::binary, b + 32>>)

  defp ascii_downcase(<<b, rest::binary>>, acc) when b < 128,
    do: ascii_downcase(rest, <<acc::binary, b>>)

  defp ascii_downcase(_, _acc),
    do: {:error, %{code: :normalizer_profile, message: "ascii_v1 normalizer requires ASCII text"}}

  defp check_bounds(actual, test, code, message) do
    valid =
      if is_integer(test["exact"]) do
        actual == test["exact"]
      else
        (is_nil(test["min"]) or actual >= test["min"]) and
          (is_nil(test["max"]) or actual <= test["max"])
      end

    if valid,
      do: :passed,
      else:
        failed(code, message,
          actual: actual,
          min: test["min"],
          max: test["max"],
          exact: test["exact"]
        )
  end

  defp collection_sum(values, path, opts) do
    Enum.reduce_while(values, {:ok, Decimal.new(0)}, fn value, {:ok, total} ->
      case fetch_path(value, path, opts) do
        @missing ->
          {:halt, {:error, :missing}}

        item ->
          add_collection_item(item, total, opts)
      end
    end)
  end

  defp check_numeric_bounds(total, test, opts) do
    cond do
      exact = test["exact"] ->
        if compare(total, exact.decimal, :eq, opts), do: :ok, else: {:error, :exact}

      minimum = test["min"] ->
        if compare(total, minimum.decimal, :gte, opts),
          do: check_numeric_maximum(total, test["max"], opts),
          else: {:error, :minimum}

      true ->
        check_numeric_maximum(total, test["max"], opts)
    end
  end

  defp check_numeric_maximum(_total, nil, _opts), do: :ok

  defp check_numeric_maximum(total, maximum, opts) do
    if compare(total, maximum.decimal, :lte, opts),
      do: :ok,
      else: {:error, :maximum}
  end

  defp compare(left, right, kind, opts) do
    Budget.arithmetic(left, right, Keyword.fetch!(opts, :rule_budget), :compare)
    comparison = Decimal.compare(left, right)

    case kind do
      :gt -> comparison == :gt
      :gte -> comparison in [:gt, :eq]
      :lt -> comparison == :lt
      :lte -> comparison in [:lt, :eq]
      :eq -> comparison == :eq
    end
  end

  defp compare_related(_value, @missing, _comparison, _opts),
    do: failed(:missing_related_value, "related comparison value is missing")

  defp compare_related(left, right, comparison, opts) when comparison in ["eq", "neq"] do
    same? = equal?(left, right, opts)
    valid = if comparison == "eq", do: same?, else: not same?

    if valid,
      do: :passed,
      else: failed(:related_value_comparison, "value violates its related-field comparison")
  end

  defp compare_related(left, right, comparison, opts) do
    cond do
      exact_numeric?(left) and exact_numeric?(right) ->
        {:ok, a} = decimal(left, opts)
        {:ok, b} = decimal(right, opts)
        valid = compare(a, b, String.to_existing_atom(comparison), opts)

        if valid,
          do: :passed,
          else: failed(:related_value_comparison, "value violates its related-field comparison")

      is_binary(left) and is_binary(right) ->
        Budget.pattern_text(left, Keyword.fetch!(opts, :rule_budget))
        Budget.pattern_text(right, Keyword.fetch!(opts, :rule_budget))

        valid =
          case comparison do
            "gt" -> left > right
            "gte" -> left >= right
            "lt" -> left < right
            "lte" -> left <= right
          end

        if valid,
          do: :passed,
          else: failed(:related_value_comparison, "value violates its related-field comparison")

      true ->
        failed(:invalid_related_value_type, "related comparison requires exact numbers or text")
    end
  end

  defp exact_numeric?(v) when is_integer(v), do: true
  defp exact_numeric?(%Decimal{}), do: true

  defp exact_numeric?(v) when is_binary(v),
    do: Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/, v)

  defp exact_numeric?(_), do: false

  defp temporal_kind("date"), do: :date
  defp temporal_kind("time"), do: :time
  defp temporal_kind("instant"), do: :instant

  defp temporal(%Date{} = value, :date), do: {:ok, value}

  defp temporal(value, :date) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> :error
    end
  end

  defp temporal(%Time{} = value, :time), do: {:ok, value}

  defp temporal(value, :time) when is_binary(value) do
    case Time.from_iso8601(value) do
      {:ok, time} -> {:ok, time}
      _ -> :error
    end
  end

  defp temporal(%DateTime{} = value, :instant), do: {:ok, value}

  defp temporal(value, :instant) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> :error
    end
  end

  defp temporal(_value, _kind), do: :error

  defp temporal_comparison(left, right, comparison) do
    compared = compare_temporal(left, right)

    valid =
      case comparison do
        "gt" -> compared == :gt
        "gte" -> compared in [:gt, :eq]
        "lt" -> compared == :lt
        "lte" -> compared in [:lt, :eq]
        "eq" -> compared == :eq
        "neq" -> compared != :eq
      end

    if valid,
      do: :passed,
      else: failed(:temporal_comparison, "value violates its temporal comparison")
  end

  defp compare_temporal(%Date{} = left, %Date{} = right), do: Date.compare(left, right)
  defp compare_temporal(%Time{} = left, %Time{} = right), do: Time.compare(left, right)

  defp compare_temporal(%DateTime{} = left, %DateTime{} = right),
    do: DateTime.compare(left, right)

  defp decimal(value, opts) when is_integer(value) do
    Budget.value(value, Keyword.fetch!(opts, :rule_budget))
    {:ok, Decimal.new(value)}
  end

  defp decimal(%Decimal{} = value, opts) do
    Budget.number(value, Keyword.fetch!(opts, :rule_budget))
    {:ok, value}
  end

  defp decimal(value, opts) when is_binary(value) do
    Budget.pattern_text(value, Keyword.fetch!(opts, :rule_budget))

    if Keyword.get(opts, :portable_subject, false) and exact_numeric?(value) and
         byte_size(String.replace(value, ["-", "."], "")) > 1024,
       do: Budget.refuse()

    if Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/, value) do
      case Budget.parse_number(value) do
        {:ok, decimal} ->
          Budget.number(decimal, Keyword.fetch!(opts, :rule_budget))
          {:ok, decimal}

        :error ->
          :error
      end
    else
      :error
    end
  end

  defp decimal(_value, _opts), do: :error

  defp equal?(left, right, opts) do
    Budget.value(left, Keyword.fetch!(opts, :rule_budget))
    Budget.value(right, Keyword.fetch!(opts, :rule_budget))
    json_equal?(left, right)
  end

  defp count_unicode_scalars(<<>>, n), do: n

  defp count_unicode_scalars(<<b, rest::binary>>, n) when b < 128,
    do: count_unicode_scalars(rest, n + 1)

  defp count_unicode_scalars(<<_::utf8, rest::binary>>, n), do: count_unicode_scalars(rest, n + 1)

  defp unique_json_keys?([], _seen), do: true

  defp unique_json_keys?([key | rest], seen) do
    k = json_key(key)
    if MapSet.member?(seen, k), do: false, else: unique_json_keys?(rest, MapSet.put(seen, k))
  end

  # The budget admits no number that has no key.
  defp json_key(%Decimal{} = v) do
    {:ok, key} = Selecto.DecimalText.key(v)
    {:decimal, key}
  end

  defp json_key(v) when is_map(v) and not is_struct(v),
    do: Map.new(v, fn {k, v} -> {to_string(k), json_key(v)} end)

  defp json_key(v) when is_list(v), do: Enum.map(v, &json_key/1)
  defp json_key(v), do: v

  defp json_equal?(a, b) when is_map(a) and is_map(b) and not is_struct(a) and not is_struct(b) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)
    b = Map.new(b, fn {k, v} -> {to_string(k), v} end)

    map_size(a) == map_size(b) and
      Enum.all?(a, fn {k, v} -> Map.has_key?(b, k) and json_equal?(v, b[k]) end)
  end

  defp json_equal?([a | as], [b | bs]), do: json_equal?(a, b) and json_equal?(as, bs)
  defp json_equal?(a, b), do: a === b

  defp fetch_path(value, [], _opts), do: value

  defp fetch_path(map, [segment | rest], opts) when is_map(map) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget), map_size(map) + 1)

    case Map.fetch(map, segment) do
      {:ok, value} ->
        fetch_path(value, rest, opts)

      :error ->
        try do
          atom = String.to_existing_atom(segment)

          case Map.fetch(map, atom) do
            {:ok, value} -> fetch_path(value, rest, opts)
            :error -> @missing
          end
        rescue
          ArgumentError -> @missing
        end
    end
  end

  defp fetch_path(_value, _path, opts) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget))
    @missing
  end

  defp put_path(map, [segment], value, opts) when is_map(map) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget), map_size(map) + 1)

    if Map.has_key?(map, segment) do
      Map.put(map, segment, value)
    else
      try do
        atom = String.to_existing_atom(segment)

        if Map.has_key?(map, atom),
          do: Map.put(map, atom, value),
          else: Map.put(map, segment, value)
      rescue
        ArgumentError -> Map.put(map, segment, value)
      end
    end
  end

  defp put_path(map, [segment | rest], value, opts) when is_map(map) do
    Budget.spend(Keyword.fetch!(opts, :rule_budget), map_size(map) + 1)

    key =
      if Map.has_key?(map, segment) do
        segment
      else
        try do
          atom = String.to_existing_atom(segment)
          if Map.has_key?(map, atom), do: atom, else: segment
        rescue
          ArgumentError -> segment
        end
      end

    child = Map.get(map, key, %{})
    Map.put(map, key, put_path(child, rest, value, opts))
  end

  defp put_path(value, _path, _replacement, _opts), do: value

  defp guarded_values(values, opts) do
    Budget.value(values, Keyword.fetch!(opts, :rule_budget))
    :ok
  rescue
    Budget.Limit -> evaluation_limit()
  end

  defp evaluation_limit,
    do: errored(:evaluation_limit, "portable rule evaluation limit exceeded")

  defp failed(code, message, attrs \\ []),
    do: {:failed, attrs |> Map.new() |> Map.merge(%{code: code, message: message})}

  defp errored(code, message, attrs \\ []),
    do: {:error, attrs |> Map.new() |> Map.merge(%{code: code, message: message})}

  defp display_number(number), do: Decimal.to_string(number, :normal)
  defp maybe_string(nil), do: nil
  defp maybe_string(value), do: to_string(value)

  defp evaluate_normalized_condition(binding, normalized, evaluation_opts, updated, definition) do
    case evaluate_condition(
           binding.condition,
           normalized,
           Keyword.put(evaluation_opts, :condition_values, updated)
         ) do
      :passed -> safe_evaluate(definition.test, normalized, evaluation_opts)
      :not_applicable -> :not_applicable
      {:error, error} -> {:error, error}
    end
  end

  defp portable_type?(type, value, opts) do
    case type do
      type when type in ["text", "string"] -> is_binary(value)
      "integer" -> is_integer(value)
      "decimal" -> match?({:ok, _}, decimal(value, opts))
      "boolean" -> is_boolean(value)
      "collection" -> is_list(value)
      "object" -> is_map(value) and not is_struct(value)
    end
  end

  defp evaluate_property(property_test, property_value, opts, key) do
    case do_evaluate(property_test, property_value, opts) do
      :passed -> {:cont, :passed}
      {:failed, details} -> {:halt, {:failed, Map.put(details, :object_key, key)}}
      {:error, details} -> {:halt, {:error, Map.put(details, :object_key, key)}}
    end
  end

  defp add_collection_item(item, total, opts) do
    case decimal(item, opts) do
      {:ok, number} ->
        Budget.arithmetic(total, number, Keyword.fetch!(opts, :rule_budget), :add)

        sum = Budget.exact(fn -> Decimal.add(total, number) end)

        Budget.number(sum, Keyword.fetch!(opts, :rule_budget))
        {:cont, {:ok, sum}}

      :error ->
        {:halt, {:error, :invalid}}
    end
  end
end
