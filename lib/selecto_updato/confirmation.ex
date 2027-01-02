defmodule SelectoUpdato.Confirmation do
  @moduledoc """
  A person's yes to one planned action.

  An action whose domain has `confirmation: %{required: true}` is refused until the host says
  who confirmed it, and carried out only if it still is what that person was shown. The
  preview gives a `t:review/0`; the host hands its token back in the option `:confirmed` of
  `SelectoUpdato.execute/2`. See `docs/confirmation.md`.
  """

  alias Selecto.Domain.Contract.Shared.Core, as: M
  alias Selecto.Domain.{LookupVisibility, Redaction}
  alias Selecto.RowRevision
  alias Selecto.Write.{Preview, RecordRequest, RecordState}
  alias SelectoUpdato.{ActionPlan, Error, Operation, WriteContract}

  @typedoc """
  What a person has to see before they confirm an action.

  `row` has the fields of the stored row that the domain shows for this, and `rows` those of
  each row of a list, in the order of their primary keys. An insert has neither. `token`
  stands for the table, the planned action, the tenant and those rows, and holds no value of
  them.
  """
  @type review :: %{
          required(:token) => String.t(),
          optional(:row) => %{String.t() => term()},
          optional(:rows) => [%{String.t() => term()}]
        }

  @doc false
  # What an operation carries: `token` is what the person confirmed, or nil in a preview,
  # which sends the rows to `reply`.
  defstruct [:identity, :fields, :list?, :token, :reply]

  @doc false
  def required?(confirmation),
    do:
      is_map(confirmation) and
        match?({:ok, value} when value != false, M.fetch_key(confirmation, :required))

  @doc false
  # The policy that a planned operation carries, checked where it is compiled: a host that
  # runs the authorized operation on its own needs the confirmation as well.
  def admitted(%Operation{action_policy: policy, confirmation: guard}, :execute)
      when is_nil(guard) or is_nil(guard.token) do
    if policy[:confirmation_required],
      do: needed(policy[:action]),
      else: :ok
  end

  def admitted(_operation, _phase), do: :ok

  @doc false
  # The authorized plan with what its operation has to compare.
  def admit(%ActionPlan{} = plan, context, opts) do
    given = Keyword.get(opts, :confirmed)

    cond do
      Keyword.has_key?(opts, :review) ->
        invalid("a review belongs to a preview")

      is_nil(given) and required?(plan.confirmation) ->
        needed(plan.action)

      is_nil(given) ->
        {:ok, plan}

      not given?(given) ->
        invalid("a confirmation names a person and has the token of a review")

      true ->
        with {:ok, guard} <- guard(plan, context),
             do: {:ok, attach(plan, %{guard | token: M.map_value(given, :token)})}
    end
  end

  @doc false
  # Runs the preview of an authorized plan and adds the review, if one is wanted.
  def review(%ActionPlan{} = plan, context, opts, preview) do
    cond do
      Keyword.has_key?(opts, :confirmed) ->
        invalid("a preview is not confirmed")

      not (required?(plan.confirmation) or Keyword.get(opts, :review, false) == true) ->
        preview.(plan)

      true ->
        with {:ok, guard} <- guard(plan, context), do: review_with(plan, guard, preview)
    end
  end

  defp review_with(plan, guard, preview) do
    reply = {self(), make_ref()}
    result = plan |> attach(%{guard | reply: reply}) |> preview.()

    case {result, received(reply, nil)} do
      {{:ok, _shown}, nil} ->
        error(
          :action_confirmation_unsupported,
          "the action's adapter did not preview the operation of the plan",
          %{action: plan.action}
        )

      {_result, review} ->
        put_review(result, review)
    end
  end

  # An adapter may read the rows again. What it read last is what its preview is about.
  defp received({_pid, ref} = reply, last) do
    receive do
      {^ref, review} -> received(reply, review)
    after
      0 -> last
    end
  end

  defp put_review({:ok, %Preview{} = shown}, review), do: {:ok, %{shown | review: review}}

  defp put_review({:ok, shown}, review) when is_non_struct_map(shown),
    do: {:ok, Map.put(shown, :review, review)}

  defp put_review({:ok, _shown}, _review),
    do:
      error(
        :action_confirmation_unsupported,
        "the adapter's preview has no place for a review",
        %{}
      )

  defp put_review(error, _review), do: error

  defp attach(plan, guard),
    do: %{plan | operation_builder: %{plan.operation_builder | confirmation: guard}}

  defp guard(%ActionPlan{operation_builder: %Operation{} = operation} = plan, context) do
    guard = %__MODULE__{
      identity: identity(plan, operation, context),
      fields: fields(operation.domain, plan.confirmation)
    }

    cond do
      plan.collection_operations not in [nil, %{}] or operation.type == :upsert or
        is_map_key(operation.action_policy || %{}, :document) or nested?(operation) ->
        unsupported(plan.action)

      operation.type == :insert ->
        {:ok, guard}

      match?({:exactly, _count}, plan.expected_cardinality) ->
        {:ok, %{guard | list?: listed?(plan.target)}}

      true ->
        unsupported(plan.action)
    end
  end

  defp guard(plan, _context), do: unsupported(plan.action)

  # The target of the action, and not a condition on its key, says whether it names a list.
  defp listed?(target), do: is_map(target) and match?({:ok, _ids}, M.fetch_key(target, :ids))

  # A nested write changes rows that nobody is shown.
  defp nested?(operation) do
    relationships = M.map_value(M.map_value(operation.domain, :writes) || %{}, :relationships)
    names = MapSet.new(Map.keys(relationships || %{}), &to_string/1)

    Enum.any?(
      Map.keys(operation.attrs || %{}) ++ Map.keys(operation.changes || %{}),
      &MapSet.member?(names, to_string(&1))
    )
  end

  # Two hosts that ask for the same, with other limits, get the same. The rows that the
  # target names are in the filters.
  defp identity(plan, operation, context) do
    tenant = SelectoUpdato.Tenant.execution_context_tenant(context) || %{}

    {"selecto.action_confirmation.v1", table(operation.domain), text(tenant[:tenant_id]),
     plan.action, plan.operation, plan.inputs, plan.variant, plan.execution_case, plan.changes,
     plan.filters, plan.expected_cardinality}
  end

  # A yes of one site is none of another. A table with the tenant alone has no more than that.
  defp scoped(guard, %{scope: %{site_pin: %{field: field, values: values}}}),
    do:
      {guard.identity, to_string(field),
       values |> List.wrap() |> Enum.map(&text/1) |> Enum.sort()}

  defp scoped(guard, _contract), do: guard.identity

  defp table(domain), do: domain |> M.map_value(:source) |> WriteContract.relation_name()

  defp text(nil), do: nil
  defp text(value), do: to_string(value)

  # The stored fields that a person sees: those of `show`, or all that the domain shows.
  defp fields(domain, confirmation) do
    case is_map(confirmation) && M.map_value(confirmation, :show) do
      fields when is_list(fields) -> Enum.map(fields, &to_string/1)
      _all -> shown(domain)
    end
  end

  defp shown(domain) do
    source = M.map_value(domain, :source)
    hidden = Redaction.root_fields(domain)

    for {field, column} <- M.map_value(source, :columns) || %{},
        not is_map(column) or is_nil(M.map_value(column, :computed)),
        field = to_string(field),
        not MapSet.member?(hidden, field),
        not LookupVisibility.marked?(source, field),
        uniq: true,
        do: field
  end

  @doc false
  # Reads the rows of the write under its whole condition, and compares or shows them. In
  # the write, the adapter keeps them locked until its transaction ends.
  def check(%Operation{confirmation: nil}, _contract, predicate, _context, _opts),
    do: {:ok, predicate}

  def check(
        %Operation{confirmation: guard, type: :insert} = operation,
        contract,
        predicate,
        _,
        _
      ),
      do: answer(guard, operation, predicate, [], token(scoped(guard, contract), []))

  def check(%Operation{confirmation: guard} = operation, contract, predicate, context, opts) do
    key = to_string(M.map_value(contract.source, :primary_key))
    provider = opts[:record_state_provider]

    with {:ok, targets} <- targets(operation, predicate, key),
         :ok <- readable(provider),
         {:ok, rows} <-
           read(operation, contract, targets, predicate, key, provider, context, opts) do
      found = token(scoped(guard, contract), Enum.map(rows, &stored(&1, [key | guard.fields])))
      answer(guard, operation, predicate, rows, found)
    end
  end

  # An insert has no row to show.
  defp answer(%{token: nil, reply: {pid, ref}}, %{type: :insert}, predicate, [], found) do
    send(pid, {ref, %{token: found}})
    {:ok, predicate}
  end

  defp answer(%{token: nil, reply: {pid, ref}} = guard, _operation, predicate, rows, found) do
    rows = Enum.map(rows, &Map.new(guard.fields, fn field -> {field, get(&1, field)} end))
    shown = if guard.list?, do: %{rows: rows}, else: %{row: hd(rows)}
    send(pid, {ref, Map.put(shown, :token, found)})
    {:ok, predicate}
  end

  defp answer(guard, operation, predicate, _rows, found) do
    if same?(found, guard.token), do: {:ok, predicate}, else: outdated(action(operation))
  end

  defp readable(provider) when is_function(provider, 1), do: :ok

  defp readable(_none),
    do:
      error(
        :write_capability_missing,
        "the adapter cannot compare a row with what was confirmed",
        %{
          missing: [:row_revision]
        }
      )

  # The keys that every condition on the primary key allows. They have to be as many as the
  # action names, or a row of it is out of reach.
  defp targets(%{expected_cardinality: {:exactly, count}} = operation, predicate, key) do
    case named(predicate, key) do
      [] ->
        unsupported(action(operation))

      [first | more] ->
        keys =
          more |> Enum.reduce(first, &Enum.filter(&2, fn key -> key in &1 end)) |> Enum.uniq()

        if length(keys) == count, do: {:ok, Enum.sort(keys)}, else: missing(operation, count)
    end
  end

  defp targets(operation, _predicate, _key), do: unsupported(action(operation))

  defp named({:and, parts}, key), do: Enum.flat_map(parts, &named(&1, key))

  defp named({:eq, {:field, field}, {:literal, value}}, key) when not is_nil(value),
    do: if(to_string(field) == key, do: [[value]], else: [])

  defp named({:in, {:field, field}, values}, key) when is_list(values) do
    literals = for {:literal, value} <- values, not is_nil(value), do: value
    if to_string(field) == key and length(literals) == length(values), do: [literals], else: []
  end

  defp named(_other, _key), do: []

  defp read(operation, contract, targets, predicate, key, provider, context, opts) do
    Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, rows} ->
      one = {:and, [predicate, {:eq, {:field, key}, {:literal, target}}]}

      with {:ok, {scope, metadata}} <- Keyword.fetch!(opts, :record_state_scope).(one),
           {:ok, %RecordState{complete?: true, exists?: true, protection: protection} = state}
           when protection in [:locked, :serializable] <-
             provider.(%RecordRequest{
               operation: :update,
               relation: WriteContract.relation_name(contract.source),
               predicate: scope,
               metadata: metadata,
               context: context,
               fields: Enum.uniq([key | operation.confirmation.fields]),
               candidate: false
             }) do
        {:cont, {:ok, [state.values | rows]}}
      else
        {:error, %{type: :cardinality_mismatch}} -> {:halt, missing(operation, length(targets))}
        {:error, error} -> {:halt, {:error, error}}
        _unprotected -> {:halt, readable(nil)}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  # A row to which the action does not apply any more is not what the person was shown.
  defp missing(%{confirmation: %{reply: nil}} = operation, _count),
    do: outdated(action(operation))

  defp missing(operation, count),
    do:
      error(:cardinality_mismatch, "the action does not apply to every row that it names", %{
        action: action(operation),
        expected: count
      })

  defp stored(values, fields),
    do: for(field <- Enum.uniq(fields), do: {field, RowRevision.canonical(get(values, field))})

  defp get(values, field) do
    case M.fetch_key(values, field) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "the adapter did not read the field #{field}"
    end
  end

  defp token(identity, rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary({identity, rows}, [:deterministic]))
    "sc1_" <> Base.url_encode64(digest, padding: false)
  end

  defp same?(left, right), do: RowRevision.secure_equal?(left, right)

  defp given?(%{} = given) do
    by = M.map_value(given, :by)
    token = M.map_value(given, :token)

    is_binary(by) and String.trim(by) != "" and is_binary(token) and
      Regex.match?(~r/\Asc1_[A-Za-z0-9_-]{43}\z/, token)
  end

  defp given?(_given), do: false

  defp action(%Operation{action_policy: policy}), do: M.map_value(policy || %{}, :action)

  defp needed(action),
    do:
      error(:action_needs_confirmation, "a person has to confirm this action", %{action: action})

  defp outdated(action),
    do:
      error(
        :action_confirmation_outdated,
        "the action or a row of it is not what the person was shown",
        %{
          action: action
        }
      )

  defp unsupported(action),
    do:
      error(
        :action_confirmation_unsupported,
        "only an insert, or an update or delete of rows by their primary keys, can be confirmed",
        %{action: action}
      )

  defp invalid(message), do: error(:invalid_action_confirmation, message, %{})

  defp error(code, message, details),
    do: {:error, Error.new(code, message, details: Map.put(details, :code, code))}

  @doc false
  # Only an action is confirmed. ActionExecutionAdapter takes these options from its own.
  def for_action(opts) do
    if Keyword.has_key?(opts, :confirmed) or Keyword.has_key?(opts, :review),
      do: invalid("only an action is reviewed and confirmed"),
      else: :ok
  end

  @doc false
  # What is wrong with the declarations, when a domain is loaded.
  def errors(domain) do
    actions = M.map_value(domain, :actions)

    for {id, action} <- if(is_map(actions), do: actions, else: %{}),
        is_map(action),
        {key, {:ok, confirmation}} <- [{:confirmation, declared(action)}],
        {member, message} <- faults(domain, confirmation),
        do:
          M.error(
            :invalid_action_confirmation,
            [:actions, id, key] ++ List.wrap(member),
            message,
            action: id
          )
  end

  defp declared(action) do
    with :error <- M.fetch_key(action, :confirmation), do: M.fetch_key(action, :confirm)
  end

  defp faults(_domain, nil), do: []

  defp faults(domain, confirmation) when is_map(confirmation),
    do: required_faults(confirmation) ++ show_faults(domain, confirmation)

  defp faults(_domain, _confirmation), do: [{nil, "confirmation must be a map"}]

  defp required_faults(confirmation) do
    case M.fetch_key(confirmation, :required) do
      {:ok, value} when not is_boolean(value) ->
        [{:required, "confirmation.required must be true or false"}]

      _valid ->
        []
    end
  end

  defp show_faults(domain, confirmation) do
    case M.fetch_key(confirmation, :show) do
      :error ->
        []

      {:ok, [_ | _] = fields} ->
        names = for field <- fields, is_atom(field) or is_binary(field), do: to_string(field)

        if length(names) == length(fields) and names == Enum.uniq(names) and
             names -- shown(domain) == [],
           do: [],
           else: [
             {:show,
              "confirmation.show takes stored fields of the domain's own table that it does not hide, each once"}
           ]

      {:ok, _other} ->
        [{:show, "confirmation.show must be a list of fields"}]
    end
  end
end
