defmodule Selecto.Domain.Contract.Actions do
  @moduledoc false

  alias Selecto.Domain.ActionPreconditions
  alias Selecto.Domain.Contract.Shared.Core

  def validate(errors, actions, capabilities, writes, events, field_index, source) do
    validate_actions(errors, actions, capabilities, writes, events, field_index, source)
  end

  def validate_actions(errors, actions, capabilities, writes, events, field_index, source)
      when is_map(actions) do
    Enum.reduce(actions, errors, fn {action_id, action}, acc ->
      path = [:actions, action_id]

      acc
      |> validate_action_id(action_id, path)
      |> validate_action(
        action_id,
        action,
        path,
        capabilities,
        writes,
        events,
        field_index,
        source
      )
    end)
  end

  def validate_actions(errors, actions, _capabilities, _writes, _events, _field_index, _source) do
    [
      Core.error(
        :invalid_section_shape,
        [:actions],
        "domain section :actions must be a map",
        expected: :map,
        actual: Core.value_type(actions)
      )
      | errors
    ]
  end

  def validate_action_id(errors, action_id, _path)
      when is_atom(action_id) or is_binary(action_id) do
    errors
  end

  def validate_action_id(errors, action_id, path) do
    [
      Core.error(
        :invalid_action_id,
        path,
        "action ids must be atoms or strings",
        expected: "atom or string",
        actual: Core.value_type(action_id),
        action: action_id
      )
      | errors
    ]
  end

  def validate_action(
        errors,
        action_id,
        action,
        path,
        capabilities,
        writes,
        events,
        field_index,
        source
      )
      when is_map(action) do
    errors
    |> validate_action_inputs(action_id, action, path)
    |> validate_action_capability(action_id, action, path, capabilities)
    |> validate_action_preconditions(action_id, action, path, field_index)
    |> validate_action_selection(action_id, action, path)
    |> validate_action_eligibility_field(action_id, action, path, source)
    |> validate_action_transition(action_id, action, path, writes, field_index)
    |> validate_action_execution(action_id, action, path, events)
  end

  def validate_action(
        errors,
        action_id,
        action,
        path,
        _capabilities,
        _writes,
        _events,
        _field_index,
        _source
      ) do
    [
      Core.error(
        :invalid_section_shape,
        path,
        "action #{inspect(action_id)} must be a map",
        expected: :map,
        actual: Core.value_type(action),
        action: action_id
      )
      | errors
    ]
  end

  defp validate_action_selection(errors, action_id, action, path) do
    case Core.map_value(action, :selection) do
      nil ->
        errors

      selection when is_map(selection) ->
        mode = Core.map_value(selection, :mode) || :rows
        min_rows = Core.map_value(selection, :min_rows)
        max_rows = Core.map_value(selection, :max_rows)
        presentation = Core.map_value(selection, :presentation) || :toolbar

        errors
        |> selection_enum(mode, [:rows, :groups], path ++ [:selection, :mode], action_id)
        |> selection_bound(min_rows, path ++ [:selection, :min_rows], action_id)
        |> selection_bound(max_rows, path ++ [:selection, :max_rows], action_id)
        |> selection_range(min_rows, max_rows, path, action_id)
        |> selection_enum(
          presentation,
          [:toolbar, :row_dialog, :row_inline],
          path ++ [:selection, :presentation],
          action_id
        )
        |> row_presentation(mode, max_rows, presentation, path, action_id)

      value ->
        [
          Core.error(
            :invalid_action_selection,
            path ++ [:selection],
            "action selection must be a map",
            action: action_id,
            actual: Core.value_type(value)
          )
          | errors
        ]
    end
  end

  defp selection_enum(errors, value, allowed, path, action_id) do
    normalized = if is_atom(value), do: value, else: Enum.find(allowed, &(to_string(&1) == value))

    if normalized in allowed do
      errors
    else
      [
        Core.error(:invalid_action_selection, path, "action selection value is not available",
          action: action_id,
          actual: value
        )
        | errors
      ]
    end
  end

  defp selection_bound(errors, nil, _path, _action_id), do: errors

  defp selection_bound(errors, value, _path, _action_id)
       when is_integer(value) and value in 1..1000, do: errors

  defp selection_bound(errors, value, path, action_id),
    do: [
      Core.error(
        :invalid_action_selection,
        path,
        "action selection bounds must be integers from 1 to 1000",
        action: action_id,
        actual: value
      )
      | errors
    ]

  defp selection_range(errors, minimum, maximum, _path, _action_id)
       when is_nil(minimum) or is_nil(maximum),
       do: errors

  defp selection_range(errors, minimum, maximum, _path, _action_id)
       when is_integer(minimum) and is_integer(maximum) and maximum >= minimum,
       do: errors

  defp selection_range(errors, _minimum, _maximum, path, action_id),
    do: [
      Core.error(
        :invalid_action_selection,
        path ++ [:selection, :max_rows],
        "max_rows must be at least min_rows",
        action: action_id
      )
      | errors
    ]

  defp row_presentation(errors, mode, maximum, presentation, path, action_id) do
    mode = Core.scalar_string(mode)
    presentation = Core.scalar_string(presentation)

    if presentation == "toolbar" or (mode == "rows" and maximum == 1) do
      errors
    else
      [
        Core.error(
          :invalid_action_selection,
          path ++ [:selection, :presentation],
          "row presentations require rows mode and max_rows 1",
          action: action_id
        )
        | errors
      ]
    end
  end

  def validate_action_inputs(errors, action_id, action, path) do
    case Core.map_value(action, :inputs) do
      nil ->
        errors

      inputs when is_map(inputs) ->
        Enum.reduce(inputs, errors, fn {input_id, spec}, acc ->
          input_path = path ++ [:inputs, input_id]

          acc
          |> validate_action_input_id(action_id, input_id, input_path)
          |> validate_action_input_spec(action_id, input_id, spec, input_path)
        end)

      inputs ->
        [
          Core.error(
            :invalid_action_inputs,
            path ++ [:inputs],
            "action #{inspect(action_id)} inputs must be a map keyed by input id",
            action: action_id,
            expected: :map,
            actual: Core.value_type(inputs)
          )
          | errors
        ]
    end
  end

  defp validate_action_input_id(errors, _action_id, input_id, _path)
       when (is_atom(input_id) and not is_nil(input_id)) or
              (is_binary(input_id) and input_id != ""),
       do: errors

  defp validate_action_input_id(errors, action_id, input_id, path) do
    [
      Core.error(
        :invalid_action_input_id,
        path,
        "action input ids must be non-empty atoms or strings",
        action: action_id,
        input: input_id
      )
      | errors
    ]
  end

  defp validate_action_input_spec(errors, action_id, input_id, spec, path)
       when is_map(spec) do
    errors
    |> validate_action_input_type(action_id, input_id, Core.map_value(spec, :type), path)
    |> validate_action_input_required(action_id, input_id, Core.map_value(spec, :required), path)
  end

  defp validate_action_input_spec(errors, action_id, input_id, spec, path) do
    [
      Core.error(
        :invalid_action_input_spec,
        path,
        "action input specifications must be maps",
        action: action_id,
        input: input_id,
        actual: Core.value_type(spec)
      )
      | errors
    ]
  end

  defp validate_action_input_type(errors, _action_id, _input_id, nil, _path), do: errors

  defp validate_action_input_type(errors, _action_id, _input_id, type, _path)
       when (is_atom(type) and not is_nil(type)) or (is_binary(type) and type != ""),
       do: errors

  defp validate_action_input_type(errors, action_id, input_id, type, path) do
    [
      Core.error(
        :invalid_action_input_type,
        path ++ [:type],
        "action input types must be non-empty atoms or strings",
        action: action_id,
        input: input_id,
        actual: type
      )
      | errors
    ]
  end

  defp validate_action_input_required(errors, _action_id, _input_id, value, _path)
       when value in [nil, true, false],
       do: errors

  defp validate_action_input_required(errors, action_id, input_id, value, path) do
    [
      Core.error(
        :invalid_action_input_required,
        path ++ [:required],
        "action input required must be boolean",
        action: action_id,
        input: input_id,
        actual: value
      )
      | errors
    ]
  end

  def validate_action_eligibility_field(errors, action_id, action, path, source) do
    selection = Core.map_value(action, :selection)
    field = if is_map(selection), do: Core.map_value(selection, :eligibility_field)

    cond do
      is_nil(field) ->
        errors

      not (is_atom(field) or is_binary(field)) or String.contains?(to_string(field), ".") ->
        [
          Core.error(
            :invalid_action_eligibility_field,
            path ++ [:selection, :eligibility_field],
            "action #{inspect(action_id)} eligibility_field must name a direct source field"
          )
          | errors
        ]

      true ->
        validate_boolean_eligibility_field(source, field, errors, path, action_id)
    end
  end

  def validate_action_capability(errors, action_id, action, path, capabilities) do
    case Core.map_value(action, :capability) do
      nil ->
        errors

      capability when is_atom(capability) or is_binary(capability) ->
        if is_map(capabilities) and Core.fetch_key(capabilities, capability) != :error do
          errors
        else
          [
            Core.error(
              :action_capability_not_found,
              path ++ [:capability],
              "action #{inspect(action_id)} references missing capability #{inspect(capability)}",
              action: action_id,
              capability: capability
            )
            | errors
          ]
        end

      capability ->
        [
          Core.error(
            :invalid_action_capability,
            path ++ [:capability],
            "action #{inspect(action_id)} capability must be an atom or string",
            expected: "atom or string",
            actual: Core.value_type(capability),
            action: action_id,
            capability: capability
          )
          | errors
        ]
    end
  end

  def validate_action_preconditions(errors, action_id, action, path, field_index) do
    case ActionPreconditions.normalize(Core.map_value(action, :preconditions)) do
      {:ok, preconditions} ->
        validate_action_precondition_fields(preconditions, errors, field_index, path, action_id)

      {:error, error} ->
        [
          Core.error(
            error.code,
            path ++ [:preconditions] ++ error.path,
            "action #{inspect(action_id)}: #{error.message}",
            action: action_id
          )
          | errors
        ]
    end
  end

  def validate_action_transition(errors, action_id, action, path, writes, field_index) do
    transition = Core.map_value(action, :transition)
    action_type = Core.map_value(action, :type)

    cond do
      is_nil(transition) and transition_action_type?(action_type) ->
        [
          Core.error(
            :action_missing_transition,
            path ++ [:transition],
            "transition action #{inspect(action_id)} must declare a direct transition map",
            action: action_id
          )
          | errors
        ]

      is_nil(transition) ->
        errors

      is_map(transition) ->
        errors
        |> validate_action_transition_required_keys(action_id, transition, path ++ [:transition])
        |> validate_action_transition_field(action_id, transition, path, field_index)
        |> validate_action_transition_states(action_id, transition, path)
        |> validate_action_transition_edge(action_id, transition, path, writes, field_index)

      true ->
        [
          Core.error(
            :invalid_action_transition,
            path ++ [:transition],
            "action #{inspect(action_id)} transition must be a map with :field, :from, and :to",
            expected: :map,
            actual: Core.value_type(transition),
            action: action_id
          )
          | errors
        ]
    end
  end

  def validate_action_transition_required_keys(errors, action_id, transition, path) do
    missing_keys = Enum.reject([:field, :from, :to], &Core.has_key?(transition, &1))

    case missing_keys do
      [] ->
        errors

      _ ->
        [
          Core.error(
            :action_transition_missing_required_keys,
            path,
            "action #{inspect(action_id)} transition is missing required keys #{inspect(missing_keys)}",
            action: action_id,
            keys: missing_keys
          )
          | errors
        ]
    end
  end

  def validate_action_transition_field(errors, action_id, transition, path, field_index) do
    case Core.map_value(transition, :field) do
      nil ->
        errors

      field when is_atom(field) or is_binary(field) ->
        if Core.known_field?(field_index, field) do
          errors
        else
          [
            Core.error(
              :action_transition_field_not_found,
              path ++ [:transition, :field],
              "action #{inspect(action_id)} transition field #{inspect(field)} is not defined in source, schemas, or custom columns",
              action: action_id,
              field: field
            )
            | errors
          ]
        end

      field ->
        [
          Core.error(
            :invalid_action_transition_field,
            path ++ [:transition, :field],
            "action #{inspect(action_id)} transition field must be an atom or string",
            expected: "atom or string",
            actual: Core.value_type(field),
            action: action_id,
            field: field
          )
          | errors
        ]
    end
  end

  def validate_action_transition_states(errors, action_id, transition, path) do
    errors
    |> validate_action_transition_state(
      action_id,
      Core.map_value(transition, :from),
      path ++ [:transition, :from],
      :from
    )
    |> validate_action_transition_state(
      action_id,
      Core.map_value(transition, :to),
      path ++ [:transition, :to],
      :to
    )
  end

  def validate_action_transition_state(errors, _action_id, nil, _path, _state_key), do: errors

  def validate_action_transition_state(errors, _action_id, state, _path, _state_key)
      when is_atom(state) or is_binary(state),
      do: errors

  def validate_action_transition_state(errors, action_id, state, path, state_key) do
    [
      Core.error(
        :invalid_action_transition_state,
        path,
        "action #{inspect(action_id)} transition #{inspect(state_key)} state must be an atom or string",
        expected: "atom or string",
        actual: Core.value_type(state),
        action: action_id,
        state: state,
        state_key: state_key
      )
      | errors
    ]
  end

  def validate_action_transition_edge(errors, action_id, transition, path, writes, field_index) do
    field = Core.map_value(transition, :field)
    from_state = Core.map_value(transition, :from)
    to_state = Core.map_value(transition, :to)

    if Core.field_ref?(field) and Core.known_field?(field_index, field) and state_ref?(from_state) and
         state_ref?(to_state) do
      transitions = Core.map_value(writes, :transitions)

      if is_map(transitions) and transition_edge?(transitions, field, from_state, to_state) do
        errors
      else
        [
          Core.error(
            :action_transition_edge_not_found,
            path ++ [:transition],
            "action #{inspect(action_id)} transition edge #{inspect(field)} #{inspect(from_state)} -> #{inspect(to_state)} is not declared in writes.transitions",
            action: action_id,
            field: field,
            from: from_state,
            to: to_state
          )
          | errors
        ]
      end
    else
      errors
    end
  end

  def validate_action_execution(errors, action_id, action, path, events) do
    transition = Core.map_value(action, :transition)
    action_type = Core.map_value(action, :type)
    execution = Core.map_value(action, :execution)

    cond do
      execution_operation_shape_errors(execution, path) != [] ->
        execution_operation_shape_errors(execution, path) ++ errors

      is_map(execution) and event_stream_execution?(execution) ->
        validate_event_stream_execution(errors, action_id, execution, events, path)

      is_nil(transition) and not transition_action_type?(action_type) ->
        errors

      true ->
        validate_direct_action_execution(errors, action_id, action, path)
    end
  end

  @doc false
  def execution_operation_shape_errors(execution, path) do
    operation = if is_map(execution), do: Core.map_value(execution, :operation)

    if is_map(operation) or is_list(operation),
      do: [
        Core.error(
          :invalid_action_execution_operation,
          path ++ [:execution, :operation],
          "action execution operation must be a scalar name"
        )
      ],
      else: []
  end

  def validate_event_stream_execution(errors, action_id, execution, events, path) do
    errors
    |> validate_event_stream_aggregate(action_id, execution, path)
    |> validate_event_stream_bounded_context(action_id, execution, path)
    |> validate_event_stream_id(action_id, execution, path)
    |> validate_event_stream_consistency(action_id, execution, path)
    |> validate_event_stream_possible_events(action_id, execution, events, path)
    |> validate_event_stream_write_keys(action_id, execution, path)
  end

  def validate_event_stream_bounded_context(errors, action_id, execution, path) do
    case Core.map_value(execution, :bounded_context) do
      context
      when (is_atom(context) or is_binary(context)) and context not in ["", nil] ->
        errors

      context ->
        [
          Core.error(
            :invalid_event_stream_bounded_context,
            path ++ [:execution, :bounded_context],
            "event-stream action #{inspect(action_id)} must name a non-empty bounded context",
            action: action_id,
            actual: context
          )
          | errors
        ]
    end
  end

  def validate_event_stream_aggregate(errors, action_id, execution, path) do
    case Core.map_value(execution, :aggregate) do
      aggregate
      when (is_atom(aggregate) or is_binary(aggregate)) and aggregate not in ["", nil] ->
        errors

      aggregate ->
        [
          Core.error(
            :invalid_event_stream_aggregate,
            path ++ [:execution, :aggregate],
            "event-stream action #{inspect(action_id)} must name a non-empty aggregate",
            action: action_id,
            actual: aggregate
          )
          | errors
        ]
    end
  end

  def validate_event_stream_id(errors, action_id, execution, path) do
    stream_id = Core.map_value(execution, :stream_id)

    if valid_stream_id_spec?(stream_id) do
      errors
    else
      [
        Core.error(
          :invalid_event_stream_id,
          path ++ [:execution, :stream_id],
          "event-stream action #{inspect(action_id)} must declare a stream id or a target/input/context field reference",
          action: action_id,
          actual: stream_id
        )
        | errors
      ]
    end
  end

  def validate_event_stream_consistency(errors, action_id, execution, path) do
    case Core.map_value(execution, :consistency) do
      consistency when consistency in [:expected_version, "expected_version"] ->
        errors

      consistency ->
        [
          Core.error(
            :invalid_event_stream_consistency,
            path ++ [:execution, :consistency],
            "event-stream action #{inspect(action_id)} must use expected-version consistency",
            action: action_id,
            expected: :expected_version,
            actual: consistency
          )
          | errors
        ]
    end
  end

  def validate_event_stream_possible_events(errors, action_id, execution, events, path) do
    case Core.map_value(execution, :possible_events) do
      possible_events when is_list(possible_events) and possible_events != [] ->
        validate_possible_event_list(possible_events, errors, events, path, action_id)

      possible_events ->
        [
          Core.error(
            :invalid_action_possible_events,
            path ++ [:execution, :possible_events],
            "event-stream action #{inspect(action_id)} must declare a non-empty possible_events list",
            action: action_id,
            actual: possible_events
          )
          | errors
        ]
    end
  end

  def validate_event_stream_write_keys(errors, action_id, execution, path) do
    forbidden = Enum.filter([:operation, :set], &Core.has_key?(execution, &1))

    if forbidden == [] do
      errors
    else
      [
        Core.error(
          :event_stream_execution_has_write_keys,
          path ++ [:execution],
          "event-stream action #{inspect(action_id)} cannot declare direct Updato write keys",
          action: action_id,
          keys: forbidden
        )
        | errors
      ]
    end
  end

  def validate_direct_action_execution(errors, action_id, action, path) do
    case Core.map_value(action, :execution) do
      nil ->
        errors

      execution when is_map(execution) ->
        errors
        |> validate_action_execution_kind(action_id, execution, path)
        |> validate_action_execution_operation(action_id, execution, path)
        |> validate_action_execution_set(action_id, action, execution, path)

      execution ->
        [
          Core.error(
            :invalid_action_execution,
            path ++ [:execution],
            "action #{inspect(action_id)} execution must be a map",
            expected: :map,
            actual: Core.value_type(execution),
            action: action_id
          )
          | errors
        ]
    end
  end

  def validate_action_execution_kind(errors, action_id, execution, path) do
    case Core.map_value(execution, :kind) do
      nil ->
        errors

      kind when kind in [:updato, "updato"] ->
        errors

      kind ->
        [
          Core.error(
            :invalid_action_execution_kind,
            path ++ [:execution, :kind],
            "action #{inspect(action_id)} direct transition execution currently supports only :updato",
            expected: :updato,
            actual: kind,
            action: action_id
          )
          | errors
        ]
    end
  end

  def validate_action_execution_operation(errors, action_id, execution, path) do
    case Core.map_value(execution, :operation) do
      nil ->
        errors

      operation when operation in [:update, "update"] ->
        errors

      operation ->
        [
          Core.error(
            :invalid_action_execution_operation,
            path ++ [:execution, :operation],
            "action #{inspect(action_id)} direct transition execution currently supports only :update",
            expected: :update,
            actual: operation,
            action: action_id
          )
          | errors
        ]
    end
  end

  def validate_action_execution_set(errors, action_id, action, execution, path) do
    transition = Core.map_value(action, :transition)

    case Core.map_value(execution, :set) do
      nil ->
        errors

      set when is_map(set) and is_map(transition) ->
        field = Core.map_value(transition, :field)
        to_state = Core.map_value(transition, :to)

        if Core.field_ref?(field) and state_ref?(to_state) and
             execution_sets_transition?(set, field, to_state) do
          errors
        else
          [
            Core.error(
              :action_execution_set_mismatch,
              path ++ [:execution, :set],
              "action #{inspect(action_id)} execution set must set the transition field to the target state",
              action: action_id,
              field: field,
              to: to_state
            )
            | errors
          ]
        end

      set when is_map(set) ->
        errors

      set ->
        [
          Core.error(
            :invalid_action_execution_set,
            path ++ [:execution, :set],
            "action #{inspect(action_id)} execution set must be a map",
            expected: :map,
            actual: Core.value_type(set),
            action: action_id
          )
          | errors
        ]
    end
  end

  def transition_action_type?(type), do: type in [:transition, "transition"]

  def transition_edge?(transitions, field, from_state, to_state) do
    with {:ok, graph} when is_map(graph) <- Core.fetch_key(transitions, field),
         {:ok, target_states} when is_list(target_states) <- Core.fetch_key(graph, from_state) do
      Enum.any?(target_states, &(Core.field_id(&1) == Core.field_id(to_state)))
    else
      _ -> false
    end
  end

  def execution_sets_transition?(set, field, to_state) do
    case Core.fetch_key(set, field) do
      {:ok, value} -> Core.field_id(value) == Core.field_id(to_state)
      :error -> false
    end
  end

  def event_stream_execution?(execution) do
    Core.map_value(execution, :kind) in [:event_stream, "event_stream"]
  end

  def valid_stream_id_spec?(value) when is_atom(value), do: true
  def valid_stream_id_spec?(value) when is_binary(value), do: value != ""

  def valid_stream_id_spec?({source, field}) do
    source in [:target, :input, :context, "target", "input", "context"] and
      valid_identifier?(field)
  end

  def valid_stream_id_spec?([source, field]) do
    valid_stream_id_spec?({source, field})
  end

  def valid_stream_id_spec?(%{} = value) do
    valid_stream_id_spec?({Core.map_value(value, :source), Core.map_value(value, :field)})
  end

  def valid_stream_id_spec?(_value), do: false

  def valid_identifier?(value) when is_atom(value), do: true
  def valid_identifier?(value) when is_binary(value), do: value != ""
  def valid_identifier?(_value), do: false

  def state_ref?(state), do: is_atom(state) or is_binary(state)

  defp validate_boolean_eligibility_field(source, field, errors, path, action_id) do
    columns = Core.map_value(source, :columns) || %{}

    column =
      Enum.find_value(columns, fn {key, value} ->
        if Core.field_id(key) == Core.field_id(field), do: value
      end)

    if is_map(column) and Core.map_value(column, :type) in [:boolean, "boolean"] do
      errors
    else
      [
        Core.error(
          :invalid_action_eligibility_field,
          path ++ [:selection, :eligibility_field],
          "action #{inspect(action_id)} eligibility_field must reference a boolean source field"
        )
        | errors
      ]
    end
  end

  defp validate_action_precondition_fields(preconditions, errors, field_index, path, action_id) do
    preconditions
    |> Enum.with_index()
    |> Enum.reject(fn {precondition, _index} -> Map.has_key?(precondition, :filter) end)
    |> Enum.reduce(errors, fn {precondition, index}, acc ->
      if Core.known_field?(field_index, precondition.field) do
        acc
      else
        [
          Core.error(
            :action_precondition_field_not_found,
            path ++ [:preconditions, index, :field],
            "action #{inspect(action_id)} precondition field #{inspect(precondition.field)} is not defined in source, schemas, or custom columns",
            action: action_id,
            field: precondition.field
          )
          | acc
        ]
      end
    end)
  end

  defp validate_possible_event_list(possible_events, errors, events, path, action_id) do
    Enum.reduce(possible_events, errors, fn event_id, acc ->
      if valid_identifier?(event_id) and Core.fetch_key(events, event_id) != :error do
        acc
      else
        [
          Core.error(
            :action_event_not_found,
            path ++ [:execution, :possible_events],
            "event-stream action #{inspect(action_id)} references an unknown event",
            action: action_id,
            event: event_id
          )
          | acc
        ]
      end
    end)
  end
end
