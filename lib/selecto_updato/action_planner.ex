defmodule SelectoUpdato.ActionPlanner do
  @moduledoc """
  Builds non-executing Updato action plans from Selecto domain action metadata.

  The planner is intentionally conservative. Direct writes must name the
  shared `updato` executor and pass the write contract. Event-sourced commands
  must name the `event_stream` executor and preserve their aggregate, stream,
  expected-version, and possible-event contract without producing a SQL
  operation builder.
  """

  alias Selecto.Document.ObjectId
  alias Selecto.Domain
  alias Selecto.Domain.ActionPreconditions
  alias Selecto.Domain.WriteContract.Cache, as: ContractCache
  alias Selecto.Rule.Contract, as: RuleContract

  alias SelectoUpdato.{
    ActionCondition,
    ActionInputCoercion,
    CollectionPatch,
    Limits,
    RuleValidation
  }

  alias SelectoUpdato.{ActionPlan, ActionTemplate, DomainContract, Operation, PlannedOperation}
  alias SelectoUpdato.QueryEnforcement.Scalar

  import SelectoUpdato.ActionPlanner.Support

  @type result :: {:ok, ActionPlan.t()} | {:error, map()}

  @supported_operations ~w(insert update upsert delete)
  @supported_executors ~w(updato event_stream)
  @int64_min -9_223_372_036_854_775_808
  @int64_max 9_223_372_036_854_775_807
  @int64_digits 19
  # A float-form number (a native float or a Decimal) is an integer key only
  # within +/-(2^53 - 1): beyond it a float-based JSON reader may already have
  # rounded the submitted number to a neighbouring row id.
  @float_safe_max 9_007_199_254_740_991
  @float_safe_digits 16

  @doc """
  Plans a domain action without executing it.

  The input may be either a Selecto domain map or an existing Updato domain
  contract. Every successful plan includes an opaque
  `%SelectoUpdato.PlannedOperation{}` handle. For a full domain, authorization
  materializes the validated write operation inside the trusted adapter
  callback. Contract-only plans preserve a `nil` materialized operation while
  still requiring registered immutable provenance.
  """
  @spec plan(map(), map(), keyword()) :: result()
  def plan(input, intent, opts \\ [])

  def plan(input, intent, opts) when is_map(intent) do
    Selecto.Rule.Budget.with_scope(fn -> plan_scoped(input, intent, opts) end)
  end

  def plan(_input, _intent, _opts) do
    {:error,
     error(
       :invalid_action_intent,
       [:intent],
       "Action planning requires an intent map with an action id."
     )}
  end

  defp plan_scoped(input, intent, opts) do
    with {:ok, contract, diagnostics, compiled_rules} <- contract_and_rules(input),
         :ok <- supported_action(contract, intent),
         {:ok, action} <- validate_and_fetch_action(contract, intent, opts),
         :ok <- known_members(action, intent, primary_key(contract)),
         {:ok, runtime} <- action_runtime(contract, action, intent, compiled_rules) do
      plan_runtime(input, contract, action, runtime, intent, diagnostics, opts)
    end
  end

  defp plan_runtime(input, contract, action, runtime, intent, diagnostics, opts) do
    with :ok <- readonly_source(contract, action, runtime) do
      plan_executor(input, contract, action, runtime, intent, diagnostics, opts)
    end
  end

  # Every action of a read-only source is refused when it is planned, so no
  # host execution adapter is ever called for it.
  defp readonly_source(contract, action, runtime) do
    source = map_get(contract, :source)

    if SelectoUpdato.ReadOnlySource.readonly?(source) do
      with :ok <- operation_answer(contract, Map.fetch!(runtime, :execution)) do
        readonly_error(source, action, runtime)
      end
    else
      :ok
    end
  end

  # An updato action whose operation the contract does not enable keeps the
  # planner's own answer, as a write keeps its not-enabled answer.
  defp operation_answer(contract, execution) do
    if execution_kind(execution) == "updato" do
      with {:ok, operation_id} <- execution_operation(execution),
           {:ok, _spec} <- operation_spec(contract, operation_id),
           do: :ok
    else
      :ok
    end
  end

  defp readonly_error(source, action, runtime) do
    relation = SelectoUpdato.ReadOnlySource.relation(source)
    operation = map_get(Map.fetch!(runtime, :execution), :operation)

    {:error,
     error(
       :write_operation_not_enabled,
       [:source, :readonly],
       "the #{relation} source is read-only",
       details: %{
         relation: relation,
         operation: operation || :action,
         action: id(map_get(action, :id)),
         readonly: true
       }
     )}
  end

  defp plan_executor(input, contract, action, runtime, intent, diagnostics, opts) do
    case execution_kind(Map.fetch!(runtime, :execution)) do
      "updato" ->
        plan_updato_action(input, contract, action, runtime, intent, diagnostics, opts)

      "event_stream" ->
        plan_event_stream_action(contract, action, runtime, intent, diagnostics, opts)

      other ->
        {:error,
         error(
           :unsupported_action_executor,
           [:actions, id(map_get(action, :id)), :execution, :kind],
           "Action #{inspect(id(map_get(action, :id)))} uses unsupported executor #{inspect(other)}."
         )}
    end
  end

  defp plan_updato_action(input, contract, action, runtime, intent, diagnostics, opts) do
    execution = Map.fetch!(runtime, :execution)

    with {:ok, operation_id} <- execution_operation(execution),
         {:ok, operation_spec} <- operation_spec(contract, operation_id),
         {:ok, revision} <- intent_revision(intent),
         {:ok, changes} <-
           execution_changes(
             without_unsent(execution, action, runtime),
             operation_id,
             Map.fetch!(runtime, :inputs),
             trusted_context(opts)
           ),
         :ok <- something_to_set(operation_id, changes, execution, runtime),
         {:ok, preconditions} <- action_preconditions(contract, action, changes),
         {:ok, conditions} <- action_conditions(action, preconditions, trusted_context(opts)),
         :ok <- validate_precondition_fields(contract, preconditions),
         :ok <- validate_precondition_operation(operation_id, preconditions),
         {:ok, collection_operations} <-
           CollectionPatch.operations(contract, Map.fetch!(runtime, :collection_patches)),
         {:ok, intent, target_filters} <- action_filters(contract, intent),
         filters <- target_filters ++ precondition_filters(preconditions),
         :ok <- validate_target_cardinality(action, intent),
         expected_cardinality <- target_cardinality(contract, intent),
         :ok <- enforce_required_filter(operation_spec, filters),
         {:ok, scope} <-
           action_scope(contract, action, operation_id, operation_spec, intent, filters),
         # The preconditions are the domain's: they do not stand for a target.
         :ok <- enforce_required_filter(operation_spec, target_filters),
         returning <- action_returning(execution, operation_spec),
         operation_intent <-
           operation_intent(
             action,
             intent,
             operation_id,
             scope,
             changes,
             filters,
             returning,
             runtime,
             preconditions,
             collection_operations,
             revision
           ),
         :ok <- validate_operation_intent(contract, operation_intent, opts),
         {:ok, operation_builder} <-
           operation_builder(
             input,
             action,
             operation_id,
             changes,
             {filters, conditions, revision},
             returning,
             expected_cardinality,
             execution,
             opts
           ) do
      plan = %ActionPlan{
        action: id(map_get(action, :id)),
        type: map_get(action, :type),
        label: map_get(action, :label),
        description: map_get(action, :description),
        capability: map_get(action, :capability),
        icon: map_get(action, :icon),
        confirmation: map_get(action, :confirmation),
        audit: map_get(action, :audit),
        presentation: map_get(action, :presentation),
        operation: operation_id,
        scope: scope,
        operation_intent: operation_intent,
        operation_builder: operation_builder,
        transition: map_get(action, :transition),
        preconditions: preconditions,
        execution: execution,
        inputs: Map.fetch!(runtime, :inputs),
        variant: Map.get(runtime, :variant),
        execution_case: Map.get(runtime, :execution_case),
        collection_patches: Map.fetch!(runtime, :collection_patches),
        collection_operations: collection_operations,
        target: map_get(intent, :target),
        filters: filters,
        changes: changes,
        returning: returning,
        expected_cardinality: expected_cardinality,
        diagnostics: diagnostics_summary(diagnostics)
      }

      with {:ok, plan} <- SelectoUpdato.DocumentAction.attach(plan) do
        seal_planned_action(plan, opts)
      end
    end
  end

  defp plan_event_stream_action(contract, action, runtime, intent, diagnostics, opts) do
    execution = Map.fetch!(runtime, :execution)

    with {:ok, []} <- declared_action_preconditions(action),
         {:revision, {:ok, nil}} <- {:revision, intent_revision(intent)},
         {:ok, target} <- event_stream_target(contract, action, intent) do
      plan = %ActionPlan{
        action: id(map_get(action, :id)),
        type: map_get(action, :type),
        label: map_get(action, :label),
        description: map_get(action, :description),
        capability: map_get(action, :capability),
        icon: map_get(action, :icon),
        confirmation: map_get(action, :confirmation),
        audit: map_get(action, :audit),
        presentation: map_get(action, :presentation),
        operation: nil,
        scope: event_stream_scope(action),
        operation_intent: %{
          executor: "event_stream",
          aggregate: map_get(execution, :aggregate),
          bounded_context: map_get(execution, :bounded_context),
          stream_id: map_get(execution, :stream_id),
          consistency: map_get(execution, :consistency),
          possible_events: list_value(execution, :possible_events)
        },
        operation_builder: nil,
        transition: map_get(action, :transition),
        preconditions: [],
        execution: execution,
        inputs: Map.fetch!(runtime, :inputs),
        variant: Map.get(runtime, :variant),
        execution_case: Map.get(runtime, :execution_case),
        collection_patches: %{},
        collection_operations: %{},
        target: target,
        filters: [],
        changes: %{},
        returning: nil,
        expected_cardinality: nil,
        diagnostics: diagnostics_summary(diagnostics)
      }

      seal_planned_action(plan, opts)
    else
      {:revision, {:ok, _revision}} ->
        {:error,
         error(
           :unsupported_feature,
           [:intent, :row_revision],
           "An event-stream action compares no revision of a row.",
           details: %{unsupported: "row_revision"}
         )}

      {:revision, error} ->
        error

      {:ok, _preconditions} ->
        {:error,
         error(
           :action_preconditions_unsupported_executor,
           [:actions, id(map_get(action, :id)), :preconditions],
           "Relational filter preconditions are not supported by event-stream actions."
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  # This private protocol assumes application code in the host BEAM is trusted;
  # it is not a sandbox against a module that can send arbitrary GenServer
  # messages. Keeping registration out of the public API prevents untrusted
  # external plan data from minting provenance without passing this planner.
  defp seal_planned_action(%ActionPlan{} = plan, opts) do
    case Process.whereis(SelectoUpdato.ActionAuthorization) do
      nil ->
        action_authorization_unavailable()

      _pid ->
        requested_ttl = Keyword.get(opts, :planned_operation_ttl)

        try do
          case GenServer.call(
                 SelectoUpdato.ActionAuthorization,
                 {:seal_planned_action, plan, requested_ttl},
                 5_000
               ) do
            {:ok, %PlannedOperation{} = handle} ->
              {:ok, %{plan | operation_builder: handle}}

            {:error, _reason} = error ->
              error
          end
        catch
          :exit, _reason -> action_authorization_unavailable()
        end
    end
  end

  defp action_authorization_unavailable do
    {:error,
     {:validation_error, "Action authorization service is unavailable.",
      %{code: :action_authorization_unavailable}}}
  end

  defp contract_and_rules(input) do
    cond do
      contract_document?(input) ->
        {:ok, input, %{errors: [], warnings: []}, nil}

      is_map(input) ->
        case ContractCache.fetch_tagged(:action_domain_contract, input, fn domain ->
               case DomainContract.build_with_rules(domain) do
                 {:ok, contract, diagnostics, rules} -> {:ok, {contract, diagnostics, rules}}
                 error -> error
               end
             end) do
          {:ok, {contract, diagnostics, rules}} -> {:ok, contract, diagnostics, rules}
          error -> error
        end

      true ->
        DomainContract.build_with_rules(input)
    end
  end

  defp validate_and_fetch_action(contract, intent, opts) do
    case DomainContract.validate_intent(contract, intent, opts) do
      %{valid?: true} ->
        action_spec(contract, map_get(intent, :action))

      validation ->
        {:error,
         validation_error(
           :invalid_action_intent,
           [:intent],
           "The action intent is not valid for this domain.",
           validation
         )}
    end
  end

  # The compiler of format 3 names what it cannot keep of an action.
  defp supported_action(contract, intent) do
    with {:ok, action} <- action_spec(contract, map_get(intent, :action)),
         word when is_binary(word) <- action |> map_get(:raw, %{}) |> map_get(:unsupported) do
      {:error,
       error(
         :unsupported_feature,
         [:actions, id(map_get(action, :id)), word],
         "unsupported: #{word} of the action #{id(map_get(action, :id))}",
         details: %{unsupported: word}
       )}
    else
      _supported_or_unknown -> :ok
    end
  end

  defp action_spec(contract, action_id) do
    action_id = id(action_id)

    contract
    |> list_value(:actions)
    |> Enum.find(&(id(map_get(&1, :id)) == action_id))
    |> case do
      nil ->
        {:error,
         error(
           :unknown_action,
           [:action],
           "Action #{inspect(action_id)} is not available in this domain contract."
         )}

      action ->
        {:ok, action}
    end
  end

  defp action_runtime(contract, action, intent, compiled_rules) do
    submitted_inputs = submitted_action_inputs(action, intent)
    base_input_specs = list_value(action, :inputs)

    with {:ok, base_inputs} <-
           ActionInputCoercion.normalize_values(
             base_input_specs,
             submitted_inputs,
             [
               :intent,
               :inputs
             ],
             required?: true,
             defaults?: true
           ),
         {:ok, selected_variant, variant_inputs} <-
           select_variant(action, base_inputs, submitted_inputs),
         input_specs = base_input_specs ++ list_value(selected_variant || %{}, :inputs),
         :ok <- known_inputs(input_specs, submitted_inputs),
         inputs = Map.merge(base_inputs, variant_inputs),
         {:ok, execution} <- selected_execution(action, selected_variant),
         {:ok, rule_contract} <- resolve_action_rules(contract, compiled_rules),
         {:ok, inputs} <-
           RuleValidation.validate_action_inputs(
             rule_contract,
             id(map_get(action, :id)),
             inputs,
             map_get(execution, :operation)
           ),
         {:ok, execution_case, execution} <- select_execution_case(execution, inputs),
         {:ok, execution} <- supported_execution(execution, action),
         {:ok, collection_patches} <-
           CollectionPatch.normalize_patches(contract, execution, input_specs, inputs) do
      {:ok,
       %{
         inputs: inputs,
         variant: selected_id(selected_variant),
         execution_case: execution_case,
         execution: execution,
         collection_patches: collection_patches
       }}
    end
  end

  defp resolve_action_rules(_contract, %RuleContract{} = compiled_rules),
    do: {:ok, compiled_rules}

  defp resolve_action_rules(contract, nil) when is_map(contract) do
    ContractCache.fetch_tagged(:action_contract_rules, contract, &compile_action_rules/1)
  end

  defp resolve_action_rules(contract, nil), do: compile_action_rules(contract)

  defp compile_action_rules(contract) do
    rules =
      contract
      |> map_get(:rules, %{})
      |> authored_rule_contract()

    result =
      with {:ok, _} <- RuleContract.compile_rules(complete_rule_registries(rules)),
           do:
             RuleContract.compile(%{
               source: map_get(contract, :source, %{}),
               schemas: %{},
               actions: map_get(contract, :actions, []),
               rules: rules
             })

    case result do
      {:ok, rule_contract} ->
        {:ok, rule_contract}

      {:error, errors} ->
        {:error,
         error(
           :invalid_data_rules,
           [:rules],
           "The action data-rule contract is invalid.",
           errors: errors
         )}
    end
  end

  defp complete_rule_registries(rules) when rules in [nil, %{}],
    do: %{schema: "selecto.data_rules.v1", definitions: %{}, normalizers: %{}, bindings: %{}}

  defp complete_rule_registries(rules), do: rules

  # API contracts carry compiled projection metadata for consumers. Action
  # planning recompiles the authored portable members; the derived fingerprint,
  # feature list, and authority markers are never treated as author input.
  defp authored_rule_contract(rules) when is_map(rules) and map_size(rules) > 0,
    do: RuleContract.authored(rules)

  defp authored_rule_contract(rules), do: rules

  # Nothing that is asked for is passed over. `dry_run` is for who runs the plan: the controllers
  # that selecto_api generates hand on the whole body, and read it themselves.
  defp known_members(action, intent, primary_key) do
    members =
      ~w(action target filters inputs row_revision retry_key dry_run) ++
        declared_input_ids(action)

    target = map_get(intent, :target)
    inputs = map_get(intent, :inputs)
    row = if is_map(target) and not is_struct(target), do: Map.keys(target), else: []
    row_members = [primary_key, "id", "ids", "row_revision"]

    cond do
      not is_nil(map_get(intent, :retry_key)) ->
        {:error,
         error(
           :unsupported_feature,
           [:intent, :retry_key],
           "An action is not kept to be sent again, so it takes no retry key.",
           details: %{unsupported: "retry_key"}
         )}

      name = Enum.find(Map.keys(intent), &(id(&1) not in members)) ->
        unknown_member([:intent, id(name)], "An action knows no #{inspect(id(name))}.")

      not (is_nil(inputs) or is_map(inputs)) ->
        unknown_member([:intent, :inputs], "The inputs of an action are a map.")

      # A target that names no row at all is refused as such.
      name =
          Enum.any?(row, &(id(&1) in row_members)) && Enum.find(row, &(id(&1) not in row_members)) ->
        unknown_member(
          [:intent, :target, id(name)],
          "A target names a row by its primary key, and has no #{inspect(id(name))}."
        )

      true ->
        :ok
    end
  end

  defp known_inputs(input_specs, submitted) do
    case Map.keys(submitted) -- input_ids(input_specs) do
      [] ->
        :ok

      [name | _] ->
        unknown_member([:intent, :inputs, name], "The action has no input #{inspect(name)}.")
    end
  end

  defp unknown_member(path, message), do: {:error, error(:invalid_action_intent, path, message)}

  # The text that the caller got for the row, beside the target or in it.
  defp intent_revision(intent) do
    target = map_get(intent, :target)
    own = if is_map(target) and not is_struct(target), do: map_get(target, :row_revision)

    case Enum.uniq(Enum.reject([map_get(intent, :row_revision), own], &is_nil/1)) do
      [] ->
        {:ok, nil}

      [revision] ->
        {:ok, revision}

      _two ->
        unknown_member([:intent, :row_revision], "The action has two revisions for one row.")
    end
  end

  defp submitted_action_inputs(action, intent) do
    declared_ids =
      action
      |> declared_input_ids()
      |> MapSet.new()

    flat_inputs =
      Enum.reduce(declared_ids, %{}, fn input_id, acc ->
        case fetch_value(intent, input_id) do
          {:ok, value} -> Map.put(acc, input_id, value)
          :error -> acc
        end
      end)

    explicit_inputs =
      case map_get(intent, :inputs, %{}) do
        %{} = inputs ->
          inputs
          |> Enum.map(fn {key, value} -> {id(key), value} end)
          |> Map.new()

        _other ->
          %{}
      end

    Map.merge(flat_inputs, explicit_inputs)
  end

  defp declared_input_ids(action) do
    base_ids = input_ids(list_value(action, :inputs))

    variant_ids =
      action
      |> list_value(:variants)
      |> Enum.flat_map(&input_ids(list_value(&1, :inputs)))

    base_ids ++ variant_ids
  end

  defp input_ids(input_specs) do
    input_specs
    |> Enum.map(&(map_get(&1, :id) |> id()))
    |> Enum.reject(&(&1 == ""))
  end

  defp select_variant(action, base_inputs, submitted_inputs) do
    case list_value(action, :variants) do
      [] ->
        {:ok, nil, %{}}

      variants ->
        matches =
          Enum.filter(variants, fn variant ->
            condition_matches?(map_get(variant, :when, %{}), base_inputs)
          end)

        case matches do
          [variant] ->
            normalize_variant_inputs(variant, submitted_inputs)

          [] ->
            {:error,
             error(
               :no_matching_action_variant,
               [:intent, :inputs],
               "Action #{inspect(id(map_get(action, :id)))} did not match any input variant."
             )}

          variants ->
            {:error,
             error(
               :ambiguous_action_variant,
               [:intent, :inputs],
               "Action #{inspect(id(map_get(action, :id)))} matched multiple input variants.",
               variants: Enum.map(variants, &selected_id/1)
             )}
        end
    end
  end

  defp selected_execution(action, nil), do: execution_from(action, action)

  defp selected_execution(action, variant) do
    case map_get(variant, :execution) do
      %{} = execution -> {:ok, execution}
      _other -> execution_from(action, action)
    end
  end

  defp execution_from(source, action) do
    case map_get(source, :execution) do
      %{} = execution ->
        {:ok, execution}

      _ ->
        {:error,
         error(
           :missing_action_execution,
           [:actions, id(map_get(action, :id)), :execution],
           "Action #{inspect(id(map_get(action, :id)))} does not declare execution metadata."
         )}
    end
  end

  defp select_execution_case(execution, inputs) do
    case list_value(execution, :cases) do
      [] ->
        {:ok, nil, execution}

      cases ->
        matches =
          Enum.filter(cases, fn case_spec ->
            condition_matches?(map_get(case_spec, :when, %{}), inputs)
          end)

        case matches do
          [case_spec] ->
            {:ok, selected_id(case_spec), merge_execution_case(execution, case_spec)}

          [] ->
            {:error,
             error(
               :no_matching_action_execution_case,
               [:intent, :inputs],
               "Action execution did not match any execution case."
             )}

          cases ->
            {:error,
             error(
               :ambiguous_action_execution_case,
               [:intent, :inputs],
               "Action execution matched multiple execution cases.",
               cases: Enum.map(cases, &selected_id/1)
             )}
        end
    end
  end

  defp merge_execution_case(execution, case_spec) do
    execution
    |> Map.drop([:cases, "cases"])
    |> Map.merge(Map.drop(case_spec, [:raw, "raw", :when, "when", :match, "match"]))
  end

  defp condition_matches?(condition, _inputs) when condition in [nil, %{}, []], do: true

  defp condition_matches?(%{} = condition, inputs) do
    Enum.all?(condition, fn {field, expected} ->
      case fetch_value(inputs, id(field)) do
        {:ok, actual} -> values_match?(actual, expected)
        :error -> false
      end
    end)
  end

  defp condition_matches?(_condition, _inputs), do: false

  defp values_match?(actual, expected) when is_boolean(expected) do
    case ActionInputCoercion.boolean_value(actual) do
      {:ok, value} -> value == expected
      :error -> false
    end
  end

  defp values_match?(actual, expected), do: actual == expected or id(actual) == id(expected)

  defp supported_execution(%{} = execution, action) do
    case execution_kind(execution) do
      kind when kind in @supported_executors ->
        {:ok, execution}

      kind ->
        {:error,
         error(
           :unsupported_action_executor,
           [:actions, id(map_get(action, :id)), :execution, :kind],
           "Action #{inspect(id(map_get(action, :id)))} uses unsupported executor #{inspect(kind)}."
         )}
    end
  end

  defp execution_kind(execution), do: id(map_get(execution, :kind))

  # An event-stream action's target names the aggregate's row and is checked
  # like any other action target; a row-scoped one must name a row.
  defp event_stream_target(contract, action, intent) do
    primary_key = primary_key(contract)
    key_type = primary_key_type(contract, primary_key)

    case target_filters(map_get(intent, :target), primary_key, key_type) do
      {:ok, nil, []} ->
        if event_stream_scope(action) == "row",
          do:
            {:error,
             error(
               :action_scope_mismatch,
               [:intent, :target],
               "This action is row-scoped and requires a concrete target."
             )},
          else: {:ok, nil}

      {:ok, target, _filters} ->
        {:ok, target}

      {:error, error} ->
        {:error, error}
    end
  end

  defp event_stream_scope(action) do
    case id(map_get(action, :scope)) do
      "" -> "row"
      scope -> scope
    end
  end

  defp execution_operation(execution) do
    operation_id = id(map_get(execution, :operation))

    cond do
      operation_id in @supported_operations ->
        {:ok, operation_id}

      operation_id == "" ->
        {:error,
         error(
           :missing_action_operation,
           [:execution, :operation],
           "Updato action execution must name an operation."
         )}

      true ->
        {:error,
         error(
           :unsupported_action_operation,
           [:execution, :operation],
           "Updato action execution does not support operation #{inspect(operation_id)} yet."
         )}
    end
  end

  defp operation_spec(contract, operation_id) do
    contract
    |> list_value(:operations)
    |> Enum.find(&(id(map_get(&1, :id)) == operation_id))
    |> case do
      nil ->
        {:error,
         error(
           :unknown_operation,
           [:operations, operation_id],
           "Action execution references operation #{inspect(operation_id)}, but the domain contract does not expose it."
         )}

      %{enabled: false} ->
        {:error,
         error(
           :disabled_operation,
           [:operations, operation_id],
           "Action execution references disabled operation #{inspect(operation_id)}."
         )}

      %{"enabled" => false} ->
        {:error,
         error(
           :disabled_operation,
           [:operations, operation_id],
           "Action execution references disabled operation #{inspect(operation_id)}."
         )}

      operation ->
        {:ok, operation}
    end
  end

  # An input that is not sent leaves its column alone, so that a new row has the default.
  defp without_unsent(execution, action, runtime) do
    with %{} = set <- map_get(execution, :set),
         unsent = declared_input_ids(action) -- Map.keys(Map.fetch!(runtime, :inputs)),
         [_ | _] = columns <- for({column, value} <- set, input_of(value) in unsent, do: column) do
      key = if Map.has_key?(execution, :set), do: :set, else: "set"
      Map.put(execution, key, Map.drop(set, columns))
    else
      _all_sent -> execution
    end
  end

  defp input_of([kind, name | _transforms]) when kind in ["input", :input], do: id(name)
  defp input_of({:input, name}), do: id(name)
  defp input_of({:input, name, _transforms}), do: id(name)
  defp input_of(_value), do: nil

  # An update that sets nothing looks for no row.
  defp something_to_set("update", changes, execution, runtime) when changes == %{} do
    if map_get(execution, :set, %{}) == %{} or Map.fetch!(runtime, :collection_patches) != %{},
      do: :ok,
      else:
        {:error,
         error(
           :missing_action_changes,
           [:intent, :inputs],
           "No input is sent that the action sets a column from."
         )}
  end

  defp something_to_set(_operation, _changes, _execution, _runtime), do: :ok

  defp execution_changes(execution, "delete", inputs, trusted_context) do
    changes = map_get(execution, :set, %{})

    if is_map(changes) do
      ActionTemplate.resolve(changes, inputs, trusted_context, [:execution, :set])
    else
      {:error,
       error(
         :invalid_action_changes,
         [:execution, :set],
         "Action execution set must be a map when present."
       )}
    end
  end

  defp execution_changes(%{document: document} = execution, "update", inputs, trusted_context)
       when is_map(document) do
    ActionTemplate.resolve(map_get(execution, :set, %{}), inputs, trusted_context, [
      :execution,
      :set
    ])
  end

  defp execution_changes(execution, _operation_id, inputs, trusted_context) do
    case map_get(execution, :set) do
      %{} = changes ->
        ActionTemplate.resolve(changes, inputs, trusted_context, [:execution, :set])

      nil ->
        {:error,
         error(
           :missing_action_changes,
           [:execution, :set],
           "Updato action execution must declare the field changes it will apply."
         )}

      _ ->
        {:error,
         error(
           :invalid_action_changes,
           [:execution, :set],
           "Action execution set must be a map."
         )}
    end
  end

  defp action_preconditions(contract, action, changes) do
    with {:ok, declared} <- declared_action_preconditions(action) do
      case map_get(action, :transition) do
        nil ->
          {:ok, declared}

        transition when transition == %{} ->
          {:ok, declared}

        %{} = transition ->
          action_transition_preconditions(transition, changes, contract, declared)

        _transition ->
          {:error,
           error(
             :invalid_action_transition,
             [:actions, id(map_get(action, :id)), :transition],
             "Action transition must be a map."
           )}
      end
    end
  end

  defp declared_action_preconditions(action) do
    case ActionPreconditions.normalize(map_get(action, :preconditions)) do
      {:ok, preconditions} ->
        {:ok,
         Enum.map(preconditions, fn precondition ->
           precondition
           |> Map.put(:type, :filter)
           |> Map.put(:reason, :action_precondition)
         end)}

      {:error, reason} ->
        {:error,
         error(
           reason.code,
           [:actions, id(map_get(action, :id)), :preconditions] ++ reason.path,
           reason.message
         )}
    end
  end

  # What the `if` asks of the stored row, with the host's values in place.
  defp action_conditions(action, preconditions, context) do
    path = [:actions, id(map_get(action, :id)), :if]

    Enum.reduce_while(preconditions, {:ok, []}, fn
      %{filter: filter}, {:ok, conditions} ->
        case ActionCondition.bind(filter, context, path) do
          {:ok, condition} -> {:cont, {:ok, conditions ++ [condition]}}
          error -> {:halt, error}
        end

      _precondition, conditions ->
        {:cont, conditions}
    end)
  end

  defp validate_precondition_fields(contract, preconditions) do
    columns = contract |> map_get(:source, %{}) |> map_get(:columns, %{})

    preconditions
    |> Enum.flat_map(fn
      %{filter: filter} ->
        for field <- ActionCondition.fields(filter), do: %{type: :filter, field: field}

      precondition ->
        [precondition]
    end)
    |> Enum.reduce_while(:ok, fn
      %{type: :filter, field: field}, :ok ->
        if not String.contains?(field, ".") and has_key?(columns, field) do
          {:cont, :ok}
        else
          {:halt,
           {:error,
            error(
              :action_precondition_field_not_found,
              [:preconditions, field],
              "Action precondition fields must name direct source columns."
            )}}
        end

      _transition, :ok ->
        {:cont, :ok}
    end)
  end

  defp validate_precondition_operation(operation, preconditions)
       when operation in ["update", "delete"] or preconditions == [],
       do: :ok

  defp validate_precondition_operation(operation, _preconditions) do
    {:error,
     error(
       :action_preconditions_unsupported_operation,
       [:execution, :operation],
       "Action precondition filters are supported only for update and delete operations.",
       operation: operation
     )}
  end

  defp normalize_action_transition(transition) do
    normalized = %{
      field: field_id_or_nil(map_get(transition, :field)),
      from: field_id_or_nil(map_get(transition, :from)),
      to: field_id_or_nil(map_get(transition, :to))
    }

    missing =
      normalized
      |> Enum.filter(fn {_key, value} -> is_nil(value) end)
      |> Enum.map(fn {key, _value} -> key end)

    if missing == [] do
      {:ok, normalized}
    else
      {:error,
       error(
         :invalid_action_transition,
         [:transition],
         "Action transition requires field, from, and to values.",
         missing: missing
       )}
    end
  end

  defp validate_transition_change(%{field: field, to: to}, changes) do
    case fetch_value(changes, field) do
      {:ok, value} ->
        if id(value) == to do
          :ok
        else
          {:error,
           error(
             :action_transition_change_mismatch,
             [:execution, :set, field],
             "Action transition target must match the planned field change.",
             field: field,
             expected: to,
             value: value
           )}
        end

      :error ->
        {:error,
         error(
           :action_transition_missing_change,
           [:execution, :set, field],
           "Action transition requires a planned change for its transition field.",
           field: field,
           expected: to
         )}
    end
  end

  defp validate_transition_contract(contract, %{field: field, from: from, to: to}) do
    case transition_entry(contract, field) do
      nil ->
        :ok

      transition_entry ->
        if transition_allows?(transition_entry, from, to) do
          :ok
        else
          {:error,
           error(
             :action_transition_not_allowed,
             [:transition],
             "Action transition is not allowed by writes.transitions.",
             field: field,
             from: from,
             to: to
           )}
        end
    end
  end

  defp transition_entry(contract, field) do
    contract
    |> list_value(:transitions)
    |> Enum.find(&(id(map_get(&1, :field)) == field))
  end

  defp transition_allows?(transition_entry, from, to) do
    transition_entry
    |> list_value(:transitions)
    |> Enum.any?(fn transition ->
      id(map_get(transition, :from)) == from and
        to in Enum.map(list_value(transition, :to), &id/1)
    end)
  end

  defp transition_precondition(%{field: field, from: from, to: to}) do
    %{
      type: :field_equals,
      field: field,
      value: from,
      reason: :transition_from,
      transition: %{field: field, from: from, to: to}
    }
  end

  defp action_filters(contract, intent) do
    primary_key = primary_key(contract)
    key_type = primary_key_type(contract, primary_key)

    with {:ok, explicit_filters} <- normalize_filters(map_get(intent, :filters, [])),
         {:ok, explicit_filters} <- key_filters(explicit_filters, primary_key, key_type),
         {:ok, target, target_filters} <-
           target_filters(map_get(intent, :target), primary_key, key_type) do
      {:ok, put_intent_target(intent, target), explicit_filters ++ target_filters}
    end
  end

  # An intent filter on the primary key is a target value too: each value it
  # compares the key with goes through the target normalizer, so a row scope
  # planned from `filters: [%{field: "id", value: true}]` is refused like the
  # target `true`. IS NULL / NOT NULL filters carry no key value.
  defp key_filters(filters, primary_key, key_type) do
    if Scalar.integer_key_type?(key_type) do
      filters
      |> Enum.reduce_while({:ok, []}, fn filter, {:ok, acc} ->
        case key_filter(filter, primary_key, key_type) do
          {:ok, filter} -> {:cont, {:ok, [filter | acc]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
      |> case do
        {:ok, filters} -> {:ok, Enum.reverse(filters)}
        {:error, error} -> {:error, error}
      end
    else
      {:ok, filters}
    end
  end

  defp key_filter({primary_key, value}, primary_key, key_type) do
    with {:ok, value} <- key_filter_operand(value, primary_key, key_type) do
      {:ok, {primary_key, value}}
    end
  end

  defp key_filter({primary_key, comparator, value} = filter, primary_key, key_type) do
    if comparator in [:is_null, "is_null", :not_null, "not_null"] and is_nil(value) do
      {:ok, filter}
    else
      with {:ok, value} <- key_filter_operand(value, primary_key, key_type) do
        {:ok, {primary_key, comparator, value}}
      end
    end
  end

  defp key_filter(filter, _primary_key, _key_type), do: {:ok, filter}

  # A list is a membership; a Selecto operator expression ({:in, list},
  # {:>, value}, {:between, low, high}) keeps its operator and has its
  # operands normalized; a bare atom (:not_null) carries no value.
  defp key_filter_operand(values, primary_key, key_type) when is_list(values) do
    values
    |> normalize_target_values(primary_key, key_type)
    |> filter_error_path()
  end

  defp key_filter_operand(expression, primary_key, key_type)
       when is_tuple(expression) and tuple_size(expression) > 1 do
    [operator | operands] = Tuple.to_list(expression)

    operands
    |> Enum.reduce_while({:ok, []}, fn operand, {:ok, acc} ->
      case key_filter_operand(operand, primary_key, key_type) do
        {:ok, operand} -> {:cont, {:ok, [operand | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, operands} -> {:ok, List.to_tuple([operator | Enum.reverse(operands)])}
      {:error, error} -> {:error, error}
    end
  end

  defp key_filter_operand(operator, _primary_key, _key_type)
       when operator in [:not_null, :not_nil],
       do: {:ok, operator}

  defp key_filter_operand(value, primary_key, key_type) do
    primary_key
    |> normalize_target_value(key_type, value)
    |> filter_error_path()
  end

  defp filter_error_path({:error, error}), do: {:error, %{error | path: [:intent, :filters]}}
  defp filter_error_path(ok), do: ok

  defp normalize_filters(nil), do: {:ok, []}

  defp normalize_filters(filters) when is_list(filters) do
    Enum.reduce_while(filters, {:ok, []}, fn filter, {:ok, acc} ->
      case normalize_filter(filter) do
        {:ok, normalized} -> {:cont, {:ok, acc ++ [normalized]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp normalize_filters(filter) do
    case normalize_filter(filter) do
      {:ok, normalized} -> {:ok, [normalized]}
      {:error, error} -> {:error, error}
    end
  end

  defp normalize_filter({field, value}), do: {:ok, {field_name(field), value}}

  defp normalize_filter({field, comparator, value}),
    do: {:ok, {field_name(field), comparator, value}}

  defp normalize_filter(%{} = filter) do
    field = map_get(filter, :field)

    comparator =
      map_get(filter, :comparator) || map_get(filter, :op) || map_get(filter, :operator) || "eq"

    cond do
      is_nil(field) ->
        {:error,
         error(
           :invalid_action_filter,
           [:intent, :filters],
           "Action filters must include a field."
         )}

      comparator in ["eq", "=", :eq] ->
        {:ok, {field_name(field), map_get(filter, :value)}}

      true ->
        {:ok, {field_name(field), comparator, map_get(filter, :value)}}
    end
  end

  defp normalize_filter(_filter) do
    {:error,
     error(
       :invalid_action_filter,
       [:intent, :filters],
       "Action filters must be maps or filter tuples."
     )}
  end

  # Returns the target with every key value normalized against the primary
  # key's declared type, plus the primary-key filter built from it. Bare,
  # wrapped and bulk targets all pass through normalize_target_value/3, so the
  # plan, its filter and bulk duplicate detection see the same values.
  defp target_filters(nil, _primary_key, _key_type), do: {:ok, nil, []}

  defp target_filters(target, primary_key, key_type) do
    case target_ids(target) do
      {:ok, ids} ->
        with {:ok, ids} <- normalize_target_ids(ids, primary_key, key_type) do
          {:ok, put_target_ids(target, ids), [{primary_key, :in, ids}]}
        end

      :missing ->
        single_target_filters(target, primary_key, key_type)
    end
  end

  defp put_target_ids(target, ids) do
    if Map.has_key?(target, "ids"),
      do: Map.put(target, "ids", ids),
      else: Map.put(target, :ids, ids)
  end

  defp put_intent_target(intent, target) do
    cond do
      Map.has_key?(intent, :target) -> Map.put(intent, :target, target)
      Map.has_key?(intent, "target") -> Map.put(intent, "target", target)
      true -> intent
    end
  end

  defp target_ids(%{} = target) do
    cond do
      Map.has_key?(target, "ids") -> {:ok, Map.fetch!(target, "ids")}
      Map.has_key?(target, :ids) -> {:ok, Map.fetch!(target, :ids)}
      true -> :missing
    end
  end

  defp target_ids(_target), do: :missing

  defp normalize_target_ids(ids, _primary_key, _key_type) when not is_list(ids) or ids == [] do
    {:error,
     error(
       :invalid_action_target,
       [:intent, :target, :ids],
       "Bulk action target ids must be a non-empty list."
     )}
  end

  defp normalize_target_ids(ids, primary_key, key_type) do
    with {:ok, ids} <- normalize_target_values(ids, primary_key, key_type) do
      if length(Enum.uniq(ids)) == length(ids) do
        {:ok, ids}
      else
        {:error,
         error(
           :invalid_action_target,
           [:intent, :target, :ids],
           "Bulk action target ids must not contain duplicates."
         )}
      end
    end
  end

  # A null id names no row, whatever the key type.
  defp normalize_target_values(values, primary_key, key_type) do
    values
    |> Enum.reduce_while({:ok, []}, fn
      nil, {:ok, _normalized} ->
        {:halt,
         {:error,
          error(
            :invalid_action_target,
            [:intent, :target, :ids],
            "Bulk action target ids for #{inspect(primary_key)} must not contain null."
          )}}

      value, {:ok, normalized} ->
        case normalize_target_value(primary_key, key_type, value) do
          {:ok, value} -> {:cont, {:ok, [value | normalized]}}
          {:error, error} -> {:halt, {:error, error}}
        end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, error} -> {:error, error}
    end
  end

  defp primary_key_type(contract, primary_key) do
    field_spec = contract_entry(contract, :fields, primary_key)
    columns = contract |> map_get(:source, %{}) |> map_get(:columns, %{})

    source_field_spec =
      Map.get(columns, primary_key) ||
        if(atom_key = existing_atom(primary_key), do: Map.get(columns, atom_key), else: nil)

    id(map_get(field_spec, :type) || map_get(source_field_spec, :type))
  end

  defp normalize_target_value(primary_key, "object_id", value) do
    if ObjectId.valid?(value),
      do: {:ok, value},
      else: invalid_target_value(primary_key, value, "object_id")
  end

  # An integer key is a type the scalar classifier's integer key predicate
  # accepts (int(11), bigint unsigned, serial, hugeint, id, ...).
  defp normalize_target_value(primary_key, key_type, value) do
    if Scalar.integer_key_type?(key_type) do
      case integer_target(value) do
        {:ok, integer} -> {:ok, integer}
        :error -> invalid_target_value(primary_key, value, key_type)
      end
    else
      {:ok, value}
    end
  end

  # An integer key value is an integer or a canonical base-10 string inside the
  # signed 64-bit range, or an integral float-form number inside +/-(2^53 - 1).
  # Booleans, other strings, lists and maps never are, whatever the database
  # would coerce them to.
  defp integer_target(value) when is_integer(value), do: int64(value)

  defp integer_target(value) when is_float(value) do
    integer = trunc(value)
    if integer == value, do: float_safe(integer), else: :error
  end

  # The HTTP host decodes fractional and exponent JSON numbers as exact
  # Decimals; they are float-form numbers, bounded like floats. Their
  # magnitude is checked from the digits before any conversion, so a large
  # exponent never expands.
  defp integer_target(%Decimal{coef: coef, exp: exp, sign: sign}) when is_integer(coef) do
    cond do
      coef == 0 ->
        {:ok, 0}

      exp >= 0 ->
        if decimal_digits(coef) + exp > @float_safe_digits,
          do: :error,
          else: float_safe(sign * coef * Integer.pow(10, exp))

      -exp > decimal_digits(coef) ->
        :error

      rem(coef, Integer.pow(10, -exp)) == 0 ->
        float_safe(sign * div(coef, Integer.pow(10, -exp)))

      true ->
        :error
    end
  end

  defp integer_target(value) when is_binary(value) and byte_size(value) <= @int64_digits + 1 do
    if Regex.match?(~r/\A-?(0|[1-9][0-9]*)\z/, value),
      do: int64(String.to_integer(value)),
      else: :error
  end

  defp integer_target(_value), do: :error

  defp int64(integer) when integer >= @int64_min and integer <= @int64_max, do: {:ok, integer}
  defp int64(_integer), do: :error

  defp float_safe(integer) when integer >= -@float_safe_max and integer <= @float_safe_max,
    do: {:ok, integer}

  defp float_safe(_integer), do: :error

  defp decimal_digits(coef), do: coef |> Integer.digits() |> length()

  defp invalid_target_value(primary_key, value, field_type) do
    {:error,
     error(
       :invalid_action_target,
       [:intent, :target],
       "Action target #{inspect(primary_key)} must be a valid #{field_type} value.",
       value: value,
       type: field_type
     )}
  end

  defp target_value(target, primary_key) do
    case target_entry(target, primary_key) do
      {:key, _key, value} -> {:ok, value}
      {:bare, value} -> {:ok, value}
      :missing -> :missing
    end
  end

  # Where a row target keeps its key value: under one of the accepted keys of
  # a wrapped target, or the bare target itself.
  # A struct, such as an exact Decimal from the HTTP decoder, is a bare value.
  defp target_entry(%_{} = value, _primary_key), do: {:bare, value}

  defp target_entry(%{} = target, primary_key) do
    atom_key = existing_atom(primary_key)

    cond do
      Map.has_key?(target, primary_key) ->
        {:key, primary_key, Map.fetch!(target, primary_key)}

      not is_nil(atom_key) and Map.has_key?(target, atom_key) ->
        {:key, atom_key, Map.fetch!(target, atom_key)}

      primary_key != "id" and Map.has_key?(target, "id") ->
        {:key, "id", Map.fetch!(target, "id")}

      primary_key != "id" and Map.has_key?(target, :id) ->
        {:key, :id, Map.fetch!(target, :id)}

      true ->
        :missing
    end
  end

  defp target_entry(value, _primary_key), do: {:bare, value}

  defp existing_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp precondition_filters(preconditions) do
    Enum.flat_map(preconditions, fn
      %{type: :filter, field: field, comparator: :eq, value: value} ->
        [{field_name(field), value}]

      %{type: :filter, field: field, comparator: comparator, value: value} ->
        [{field_name(field), comparator, value}]

      %{type: :field_equals, field: field, value: value} ->
        [{field_name(field), value}]

      %{"type" => "field_equals", "field" => field, "value" => value} ->
        [{field_name(field), value}]

      _precondition ->
        []
    end)
  end

  defp target_cardinality(contract, intent) do
    target = map_get(intent, :target)

    case target_ids(target) do
      {:ok, ids} when is_list(ids) and ids != [] ->
        {:exactly, length(ids)}

      :missing ->
        case target_value(target, primary_key(contract)) do
          {:ok, _value} -> {:exactly, 1}
          :missing -> nil
        end

      _other ->
        nil
    end
  end

  defp validate_target_cardinality(action, intent) do
    selection = map_get(action, :selection, %{})
    minimum = map_get(selection, :min_rows, 1)
    maximum = map_get(selection, :max_rows)

    case target_ids(map_get(intent, :target)) do
      {:ok, ids} when is_list(ids) ->
        count = length(ids)

        cond do
          is_integer(minimum) and count < minimum ->
            {:error,
             error(
               :action_cardinality_mismatch,
               [:intent, :target, :ids],
               "Action target does not meet the minimum row count.",
               minimum: minimum,
               actual: count
             )}

          is_integer(maximum) and count > maximum ->
            {:error,
             error(
               :action_cardinality_mismatch,
               [:intent, :target, :ids],
               "Action target exceeds the maximum row count.",
               maximum: maximum,
               actual: count
             )}

          true ->
            :ok
        end

      _ ->
        :ok
    end
  end

  defp primary_key(contract) do
    contract
    |> map_get(:source, %{})
    |> map_get(:primary_key, "id")
    |> field_name()
  end

  defp enforce_required_filter(operation_spec, filters) do
    if truthy?(map_get(operation_spec, :require_filter)) and filters == [] do
      {:error,
       error(
         :missing_required_filter,
         [:intent, :filters],
         "This action requires a target or filter scope before it can be planned."
       )}
    else
      :ok
    end
  end

  defp action_scope(contract, action, operation_id, operation_spec, intent, filters) do
    declared_scope = declared_action_scope(action)
    planned_scope = planned_action_scope(contract, intent, filters)

    cond do
      declared_scope == "row" and planned_scope != "row" and
          not (planned_scope == "bulk" and bulk_action_enabled?(action)) ->
        {:error,
         error(
           :action_scope_mismatch,
           [:intent, :filters],
           "This action is row-scoped and requires a concrete target or primary-key filter scope.",
           declared_scope: declared_scope,
           planned_scope: planned_scope
         )}

      planned_scope == "bulk" and not truthy?(map_get(operation_spec, :bulk)) ->
        {:error,
         error(
           :bulk_action_operation_not_enabled,
           [:operations, operation_id, :bulk],
           "Bulk action planning requires the referenced write operation to declare bulk: true.",
           operation: operation_id
         )}

      true ->
        {:ok, planned_scope}
    end
  end

  defp declared_action_scope(action) do
    case id(map_get(action, :scope)) do
      scope when scope in ["row", "bulk", "global", "scheduled", "view"] ->
        scope

      _ ->
        case id(map_get(action, :type)) do
          type when type in ["detail_action", "row_action", "transition"] -> "row"
          "bulk_action" -> "bulk"
          _type -> nil
        end
    end
  end

  defp bulk_action_enabled?(action) do
    bulk = map_get(action, :bulk) || action |> map_get(:raw, %{}) |> map_get(:bulk)

    case bulk do
      bulk when is_map(bulk) -> truthy?(map_get(bulk, :enabled))
      value -> truthy?(value)
    end
  end

  defp planned_action_scope(contract, intent, filters) do
    cond do
      match?({:ok, _ids}, target_ids(map_get(intent, :target))) ->
        "bulk"

      not is_nil(map_get(intent, :target)) ->
        "row"

      primary_key_filter?(filters, primary_key(contract)) ->
        "row"

      filters == [] ->
        "global"

      true ->
        "bulk"
    end
  end

  defp primary_key_filter?(filters, primary_key) do
    Enum.any?(filters, fn
      {field, _value} ->
        field_name(field) == primary_key

      {field, comparator, _value} ->
        field_name(field) == primary_key and comparator in ["eq", "=", :eq]

      _filter ->
        false
    end)
  end

  defp action_returning(execution, operation_spec) do
    case map_get(execution, :returning) do
      nil -> map_get(operation_spec, :returning)
      returning -> returning
    end
  end

  defp operation_intent(
         action,
         intent,
         operation_id,
         scope,
         changes,
         filters,
         returning,
         runtime,
         preconditions,
         collection_operations,
         revision
       ) do
    %{
      action: id(map_get(action, :id)),
      operation: operation_id,
      scope: scope,
      filters: Enum.map(filters, &filter_intent/1)
    }
    |> maybe_put(:inputs, Map.get(runtime, :inputs))
    |> maybe_put(:variant, Map.get(runtime, :variant))
    |> maybe_put(:execution_case, Map.get(runtime, :execution_case))
    |> maybe_put(:preconditions, preconditions)
    |> maybe_put(:collection_patches, Map.get(runtime, :collection_patches))
    |> maybe_put(:collection_operations, collection_operations)
    |> maybe_put(:target, map_get(intent, :target))
    |> maybe_put(:row_revision, revision)
    |> maybe_put(:conflict_target, map_get(Map.fetch!(runtime, :execution), :conflict_target))
    |> put_changes(operation_id, changes)
    |> maybe_put(:returning, returning)
  end

  defp put_changes(intent, operation_id, changes) when operation_id in ["insert", "upsert"] do
    Map.put(intent, :attrs, changes)
  end

  defp put_changes(intent, "update", changes) do
    Map.put(intent, :changes, changes)
  end

  defp put_changes(intent, _operation_id, _changes), do: intent

  defp filter_intent({field, value}) do
    %{field: field_name(field), comparator: "eq", value: value}
  end

  defp filter_intent({field, comparator, value}) do
    %{field: field_name(field), comparator: comparator, value: value}
  end

  defp filter_intent(filter), do: filter

  defp validate_operation_intent(contract, operation_intent, opts) do
    case DomainContract.validate_intent(contract, operation_intent, opts) do
      %{valid?: true} ->
        :ok

      validation ->
        {:error,
         validation_error(
           :invalid_action_operation_intent,
           [:operation_intent],
           "The action produces an operation intent that is not valid for this domain.",
           validation
         )}
    end
  end

  defp operation_builder(
         input,
         action,
         operation_id,
         changes,
         {filters, conditions, revision},
         returning,
         expected_cardinality,
         execution,
         opts
       ) do
    case operation_domain(input) do
      :contract_only ->
        {:ok, nil}

      {:ok, domain} ->
        base_operation =
          domain
          |> SelectoUpdato.new()
          |> apply_filters(filters)
          |> Map.update!(:limits, &Limits.ask(&1, conditions))
          |> enforce_input_query(input, Keyword.take(opts, [:host_scope]))

        with {:ok, operation} <- apply_operation(base_operation, operation_id, changes),
             {:ok, operation} <-
               operation
               |> maybe_conflict_target(map_get(execution, :conflict_target))
               |> SelectoUpdato.Upsert.apply_domain_conflict_policy() do
          {:ok,
           operation
           |> maybe_returning(returning)
           |> Operation.row_revision(revision)
           |> Map.put(:input_references, map_get(execution, :references, %{}))
           |> maybe_expected_cardinality(expected_cardinality)
           |> Operation.put_action_policy(%{
             action: id(map_get(action, :id)),
             capability: map_get(action, :capability),
             operation: operation.type,
             returning: returning_value(returning),
             expected_cardinality: expected_cardinality,
             confirmation_required:
               SelectoUpdato.Confirmation.required?(map_get(action, :confirmation))
           })}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  # A scoped Selecto is host-owned eligibility evidence, just as it is for
  # enforce_query/2 on ordinary writes. Capture it before the plan is sealed
  # so the single-use action grant binds the same predicate that executes. With
  # `host_scope` the query is an engine without the caller's filters, whose limits
  # may name the site of a domain with two tenant columns.
  defp enforce_input_query(operation, %Selecto{} = input, opts) do
    if SelectoUpdato.QueryEnforcement.limits_rows?(input, opts),
      do: SelectoUpdato.enforce_query(operation, input, opts),
      else: operation
  end

  defp enforce_input_query(operation, _input, _opts), do: operation

  defp maybe_conflict_target(%Operation{type: :upsert} = operation, target) when is_list(target),
    do: SelectoUpdato.conflict_target(operation, target)

  defp maybe_conflict_target(operation, _target), do: operation

  defp operation_domain(input) do
    cond do
      contract_document?(input) ->
        :contract_only

      is_struct(input, Selecto) ->
        normalize_operation_domain(input.domain)

      is_map(input) ->
        normalize_operation_domain(input)

      true ->
        :contract_only
    end
  end

  defp normalize_operation_domain(domain) do
    case Domain.normalize(domain) do
      {:ok, normalized, _diagnostics} ->
        {:ok, normalized}

      {:error, reason} ->
        {:error,
         error(
           :invalid_action_domain,
           [:domain],
           "Action planning could not normalize the source domain.",
           reason: reason
         )}
    end
  end

  defp apply_filters(operation, filters) do
    Enum.reduce(filters, operation, fn filter, acc -> SelectoUpdato.filter(acc, filter) end)
  end

  defp apply_operation(operation, "insert", changes),
    do: {:ok, SelectoUpdato.insert(operation, changes)}

  defp apply_operation(operation, "update", changes),
    do: {:ok, SelectoUpdato.update(operation, changes)}

  defp apply_operation(operation, "upsert", changes),
    do: {:ok, SelectoUpdato.upsert(operation, changes)}

  defp apply_operation(operation, "delete", _changes), do: {:ok, SelectoUpdato.delete(operation)}

  defp apply_operation(_operation, operation_id, _changes) do
    {:error,
     error(
       :unsupported_action_operation,
       [:execution, :operation],
       "Updato action execution does not support operation #{inspect(operation_id)} yet."
     )}
  end

  defp maybe_returning(operation, nil), do: operation
  defp maybe_returning(operation, []), do: SelectoUpdato.returning(operation, [])

  defp maybe_returning(operation, returning),
    do: SelectoUpdato.returning(operation, returning_value(returning))

  defp maybe_expected_cardinality(operation, nil), do: operation

  defp maybe_expected_cardinality(operation, expected),
    do: SelectoUpdato.expected_cardinality(operation, expected)

  # Domain actions describe their API result shape as record(s) or count. The
  # portable command is lower-level and accepts only SQL-style returning values.
  defp returning_value(value) when value in ["record", :record, "records", :records], do: :all

  defp returning_value(value) when value in [false, :minimal, "minimal", "count", :count],
    do: :none

  defp returning_value(value) when value in [true, "all"], do: :all
  defp returning_value(value) when value in ["none", :none, nil], do: :none
  defp returning_value(value), do: value

  defp contract_document?(%{} = input) do
    map_get(input, :projection) in ["updato_write_contract", :updato_write_contract]
  end

  defp contract_document?(_input), do: false

  defp diagnostics_summary(%{errors: errors, warnings: warnings}) do
    %{errors: errors, warnings: warnings}
  end

  defp selected_id(nil), do: nil

  defp selected_id(spec) do
    case map_get(spec, :id) do
      nil -> nil
      "" -> nil
      value -> id(value)
    end
  end

  defp trusted_context(opts) do
    case Keyword.get(opts, :trusted_context, %{}) do
      %{} = context ->
        context

      context when is_list(context) ->
        keyword_trusted_context(context)

      _context ->
        %{}
    end
  end

  defp validation_error(code, path, message, validation) do
    error(code, path, message, validation: validation)
  end

  defp normalize_variant_inputs(variant, submitted_inputs) do
    with {:ok, variant_inputs} <-
           ActionInputCoercion.normalize_values(
             list_value(variant, :inputs),
             submitted_inputs,
             [:intent, :inputs],
             required?: true,
             defaults?: true
           ) do
      {:ok, variant, variant_inputs}
    end
  end

  defp action_transition_preconditions(transition, changes, contract, declared) do
    with {:ok, transition} <- normalize_action_transition(transition),
         :ok <- validate_transition_change(transition, changes),
         :ok <- validate_transition_contract(contract, transition) do
      {:ok, declared ++ [transition_precondition(transition)]}
    end
  end

  # A wrapped target whose key member is missing or null names no row, like an
  # omitted target, so it is a scope refusal rather than an invalid value.
  defp single_target_filters(target, primary_key, key_type) do
    case target_entry(target, primary_key) do
      {:key, key, value} when not is_nil(value) ->
        with {:ok, value} <- normalize_target_value(primary_key, key_type, value) do
          {:ok, Map.put(target, key, value), [{primary_key, value}]}
        end

      {:bare, value} ->
        with {:ok, value} <- normalize_target_value(primary_key, key_type, value) do
          {:ok, value, [{primary_key, value}]}
        end

      _missing ->
        {:error,
         error(
           :action_scope_mismatch,
           [:intent, :target],
           "Action target must include primary key #{inspect(primary_key)} or a non-empty ids list."
         )}
    end
  end

  defp keyword_trusted_context(context) do
    if Keyword.keyword?(context) do
      context
      |> Enum.map(fn {key, value} -> {id(key), value} end)
      |> Map.new()
    else
      %{}
    end
  end
end
