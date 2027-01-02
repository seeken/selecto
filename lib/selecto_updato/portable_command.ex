defmodule SelectoUpdato.PortableCommand do
  @moduledoc false

  alias Selecto.Builder.ExactCompare
  alias Selecto.Builder.Instant
  alias Selecto.Domain
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Ownership
  alias Selecto.Domain.Redaction
  alias Selecto.Domain.TableFilters
  alias Selecto.Domain.Values, as: DomainValues
  alias Selecto.Domain.WriteContract
  alias Selecto.SqlName
  alias Selecto.Tenant.Scope
  alias Selecto.Write.{AssociationRows, Command, RecordRequest, SharedContract}

  alias SelectoUpdato.{
    ColumnLimits,
    ActionAuthorization,
    AssignmentShape,
    ChoiceMembership,
    Confirmation,
    Error,
    FilterTimes,
    Limits,
    Mutation,
    NestedGraph,
    Operation,
    PlannedOperation,
    QueryEnforcement,
    RuleValidation,
    Tenant,
    Upsert
  }

  @spec compile(Operation.t() | PlannedOperation.t(), keyword()) ::
          {:ok, Command.t() | Selecto.Write.Graph.t(), map()} | {:error, Error.t()}
  def compile(operation, opts \\ [])

  def compile(operation, opts), do: compile_internal(operation, public_options(opts))

  # The internal compilers take the contract their caller already holds for the
  # operation's domain (`WriteContract.known/2`). It is an argument, not an
  # option, so `compile/2` callers cannot supply one, and it is used only when
  # it was compiled from exactly `operation.domain`.
  @doc false
  def compile_internal(operation, opts \\ [], known \\ nil)

  def compile_internal(%Operation{} = operation, opts, known) when is_list(opts) do
    Selecto.Rule.Budget.with_scope(fn -> compile_scoped(operation, opts, known) end)
  end

  def compile_internal(%PlannedOperation{}, _opts, _known) do
    {:error,
     Error.new(:authorization, "Opaque planned operations cannot be compiled directly",
       details: %{code: :opaque_planned_operation}
     )}
  end

  @doc false
  def public_options(opts) do
    Keyword.drop(opts, [
      :protected_rule_transaction?,
      :graph_bound_fields,
      :candidate_state_provider,
      :record_state_provider,
      :rule_candidate_provider,
      :upsert_candidate_provider,
      :protected_upsert_candidates?,
      :native_rule_candidate?,
      :require_protected_record_state,
      :record_state_ownership,
      :record_state_request,
      :candidate_parent_command,
      :collection_rule_operation,
      :collection_field_types,
      :collection_fields,
      :collection_parent_field_types,
      :collection_scope_predicate,
      :collection_scope_columns,
      :collection_association,
      :collection_ownership,
      :association,
      :collection_path,
      :collection_delete_missing,
      :graph_root_tenant,
      :graph_limits,
      :rule_candidate_types,
      :rule_candidate_fields,
      :rule_candidate_relation,
      :rule_candidate_dependency_fields,
      :upsert_choice_candidate?
    ])
  end

  @doc false
  @spec requires_prepared_record_state?(Operation.t(), WriteContract.known() | nil) :: boolean()
  def requires_prepared_record_state?(operation, known \\ nil)

  def requires_prepared_record_state?(%Operation{type: type} = operation, _known)
      when type in [:update, :delete] and
             (not is_nil(operation.row_revision) or not is_nil(operation.confirmation)),
      do: true

  def requires_prepared_record_state?(%Operation{type: operation, domain: domain}, known)
      when operation in [:update, :upsert] do
    case WriteContract.compile(domain, known) do
      {:ok, contract} -> RuleValidation.requires_record_state?(operation, contract)
      _ -> false
    end
  end

  def requires_prepared_record_state?(%Operation{}, _known), do: false

  @doc false
  @spec compile_flat(Operation.t(), keyword()) ::
          {:ok, Command.t(), map()} | {:error, Error.t()}
  def compile_flat(%Operation{} = operation, opts \\ []) when is_list(opts) do
    result =
      with {:ok, contract} <- compile_contract(operation.domain),
           :ok <- SelectoUpdato.ReadOnlySource.check(contract, operation.type),
           :ok <- SelectoUpdato.DeclaredFlags.flat(contract, operation.type) do
        compile_flat_internal(operation, public_options(opts), {operation.domain, contract})
      end

    invalidate_rejected_action(operation, result)
  end

  @doc false
  def compile_flat_internal(%Operation{} = operation, opts, known \\ nil) when is_list(opts) do
    Selecto.Rule.Budget.with_scope(fn -> compile_flat_scoped(operation, opts, known) end)
  end

  defp compile_flat_scoped(operation, opts, known) do
    # Library-only path for graph bindings and adapter-derived state. The
    # contract always comes from the operation's own domain.
    result =
      with {:ok, contract} <- compile_contract(operation.domain, known) do
        do_compile_flat(operation, contract, opts)
      end

    invalidate_rejected_action(operation, result)
  end

  defp compile_scoped(%Operation{} = operation, opts, known) do
    result =
      with :ok <-
             SharedContract.preflight(
               operation,
               Keyword.get(opts, :storage_backend)
             ),
           {:ok, contract} <- compile_contract(operation.domain, known),
           :ok <- safe_paths(contract) do
        compile_nested_or_flat(operation, opts, {operation.domain, contract})
      end

    invalidate_rejected_action(operation, result)
  end

  # A malformed action can fail before the normal consumption step, including
  # phase/evidence checks and domain admission. These refusals must still burn
  # the identified grant; restoring the original builder cannot revive it.
  defp invalidate_rejected_action(%Operation{action_policy: policy}, {:error, _} = error)
       when is_map(policy) do
    if grant = map_value(policy, :authorization_grant) do
      _ = ActionAuthorization.consume(grant, %{rejected_action_operation: true})
    end

    error
  end

  defp invalidate_rejected_action(%Operation{}, result), do: result

  defp do_compile_flat(%Operation{} = operation, contract, opts, preflight_done? \\ false)
       when is_list(opts) do
    contract = SelectoUpdato.DeclaredFlags.bound_contract(contract, opts)
    native_constraints = RuleValidation.native_constraints(operation.type, contract)

    # Every flat write, a nested graph's root and children included, compiles
    # here: a read-only source is refused before any other step.
    with :ok <-
           if(preflight_done?,
             do: :ok,
             else: SelectoUpdato.ReadOnlySource.check(contract, operation.type)
           ),
         :ok <-
           if(preflight_done?,
             do: :ok,
             else: SharedContract.preflight(operation, Keyword.get(opts, :storage_backend))
           ),
         :ok <- ensure_trusted_filters_applied(operation, opts),
         :ok <- ensure_write_policy(contract, operation.type),
         :ok <- ensure_supported_operation(contract, operation.type),
         :ok <- ensure_readable_scope(contract),
         {:ok, operation} <- Upsert.apply_domain_conflict_policy(operation),
         :ok <- RuleValidation.ensure_supported_operation_rules(operation, contract),
         {:ok, context} <- trusted_context(operation, opts),
         contract = effective_tenant_contract(contract, operation, context, opts),
         :ok <- ensure_caller_filter(operation, contract, context),
         :ok <- validate_action_authorization(operation, context, opts),
         :ok <- Confirmation.admitted(operation, Keyword.get(opts, :action_phase)),
         :ok <- validate_authorization_context(operation, context, opts),
         :ok <- consume_action_authorization(operation, context, opts),
         :ok <- refuse_host_references(operation, contract, opts),
         {:ok, operation, contract} <- Selecto.HostBindings.prepare(operation, contract, context),
         :ok <- validate_operation_identifiers(operation, contract),
         {:ok, operation} <- normalize_input_operation(operation, contract),
         :ok <- validate_tenant_conflicts(operation, contract, context),
         :ok <- validate_upsert_filters(operation, contract, context),
         :ok <- validate_upsert_tenant_target(operation, contract, context),
         :ok <- validate_filter_visibility(operation, contract, context, opts),
         {:ok, query_predicate} <- QueryEnforcement.compile(operation, contract),
         {:ok, expected_cardinality} <- resolve_expected_cardinality(operation, contract),
         {:ok, returning} <- resolve_returning(operation, contract),
         {:ok, relation} <- relation(contract),
         {:ok, assignments} <- assignments(operation, contract, context),
         {:ok, assignments} <- pin_site_assignment(assignments, operation, contract, context),
         {:ok, assignments} <- root_tenant_assignment(assignments, operation, contract, context),
         {:ok, assignments} <-
           apply_foreign_key_sources(assignments, operation, contract, context, opts),
         {:ok, operation, assignments} <-
           known_choices(operation, contract, assignments, opts),
         :ok <- required_assignment_fields(assignments, operation, contract),
         :ok <- validate_upsert_required_mask(operation, contract, assignments),
         :ok <- validate_upsert_field_mask(operation, contract, assignments),
         {:ok, foreign_key_guards} <-
           foreign_key_guards(operation, contract, assignments, context, opts),
         {:ok, predicate} <- predicate(operation, contract, context, query_predicate),
         {:ok, predicate} <- keep_stored_tenant(predicate, operation, contract, assignments),
         {:ok, predicate} <- bind_filter_times(predicate, operation, opts),
         predicate = associated(predicate, operation, opts),
         state_opts =
           Keyword.put(
             opts,
             :record_state_scope,
             &record_state_scope(operation, contract, &1, context, opts)
           ),
         {:ok, predicate} <-
           Confirmation.check(operation, contract, predicate, context, state_opts),
         {:ok, predicate} <-
           Selecto.RowRevision.check(operation, contract, predicate, context, state_opts),
         {:ok, record_state_opts} <-
           record_state_options(
             operation,
             contract,
             relation,
             predicate,
             assignments,
             context,
             opts
           ),
         record_state_opts =
           opts
           |> Keyword.merge(record_state_opts)
           |> Keyword.put(:rule_candidate_relation, relation)
           |> Keyword.put(:rule_candidate_types, portable_field_types(contract))
           |> Keyword.put(:rule_candidate_fields, Map.keys(declared_field_types(contract)))
           |> Keyword.put(
             :upsert_choice_candidate?,
             operation.type == :upsert and choice_candidate?(operation)
           )
           |> Keyword.put(:context, context),
         {:ok, insert_admission} <-
           insert_admission(operation, contract, context, query_predicate, opts),
         command_attrs = %{
           operation: operation.type,
           relation: relation,
           predicate: predicate,
           expected_cardinality: expected_cardinality,
           returning: returning,
           native_constraints: native_constraints
         },
         {:ok, provisional} <-
           write_command(
             operation,
             contract,
             assignments,
             command_attrs,
             query_predicate,
             foreign_key_guards,
             insert_admission
           ),
         {:ok, assignments, upsert_proof} <-
           validate_storage_assignments(
             operation,
             contract,
             assignments,
             provisional,
             record_state_opts
           ),
         {:ok, assignments} <-
           normalized_assignment_policy(operation, contract, assignments, context),
         {:ok, assignments} <-
           apply_foreign_key_sources(assignments, operation, contract, context, opts),
         predicate <- normalized_write_once_predicate(operation, contract, assignments, predicate),
         {:ok, predicate} <- ColumnLimits.check(operation, contract, assignments, predicate),
         :ok <- validate_values_foreign_keys(operation.domain, assignments, relation),
         {:ok, command} <-
           final_command(
             provisional,
             operation,
             contract,
             assignments,
             %{command_attrs | predicate: predicate},
             query_predicate,
             insert_admission,
             context,
             opts
           ),
         {:ok, command} <- bind_assigned_times(command, operation, opts),
         :ok <-
           reject_pending_obligations(
             operation,
             contract,
             command,
             upsert_proof,
             record_state_opts
           ),
         :ok <- validate_choice_membership(operation, command, upsert_proof, context),
         :ok <-
           QueryEnforcement.validate_insert_candidate(
             operation,
             assignments,
             query_predicate,
             opts
           ),
         {:ok, command} <-
           put_post_image(command, operation, contract, context, query_predicate, opts),
         {:ok, command} <- put_reference_conditions(command, operation, contract, context, opts),
         command = put_stored_tenants(command, operation, contract, assignments),
         command = put_association(command, opts[:association]),
         command = put_written_key(command, contract),
         {:ok, command} <- put_caller_predicates(command, operation, contract, context, opts),
         {:ok, command} <- SelectoUpdato.DocumentAction.compile(operation, command, context),
         {:ok, command} <- Selecto.HostBindings.augment(command, operation, contract),
         {:ok, command} <-
           finalize_upsert_candidate(contract, command, upsert_proof, record_state_opts) do
      {:ok, command, context}
    else
      {:error, %Error{} = error} ->
        {:error, error}

      {:error, %Selecto.Write.Error{} = error} ->
        {:error, Error.new(error.type, error.message, details: error.details)}
    end
  end

  @doc false
  # Limits that cannot be told from the domain, so nothing is written.
  def ensure_readable_scope(%{scope_unreadable?: true}) do
    {:error,
     Error.new(:invalid_domain, "writes.scope and writes.scopes must be objects",
       details: %{path: [:writes, :scope]}
     )}
  end

  def ensure_readable_scope(%{scope_conflict?: false}), do: :ok

  def ensure_readable_scope(_contract) do
    {:error,
     Error.new(
       :conflicting_write_scope,
       "writes.scope and writes.scopes declare different limits",
       details: %{path: [:writes, :scopes]}
     )}
  end

  # Trusted required filters are never dropped: a compile reached without
  # the execution scope applying them (a direct PortableCommand.compile with
  # `required_filters:` or a context carrying them) is refused.
  # Graph children carry their root's trusted filters applied
  # (NestedGraph.bind_trusted_scope), so every compile, root or child, is
  # checked the same way; no option exempts one.
  defp ensure_trusted_filters_applied(operation, opts) do
    case Tenant.unapplied_required_filters(operation, opts) do
      [] ->
        :ok

      _filters ->
        {:error,
         Error.new(
           :invalid_tenant_scope,
           "trusted required filters must be applied by the execution scope",
           details: %{code: :trusted_required_filters_unapplied}
         )}
    end
  end

  # The stored row that an INSERT or UPDATE leaves must meet the host's required
  # conditions, whatever triggers, generated columns or the update's own
  # assignments did. The adapter checks the written rows under
  # `post_image.predicate` inside the write's transaction, and rolls back unless
  # every row matches.
  #
  # The conditions are taken from where the host gave them, never recovered from
  # the compiled predicate, as that also holds the caller's. An UPDATE may leave
  # those that `writes.scope.may_leave` of its domain frees, and what the caller
  # filters by. An INSERT is checked against its whole guard.
  defp put_post_image(
         %Command{} = command,
         %Operation{reference_only: true},
         _contract,
         _context,
         _query_predicate,
         _opts
       ),
       do: {:ok, command}

  defp put_post_image(
         %Command{operation: operation} = command,
         op,
         contract,
         context,
         query_predicate,
         opts
       )
       when operation in [:insert, :update, :upsert] do
    with {:ok, scope} <- bound_scope_predicates(op, contract, context),
         {:ok, required} <- required_predicates(command, op, contract, opts) do
      # An upsert may take either branch; its stored row is checked like an
      # insert's (no pre-image).
      predicates =
        case {operation, query_predicate} do
          {:update, _predicate} -> scope ++ required
          {_insert_or_upsert, nil} -> scope
          {_insert_or_upsert, predicate} -> scope ++ [predicate]
        end

      key = post_image_key(contract)

      with {:ok, predicates} <- bind_filter_times(predicates, op, opts),
           do: put_post_image_guard(command, operation, predicates, key)
    end
  end

  # A DELETE leaves no row to re-read, but under a bound scope (engine
  # tenant, trusted or host scope, a tenant-pin or any other required filter,
  # query enforcement) the adapter must still refuse what acts on rows the
  # guard excludes (statement-level DELETE triggers, DELETE rules):
  # `metadata.bound_scope`.
  defp put_post_image(
         %Command{operation: :delete} = command,
         op,
         contract,
         context,
         query_predicate,
         _opts
       ) do
    with {:ok, scope} <- bound_scope_predicates(op, contract, context) do
      if scope == [] and is_nil(query_predicate),
        do: {:ok, command},
        else: {:ok, %{command | metadata: Map.put(command.metadata, :bound_scope, true)}}
    end
  end

  defp put_post_image(command, _operation, _contract, _context, _query_predicate, _opts),
    do: {:ok, command}

  # The adapter compares the columns of the host's scope as they are stored. The
  # caller's own conditions on them keep the column's collation, as in a read:
  # compared as stored, `!=` would reach more rows than the query shows, and an
  # insert would refuse a row that it shows.
  defp put_caller_predicates(command, operation, contract, ctx, opts) do
    case guard_predicate(command) do
      nil -> {:ok, command}
      guard -> put_caller_predicates(command, guard, operation, contract, ctx, opts)
    end
  end

  defp put_caller_predicates(command, guard, operation, contract, ctx, opts) do
    trusted = Limits.at(operation.limits, :store)
    engine = Limits.at(operation.limits, :match)
    required = List.wrap(Limits.Source.required(operation.domain, operation.limits))
    guards = Limits.guards(operation)
    {captured, read} = {Limits.held(guards), Limits.from(guards, [:caller])}
    bound = Enum.filter(operation.filters, &(&1 in trusted))
    # A graph names its children by their identity fields.
    child? = Keyword.has_key?(opts, :graph_bound_fields)
    # A filter that the host has set as well is the host's, as in a read.
    own = required ++ engine ++ captured ++ bound
    kept = kept_tenants(command, operation, contract)
    written = if child?, do: [], else: Enum.reject(operation.filters, &(&1 in own))

    with {:ok, bound} <- scope_predicates(bound, contract, ctx),
         {:ok, host} <-
           QueryEnforcement.compile_scope_filters(
             required ++ engine ++ captured,
             operation.domain
           ),
         {:ok, read} <- QueryEnforcement.compile_scope_filters(read, operation.domain),
         # One that binding the tenant has replaced isn't in the command.
         written = Enum.flat_map(written, &compiled_filter/1),
         {:ok, host} <- bind_filter_times(bound ++ conjuncts(host) ++ kept, operation, opts),
         {:ok, caller} <- bind_filter_times(written ++ conjuncts(read), operation, opts) do
      all = conjuncts(guard)
      exact = scope_fields(operation, contract)

      # The admission of an insert compares every field as stored.
      caller =
        caller
        |> Enum.uniq()
        |> Enum.filter(&(&1 in all and (operation.type == :insert or compares?(&1, exact))))

      # Only beside every condition of the host.
      if Enum.any?(host, &(&1 not in all)),
        do: {:ok, command},
        else: {:ok, split_caller_predicates(command, Enum.split_with(caller, &(&1 in host)))}
    end
  end

  # What limits the rows of a write: the row that an insert leaves, or those that
  # an update or delete reaches.
  defp guard_predicate(%Command{operation: type, predicate: predicate})
       when type in [:update, :delete],
       do: predicate

  defp guard_predicate(%Command{metadata: %{insert_admission: %{predicate: predicate}}}),
    do: predicate

  defp guard_predicate(_command), do: nil

  defp narrow_guard(command, []), do: command

  defp narrow_guard(%Command{metadata: %{insert_admission: admission}} = command, predicates) do
    admission = %{admission | predicate: {:and, [admission.predicate | predicates]}}
    %{command | metadata: %{command.metadata | insert_admission: admission}}
  end

  defp narrow_guard(command, predicates),
    do: %{command | predicate: {:and, [command.predicate | predicates]}}

  # A condition that the caller and the host spell differently holds in both ways.
  # Within :or it is told from the host's. An equality is narrower as the host's.
  defp split_caller_predicates(command, {shared, own}) do
    shared = for predicate <- shared, elem(predicate, 0) not in [:eq, :in], do: {:or, [predicate]}

    case own ++ shared do
      [] ->
        command

      caller ->
        command = narrow_guard(command, shared)
        %{command | metadata: Map.put(command.metadata, :caller_predicates, caller)}
    end
  end

  defp compiled_filter(filter) do
    case compile_filters([filter]) do
      {:ok, predicates} -> predicates
      {:error, _error} -> []
    end
  end

  defp compares?({junction, predicates}, fields) when junction in [:and, :or],
    do: Enum.any?(predicates, &compares?(&1, fields))

  defp compares?({:not, predicate}, fields), do: compares?(predicate, fields)

  defp compares?({operator, left, right}, fields) when operator in [:eq, :neq, :in],
    do: Enum.any?([left, right], &(match?({:field, _}, &1) and field_id(elem(&1, 1)) in fields))

  defp compares?(_predicate, _fields), do: false

  # An assignment to a key column moves the row out from under the re-read
  # by key, unless the update's own predicate pins that column to the same
  # literal (a top-level equality conjunct), so the key cannot change.
  defp moves_key?(%{field: field, value: value}, key, %Command{predicate: predicate}) do
    field = field_id(field)

    field in key and
      not (match?({:literal, _}, value) and
             {:eq, {:field, field}, value} in top_level_conjuncts(predicate))
  end

  defp top_level_conjuncts({:and, predicates}) when is_list(predicates),
    do: Enum.flat_map(predicates, &top_level_conjuncts/1)

  defp top_level_conjuncts({:eq, {:field, field}, value}),
    do: [{:eq, {:field, field_id(field)}, value}]

  defp top_level_conjuncts({:in, field, [value]}), do: top_level_conjuncts({:eq, field, value})

  defp top_level_conjuncts(_predicate), do: []

  defp bound_scope_predicates(%Operation{} = operation, contract, context) do
    tenant =
      case context[:tenant_id] do
        nil ->
          []

        tenant_id ->
          [
            get_in(contract.scope, [:tenant, :field]),
            Core.map_value(contract.source, :tenant_field),
            contract.scope[:root_tenant_column]
          ]
          |> Enum.filter(&field_name?/1)
          |> Enum.map(&field_id/1)
          |> Enum.uniq()
          |> Enum.map(&{:eq, {:field, &1}, {:literal, tenant_id}})
      end

    trusted = Limits.at(operation.limits, :store)
    scope = operation |> Limits.guards() |> Limits.bound()

    with {:ok, trusted} <- kept_predicates(operation, contract, trusted),
         {:ok, scope} <- QueryEnforcement.compile_scope_filters(scope, operation.domain),
         do: {:ok, tenant ++ trusted ++ conjuncts(scope)}
  end

  # The required conditions of the domain and of the queries and the engine that
  # guard the write, which an updated row must still meet.
  defp required_predicates(%Command{operation: :update} = command, operation, contract, opts) do
    captured = operation |> Limits.guards() |> Limits.at(:store)
    required = List.wrap(Limits.Source.required(operation.domain, operation.limits))

    with {:ok, kept} <- kept_predicates(operation, contract, required ++ captured),
         do: {:ok, Enum.filter(kept, &checked_after?(&1, command, operation, contract, opts))}
  end

  defp required_predicates(_command, _operation, _contract, _opts), do: {:ok, []}

  # MySQL and MariaDB return no rows, so a check locks and reads them again. It is
  # left out for a condition that reads neither a tenant nor an assigned column.
  defp checked_after?(predicate, command, operation, contract, opts) do
    assigned =
      Enum.map(command.assignments, & &1.field) ++
        Map.keys(Selecto.HostBindings.fields(operation.domain))

    Keyword.get(opts, :storage_backend) not in [:mysql, :mariadb] or
      Enum.any?(
        QueryEnforcement.predicate_fields(predicate),
        &(&1 in (tenant_columns(contract) ++ Enum.map(assigned, fn field -> field_id(field) end)))
      )
  end

  # What an updated row has to meet of the host's filters: each conjunct that reads
  # a field outside `writes.scope.may_leave`, or one that the engine's domain keeps.
  defp kept_predicates(%Operation{type: type, domain: domain} = operation, contract, filters) do
    kept = operation.limits.kept_fields ++ Limits.guards(operation).kept_fields
    free = Map.get(contract.scope, :may_leave, []) -- kept

    with {:ok, predicate} <- QueryEnforcement.compile_scope_filters(Enum.uniq(filters), domain) do
      {:ok,
       predicate
       |> conjuncts()
       |> Enum.reject(&(type == :update and QueryEnforcement.predicate_fields(&1) -- free == []))}
    end
  end

  @doc false
  # The declared tenant columns, source.tenant_field first. Under a trusted
  # tenant the contract's scope names that one, and the other is the site pin.
  def tenant_columns(contract) do
    [
      Core.map_value(contract.source, :tenant_field),
      get_in(contract.scope, [:tenant, :field]),
      get_in(contract.scope, [:site_pin, :field])
    ]
    |> Enum.filter(&field_name?/1)
    |> Enum.map(&field_id/1)
    |> Enum.uniq()
  end

  @doc false
  # What limits the root of a graph on its tenant columns, for its children: the
  # columns, and each condition of the domain or the host that reads one. The
  # trusted context's required filters bind the children on their own. Where one
  # id settles a column, a condition on other columns besides needs no carrying.
  @spec graph_tenant_limits(Operation.t(), WriteContract.t(), map() | keyword()) ::
          {[String.t()], [%Limits.Limit{}]}
  def graph_tenant_limits(%Operation{} = operation, contract, context) do
    columns = tenant_columns(contract)

    guards = Limits.guards(operation)

    host =
      Enum.filter(guards.entries, &(&1.trusted? and :match in &1.places)) ++
        Limits.entries(guards, Limits.host_origins(), :children) ++
        Enum.filter(operation.limits.entries, &(:match in &1.places))

    limits =
      (Limits.Source.of_domain(operation.domain) ++ host)
      |> limit_conjuncts()
      |> Enum.uniq()
      |> Enum.filter(&reads_tenant_field?(&1.condition, columns))

    engine =
      for id <- List.wrap(context[:tenant_id]),
          column <- Enum.take(columns, 1),
          do: %Limits.Limit{condition: {column, id}, origin: :tenant}

    ids = Enum.map(limits ++ engine, & &1.condition)
    settled = Enum.filter(columns, &Scope.settled?(ids, contract.source, &1))

    settled? = &(mixed?(&1.condition, columns) and reads_only?(&1.condition, columns, settled))

    case Enum.split_with(limits, settled?) do
      {[], limits} -> {columns, limits}
      {_settled, limits} -> {columns, limits ++ engine}
    end
  end

  # Each conjunct as a limit of its own, for the rows below.
  defp limit_conjuncts(limits) do
    for limit <- limits,
        condition <- conjuncts(limit.condition),
        do: %Limits.Limit{condition: condition, origin: limit.origin}
  end

  @doc false
  # The host's tenant filters on other columns than the declared ones, such as a
  # site, each with the root's columns that it reads.
  @spec graph_tenant_filters(Operation.t(), WriteContract.t()) ::
          [{%Limits.Limit{}, [String.t()]}]
  def graph_tenant_filters(%Operation{} = operation, contract) do
    # Those of the running engine's tenant limit every child by themselves.
    limits =
      Limits.entries(Limits.guards(operation), [:tenant_filter, :host_required]) ++
        Limits.entries(operation.limits, [:host_required])

    fields = contract.source |> Core.relation_fields() |> Enum.map(&to_string/1)

    for %{condition: filter} = limit <- limit_conjuncts(limits),
        not reads_tenant_field?(filter, tenant_columns(contract)),
        do: {limit, Enum.filter(fields, &reads_tenant_field?(filter, [&1]))}
  end

  @doc false
  # The root's declared tenant columns, and the filters of the host and of the root's
  # domain. One on another column, which a child declares as its tenant, was meant as
  # the tenant's.
  @spec graph_host_limits(Operation.t(), WriteContract.t()) :: {[String.t()], [%Limits.Limit{}]}
  def graph_host_limits(%Operation{} = operation, contract) do
    origins = Limits.host_origins()

    limits =
      Limits.Source.of_domain(operation.domain) ++
        Limits.entries(Limits.guards(operation), origins, :children) ++
        Limits.entries(operation.limits, origins, :children)

    {tenant_columns(contract), limits |> Enum.uniq_by(& &1.condition) |> limit_conjuncts()}
  end

  defp mixed?(limit, columns),
    do: Enum.all?(columns, &(rename_column(limit, &1, &1) == :error))

  defp reads_only?(limit, columns, settled),
    do: not reads_tenant_field?(limit, columns -- settled)

  @doc false
  # The same limits for a child, on the columns that a bound tenant reaches: the one
  # that it declares in the same role and the one of the same name. A child with
  # neither belongs to its parent.
  @spec carry_tenant_limits({[String.t()], [Selecto.Types.filter()]}, WriteContract.t()) ::
          {:ok, [Selecto.Types.filter()]} | {:error, String.t()}
  def carry_tenant_limits({columns, limits}, contract) do
    fields = contract.source |> Core.relation_fields() |> Enum.map(&to_string/1)
    own = tenant_columns(contract)

    pairs =
      for {column, role} <- Enum.with_index(columns), into: %{} do
        declared = own |> Enum.at(role) |> List.wrap()
        {column, Enum.uniq((declared -- columns) ++ Enum.filter([column], &(&1 in fields)))}
      end

    Enum.reduce_while(limits, {:ok, []}, fn limit, {:ok, carried} ->
      {column, own} =
        Enum.find(pairs, fn {column, _own} -> reads_tenant_field?(limit, [column]) end)

      renamed = Enum.map(own, &rename_column(limit, column, &1))

      if :error in renamed,
        do: {:halt, {:error, hd(own)}},
        else: {:cont, {:ok, carried ++ Enum.map(renamed, &elem(&1, 1))}}
    end)
  end

  @doc false
  def conjuncts(nil), do: []
  def conjuncts({:and, filters}) when is_list(filters), do: Enum.flat_map(filters, &conjuncts/1)
  def conjuncts(filter), do: [filter]

  # A condition that reads anything but the column cannot be carried.
  defp rename_column({junction, filters}, column, name)
       when junction in [:and, :or] and is_list(filters) do
    filters
    |> Enum.reduce_while([], fn filter, renamed ->
      case rename_column(filter, column, name) do
        {:ok, filter} -> {:cont, [filter | renamed]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      renamed -> {:ok, {junction, Enum.reverse(renamed)}}
    end
  end

  defp rename_column({:not, filter}, column, name) do
    with {:ok, filter} <- rename_column(filter, column, name), do: {:ok, {:not, filter}}
  end

  defp rename_column({field, value}, column, name) when is_atom(field) or is_binary(field),
    do: if(tenant_field?(field, column), do: {:ok, {name, value}}, else: :error)

  defp rename_column({field, comparator, value}, column, name)
       when is_atom(field) or is_binary(field),
       do: if(tenant_field?(field, column), do: {:ok, {name, comparator, value}}, else: :error)

  defp rename_column(_filter, _column, _name), do: :error

  defp post_image_key(contract) do
    case Core.map_value(contract.source, :primary_key) do
      nil -> ["id"]
      keys when is_list(keys) -> Enum.map(keys, &field_id/1)
      key -> [field_id(key)]
    end
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp post_image_unavailable(message) do
    {:error,
     Error.new(:query_enforcement, message,
       details: %{code: :query_rule_not_evaluable, reason: :post_image_unavailable}
     )}
  end

  defp write_command(
         operation,
         contract,
         assignments,
         attrs,
         query_predicate,
         foreign_key_guards,
         insert_admission
       ) do
    protected_upsert? =
      operation.type == :upsert and RuleValidation.requires_record_state?(:upsert, contract)

    attrs
    |> Map.put(:assignments, assignments)
    |> Map.put(
      :required_capabilities,
      [operation.type] ++
        if(protected_upsert?, do: [:protected_upsert_candidates], else: []) ++
        if(insert_admission, do: [:typed_insert_admission], else: []) ++
        if(Enum.any?(assignments, &match?({:mutation, _}, &1.value)),
          do: [:mutation_expressions],
          else: []
        )
    )
    |> Map.put(
      :metadata,
      command_metadata(
        operation,
        contract,
        assignments,
        query_predicate,
        foreign_key_guards,
        insert_admission
      )
    )
    |> Command.new()
  end

  # The provisional command is a pure function of its assignments, predicate
  # and the values every command of this compile shares. When validation and
  # normalization changed neither, building and validating it again would give
  # the same command.
  defp final_command(
         %Command{assignments: assignments, predicate: predicate} = provisional,
         _operation,
         _contract,
         final_assignments,
         %{predicate: final_predicate},
         _query_predicate,
         _insert_admission,
         _context,
         _opts
       )
       when assignments === final_assignments and predicate === final_predicate,
       do: {:ok, provisional}

  defp final_command(
         _provisional,
         operation,
         contract,
         assignments,
         attrs,
         query_predicate,
         insert_admission,
         context,
         opts
       ) do
    with {:ok, foreign_key_guards} <-
           foreign_key_guards(operation, contract, assignments, context, opts) do
      write_command(
        operation,
        contract,
        assignments,
        attrs,
        query_predicate,
        foreign_key_guards,
        insert_admission
      )
    end
  end

  defp validate_storage_assignments(
         %Operation{type: :upsert},
         contract,
         assignments,
         command,
         opts
       ) do
    if RuleValidation.requires_record_state?(:upsert, contract) do
      RuleValidation.validate_upsert_candidate(contract, assignments, command, opts)
    else
      with {:ok, assignments} <-
             RuleValidation.validate_storage_candidate(:upsert, contract, assignments, opts),
           do: {:ok, assignments, nil}
    end
  end

  defp validate_storage_assignments(operation, contract, assignments, _command, opts) do
    with {:ok, assignments} <-
           RuleValidation.validate_storage_candidate(operation.type, contract, assignments, opts),
         do: {:ok, assignments, nil}
  end

  # An upsert with a proof is checked against it in `finalize_upsert_candidate/4`.
  defp reject_pending_obligations(operation, contract, command, nil, opts),
    do:
      RuleValidation.reject_pending_obligations(
        operation.type,
        contract,
        command.assignments,
        opts
      )

  defp reject_pending_obligations(_operation, _contract, _command, _proof, _opts), do: :ok

  # The adapter's receipt covers the whole command, so this is the last step.
  defp finalize_upsert_candidate(_contract, command, nil, _opts), do: {:ok, command}

  defp finalize_upsert_candidate(contract, command, proof, opts),
    do: RuleValidation.finalize_upsert_candidate(contract, command, proof, opts)

  defp normalize_input_operation(%Operation{type: type} = operation, contract)
       when type in [:insert, :upsert, :update] do
    field = if type == :update, do: :changes, else: :attrs

    case Map.fetch!(operation, field) do
      values when is_map(values) ->
        values = Map.new(values, fn {key, value} -> {key, Mutation.input(value)} end)

        with {:ok, normalized} <- RuleValidation.validate_input(type, contract, values) do
          normalized =
            restore_input_keys(values, normalized)

          {:ok, Map.put(operation, field, normalized)}
        end

      _ ->
        {:ok, operation}
    end
  end

  defp normalize_input_operation(%Operation{} = operation, contract) do
    with {:ok, _} <- RuleValidation.validate_input(operation.type, contract, %{}) do
      {:ok, operation}
    end
  end

  defp normalized_write_once_predicate(
         %Operation{type: :update} = operation,
         contract,
         assignments,
         predicate
       ) do
    changes = Map.new(assignments, &{&1.field, &1.value})

    existing = write_once_guards(operation, contract)

    case write_once_guards(%{operation | changes: changes}, contract) -- existing do
      [] -> predicate
      guards -> {:and, [predicate | guards]}
    end
  end

  defp normalized_write_once_predicate(_operation, _contract, _assignments, predicate),
    do: predicate

  defp normalized_assignment_policy(
         %Operation{type: :update, reference_only: true},
         _contract,
         [],
         _context
       ),
       do: {:ok, []}

  defp normalized_assignment_policy(operation, contract, assignments, context) do
    values =
      Map.new(assignments, fn %{field: field, value: value} ->
        {field, Mutation.input_value(value)}
      end)

    type = operation.type
    assignment_type = if type == :upsert, do: :insert, else: type

    with :ok <- validate_required_fields(values, type, contract),
         {:ok, validated} <-
           assignment_list(values, assignment_type, operation, contract, context) do
      by_field = Map.new(validated, &{to_string(&1.field), &1})
      {:ok, Enum.map(assignments, &Map.fetch!(by_field, to_string(&1.field)))}
    end
  end

  defp validate_values_foreign_keys(domain, assignments, relation) do
    {foreign_keys, _errors} = DomainValues.foreign_keys(domain)

    Enum.reduce_while(assignments, :ok, fn %{field: field, value: assignment}, _acc ->
      case {Map.get(foreign_keys, field_id(field)), assignment} do
        {nil, _} ->
          {:cont, :ok}

        {_spec, {:literal, nil}} ->
          {:cont, :ok}

        {spec, {:literal, value}} ->
          allowed = Enum.map(spec.options, & &1.value)

          validate_values_reference(spec, value, field, relation, allowed)

        {_spec, {:mutation, {:literal, nil, _type}}} ->
          {:cont, :ok}

        {_spec, _expression} ->
          {:halt, unguarded_foreign_key(field)}
      end
    end)
  end

  # A NULL reference, typed or not, points at no row.
  defp null_assignment?(%{value: {:literal, nil}}), do: true
  defp null_assignment?(%{value: {:mutation, {:literal, nil, _type}}}), do: true
  defp null_assignment?(_assignment), do: false

  # The guard proves the row that a value names before the write. It can't prove
  # one that the database computes from the row itself.
  defp unguarded_foreign_key(field) do
    {:error,
     Error.new(
       :foreign_key_source_mismatch,
       "a guarded foreign key takes a literal value, not an expression",
       details: %{code: :foreign_key_value_not_literal, field: field_id(field)}
     )}
  end

  defp record_state_options(
         %Operation{type: operation} = updato_operation,
         contract,
         relation,
         predicate,
         assignments,
         context,
         opts
       )
       when operation == :update do
    if RuleValidation.requires_record_state?(operation, contract) do
      with {:ok, predicate} <- record_state_predicate(updato_operation, predicate, assignments),
           {:ok, {predicate, metadata}} <-
             record_state_scope(updato_operation, contract, predicate, context, opts) do
        request = %RecordRequest{
          operation: operation,
          relation: relation,
          predicate: predicate,
          metadata: metadata,
          context: context,
          ownership: Keyword.get(opts, :record_state_ownership),
          fields:
            portable_field_types(contract) |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
        }

        {:ok,
         [
           record_state_provider: Keyword.get(opts, :record_state_provider),
           record_state_request: request,
           require_protected_record_state:
             Keyword.get(opts, :require_protected_record_state, false)
         ]}
      end
    else
      {:ok, [require_protected_record_state: false]}
    end
  end

  defp record_state_options(
         operation,
         contract,
         _relation,
         _predicate,
         _assignments,
         _context,
         opts
       ) do
    {:ok,
     [
       require_protected_record_state:
         Keyword.get(opts, :require_protected_record_state, false) and
           RuleValidation.requires_record_state?(operation.type, contract)
     ]}
  end

  # The stored row is read under the conditions of the write, each compared as the
  # write compares it: the host's as stored, the caller's by the column's collation.
  defp record_state_scope(%Operation{type: type} = operation, contract, predicate, context, opts) do
    command = %Command{
      operation: type,
      relation: nil,
      predicate: predicate,
      metadata: %{
        field_types: storage_field_types(operation, contract),
        tenant_fields: scope_fields(operation, contract)
      }
    }

    with {:ok, command} <- put_caller_predicates(command, operation, contract, context, opts),
         do: {:ok, {command.predicate, command.metadata}}
  end

  defp record_state_predicate(%Operation{type: :update}, predicate, _assignments),
    do: {:ok, predicate}

  defp compile_contract(domain, known \\ nil) do
    case WriteContract.compile(domain, known) do
      {:ok, contract} -> {:ok, contract}
      {:error, error} -> {:error, Error.new(error.type, error.message, details: error.details)}
    end
  end

  defp safe_paths(contract) do
    with {:error, error} <- WriteContract.safe_paths(contract),
         do: {:error, Error.new(error.type, error.message, details: error.details)}
  end

  # Every operation but a delete assigns fields, so it needs the domain's
  # writes.fields grants; there is no permissive fallback.
  defp ensure_write_policy(contract, operation) do
    case WriteContract.require_write_policy(contract, operation) do
      :ok -> :ok
      {:error, error} -> {:error, Error.new(error.type, error.message, details: error.details)}
    end
  end

  # `require_filter` asks the caller to choose the rows. The tenant, the domain's
  # required filters and what the host adds limit the write, but choose nothing.
  defp ensure_caller_filter(%Operation{type: type} = operation, contract, context)
       when type in [:update, :delete] do
    spec = Map.get(contract.operations, type) || %{}

    if map_value(spec, :require_filter) == true and
         caller_filters(operation, contract, context) == [] do
      {:error,
       Error.new(
         :missing_predicate,
         "the write operation requires a filter from the caller",
         details: %{code: :missing_predicate, operation: type}
       )}
    else
      :ok
    end
  end

  defp ensure_caller_filter(_operation, _contract, _context), do: :ok

  defp caller_filters(operation, contract, context) do
    tenant =
      if id = context[:tenant_id], do: Enum.map(tenant_columns(contract), &{&1, id}), else: []

    guards = Limits.guards(operation)
    read = Limits.from(guards, [:caller]) -- Limits.held(guards)

    ((operation.filters || []) -- operation.limits.added)
    |> Enum.concat(read)
    |> Enum.flat_map(&conjuncts/1)
    |> Enum.reject(fn
      {field, value} when is_atom(field) or is_binary(field) -> {field_id(field), value} in tenant
      _filter -> false
    end)
  end

  defp ensure_supported_operation(contract, operation)
       when operation in [:insert, :update, :delete, :upsert] do
    if WriteContract.operation_enabled?(contract, operation) do
      :ok
    else
      {:error,
       Error.new(
         :write_operation_not_enabled,
         "operation is not enabled by the domain write contract",
         details: %{operation: operation}
       )}
    end
  end

  defp ensure_supported_operation(_contract, operation) do
    {:error,
     Error.new(
       :unsupported_operation,
       "portable write adapters do not yet support this operation",
       details: %{operation: operation}
     )}
  end

  defp validate_action_authorization(%Operation{action_policy: nil}, _context, _opts), do: :ok

  defp validate_action_authorization(
         %Operation{action_policy: policy, type: operation},
         context,
         opts
       )
       when is_map(policy) do
    authorization = map_value(context, :action_authorization)
    expected_action = map_value(policy, :action)
    expected_capability = map_value(policy, :capability)
    expected_operation = map_value(policy, :operation)
    expected_grant = map_value(policy, :authorization_grant)
    execution_phase = Keyword.get(opts, :action_phase)

    cond do
      not is_map(authorization) ->
        action_authorization_error(
          :missing_action_authorization,
          "Planned action builders require authorization from ActionExecutionAdapter",
          policy
        )

      authorization_grant_mismatch?(expected_grant, authorization) ->
        action_authorization_error(
          :action_authorization_mismatch,
          "Planned action authorization does not match this builder",
          policy
        )

      normalize_status(map_value(authorization, :status)) != :enabled ->
        action_authorization_error(
          :action_authorization_denied,
          "Planned action authorization is not enabled",
          policy
        )

      not same_identifier?(map_value(authorization, :action), expected_action) ->
        action_authorization_error(
          :action_authorization_mismatch,
          "Planned action authorization does not match the builder action",
          policy
        )

      not same_identifier?(map_value(authorization, :capability), expected_capability) ->
        action_authorization_error(
          :action_authorization_mismatch,
          "Planned action authorization does not match the builder capability",
          policy
        )

      execution_phase not in [:preview, :execute] ->
        action_authorization_error(
          :missing_action_execution_phase,
          "Planned action builders require an authorized execution phase",
          policy
        )

      normalize_phase(map_value(authorization, :phase)) not in [:preview, :execute] ->
        action_authorization_error(
          :invalid_action_authorization_phase,
          "Planned action authorization must name an execution phase",
          policy
        )

      authorization_phase_mismatch?(execution_phase, authorization) ->
        action_authorization_error(
          :action_authorization_phase_mismatch,
          "Planned action authorization cannot be reused for another phase",
          policy
        )

      expected_operation != operation ->
        action_authorization_error(
          :action_operation_mismatch,
          "Planned action builder operation no longer matches domain policy",
          policy
        )

      true ->
        validate_capability_decision(context, expected_capability, policy)
    end
  end

  defp validate_capability_decision(_context, nil, _policy), do: :ok

  defp validate_capability_decision(context, capability, policy) do
    decision = map_value(context, :capability_decision)

    if is_map(decision) and normalize_status(map_value(decision, :status)) == :enabled and
         same_identifier?(map_value(decision, :capability), capability) do
      :ok
    else
      action_authorization_error(
        :action_capability_evidence_mismatch,
        "Planned action capability evidence is missing or does not match",
        policy
      )
    end
  end

  defp action_authorization_error(code, message, policy) do
    {:error,
     Error.new(:authorization, message,
       details: %{
         code: code,
         action: map_value(policy, :action),
         capability: map_value(policy, :capability)
       }
     )}
  end

  defp validate_authorization_context(%Operation{action_policy: nil}, _context, _opts), do: :ok

  defp validate_authorization_context(%Operation{} = operation, context, opts) do
    case ActionAuthorization.authorization_context(context, opts) do
      {:ok, _authorization_context} -> :ok
      {:error, error} -> reject_ambiguous_authorization_context(operation, error)
    end
  end

  defp consume_action_authorization(%Operation{action_policy: nil}, _context, _opts), do: :ok

  defp consume_action_authorization(%Operation{} = operation, context, opts) do
    policy = operation.action_policy
    grant = map_value(policy, :authorization_grant)

    evidence = %{
      action: map_value(policy, :action),
      capability: map_value(policy, :capability),
      operation: operation.type,
      operation_fingerprint: ActionAuthorization.operation_fingerprint(operation),
      phase: Keyword.fetch!(opts, :action_phase)
    }

    case ActionAuthorization.authorization_context(context, opts) do
      {:ok, authorization_context} ->
        ActionAuthorization.consume(
          grant,
          Map.put(evidence, :authorization_context, authorization_context)
        )

      {:error, {:validation_error, message, details}} ->
        reject_ambiguous_authorization_context(
          operation,
          {:validation_error, message, details},
          evidence
        )
    end
  end

  defp reject_ambiguous_authorization_context(
         operation,
         {:validation_error, message, details},
         evidence \\ %{}
       ) do
    grant = map_value(operation.action_policy, :authorization_grant)

    _ =
      ActionAuthorization.consume(
        grant,
        Map.put(evidence, :authorization_context, {:invalid, details})
      )

    {:error, Error.new(:authorization, message, details: details)}
  end

  defp validate_operation_identifiers(%Operation{} = operation, contract) do
    with :ok <- validate_assignment_identifiers(operation),
         :ok <- validate_filter_identifiers(operation.filters || [], contract) do
      validate_returning_identifiers(operation.returning, contract)
    end
  end

  defp validate_assignment_identifiers(%Operation{} = operation) do
    case operation.attrs || operation.changes do
      values when is_map(values) ->
        validate_unique_identifiers(Map.keys(values), :assignment)

      _other ->
        :ok
    end
  end

  defp validate_filter_identifiers(filters, contract) when is_list(filters) do
    fields =
      Enum.flat_map(filters, fn
        {:or, children} -> Enum.flat_map(children, &filter_field/1)
        {field, _value} when is_atom(field) or is_binary(field) -> [field]
        {field, _comparator, _value} when is_atom(field) or is_binary(field) -> [field]
        _filter -> []
      end)

    with :ok <- validate_unique_identifiers(fields, :filter) do
      validate_declared_fields(fields, contract, :filter)
    end
  end

  # A caller who may filter on a withheld field reads it from which rows a write
  # reaches. The host's own conditions may name one, and so may one that only
  # repeats the bound tenant.
  defp validate_filter_visibility(%Operation{} = operation, contract, context, opts) do
    withheld = Redaction.root_fields(operation.domain)

    if MapSet.size(withheld) == 0 do
      :ok
    else
      tenant =
        if id = context[:tenant_id],
          do: Enum.map(tenant_columns(contract), &{:eq, {:field, &1}, {:literal, id}}),
          else: []

      operation
      |> caller_filter_fields(tenant, opts)
      |> Enum.filter(&MapSet.member?(withheld, &1))
      |> withheld_field_result(:filter)
    end
  end

  defp caller_filter_fields(operation, tenant, opts) do
    guards = Limits.guards(operation)
    {captured, read} = {Limits.held(guards), Limits.from(guards, [:caller])}

    host =
      List.wrap(Limits.Source.required(operation.domain, operation.limits)) ++
        Limits.at(operation.limits, :store) ++
        Limits.at(operation.limits, :match) ++ captured

    read =
      case QueryEnforcement.compile_scope_filters(read -- host, operation.domain) do
        {:ok, predicate} -> predicate
        {:error, _refused_later} -> nil
      end

    # A graph names a child by the key that ties it to its parent.
    bound = opts |> Keyword.get(:graph_bound_fields, []) |> Enum.map(&field_id/1)

    (operation.filters || [])
    |> Enum.reject(&(&1 in host))
    |> Enum.flat_map(&compiled_filter/1)
    |> Enum.concat(conjuncts(read))
    |> Enum.reject(&(&1 in tenant))
    |> predicate_names()
    |> Kernel.--(bound)
  end

  defp predicate_names({:field, field}), do: [field_id(field)]
  defp predicate_names({:literal, _value}), do: []
  defp predicate_names(node) when is_list(node), do: Enum.flat_map(node, &predicate_names/1)
  defp predicate_names(node) when is_tuple(node), do: node |> Tuple.to_list() |> predicate_names()
  defp predicate_names(_node), do: []

  defp withheld_field_result([], _surface), do: :ok

  defp withheld_field_result(fields, surface) do
    {:error,
     Error.new(:invalid_operation, "Write names a field that the domain withholds",
       details: %{
         code: :redacted_write_field,
         identifier_kind: surface,
         fields: fields |> Enum.uniq() |> Enum.sort()
       }
     )}
  end

  defp validate_returning_identifiers(fields, contract) when is_list(fields) do
    with :ok <- validate_unique_identifiers(fields, :returning) do
      validate_declared_fields(fields, contract, :returning)
    end
  end

  defp validate_returning_identifiers(_returning, _contract), do: :ok

  defp validate_unique_identifiers(fields, :filter) do
    duplicates =
      fields
      |> Enum.filter(&(is_atom(&1) or is_binary(&1)))
      |> Enum.group_by(&field_id/1)
      |> Enum.flat_map(fn {field, representations} ->
        representation_types =
          Enum.map(representations, &identifier_representation/1) |> Enum.uniq()

        if length(representation_types) > 1, do: [field], else: []
      end)
      |> Enum.sort()

    duplicate_identifier_result(duplicates, :filter)
  end

  defp validate_unique_identifiers(fields, kind) do
    duplicates =
      fields
      |> Enum.filter(&(is_atom(&1) or is_binary(&1)))
      |> Enum.map(&field_id/1)
      |> Enum.frequencies()
      |> Enum.flat_map(fn
        {field, count} when count > 1 -> [field]
        _entry -> []
      end)
      |> Enum.sort()

    duplicate_identifier_result(duplicates, kind)
  end

  defp duplicate_identifier_result(duplicates, kind) do
    case duplicates do
      [] ->
        :ok

      fields ->
        {:error,
         Error.new(:invalid_operation, "Normalized write identifiers must be unique",
           details: %{
             code: duplicate_identifier_code(kind),
             identifier_kind: kind,
             fields: fields
           }
         )}
    end
  end

  defp identifier_representation(field) when is_atom(field), do: :atom
  defp identifier_representation(field) when is_binary(field), do: :string

  defp duplicate_identifier_code(:assignment), do: :duplicate_assignment_identifier
  defp duplicate_identifier_code(:filter), do: :duplicate_filter_identifier
  defp duplicate_identifier_code(:returning), do: :duplicate_returning_identifier

  defp validate_declared_fields(fields, contract, surface) do
    declared =
      contract.source
      |> Core.relation_fields()
      |> Enum.reject(&unstored?(surface, contract.source, &1))
      |> MapSet.new()

    unknown =
      fields
      |> Enum.filter(&(is_atom(&1) or is_binary(&1)))
      |> Enum.map(&field_id/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(declared, &1))
      |> Enum.sort()

    case unknown do
      [] ->
        :ok

      fields ->
        {:error,
         Error.new(:unknown_field, "Write identifiers must reference declared source fields",
           details: %{
             code: :undeclared_write_identifier,
             identifier_kind: surface,
             fields: fields,
             allowed_fields: declared |> MapSet.to_list() |> Enum.sort()
           }
         )}
    end
  end

  defp validate_tenant_conflicts(%Operation{} = operation, contract, context) do
    case Tenant.context_conflict(operation) do
      nil ->
        validate_tenant_values(operation, contract, context)

      conflict ->
        {:error,
         Error.new(:tenant_mismatch, "Trusted tenant sources do not agree",
           details: %{
             code: :conflicting_trusted_tenant_context,
             conflict: conflict
           }
         )}
    end
  end

  defp validate_tenant_values(
         %Operation{} = operation,
         %{scope: %{tenant: %{field: field}}},
         context
       ) do
    case context[:tenant_id] do
      nil ->
        :ok

      tenant_id ->
        with :ok <- verify_tenant_filters(operation.filters || [], field, tenant_id) do
          verify_tenant_assignment(operation, field, tenant_id)
        end
    end
  end

  defp validate_tenant_values(%Operation{}, _contract, _context), do: :ok

  # Insert and upsert values, and update changes, may name the tenant field only
  # with the trusted tenant. An update that sets another tenant would move a
  # scoped row into that tenant even though its predicate is tenant-bound.
  defp verify_tenant_assignment(%Operation{type: type} = operation, field, tenant_id)
       when type in [:insert, :upsert, :update] do
    values = if type == :update, do: operation.changes, else: operation.attrs

    if Enum.all?(values || %{}, &trusted_tenant_value?(&1, field, tenant_id)),
      do: :ok,
      else: tenant_mismatch(field)
  end

  defp verify_tenant_assignment(%Operation{}, _field, _tenant_id), do: :ok

  defp trusted_tenant_value?({key, value}, field, tenant_id)
       when is_atom(key) or is_binary(key) do
    not tenant_field?(key, field) or match?(^tenant_id, value)
  end

  defp trusted_tenant_value?(_entry, _field, _tenant_id), do: true

  # An upsert has no mutation predicate: its conflict branch updates whichever
  # row owns the conflicting key. A caller or host filter on an upsert would
  # therefore be silently ignored, so only exact conflict-key assignments and
  # the trusted tenant filter (which the tenant assignment and tenant-bearing conflict target already enforce) may
  # accompany one. Any other filter refuses the upsert, as a required predicate
  # does (specification 2.20.0).
  defp validate_upsert_filters(%Operation{type: :upsert} = operation, contract, context) do
    tenant_field = contract.scope |> Map.get(:tenant, %{}) |> Map.get(:field)
    tenant_id = context[:tenant_id]

    unenforced =
      Enum.reject(operation.filters || [], fn
        {field, value} ->
          trusted_tenant_filter?(field, value, tenant_field, tenant_id) or
            conflict_identity_filter?(operation, field, value)

        {field, comparator, value} when comparator in [:eq, "eq", "="] ->
          trusted_tenant_filter?(field, value, tenant_field, tenant_id) or
            conflict_identity_filter?(operation, field, value)

        _filter ->
          false
      end)

    case unenforced do
      [] ->
        :ok

      filters ->
        {:error,
         Error.new(
           :query_enforcement,
           "upsert cannot enforce write filters because its conflict branch can update a row outside them",
           details: %{
             code: :query_enforcement_unsupported_operation,
             operation: :upsert,
             fields: filters |> Enum.flat_map(&filter_field/1) |> Enum.uniq() |> Enum.sort()
           }
         )}
    end
  end

  defp validate_upsert_filters(%Operation{}, _contract, _context), do: :ok

  defp conflict_identity_filter?(operation, field, value) do
    not is_nil(value) and
      to_string(field) in Enum.map(operation.conflict_target || [], &to_string/1) and
      value_for_field(operation.attrs || %{}, to_string(field)) === value
  end

  # An upsert's conflict branch updates whichever row owns the conflicting
  # key, so under a bound tenant  the conflict target must include
  # the bound tenant column; otherwise another tenant's row could be updated.
  defp validate_upsert_tenant_target(
         %Operation{type: :upsert} = operation,
         %{scope: %{tenant: %{field: field}}},
         context
       ) do
    target = List.wrap(operation.conflict_target)

    cond do
      is_nil(context[:tenant_id]) ->
        :ok

      Enum.any?(target, &tenant_field?(&1, field)) ->
        :ok

      true ->
        {:error,
         Error.new(
           :invalid_operation,
           "Tenant-scoped upsert conflict targets must include the tenant field",
           details: %{
             code: :tenant_conflict_target_missing,
             tenant_field: field,
             conflict_target: target
           }
         )}
    end
  end

  defp validate_upsert_tenant_target(%Operation{}, _contract, _context), do: :ok

  defp trusted_tenant_filter?(_field, _value, nil, _tenant_id), do: false
  defp trusted_tenant_filter?(_field, _value, _tenant_field, nil), do: false

  defp trusted_tenant_filter?(field, value, tenant_field, tenant_id)
       when is_atom(field) or is_binary(field),
       do: tenant_field?(field, tenant_field) and match?(^tenant_id, value)

  defp trusted_tenant_filter?(_field, _value, _tenant_field, _tenant_id), do: false

  @doc false
  # The root columns that filters compare, in any form that a query takes.
  def filter_columns(filters) when is_list(filters), do: Enum.flat_map(filters, &filter_columns/1)

  def filter_columns({junction, filters}) when junction in [:and, :or],
    do: filter_columns(filters)

  def filter_columns({:not, filter}), do: filter_columns(filter)

  def filter_columns(filter) when is_tuple(filter) and tuple_size(filter) > 1 do
    case elem(filter, 0) do
      field when is_atom(field) or is_binary(field) ->
        [field |> to_string() |> String.split(".") |> List.last()]

      expression ->
        [inspect(expression)]
    end
  end

  def filter_columns(filter), do: [inspect(filter)]

  defp filter_field({:or, children}), do: Enum.flat_map(children, &filter_field/1)

  defp filter_field({field, _value}) when is_atom(field) or is_binary(field),
    do: [field_id(field)]

  defp filter_field({field, _comparator, _value}) when is_atom(field) or is_binary(field),
    do: [field_id(field)]

  defp filter_field(_filter), do: []

  defp tenant_mismatch(field) do
    {:error,
     Error.new(:tenant_mismatch, "tenant value must match trusted tenant context",
       details: %{field: field}
     )}
  end

  defp resolve_expected_cardinality(%Operation{} = operation, contract) do
    operation_spec = Map.fetch!(contract.operations, operation.type)

    domain_expected =
      if not is_nil(operation.expected_cardinality) and
           map_value(operation_spec, :bulk) == true and
           not Core.has_key?(operation_spec, :expected_cardinality),
         do: :many,
         else: expected_cardinality(contract, operation.type)

    with :ok <- refuse_other_cardinality(operation_spec, operation.type),
         {:ok, domain_expected} <- normalize_cardinality(domain_expected) do
      case operation.action_policy do
        nil ->
          resolve_caller_cardinality(operation.expected_cardinality, domain_expected)

        policy when is_map(policy) ->
          resolve_action_cardinality(operation, contract, policy, domain_expected)
      end
    end
  end

  # `cardinality` is another name for `expected_cardinality` in the JSON Schema. It
  # was never read, so an operation that has it states a limit that is not known.
  defp refuse_other_cardinality(operation_spec, operation) do
    if Core.has_key?(operation_spec, :cardinality) do
      {:error,
       Error.new(:invalid_domain, "a write operation takes expected_cardinality, not cardinality",
         details: %{
           code: :invalid_expected_cardinality,
           path: [:writes, :operations, operation, :cardinality]
         }
       )}
    else
      :ok
    end
  end

  defp resolve_caller_cardinality(nil, domain_expected), do: {:ok, domain_expected}

  defp resolve_caller_cardinality(requested, domain_expected) do
    with {:ok, requested} <- normalize_cardinality(requested) do
      if cardinality_subset?(requested, domain_expected) do
        {:ok, requested}
      else
        {:error,
         Error.new(:invalid_operation, "Caller cardinality cannot weaken domain policy",
           details: %{
             code: :expected_cardinality_policy_violation,
             domain_expected_cardinality: domain_expected,
             requested_expected_cardinality: requested
           }
         )}
      end
    end
  end

  defp resolve_action_cardinality(operation, contract, policy, domain_expected) do
    policy_expected = map_value(policy, :expected_cardinality)

    with :ok <-
           ensure_action_policy_value(
             operation.expected_cardinality,
             policy_expected,
             :cardinality
           ),
         {:ok, resolved} <-
           normalize_cardinality(
             if(is_nil(policy_expected), do: domain_expected, else: policy_expected)
           ),
         :ok <- validate_concrete_action_cardinality(operation, contract, policy_expected) do
      {:ok, resolved}
    end
  end

  defp validate_concrete_action_cardinality(_operation, _contract, nil), do: :ok

  # A create/upsert action submits one candidate. Its actual affected count is
  # checked atomically by the write adapter; a primary-key filter is neither
  # required nor the identity of an alternate-key conflict branch.
  defp validate_concrete_action_cardinality(%Operation{type: type}, _contract, {:exactly, 1})
       when type in [:insert, :upsert], do: :ok

  defp validate_concrete_action_cardinality(
         operation,
         contract,
         {:exactly, expected_count}
       ) do
    operation_spec = Map.fetch!(contract.operations, operation.type)

    concrete_target_count = concrete_primary_key_target_count(operation, contract)
    bulk? = map_value(operation_spec, :bulk) == true

    if concrete_target_count == expected_count and (expected_count == 1 or bulk?) do
      :ok
    else
      {:error,
       Error.new(:invalid_operation, "Action cardinality must match a concrete bulk target",
         details: %{
           code: :action_cardinality_target_mismatch,
           expected_cardinality: {:exactly, expected_count}
         }
       )}
    end
  end

  defp validate_concrete_action_cardinality(_operation, _contract, _expected) do
    {:error,
     Error.new(:invalid_operation, "Action cardinality must be derived from a concrete target",
       details: %{code: :invalid_action_cardinality}
     )}
  end

  defp concrete_primary_key_target_count(operation, contract) do
    primary_key =
      map_value(contract.source, :primary_key)
      |> Kernel.||(:id)
      |> field_id()

    Enum.find_value(operation.filters || [], fn
      {field, comparator, values}
      when comparator in [:in, "in"] and is_list(values) and values != [] ->
        if field_id(field) == primary_key and length(Enum.uniq(values)) == length(values),
          do: length(values)

      {field, _value} ->
        if field_id(field) == primary_key, do: 1

      _filter ->
        nil
    end)
  end

  defp normalize_cardinality("many"), do: {:ok, :many}
  defp normalize_cardinality(:many), do: {:ok, :many}

  defp normalize_cardinality({:exactly, value} = cardinality)
       when is_integer(value) and value > 0,
       do: {:ok, cardinality}

  defp normalize_cardinality({:at_most, value} = cardinality)
       when is_integer(value) and value >= 0,
       do: {:ok, cardinality}

  defp normalize_cardinality({:at_least, value} = cardinality)
       when is_integer(value) and value >= 0,
       do: {:ok, cardinality}

  defp normalize_cardinality({:between, minimum, maximum} = cardinality)
       when is_integer(minimum) and is_integer(maximum) and minimum >= 0 and maximum >= minimum,
       do: {:ok, cardinality}

  defp normalize_cardinality(value) do
    {:error,
     Error.new(:invalid_operation, "Invalid expected cardinality",
       details: %{code: :invalid_expected_cardinality, expected_cardinality: value}
     )}
  end

  defp cardinality_subset?(requested, domain) do
    {requested_min, requested_max} = cardinality_bounds(requested)
    {domain_min, domain_max} = cardinality_bounds(domain)

    requested_min >= domain_min and upper_bound_at_most?(requested_max, domain_max)
  end

  defp cardinality_bounds(:many), do: {0, :infinity}
  defp cardinality_bounds({:exactly, value}), do: {value, value}
  defp cardinality_bounds({:at_most, value}), do: {0, value}
  defp cardinality_bounds({:at_least, value}), do: {value, :infinity}
  defp cardinality_bounds({:between, minimum, maximum}), do: {minimum, maximum}

  defp upper_bound_at_most?(_requested, :infinity), do: true
  defp upper_bound_at_most?(:infinity, _domain), do: false
  defp upper_bound_at_most?(requested, domain), do: requested <= domain

  defp resolve_returning(%Operation{} = operation, contract) do
    operation_spec = Map.fetch!(contract.operations, operation.type)

    with {:ok, domain_returning} <- normalize_returning(map_value(operation_spec, :returning)),
         {:ok, returning} <-
           resolve_operation_returning(operation, operation_spec, domain_returning, contract) do
      public_returning(returning, operation.domain, contract)
    end
  end

  # No write returns a withheld field: one that is named is refused, and :all
  # is every stored field but those.
  defp public_returning(:none, _domain, _contract), do: {:ok, :none}

  defp public_returning(returning, domain, contract) do
    withheld = Redaction.root_fields(domain)

    cond do
      MapSet.size(withheld) == 0 ->
        {:ok, returning}

      returning == :all ->
        columns = Core.map_value(contract.source, :columns) || %{}
        computed = for {name, column} <- columns, computed_column?(column), do: field_id(name)

        fields =
          contract.source
          |> Core.map_value(:fields)
          |> List.wrap()
          |> Enum.map(&field_id/1)
          |> Enum.uniq()
          |> Enum.reject(&(MapSet.member?(withheld, &1) or &1 in computed))

        {:ok, fields}

      true ->
        with :ok <-
               returning
               |> Enum.filter(&MapSet.member?(withheld, &1))
               |> withheld_field_result(:returning),
             do: {:ok, returning}
    end
  end

  # A write returns stored columns only. Its condition may read a computed one, but not
  # one whose value comes from the rows of another table.
  defp unstored?(surface, source, field) do
    Enum.any?(map_value(source, :columns) || %{}, fn {name, column} ->
      field_id(name) == field and
        case surface do
          :returning ->
            computed_column?(column)

          :filter ->
            column |> map_value(:computed) |> map_value(:kind) |> to_string() ==
              "association_aggregate"
        end
    end)
  end

  defp computed_column?(column),
    do: not is_nil(map_value(column, :computed)) or not is_nil(map_value(column, :select))

  defp resolve_caller_returning(nil, domain_returning, contract) do
    with :ok <- validate_resolved_returning_fields(domain_returning, contract),
         do: {:ok, domain_returning}
  end

  defp resolve_caller_returning(requested, domain_returning, contract) do
    with {:ok, requested} <- normalize_returning(requested),
         true <- returning_subset?(requested, domain_returning),
         :ok <- validate_resolved_returning_fields(requested, contract) do
      {:ok, requested}
    else
      false ->
        {:error,
         Error.new(:invalid_operation, "Caller returning policy exceeds domain policy",
           details: %{
             code: :returning_policy_violation,
             domain_returning: domain_returning,
             requested_returning: requested
           }
         )}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp resolve_action_returning(operation, policy, contract) do
    policy_returning = map_value(policy, :returning)

    with {:ok, policy_returning} <- normalize_returning(policy_returning),
         {:ok, current_returning} <- normalize_returning(operation.returning),
         :ok <- ensure_action_policy_value(current_returning, policy_returning, :returning),
         :ok <- validate_resolved_returning_fields(policy_returning, contract) do
      {:ok, policy_returning}
    end
  end

  defp normalize_returning(value)
       when value in [nil, false, :minimal, "minimal", :count, "count", :none, "none"],
       do: {:ok, :none}

  defp normalize_returning(value)
       when value in [true, :all, "all", :record, "record", :records, "records"],
       do: {:ok, :all}

  defp normalize_returning(fields) when is_list(fields) do
    if Enum.all?(fields, &(is_atom(&1) or is_binary(&1))) do
      {:ok, Enum.map(fields, &field_id/1)}
    else
      invalid_returning(fields)
    end
  end

  defp normalize_returning(value), do: invalid_returning(value)

  defp invalid_returning(value) do
    {:error,
     Error.new(:invalid_operation, "Invalid returning policy",
       details: %{code: :invalid_returning_policy, returning: value}
     )}
  end

  defp returning_subset?(:none, _domain), do: true
  defp returning_subset?(_requested, :none), do: false
  defp returning_subset?(_requested, :all), do: true
  defp returning_subset?(:all, _domain), do: false

  defp returning_subset?(requested, domain) when is_list(requested) and is_list(domain) do
    MapSet.subset?(MapSet.new(requested), MapSet.new(domain))
  end

  defp returning_subset?(_requested, _domain), do: false

  defp validate_resolved_returning_fields(fields, contract) when is_list(fields),
    do: validate_declared_fields(fields, contract, :returning)

  defp validate_resolved_returning_fields(_returning, _contract), do: :ok

  defp ensure_action_policy_value(actual, expected, _kind) when actual == expected, do: :ok

  defp ensure_action_policy_value(actual, expected, kind) do
    {:error,
     Error.new(:invalid_operation, "Planned action builder policy was modified",
       details: %{
         code: :action_policy_mismatch,
         policy_kind: kind,
         expected: expected,
         actual: actual
       }
     )}
  end

  defp normalize_status("enabled"), do: :enabled
  defp normalize_status(status), do: status
  defp normalize_phase("preview"), do: :preview
  defp normalize_phase("execute"), do: :execute
  defp normalize_phase(phase), do: phase

  defp same_identifier?(nil, nil), do: true

  defp same_identifier?(left, right)
       when (is_atom(left) or is_binary(left)) and (is_atom(right) or is_binary(right)),
       do: to_string(left) == to_string(right)

  defp same_identifier?(left, right), do: left == right

  defp map_value(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp map_value(_map, _key), do: nil

  defp validate_choice_membership(%Operation{} = operation, command, nil, context) do
    record = choice_record(operation)
    names = choice_field_names(operation, record)

    attrs =
      Map.new(command.assignments, fn assignment ->
        {Map.get(names, assignment.field, assignment.field),
         Mutation.input_value(assignment.value)}
      end)

    ChoiceMembership.validate(operation, attrs, record, context)
  end

  defp validate_choice_membership(%Operation{} = operation, command, proof, context) do
    record = choice_record(operation)
    names = choice_field_names(operation, record)
    known = MapSet.new(Map.keys(proof.request.field_types), &to_string/1)

    # A conflict branch must not let ignored INSERT attributes replace stored
    # fields in a resolver's dependent record. The final projection proved this
    # exact canonical candidate, including every requested choice dependency.
    record =
      record
      |> Enum.reject(fn {key, _value} ->
        (is_atom(key) or is_binary(key)) and MapSet.member?(known, to_string(key))
      end)
      |> Map.new()
      |> Map.merge(
        Map.new(proof.normalized, fn {field, value} ->
          {Map.get(names, field, field), value}
        end)
      )

    persisted =
      if proof.state.branch == :conflict,
        do: MapSet.new(command.metadata.upsert_update_fields, &to_string/1),
        else: MapSet.new(command.assignments, &to_string(&1.field))

    attrs =
      command.assignments
      |> Enum.filter(&MapSet.member?(persisted, to_string(&1.field)))
      |> Map.new(fn assignment ->
        field = to_string(assignment.field)
        {Map.get(names, field, field), Map.fetch!(proof.normalized, field)}
      end)

    ChoiceMembership.validate(operation, attrs, record, context)
  end

  defp choice_record(operation) do
    case Keyword.get(operation.opts || [], :choice_source_record) || filter_record(operation) do
      record when is_struct(record) -> Map.from_struct(record)
      record when is_map(record) -> record
      _ -> %{}
    end
  end

  defp choice_field_names(operation, record) do
    source = map_value(operation.domain, :source) || %{}
    columns = map_value(source, :columns) || %{}
    attrs = operation.attrs || operation.changes || %{}

    [Map.keys(columns), Map.keys(record), Map.keys(attrs)]
    |> List.flatten()
    |> Enum.filter(&(is_atom(&1) or is_binary(&1)))
    |> Map.new(&{to_string(&1), &1})
  end

  defp choice_candidate?(operation) do
    source = map_value(operation.domain, :source) || %{}

    [map_value(source, :columns), map_value(operation.domain, :columns)]
    |> Enum.filter(&is_map/1)
    |> Enum.any?(fn columns ->
      Enum.any?(columns, fn {_field, column} ->
        reference = map_value(column, :reference)

        declares_choice?(column, reference)
      end)
    end)
  end

  defp filter_record(%Operation{filters: filters}) when is_list(filters) do
    filters
    |> Enum.reduce(%{}, fn
      {field, value}, record when is_atom(field) or is_binary(field) ->
        Map.put(record, field, value)

      {field, comparator, value}, record
      when (is_atom(field) or is_binary(field)) and comparator in [:eq, "eq", "="] ->
        Map.put(record, field, value)

      _filter, record ->
        record
    end)
  end

  defp relation(%{source: source}) when is_map(source) do
    relation = SelectoUpdato.WriteContract.relation_name(source)

    cond do
      not SelectoUpdato.WriteContract.relation_valid?(source) ->
        {:error,
         Error.new(
           :invalid_domain,
           "a write domain names the schema of its table once, in source_table or in source_schema",
           details: %{relation: to_string(relation)}
         )}

      is_atom(relation) or (is_binary(relation) and String.trim(relation) != "") ->
        {:ok, relation}

      true ->
        {:error,
         Error.new(:invalid_domain, "write domain source must declare source_table or table")}
    end
  end

  defp assignments(%Operation{type: :insert, attrs: attrs} = operation, contract, context)
       when is_map(attrs),
       do: assignment_list(attrs, :insert, operation, contract, context)

  defp assignments(%Operation{type: :update, changes: changes} = operation, contract, context)
       when is_map(changes),
       do: assignment_list(changes, :update, operation, contract, context)

  defp assignments(%Operation{type: :upsert, attrs: attrs} = operation, contract, context)
       when is_map(attrs),
       do: assignment_list(attrs, :insert, operation, contract, context)

  defp assignments(%Operation{type: :delete}, _contract, _context), do: {:ok, []}

  defp assignments(%Operation{type: type}, _contract, _context) do
    {:error,
     Error.new(:invalid_operation, "operation requires a map of write values",
       details: %{operation: type}
     )}
  end

  defp assignment_list(values, operation, updato_operation, contract, context) do
    tenant = contract.scope[:tenant]
    tenant_field = tenant && tenant[:field]

    with :ok <-
           validate_input_required_fields(values, operation, updato_operation, contract, context) do
      values
      |> Enum.reduce_while({:ok, []}, fn {field, value}, {:ok, assignments} ->
        field_id = field_id(field)

        value =
          normalize_assignment_value(value, updato_operation, field_id)

        assignment_value_step(
          operation,
          tenant_field,
          field_id,
          contract,
          updato_operation,
          context,
          value,
          assignments,
          field
        )
      end)
      |> case do
        {:ok, assignments} ->
          assignments = Enum.reverse(assignments)

          assignment_tenant_result(operation, tenant_field, context, assignments)

        error ->
          error
      end
    end
  end

  # These trusted values are materialized by the ordinary assignment pipeline.
  # Validate caller-required fields first without treating governed autofill as
  # an omission; the final assigned values are checked again after materialization.
  defp validate_input_required_fields(
         _values,
         :update,
         %Operation{reference_only: true},
         _contract,
         _context
       ),
       do: :ok

  defp validate_input_required_fields(values, operation, _updato_operation, contract, context)
       when operation in [:insert, :update, :upsert] do
    known = Map.new(values, fn {field, value} -> {field_id(field), value} end)
    tenant = contract.scope[:tenant]

    known =
      if tenant && not is_nil(context[:tenant_id]),
        do: Map.put_new(known, field_id(tenant[:field]), context[:tenant_id]),
        else: known

    known =
      Enum.reduce(WriteContract.foreign_keys(contract), known, fn {field, spec}, acc ->
        input_required_foreign_key(spec, context, acc, field)
      end)

    validate_required_fields(known, operation, contract)
  end

  defp validate_input_required_fields(
         _values,
         _operation,
         _updato_operation,
         _contract,
         _context
       ),
       do: :ok

  defp required_assignment_fields(_assignments, %Operation{reference_only: true}, _contract),
    do: :ok

  defp required_assignment_fields(assignments, %Operation{type: type}, contract) do
    values =
      Map.new(assignments, fn %{field: field, value: value} ->
        {field, Mutation.input_value(value)}
      end)

    validate_required_fields(values, type, contract)
  end

  defp validate_required_fields(values, operation, contract)
       when is_map(values) and operation in [:insert, :update, :upsert] do
    present_fields = values |> Map.keys() |> Enum.map(&field_id/1) |> MapSet.new()

    missing =
      contract.fields
      |> Enum.filter(fn {_field, spec} ->
        required_on = List.wrap(spec_value(spec, :required_on))

        (operation in [:insert, :upsert] and spec_value(spec, :required) == true) or
          Enum.any?(
            required_on,
            &(to_string(&1) == to_string(operation) or
                (operation == :upsert and to_string(&1) in ["insert", "update"]))
          )
      end)
      |> Enum.map(fn {field, _spec} -> field end)
      |> Enum.reject(fn field ->
        MapSet.member?(present_fields, field) and
          present_required_value?(value_for_field(values, field))
      end)

    case missing do
      [] ->
        :ok

      fields ->
        {:error,
         Error.new(:validation, "required write fields are missing",
           details: %{
             code: :missing_required_write_fields,
             errors: Enum.map(fields, &{[&1], "is required"}),
             fields: fields
           }
         )}
    end
  end

  defp validate_required_fields(_values, _operation, _contract), do: :ok

  defp present_required_value?(%Mutation{node: {:literal, value}}),
    do: present_required_value?(value)

  defp present_required_value?(%Mutation{}), do: false

  defp present_required_value?(nil), do: false
  defp present_required_value?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_required_value?(_value), do: true

  defp value_for_field(values, field) do
    Enum.find_value(values, fn {key, value} -> if field_id(key) == field, do: {:found, value} end)
    |> case do
      {:found, value} -> value
      nil -> nil
    end
  end

  # The core contract grants a field per operation; Updato additionally fails
  # closed on the flags that forbid caller writes: an immutable field never
  # changes after insert, and a server-managed field is never caller-written.
  defp field_write_denial(contract, operation, field_id) do
    spec = WriteContract.field_spec(contract, field_id) || %{}

    cond do
      not Core.relation_field?(contract.source, field_id) -> :unknown
      not WriteContract.writable?(contract, operation, field_id) -> :not_writable
      spec_value(spec, :server_managed) == true -> :server_managed
      operation == :update and spec_value(spec, :immutable) == true -> :immutable
      forbidden_field?(spec, operation) -> :forbidden_on
      true -> nil
    end
  end

  defp forbidden_field?(spec, operation) do
    Enum.any?(List.wrap(spec_value(spec, :forbidden_on)), fn op ->
      to_string(op) == to_string(operation) or
        (operation == :upsert and to_string(op) == "insert")
    end)
  end

  defp ensure_update_tenant_assignment(assignments, field, tenant_id) do
    field = field_id(field)

    if Enum.all?(assignments, fn assignment ->
         field_id(assignment.field) != field or match?({:literal, ^tenant_id}, assignment.value)
       end) do
      {:ok, assignments}
    else
      tenant_mismatch(field)
    end
  end

  defp ensure_tenant_assignment(assignments, field, tenant_id) do
    field = field_id(field)

    case Enum.find(assignments, &(field_id(&1.field) == field)) do
      nil ->
        {:ok, assignments ++ [%{field: field, value: {:literal, tenant_id}}]}

      %{value: {:literal, ^tenant_id}} ->
        {:ok, assignments}

      _ ->
        {:error,
         Error.new(:tenant_mismatch, "insert tenant value must match trusted tenant context",
           details: %{field: field}
         )}
    end
  end

  defp predicate(%Operation{type: :insert}, _contract, _context, _query_predicate),
    do: {:ok, nil}

  defp predicate(%Operation{type: :upsert}, _contract, _context, _query_predicate),
    do: {:ok, nil}

  defp predicate(%Operation{filters: filters} = operation, contract, context, query_predicate)
       when operation.type in [:update, :delete] do
    with {:ok, predicates} <- scope_predicates(filters, contract, context) do
      predicates =
        if is_nil(query_predicate), do: predicates, else: predicates ++ [query_predicate]

      predicate_result(predicates, operation, contract)
    end
  end

  # A write that gives a stored row its tenant reaches only a row that has that tenant
  # already. A row never moves to another one: a form may send the tenant back, and a real
  # move finds no row. A database may take two tenants for one, such as acme and ACME, so a
  # filter of the caller does not say it (put_caller_predicates/6). The adapter puts the
  # condition of an upsert on its update part (`metadata.stored_tenants`).
  defp keep_stored_tenant(predicate, %Operation{type: type} = operation, contract, assignments)
       when type in [:update, :upsert] do
    given =
      for field <- stored_tenants(operation, contract, assignments),
          do: {field, assignment_for(assignments, field).value}

    moved = Enum.find(given, &(not match?({_field, {:literal, _id}}, &1)))
    all = conjuncts(predicate)

    cond do
      moved ->
        tenant_mismatch(elem(moved, 0))

      type == :upsert ->
        {:ok, predicate}

      true ->
        case Enum.reject(Enum.map(given, &kept_tenant/1), &(&1 in all)) do
          [] -> {:ok, predicate}
          kept -> {:ok, {:and, all ++ kept}}
        end
    end
  end

  defp keep_stored_tenant(predicate, _operation, _contract, _assignments), do: {:ok, predicate}

  # A row of no tenant stays one.
  defp kept_tenant({field, {:literal, nil}}), do: {:is_null, {:field, field}}
  defp kept_tenant({field, value}), do: {:eq, {:field, field}, value}

  defp kept_tenants(%Command{operation: :update} = command, operation, contract) do
    for field <- stored_tenants(operation, contract, command.assignments),
        do: kept_tenant({field, assignment_for(command.assignments, field).value})
  end

  defp kept_tenants(_command, _operation, _contract), do: []

  # The declared tenant column, if the write gives it to a stored row. One of the conflict
  # target has the value already.
  defp stored_tenants(%Operation{type: type} = operation, contract, assignments) do
    column = Core.map_value(contract.source, :tenant_field)
    field = field_name?(column) && field_id(column)

    if field && assignment_for(assignments, field) &&
         (type == :update or writes_stored?(operation, contract, assignments, field)),
       do: [field],
       else: []
  end

  defp writes_stored?(operation, contract, assignments, field) do
    updated = operation.upsert_update_fields || upsert_update_fields(contract, assignments)

    Enum.any?(updated, &(field_id(&1) == field)) and
      not Enum.any?(List.wrap(operation.conflict_target), &(field_id(&1) == field))
  end

  defp put_stored_tenants(
         %Command{operation: :upsert} = command,
         operation,
         contract,
         assignments
       ) do
    case stored_tenants(operation, contract, assignments) do
      [] -> command
      fields -> %{command | metadata: Map.put(command.metadata, :stored_tenants, fields)}
    end
  end

  defp put_stored_tenants(command, _operation, _contract, _assignments), do: command

  @doc false
  # The filters of an update or delete with every condition that limits it to
  # the rows of its tenant and site. A nested sync takes the conditions of its
  # delete from here too, so it reaches no row that a single delete would not.
  def scope_predicates(filters, contract, context) do
    with {:ok, filters} <- bind_tenant_scope(filters, contract, context),
         {:ok, filters} <- bind_site_pin(filters, contract) do
      filters |> bind_root_tenant_column(contract, context) |> compile_filters()
    end
  end

  @doc false
  # The contract with the sites that `filters` name as well. For trusted filters only:
  # a filter of the caller never names the site.
  def pin_trusted_sites(%{scope: %{site_pin: %{child: false} = pin}} = contract, filters) do
    values = intersect_pins(pin.values, site_values(filters, pin.field))
    %{contract | scope: Map.put(contract.scope, :site_pin, %{pin | values: values})}
  end

  def pin_trusted_sites(contract, _filters), do: contract

  @doc false
  def bind_filter_times(predicates, operation, opts) when is_list(predicates) do
    with {:ok, {:and, predicates}} <- bind_filter_times({:and, predicates}, operation, opts),
         do: {:ok, predicates}
  end

  def bind_filter_times(predicate, operation, opts),
    do: FilterTimes.bind(predicate, QueryEnforcement.field_types(operation.domain), opts)

  # After the rules, which judge the values that the caller sent.
  defp bind_assigned_times(%Command{assignments: assignments} = command, operation, opts) do
    with {:ok, assignments} <-
           FilterTimes.bind_assignments(
             assignments,
             QueryEnforcement.field_types(operation.domain),
             opts
           ),
         do: {:ok, %{command | assignments: assignments}}
  end

  # A write-once field may be set by an update only while it is still null, so
  # the guard is part of the atomic mutation predicate rather than a prior read.
  # A row whose value is already set matches no row and fails the cardinality
  # check instead of being overwritten.
  defp write_once_guards(%Operation{type: :update, changes: changes}, contract)
       when is_map(changes) do
    changes
    |> Map.keys()
    |> Enum.filter(&(is_atom(&1) or is_binary(&1)))
    |> Enum.map(&field_id/1)
    |> Enum.filter(fn field ->
      spec = WriteContract.field_spec(contract, field) || %{}
      spec_value(spec, :write_once) == true
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{:is_null, {:field, &1}})
  end

  defp write_once_guards(%Operation{}, _contract), do: []

  defp bind_tenant_scope(filters, %{scope: %{tenant: %{field: field}}}, context) do
    case context[:tenant_id] do
      nil ->
        {:error,
         Error.new(:missing_tenant_scope, "tenant-scoped writes require trusted tenant context",
           details: %{field: field}
         )}

      tenant_id ->
        tenant_bound_filters(filters, field, tenant_id)
    end
  end

  defp bind_tenant_scope(filters, %{scope: %{}}, _context), do: {:ok, filters}

  defp verify_tenant_filters(filters, field, tenant_id) do
    # Every positive tenant conjunct must admit the trusted tenant: an
    # equality to it, or an IN set containing it (intersected). One that
    # excludes it is a tenant mismatch.
    excluding =
      Enum.find(filters, fn
        {filter_field, {comparator, values}}
        when comparator in [:in, "in"] and is_list(values) ->
          tenant_field?(filter_field, field) and tenant_id not in values

        {filter_field, {comparator, value}} when comparator in [:eq, "eq", :=, "="] ->
          tenant_field?(filter_field, field) and not match?(^tenant_id, value)

        {filter_field, value} ->
          tenant_field?(filter_field, field) and not match?(^tenant_id, value)

        {filter_field, comparator, value} when comparator in [:eq, "eq", "="] ->
          tenant_field?(filter_field, field) and not match?(^tenant_id, value)

        {filter_field, comparator, values} when comparator in [:in, "in"] and is_list(values) ->
          tenant_field?(filter_field, field) and tenant_id not in values

        # Any other comparison on the tenant field cannot be proven to admit
        # the trusted tenant.
        {filter_field, _comparator, _value} ->
          tenant_field?(filter_field, field)

        _filter ->
          false
      end)

    if is_nil(excluding), do: :ok, else: tenant_mismatch(field)
  end

  defp compile_filters(filters) when is_list(filters) do
    filters
    |> Enum.reduce_while({:ok, []}, fn
      {:or, filters}, {:ok, predicates} when is_list(filters) and length(filters) in 1..8 ->
        case compile_filters(filters) do
          {:ok, children} -> {:cont, {:ok, [{:or, children} | predicates]}}
          error -> {:halt, error}
        end

      # A NULL pin is IS NULL (`= NULL` matches nothing).
      {field, nil}, {:ok, predicates} when is_atom(field) or is_binary(field) ->
        {:cont, {:ok, [{:is_null, {:field, field_id(field)}} | predicates]}}

      # A Selecto operator expression ({:>, v}, {:in, list}, {:not_in, list},
      # {:between, a, b}, "!=", a list, :not_null, ...) is not a governed
      # write filter yet: it refuses typed before any SQL runs (bound as one
      # literal it failed in the driver; compiled, its values would need the
      # read's type coercion, which governed writes do not apply).
      {field, value}, _acc
      when (is_atom(field) or is_binary(field)) and
             (is_tuple(value) or is_list(value) or value in [:not_null, :not_nil]) ->
        {:halt, unsupported_filter_operator(field, value)}

      {field, value}, {:ok, predicates} when is_atom(field) or is_binary(field) ->
        {:cont, {:ok, [{:eq, {:field, field_id(field)}, {:literal, value}} | predicates]}}

      {field, comparator, values}, {:ok, predicates}
      when (is_atom(field) or is_binary(field)) and comparator in [:in, "in"] and
             is_list(values) and values != [] ->
        literals = Enum.map(values, &{:literal, &1})
        {:cont, {:ok, [{:in, {:field, field_id(field)}, literals} | predicates]}}

      {field, comparator, value} = filter, {:ok, predicates}
      when is_atom(field) or is_binary(field) ->
        comparison_filter_step(field, comparator, value, filter, predicates)

      filter, _acc ->
        {:halt, invalid_filter(filter)}
    end)
    |> case do
      {:ok, predicates} -> {:ok, Enum.reverse(predicates)}
      error -> error
    end
  end

  defp compile_comparison_filter(field, comparator, value) do
    case normalize_comparator(comparator) do
      {:ok, operator} when operator in [:is_null, :not_null] and is_nil(value) ->
        {:ok, {operator, {:field, field_id(field)}}}

      {:ok, operator} when operator in [:is_null, :not_null] ->
        :error

      {:ok, operator} ->
        {:ok, {operator, {:field, field_id(field)}, {:literal, value}}}

      :error ->
        :error
    end
  end

  defp normalize_comparator(value) when value in [:eq, "eq", "="], do: {:ok, :eq}
  defp normalize_comparator(value) when value in [:neq, "neq", "!=", "<>"], do: {:ok, :neq}
  defp normalize_comparator(value) when value in [:gt, "gt", ">"], do: {:ok, :gt}
  defp normalize_comparator(value) when value in [:gte, "gte", ">="], do: {:ok, :gte}
  defp normalize_comparator(value) when value in [:lt, "lt", "<"], do: {:ok, :lt}
  defp normalize_comparator(value) when value in [:lte, "lte", "<="], do: {:ok, :lte}
  defp normalize_comparator(value) when value in [:is_null, "is_null"], do: {:ok, :is_null}
  defp normalize_comparator(value) when value in [:not_null, "not_null"], do: {:ok, :not_null}
  defp normalize_comparator(_value), do: :error

  defp unsupported_filter_operator(field, value) do
    operator =
      cond do
        is_tuple(value) and tuple_size(value) > 0 -> elem(value, 0)
        is_list(value) -> :in
        true -> value
      end

    {:error,
     Error.new(
       :unsupported_filter_operator,
       "governed write filters accept a field equal to a value or nil; " <>
         "operator forms (ranges, IN, NOT IN, !=, BETWEEN, lists) are not supported",
       details: %{field: field, operator: operator}
     )}
  end

  defp invalid_filter(filter) do
    {:error,
     Error.new(
       :invalid_predicate,
       "portable writes only accept comparison, null-test and non-empty IN filters",
       details: %{filter: filter}
     )}
  end

  defp expected_cardinality(contract, operation) do
    contract.operations
    |> Map.fetch!(operation)
    |> map_value(:expected_cardinality)
    |> Command.cardinality_from_json()
    |> case do
      nil -> {:exactly, 1}
      cardinality -> cardinality
    end
  end

  defp insert_admission(operation, contract, context, query_predicate, opts) do
    case QueryEnforcement.storage_insert_admission_backend(operation, opts) do
      nil ->
        {:ok, nil}

      backend ->
        with {:ok, filters} <- bind_tenant_scope(operation.filters || [], contract, context),
             {:ok, filters} <- bind_site_pin(filters, contract),
             filters = bind_root_tenant_column(filters, contract, context),
             {:ok, predicates} <- compile_filters(filters) do
          predicates = if query_predicate, do: predicates ++ [query_predicate], else: predicates

          with {:ok, predicates} <- bind_filter_times(predicates, operation, opts),
               do: insert_admission_result(predicates, backend, contract)
        end
    end
  end

  defp admission(:sqlite, predicate, _contract),
    do: {:ok, %{storage_backend: :sqlite, predicate: predicate}}

  # The MySQL-family re-read finds the stored row by the domain primary key:
  # an undeclared key defaults to `id`, and a composite key cannot name one
  # stored row, so the guarded insert is refused as not evaluable.
  defp admission(backend, predicate, contract) do
    case primary_key_column(map_value(contract.source, :primary_key)) do
      {:ok, key} ->
        {:ok, %{storage_backend: backend, predicate: predicate, primary_key: key}}

      :error ->
        {:error,
         Error.new(
           :query_enforcement,
           "guarded insert admission needs a single-column primary key",
           details: %{code: :query_rule_not_evaluable, operation: :insert}
         )}
    end
  end

  defp primary_key_column(nil), do: {:ok, "id"}
  defp primary_key_column([key]), do: primary_key_column(key)

  defp primary_key_column(key) when (is_atom(key) and not is_boolean(key)) or is_binary(key),
    do: if(to_string(key) == "", do: :error, else: {:ok, to_string(key)})

  defp primary_key_column(_key), do: :error

  defp command_metadata(
         operation,
         contract,
         assignments,
         query_predicate,
         foreign_key_guards,
         insert_admission
       ) do
    metadata = %{
      domain_fingerprint: contract.fingerprint,
      field_types: storage_field_types(operation, contract)
    }

    metadata =
      case scope_fields(operation, contract) do
        [] -> metadata
        fields -> Map.put(metadata, :tenant_fields, fields)
      end

    metadata =
      if insert_admission,
        do: Map.put(metadata, :insert_admission, insert_admission),
        else: metadata

    metadata =
      case QueryEnforcement.metadata(operation, query_predicate) do
        nil -> metadata
        query_metadata -> Map.put(metadata, :query_enforcement, query_metadata)
      end

    metadata =
      case foreign_key_guards do
        [] -> metadata
        guards -> Map.put(metadata, :foreign_key_guards, guards)
      end

    metadata =
      if operation.reference_only == true,
        do: Map.put(metadata, :reference_only, true),
        else: metadata

    if operation.type == :upsert do
      metadata
      |> Map.put(:conflict_target, List.wrap(operation.conflict_target))
      |> Map.put(:declared_conflict_targets, declared_conflict_targets(contract))
      |> Map.put(
        :upsert_update_fields,
        if(is_list(operation.upsert_update_fields),
          do: Enum.map(operation.upsert_update_fields, &to_string/1),
          else: upsert_update_fields(contract, assignments)
        )
      )
    else
      metadata
    end
  end

  @doc false
  # The columns that decide whose row a write touches. Adapters of databases
  # whose collations can take different tenants as equal (SQLite, MySQL,
  # MariaDB) compare them as they are stored, in write conditions, re-reads
  # and admission, judged by declared type.
  def scope_fields(%Operation{} = operation, contract),
    do: Enum.uniq(tenant_fields(contract) ++ host_fields(operation))

  defp tenant_fields(contract) do
    [
      Core.map_value(contract.source, :tenant_field),
      get_in(contract.scope, [:tenant, :field]),
      contract.scope[:root_tenant_column],
      get_in(contract.scope, [:site_pin, :field])
    ]
    |> Enum.filter(&field_name?/1)
    |> Enum.map(&field_id/1)
  end

  # Every field a host-installed or trusted predicate compares with =, <>,
  # !=, IN or NOT IN anywhere in its tree (through AND/OR/NOT): the domain's
  # required filters, the trusted context's required filters and the enforced
  # query. Such a predicate decides tenant identity even on a domain without
  # tenant_field. The caller's own write filters are not host scope.
  defp host_fields(%Operation{} = operation) do
    (List.wrap(Limits.Source.required(operation.domain, operation.limits)) ++
       Limits.at(operation.limits, :store) ++
       Limits.at(Limits.guards(operation), :match))
    |> Enum.flat_map(&ExactCompare.comparison_fields/1)
    |> Enum.map(&(&1 |> String.split(".") |> List.last()))
  end

  # The tenants whose rows a write may refer to: the bound one, and within it those
  # that the host and the domain allow, on the root's own tenant column and on a
  # column with the name of the referenced one. The limits of the rows above a
  # nested one hold for what it refers to as well. Where nothing limits them, the row that
  # is written says which tenant it is (`tenant_value: :row`). A row that belongs to no
  # tenant has `nil`.
  #
  # An association that pairs a column of the row with the referenced one, by
  # `source_scope_key` and `target_scope_key`, takes the ids of that column alone:
  # those it is limited or bound to, else the value that the write assigns it.
  defp reference_tenant(operation, contract, relation, tenant_field, context, pair \\ nil) do
    column = field_id(tenant_field)
    declared = tenant_columns(contract)

    host =
      Limits.host(Limits.guards(operation)) ++
        Limits.host(operation.limits) ++ Limits.at(operation.limits, :store)

    limits = List.wrap(Limits.Source.required(operation.domain, operation.limits)) ++ host
    above = operation.limits.above
    bound = context[:tenant_id]

    {names, tenant_id} =
      case pair do
        nil ->
          {&[column, List.first(&1)], bound}

        {source, _value} ->
          held? = source in bound_columns(declared, contract, context)
          {fn _columns -> [source] end, if(held?, do: bound)}
      end

    {sets, others} =
      [{declared, Enum.flat_map(limits, &conjuncts/1)} | above]
      |> Enum.flat_map(&conditions_on(&1, names, bound))
      |> Enum.unzip()

    sets = if tenant_id, do: [[tenant_id] | Enum.concat(sets)], else: Enum.concat(sets)

    case {sets, Enum.concat(others), pair} do
      {[], [], _pair} when is_nil(bound) ->
        {:ok, if(tenant_row?(operation, contract), do: tenant_of_row(column))}

      {[], [], {source, nil}} ->
        unbound_reference(relation, source)

      {[], [], {_source, value}} ->
        reference_guard(operation, relation, column, [value])

      {[_ | _], [], _pair} ->
        reference_guard(operation, relation, column, common_ids(sets))

      _other ->
        unbound_reference(relation, column)
    end
  end

  # The tenants of each tenant column of a referenced table, a list with one entry
  # for each. With one tenant column that is `reference_tenant/6`.
  #
  # With two, a referenced table that lists both is held to both, each by its own name
  # and with its own values, whichever of them the domain names as its tenant column. A
  # table that lists one of them is held to that one. A column without a value refuses
  # the write: the row that it refers to may be another tenant's.
  defp reference_tenants(operation, contract, reference, tenant_field, context, pair \\ nil) do
    relation = reference.relation
    column = field_id(tenant_field)

    case contract.scope[:held] do
      nil ->
        with {:ok, tenant} <-
               reference_tenant(operation, contract, relation, column, context, pair),
             do: {:ok, List.wrap(tenant)}

      held ->
        with {:ok, pairs, tenants} <-
               named_pairs(operation, contract, relation, column, held, context, pair),
             {:ok, tenants} <-
               held_tenants(pairs, tenants, operation, contract, relation, held),
             do: one_referenced_row(tenants, operation, contract, reference)
    end
  end

  # The columns of the referenced table with the tenant column of the write that each
  # one is compared with, and the limit by a column of the row that is none of these.
  defp named_pairs(operation, contract, relation, column, held, context, pair) do
    names = Enum.map(held, &elem(&1, 0))

    fields =
      operation.domain
      |> referenced_relations(contract, to_string(relation), &SqlName.same_table?/2)
      |> Enum.flat_map(fn {source, _tenant_field} -> Core.relation_fields(source) end)
      |> Enum.map(&field_id/1)

    listed = Enum.filter(names, &(&1 == column or &1 in fields))
    by_name = Enum.map(listed, &{&1, &1})

    source = pair && elem(pair, 0)

    cond do
      is_nil(pair) and column in names ->
        {:ok, by_name, []}

      is_nil(pair) ->
        unpaired_tenant_column(relation, column)

      source in names and listed == names ->
        {:ok, Enum.uniq([{column, source} | by_name]), []}

      source in names ->
        {:ok, [{column, source}], []}

      true ->
        with {:ok, tenant} <-
               reference_tenant(operation, contract, relation, column, context, pair),
             do: {:ok, by_name, List.wrap(tenant)}
    end
  end

  defp held_tenants(pairs, tenants, operation, contract, relation, held) do
    values =
      Enum.map(pairs, fn {column, name} ->
        {column, held_ids(operation, contract, name, List.keyfind(held, name, 0), held)}
      end)

    # Host code without any tenant has that of the row, as with one tenant column.
    if tenants == [] and Enum.all?(held, fn {_name, ids} -> is_nil(ids) end) and
         Enum.all?(values, fn {_column, ids} -> ids == {:ok, nil} end) do
      {:ok, Enum.map(values, fn {column, _ids} -> tenant_of_row(column) end)}
    else
      Enum.reduce_while(values, {:ok, tenants}, fn
        {column, {:ok, [_ | _] = ids}}, {:ok, tenants} ->
          case reference_guard(operation, relation, column, ids) do
            {:ok, tenant} -> {:cont, {:ok, tenants ++ [tenant]}}
            error -> {:halt, error}
          end

        {column, {:ok, nil}}, _tenants ->
          {:halt, unbound_reference(relation, column, :missing_tenant_scope)}

        {column, _none}, _tenants ->
          {:halt, unbound_reference(relation, column)}
      end)
    end
  end

  defp tenant_of_row(column), do: %{tenant_field: column, tenant_value: :row}

  # The values of one tenant column: those that it is held to, within the conditions of
  # the host and the domain on it, also those of the rows above.
  defp held_ids(operation, contract, name, {name, ids}, held) do
    names = Enum.map(held, &elem(&1, 0))
    first? = name == hd(names)

    host =
      Limits.host(Limits.guards(operation)) ++
        Limits.host(operation.limits) ++ Limits.at(operation.limits, :store)

    limits = List.wrap(Limits.Source.required(operation.domain, operation.limits)) ++ host

    {sets, others} =
      [{tenant_columns(contract), Enum.flat_map(limits, &conjuncts/1)} | operation.limits.above]
      |> Enum.flat_map(fn {declared, filters} ->
        own = List.first(declared)
        role = if first? and own not in names, do: own

        for column <- Enum.uniq([name, role]),
            not is_nil(column),
            do: Selecto.Tenant.column_conditions(filters, column)
      end)
      |> Enum.unzip()

    case {List.wrap(ids && [ids]) ++ Enum.concat(sets), Enum.concat(others)} do
      {[], []} -> {:ok, nil}
      {sets, []} -> {:ok, common_ids(sets)}
      # A bound row lies within these conditions, so its tenant does as well.
      {_sets, _others} when first? and not is_nil(ids) -> {:ok, ids}
      _other -> :error
    end
  end

  # Each limit is a guard of its own. They speak of one row where the key names one.
  defp one_referenced_row([_, _ | _] = tenants, operation, contract, reference) do
    primary_key? =
      operation.domain
      |> referenced_relations(contract, to_string(reference.relation), &SqlName.same_table?/2)
      |> Enum.any?(fn {source, _tenant_field} ->
        primary_key?(reference.target_field, source, nil)
      end)

    if primary_key? do
      {:ok, tenants}
    else
      {:error,
       Error.new(
         :invalid_domain,
         "a reference to a table with two tenant columns must name its primary key",
         details: %{
           code: :foreign_key_tenant_scope_undeclared,
           reason: :not_the_primary_key,
           relation: reference.relation,
           target_field: reference.target_field
         }
       )}
    end
  end

  defp one_referenced_row(tenants, _operation, _contract, _reference), do: {:ok, tenants}

  defp unpaired_tenant_column(relation, column) do
    {:error,
     Error.new(
       :invalid_domain,
       "the tenant column of #{relation} is neither of the two that this write is held to; " <>
         "pair it by source_scope_key and target_scope_key",
       details: %{
         code: :foreign_key_tenant_scope_undeclared,
         reason: :unpaired_tenant_column,
         relation: relation,
         tenant_field: column
       }
     )}
  end

  # A bound row is its tenant's and lies within these limits, so its own tenant
  # column is settled.
  defp conditions_on({declared, filters}, names, bound) do
    own = List.first(declared)
    settled = if bound, do: own

    for name <- Enum.uniq(names.(declared)),
        name not in [nil, settled],
        do: Selecto.Tenant.column_conditions(filters, name)
  end

  # The columns that a bound tenant holds: the root's own tenant column, the one
  # that the tenant names and the one that a graph child takes it on.
  defp bound_columns(declared, contract, context) do
    [List.first(declared), context[:tenant_field], contract.scope[:root_tenant_column]]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&field_id/1)
  end

  # An id is the same as a number and as text.
  defp common_ids([first | sets]) do
    sets = Enum.map(sets, &MapSet.new(&1, fn id -> to_string(id) end))

    first
    |> Enum.filter(fn id -> Enum.all?(sets, &(to_string(id) in &1)) end)
    |> Enum.uniq()
  end

  # The ids as the referenced column holds them.
  defp reference_guard(_operation, relation, column, []), do: unbound_reference(relation, column)

  defp reference_guard(operation, relation, column, ids) do
    type =
      operation.domain
      |> ExactCompare.relations_for_table(relation)
      |> Enum.map(&ExactCompare.declared_type_of(&1, column))
      |> Enum.uniq()

    typed = Enum.map(ids, &reference_id(&1, type))

    cond do
      :error in typed -> invalid_reference_id(relation, column)
      match?([_], typed) -> {:ok, guard_tenant(operation.domain, column, hd(typed))}
      true -> {:ok, guard_tenant(operation.domain, column, Enum.uniq(typed))}
    end
  end

  defp reference_id(id, [type]) when type in [:integer, :id] and is_binary(id) do
    Selecto.Builder.Sql.Where.typed_value(type, id)
  rescue
    _refusal in Selecto.Builder.ScopeRefusal -> :error
  end

  defp reference_id(id, [type]) when type in [:string, :text] and is_number(id),
    do: to_string(id)

  defp reference_id(id, _type), do: id

  defp invalid_reference_id(relation, column) do
    {:error,
     Error.new(
       :missing_tenant_scope,
       "a tenant limit names an id that #{relation}.#{column} cannot hold",
       details: %{code: :unbound_reference_tenant, relation: relation, tenant_field: column}
     )}
  end

  defp unbound_reference(relation, column, code \\ :unbound_reference_tenant) do
    {:error,
     Error.new(
       :missing_tenant_scope,
       "the limits of this write name no tenant whose #{relation} rows it may refer to; " <>
         "limit #{column} by a value or an :in list, or bind the tenant",
       details: %{code: code, relation: relation, tenant_field: column}
     )}
  end

  # A reference guard's tenant binding. `tenant_exact: false` when the domain
  # types the tenant column as a value that compares exactly already
  # everywhere it declares it (MySQL-family adapters keep the plain
  # comparison), `:bytes` for a UUID tenant (compared by its stored bytes,
  # unconverted).
  defp guard_tenant(domain, tenant_field, tenant_id) do
    guard = %{tenant_field: tenant_field, tenant_value: tenant_id}

    case ExactCompare.text_column?(domain, tenant_field) do
      true -> guard
      mode -> Map.put(guard, :tenant_exact, mode)
    end
  end

  defp declared_conflict_targets(contract) do
    contract.operations
    |> Map.fetch!(:upsert)
    |> map_value(:conflict_targets)
    |> case do
      nil -> []
      targets -> targets
    end
  end

  # An epoch is stored as a number, which in milliseconds needs 64 bits.
  defp storage_field_types(operation, contract) do
    columns = QueryEnforcement.field_types(operation.domain)

    Map.new(portable_field_types(contract), fn {field, type} ->
      epoch? = columns |> Map.get(to_string(field), %{type: type}) |> Instant.epoch?()
      {field, if(epoch?, do: :bigint, else: type)}
    end)
  end

  # The columns of the table. A computed one is not stored, so no adapter is asked for it.
  defp portable_field_types(contract) do
    contract
    |> declared_columns()
    |> Map.reject(fn {_field, spec} -> not is_nil(map_value(spec, :computed)) end)
    |> column_types()
  end

  defp declared_field_types(contract), do: contract |> declared_columns() |> column_types()

  defp declared_columns(contract) do
    case map_value(contract.source, :columns) do
      columns when is_map(columns) -> columns
      _columns -> %{}
    end
  end

  defp column_types(columns) do
    Enum.reduce(columns, %{}, fn {field, spec}, types ->
      portable_field_type(spec, types, field)
    end)
  end

  defp validate_upsert_required_mask(%Operation{type: :upsert} = operation, contract, assignments) do
    fields = operation.upsert_update_fields || upsert_update_fields(contract, assignments)

    if is_list(fields) and Enum.all?(fields, &field_name?/1) do
      selected = MapSet.new(fields, &to_string/1)

      values =
        assignments
        |> Enum.filter(&MapSet.member?(selected, to_string(&1.field)))
        |> Map.new(&{&1.field, Mutation.input_value(&1.value)})

      validate_required_fields(values, :update, contract)
    else
      :ok
    end
  end

  defp validate_upsert_required_mask(_, _, _), do: :ok

  defp validate_upsert_field_mask(
         %Operation{type: :upsert, upsert_update_fields: fields},
         contract,
         assignments
       )
       when is_list(fields) do
    if Enum.all?(fields, &field_name?/1),
      do: validate_upsert_field_names(fields, contract, assignments),
      else: {:error, Error.new(:invalid_write, "upsert_update_fields must contain field names")}
  end

  defp validate_upsert_field_mask(%Operation{type: :upsert, upsert_update_fields: fields}, _, _)
       when not is_nil(fields),
       do:
         {:error, Error.new(:invalid_write, "upsert_update_fields must be a list of field names")}

  defp validate_upsert_field_mask(%Operation{}, _contract, _assignments), do: :ok

  defp validate_upsert_field_names(fields, contract, assignments) do
    allowed = upsert_update_fields(contract, assignments)

    case Enum.find(fields, &(not (is_atom(&1) or is_binary(&1)) or to_string(&1) not in allowed)) do
      nil ->
        :ok

      field ->
        {:error,
         Error.new(:write_field_not_writable, "Upsert conflict field is protected",
           details: %{
             field: to_string(field),
             reason:
               field_write_denial(contract, :update, to_string(field)) ||
                 if(Enum.any?(assignments, &(to_string(&1.field) == to_string(field))),
                   do: :write_once,
                   else: :unassigned_field
                 )
           }
         )}
    end
  end

  defp upsert_update_fields(contract, assignments) do
    assignments
    |> Enum.filter(fn %{field: field} ->
      spec = WriteContract.field_spec(contract, field) || %{}

      WriteContract.writable?(contract, :update, field) and
        spec_value(spec, :immutable) != true and
        spec_value(spec, :write_once) != true and spec_value(spec, :defaulted) != true and
        spec_value(spec, :server_managed) != true and not forbidden_field?(spec, :update)
    end)
    |> Enum.map(& &1.field)
  end

  defp apply_foreign_key_sources(assignments, operation, contract, context, opts) do
    # The parent of a nested row fills these, so they are not left out.
    bound = opts |> Keyword.get(:graph_bound_fields, []) |> Enum.map(&field_id/1)

    contract
    |> WriteContract.foreign_keys()
    |> Enum.reduce_while({:ok, assignments}, fn {field, spec}, {:ok, current} ->
      case foreign_key_source(spec) do
        :input ->
          if field_id(field) in bound,
            do: {:ok, current},
            else: ensure_required_foreign_key(current, field, spec, operation.type)

        {:context, key} ->
          apply_context_foreign_key(current, field, key, spec, operation.type, context)
      end
      |> case do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # The host fills a reference with a context source, so a caller gives it no value,
  # not even the host's own.
  defp refuse_host_references(%Operation{attrs: attrs, changes: changes}, contract, opts) do
    bound = opts |> Keyword.get(:graph_bound_fields, []) |> Enum.map(&field_id/1)

    given =
      for row <- List.wrap(attrs || changes),
          is_map(row),
          {field, _value} <- row,
          do: field_id(field)

    contract
    |> WriteContract.foreign_keys()
    |> Enum.find_value(:ok, fn {field, spec} ->
      with {:context, key} <- foreign_key_source(spec),
           true <- field_id(field) in given and field_id(field) not in bound,
           do: foreign_key_source_mismatch(field, key),
           else: (_none -> nil)
    end)
  end

  defp ensure_required_foreign_key(assignments, field, spec, operation) do
    assignment = assignment_for(assignments, field)

    missing? =
      if is_nil(assignment),
        do: operation in [:insert, :upsert],
        else: null_assignment?(assignment)

    if spec_value(spec, :required) == true and missing? do
      {:error,
       Error.new(:missing_foreign_key, "required foreign-key value is missing",
         details: %{field: field}
       )}
    else
      {:ok, assignments}
    end
  end

  defp apply_context_foreign_key(assignments, field, key, spec, operation, context)
       when operation in [:insert, :upsert] do
    required? = spec_value(spec, :required) == true

    case Core.fetch_key(context, key) do
      {:ok, value} when not (required? and is_nil(value)) ->
        case assignment_for(assignments, field) do
          nil ->
            {:ok, assignments ++ [%{field: field, value: {:literal, value}}]}

          %{value: {:literal, ^value}} ->
            {:ok, assignments}

          _ ->
            foreign_key_source_mismatch(field, key)
        end

      _none ->
        cond do
          required? ->
            {:error,
             Error.new(:missing_foreign_key_context, "required foreign-key context is missing",
               details: %{field: field, context_key: key}
             )}

          assignment_for(assignments, field) ->
            foreign_key_source_mismatch(field, key)

          true ->
            {:ok, assignments}
        end
    end
  end

  defp apply_context_foreign_key(assignments, field, key, _spec, :update, context) do
    case assignment_for(assignments, field) do
      nil ->
        {:ok, assignments}

      %{value: {:literal, value}} ->
        if Core.fetch_key(context, key) == {:ok, value},
          do: {:ok, assignments},
          else: foreign_key_source_mismatch(field, key)

      _ ->
        foreign_key_source_mismatch(field, key)
    end
  end

  defp apply_context_foreign_key(assignments, _field, _key, _spec, _operation, _context),
    do: {:ok, assignments}

  defp foreign_key_source_mismatch(field, key) do
    {:error,
     Error.new(
       :foreign_key_source_mismatch,
       "the host fills this reference; a write gives it no value",
       details: %{field: field, context_key: key}
     )}
  end

  # Each guard asks the adapter to prove the referenced row exists. When the
  # referenced relation is tenant-scoped the guard also carries the trusted
  # tenant (`tenant_field`/`tenant_value`), so a caller cannot attach a row to,
  # or probe the existence of, another tenant's parent. References come from
  # `writes.constraints.foreign_keys` and from the owner keys of direct to-one
  # associations; a declared foreign key takes precedence on its field.
  #
  # A field that a graph binds has the value of a row that the same write has just
  # held to its tenant (`{:bound, {relation, key}}`): what is left to guard are its
  # references to other rows.
  defp foreign_key_guards(%Operation{} = operation, contract, assignments, context, opts) do
    declared = WriteContract.foreign_keys(contract)
    given = assignments
    # A NULL reference points at no row, so it needs no parent (as in Perl).
    assignments =
      bound_assignments(operation, opts) ++ Enum.reject(assignments, &null_assignment?/1)

    with :ok <- keeps_named_relation(operation, declared, given),
         {:ok, declared_guards} <-
           declared_foreign_key_guards(declared, operation, contract, assignments, context),
         {:ok, association_guards} <-
           association_reference_guards(declared, operation, contract, assignments, context) do
      {:ok, Enum.uniq(declared_guards ++ association_guards)}
    end
  end

  # NULL in the column that says which table another one refers to leaves that one without a table.
  defp keeps_named_relation(%Operation{type: :insert}, _declared, _given), do: :ok

  defp keeps_named_relation(_operation, declared, given) do
    Enum.find_value(declared, :ok, fn {field, spec} ->
      if match?([["names_relation" | _]], spec_value(spec, :where)) and
           assignment_for(given, field),
         do: unchecked_condition(field)
    end)
  end

  defp bound_assignments(%Operation{type: type}, opts) when type in [:insert, :upsert] do
    case opts[:record_state_ownership] do
      %{parent_command: %{relation: relation}, parent_key: key, child_key: field} ->
        [%{field: field, value: {:bound, {to_string(relation), field_id(key)}}}]

      _none ->
        []
    end
  end

  defp bound_assignments(_operation, _opts), do: []

  # Whether a guard can compare the value: the row of a graph has it by then.
  defp guardable?({kind, _value}), do: kind in [:literal, :bound]
  defp guardable?(_value), do: false

  defp declared_foreign_key_guards(declared, operation, contract, assignments, context) do
    (Enum.to_list(declared) ++ Enum.to_list(operation.input_references))
    |> Enum.sort_by(fn {field, _spec} -> field end)
    |> Enum.reduce_while({:ok, []}, fn {field, spec}, {:ok, guards} ->
      case {assignment_for(assignments, field), spec_value(spec, :references)} do
        {%{value: value, field: assignment_field}, references}
        when is_map(references) ->
          cond do
            conditional_reference?(spec, references) ->
              {:halt, unchecked_condition(assignment_field)}

            guardable?(value) ->
              declared_reference_guard(
                references,
                operation,
                contract,
                {assignment_field, value},
                context,
                guards,
                spec
              )

            true ->
              {:halt, unguarded_foreign_key(assignment_field)}
          end

        _ ->
          {:cont, {:ok, guards}}
      end
    end)
    |> case do
      {:ok, guards} -> {:ok, Enum.reverse(guards)}
      error -> error
    end
  end

  # `where` would limit the rows that a reference may name. The guard compares the
  # key and the tenant only, so a value for such a reference is refused.
  defp conditional_reference?(spec, references),
    do: Enum.any?([spec, references], &(spec_value(&1, :where) != nil))

  defp unchecked_condition(field) do
    {:error,
     Error.new(:invalid_domain, "the where of a foreign key cannot be checked in a write",
       details: %{
         code: :foreign_key_condition_unsupported,
         field: field_id(field),
         path: [:writes, :constraints, :foreign_keys, field_id(field), :where]
       }
     )}
  end

  defp foreign_key_guard_scope(operation, contract, spec, references, context, guard) do
    relation = spec_value(references, :relation)

    case referenced_tenant_field(operation, contract, references) do
      {:tenant, tenant_field} ->
        if context[:tenant_id] || tenant_row?(operation, contract) do
          reference = %{guard | relation: relation}
          reference_tenants(operation, contract, reference, tenant_field, context)
        else
          {:error,
           Error.new(
             :missing_tenant_scope,
             "foreign-key guard references a tenant-scoped relation without trusted tenant context",
             details: %{relation: relation, tenant_field: tenant_field}
           )}
        end

      :shared ->
        {:ok, []}

      :undeclared ->
        if tenant_row?(operation, contract) and
             foreign_key_source(spec) == :input do
          {:error,
           Error.new(
             :invalid_domain,
             "an input foreign key on a tenant-scoped write must declare the referenced relation's tenant field",
             details: %{
               code: :foreign_key_tenant_scope_undeclared,
               relation: relation,
               required: [:references, :tenant_field]
             }
           )}
        else
          {:ok, []}
        end

      {:error, {code, fields}} ->
        right =
          fields
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.map_join(" or ", &~s("tenant_field": "#{&1}"))

        {:error,
         Error.new(:invalid_domain, "foreign-key tenant scope is invalid; declare #{right}",
           details: %{code: code, relation: relation}
         )}

      {:error, code} ->
        {:error,
         Error.new(:invalid_domain, "foreign-key tenant scope is invalid",
           details: %{code: code, relation: relation}
         )}
    end
  end

  # Resolution order: an explicit `references.tenant_field` (a field, or
  # `false` for a relation shared by every tenant; neither may contradict what
  # the domain declares, or another domain of the same nested write; `nil`
  # declares nothing), then the root relation for a self-reference, then every
  # domain schema backed by the referenced relation that declares `tenant_field`.
  defp referenced_tenant_field(%Operation{domain: domain} = operation, contract, references) do
    relation = to_string(spec_value(references, :relation))
    candidates = referenced_relations(domain, contract, relation, &SqlName.same_table?/2)

    declared =
      candidates
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&field_id/1)
      |> Enum.uniq()

    # What the associations and the other domains say only contradicts: it fills nothing in.
    recorded = fn ->
      case declared ++ associated_tenant_fields(domain, relation, []) do
        [] -> graph_tenant_fields(operation.limits.graph || domain, relation)
        fields -> fields
      end
    end

    case Core.map_value(references, :tenant_field) do
      false ->
        if recorded.() == [],
          do: :shared,
          else: {:error, {:foreign_key_tenant_field_conflict, recorded.()}}

      nil ->
        case declared do
          [] -> unrecorded_tenancy(operation.limits.graph || domain, relation)
          [field] -> validate_referenced_tenant_field(field, candidates)
          _fields -> {:error, :ambiguous_foreign_key_tenant_field}
        end

      field when is_atom(field) or is_binary(field) ->
        fields = recorded.()

        if fields == [] or field_id(field) in fields,
          do: validate_referenced_tenant_field(field_id(field), candidates),
          else: {:error, {:foreign_key_tenant_field_conflict, fields}}

      _value ->
        {:error, :invalid_foreign_key_tenant_field}
    end
  end

  # The tenancy of a table for which neither the domain nor the reference names a tenant.
  # `tenant_field: false` on the table, in any domain of the write, says as much as on the
  # reference, unless another one records a tenant.
  defp unrecorded_tenancy(graph, relation) do
    said? =
      Enum.any?(Map.get(graph, :shared_schemas, []), fn {key, schema} ->
        relation_name?(schema, key, relation, &SqlName.same_table?/2)
      end)

    if said? and graph_tenant_fields(graph, relation) == [], do: :shared, else: :undeclared
  end

  # The tenant columns that the root's domain of a nested write and the domains of the
  # relationships below it declare for a table, or treat as a tenant.
  defp graph_tenant_fields(domain, relation) do
    domains = graph_domains(domain)

    # A domain that says nothing of the table needs no contract.
    names =
      if Enum.any?(domains, &(related_associations(&1, relation) != [])),
        do: domains |> Enum.map(&tenants_of/1) |> Enum.concat() |> Enum.uniq(),
        else: []

    domains
    |> Enum.flat_map(fn domain ->
      own = if own_table?(domain, relation), do: tenants_of(domain), else: []

      schemas =
        for {key, schema} <- domain_schemas(domain),
            is_map(schema),
            relation_name?(schema, key, relation, &SqlName.same_table?/2),
            field = Core.map_value(schema, :tenant_field),
            field_name?(field),
            do: field_id(field)

      own ++ schemas ++ associated_tenant_fields(domain, relation, names)
    end)
    |> Enum.uniq()
  end

  defp graph_domains(domain) do
    writes = Core.map_value(domain, :writes) || %{}

    below =
      for {_name, spec} <- Core.map_value(writes, :relationships) || %{},
          is_map(spec),
          child = Core.map_value(spec, :domain),
          is_map(child),
          do: child

    [domain | Enum.flat_map(below, &graph_domains/1)]
  end

  defp own_table?(domain, relation),
    do:
      relation_name?(
        Core.map_value(domain, :source) || %{},
        nil,
        relation,
        &SqlName.same_table?/2
      )

  defp tenants_of(domain) do
    case compile_contract(domain) do
      {:ok, contract} -> tenant_columns(contract)
      _other -> []
    end
  end

  # The columns of a table that the associations of a domain treat as a tenant. An
  # association pairs the column with the domain's own tenant, by its scope keys, by a
  # condition or by its own keys, or its `where` names a column as this domain or another
  # of the write names its tenant. Its own keys count where the table declares no tenant:
  # the table of the tenants itself.
  defp associated_tenant_fields(domain, relation, names) do
    case related_associations(domain, relation) do
      [] ->
        []

      associations ->
        tenants = tenants_of(domain)

        associations
        |> Enum.flat_map(fn association ->
          tenants_table_key(domain, association, tenants) ++
            association_tenant_fields(association, tenants, tenants ++ names)
        end)
        |> Enum.uniq()
    end
  end

  defp tenants_table_key(domain, association, tenants) do
    schema =
      Enum.find_value(domain_schemas(domain), %{}, fn {key, schema} ->
        to_string(key) == to_string(Core.map_value(association, :queryable)) && schema
      end)

    owner = Core.map_value(association, :owner_key)
    related = Core.map_value(association, :related_key)
    said = [Core.map_value(association, :through), Core.map_value(association, :target_scope_key)]

    if Enum.all?([Core.map_value(schema, :tenant_field) | said], &is_nil/1) and
         not is_nil(owner) and not is_nil(related) and field_id(owner) in tenants,
       do: [field_id(related)],
       else: []
  end

  defp association_tenant_fields(association, tenants, names) do
    source = Core.map_value(association, :source_scope_key)
    target = Core.map_value(association, :target_scope_key)

    scoped =
      if not is_nil(source) and not is_nil(target) and field_id(source) in tenants,
        do: [field_id(target)],
        else: []

    matched =
      for %{left: left, op: "eq", right: right} <-
            Selecto.Domain.JoinConditions.normalize(Core.map_value(association, :conditions)),
          left in tenants,
          do: right

    where = Core.map_value(association, :where)

    filtered =
      for {column, _value} <- if(is_map(where), do: where, else: %{}),
          field_id(column) in names,
          do: field_id(column)

    scoped ++ matched ++ filtered
  end

  defp related_associations(domain, relation) do
    names =
      for {key, schema} <- domain_schemas(domain),
          is_map(schema),
          relation_name?(schema, key, relation, &SqlName.same_table?/2),
          do: to_string(key)

    associations = Core.map_value(Core.map_value(domain, :source) || %{}, :associations)

    for association <- if(is_map(associations), do: Map.values(associations), else: []),
        is_map(association),
        to_string(Core.map_value(association, :queryable)) in names,
        do: association
  end

  defp validate_referenced_tenant_field(field, candidates) do
    if Enum.all?(candidates, fn {relation, _tenant_field} ->
         Core.field_in_list?(Core.relation_fields(relation), field)
       end),
       do: {:tenant, field},
       else: {:error, :unknown_foreign_key_tenant_field}
  end

  # The tenant of a table is looked for under its name with and without a schema.
  defp referenced_relations(domain, contract, relation, same? \\ &==/2) do
    root =
      if relation_name?(contract.source, nil, relation, same?) do
        root_tenant =
          get_in(contract.scope, [:tenant, :field]) ||
            Core.map_value(contract.source, :tenant_field)

        [{contract.source, root_tenant}]
      else
        []
      end

    schemas =
      case Core.map_value(domain, :schemas) do
        schemas when is_map(schemas) ->
          schemas
          |> Enum.filter(fn {key, schema} ->
            is_map(schema) and relation_name?(schema, key, relation, same?)
          end)
          |> Enum.map(fn {_key, schema} -> {schema, Core.map_value(schema, :tenant_field)} end)

        _schemas ->
          []
      end

    root ++ schemas
  end

  # a reference resolves through the schema the domain declares for that
  # relation, never the connection's path, where a namesake could answer for
  # it. With schemas declared, a bare name the domain does not know refuses.
  defp declared_relation(domain, contract, relation) do
    name = to_string(relation)

    names =
      domain
      |> referenced_relations(contract, name)
      |> Enum.map(fn {source, _tenant_field} ->
        to_string(SelectoUpdato.WriteContract.relation_under(source, contract.source) || name)
      end)
      |> Enum.uniq()

    declared? = not is_nil(SelectoUpdato.WriteContract.declared_schema(contract.source))

    case names do
      [one] ->
        {:ok, one}

      [] ->
        if declared? and not String.contains?(name, "."),
          do: undeclared_relation(name),
          else: {:ok, relation}

      _several ->
        undeclared_relation(name)
    end
  end

  defp undeclared_relation(name) do
    {:error,
     Error.new(
       :invalid_domain,
       "a reference's relation must resolve to one declared relation; name its schema",
       details: %{code: :foreign_key_relation_undeclared, relation: name}
     )}
  end

  # A reference names a physical relation, so a schema matches by its table,
  # or by that table in its declared schema; a schema key stands in only for a
  # schema that declares no table.
  defp relation_name?(relation, key, name, same? \\ &==/2) do
    case Enum.reject(
           [Core.map_value(relation, :source_table), Core.map_value(relation, :table)],
           &is_nil/1
         ) do
      [] ->
        not is_nil(key) and to_string(key) == name

      tables ->
        Enum.any?(tables, &same?.(to_string(&1), name)) or
          same?.(to_string(SelectoUpdato.WriteContract.relation_name(relation)), name)
    end
  end

  # A row with a tenant column, or one without it below such a row, belongs to a tenant,
  # whatever limits the host gives. A reference whose tenancy the domain does not record
  # cannot be kept to that tenant.
  defp tenant_row?(operation, contract) do
    tenant_columns(contract) != [] or
      Enum.any?(operation.limits.above, fn {columns, _limits} -> columns != [] end)
  end

  # The owner key of a direct to-one association references the target row.
  # Not guarded: a to-many, `through` or values-backed association, a filtered
  # lookup by a key that is not the target's primary key, a field a declared
  # foreign key already covers, a null reference, which names no parent, and the row
  # that a graph takes the key from.
  #
  # The row's own primary key may be the target's as well. Which of the two rows
  # comes first is not known (the target may be a has-one that is written later),
  # so the guard takes a missing target but none outside the tenants that the write
  # may refer to (`presence: :optional`). An association that pairs the two tenant
  # columns says that the key is each tenant's own, and has no guard. By any other
  # key of the target, the row is the one that is referred to, and has no guard.
  # An update that sends back the key by which it finds its row gives no new key.
  #
  # An association that names its target by another field than the primary key says of
  # which row the value is, not that there is one: this guard takes a missing target too
  # (`lookup?: true`).
  # A key that the database makes is checked when the row is written
  # (`generated: true`, Selecto.Write.ReferenceGuards).
  defp association_reference_guards(declared, operation, contract, assignments, context) do
    schemas = domain_schemas(operation.domain)

    root =
      operation
      |> reference_root(contract)
      |> Map.put(:untenanted_keys, untenanted_keys(declared, operation, contract))
      |> Map.put(:owns?, false)

    case Core.map_value(contract.source, :associations) do
      associations when is_map(associations) ->
        associations
        |> Enum.sort_by(fn {name, _association} -> to_string(name) end)
        |> Enum.map(fn {name, association} ->
          root = %{root | owns?: owns_rows?(name, association, operation.domain)}
          association_reference(association, schemas, declared, root, assignments)
        end)
        |> Enum.reject(&is_nil/1)
        |> reject_binding_sources()
        |> association_guards(operation, contract, context)

      _associations ->
        {:ok, []}
    end
  end

  # Whether the domain says that the rows of an association belong to the row before them.
  defp owns_rows?(name, association, domain) do
    relationships = domain |> Core.map_value(:writes) |> Core.map_value(:relationships)

    relationship =
      Enum.find_value(relationships || %{}, fn {id, spec} ->
        field_id(id) == field_id(name) && spec
      end)

    Ownership.owned?(association, relationship)
  end

  defp domain_schemas(domain) do
    case Core.map_value(domain, :schemas) do
      schemas when is_map(schemas) -> schemas
      _schemas -> %{}
    end
  end

  defp reference_root(operation, contract) do
    %{
      creates?: operation.type in [:insert, :upsert],
      same_key?: &same_key?(operation, contract, &1, &2),
      table: relation_table(contract.source),
      relation: to_string(SelectoUpdato.WriteContract.relation_name(contract.source)),
      source: contract.source,
      graph: operation.limits.graph || operation.domain,
      tenant_field: root_tenant_field(contract),
      tenant_fields:
        [
          get_in(contract.scope, [:tenant, :field]),
          Core.map_value(contract.source, :tenant_field)
        ]
        |> Enum.filter(&field_name?/1)
        |> Enum.map(&field_id/1),
      primary_keys: root_primary_keys(contract)
    }
  end

  defp root_tenant_field(contract) do
    get_in(contract.scope, [:tenant, :field]) || Core.map_value(contract.source, :tenant_field)
  end

  defp root_primary_keys(contract) do
    contract.source
    |> Core.map_value(:primary_key)
    |> Kernel.||(:id)
    |> List.wrap()
    |> Enum.filter(&field_name?/1)
    |> Enum.map(&field_id/1)
  end

  # The row that a bound field takes its value from needs no guard. Where a condition
  # says that the key names this row (a note on an order or on a customer), those that
  # name another one under other conditions do not hold.
  defp reject_binding_sources(references) do
    {sources, others} =
      Enum.split_with(references, &(&1.value == {:bound, {&1.relation, &1.target_field}}))

    alternatives = for source <- sources, source.conditional?, do: source.field
    Enum.reject(others, &(&1.conditional? and &1.field in alternatives))
  end

  defp association_guards(references, operation, contract, context) do
    with :ok <- one_target_per_field(references, operation, contract) do
      references
      |> Enum.reduce_while({:ok, []}, fn
        %{value: value} = reference, {:ok, guards} ->
          reference = Map.drop(reference, [:value, :conditional?])
          guarded = association_guard_step(reference, operation, contract, context, guards)

          # A computed value has no guard. The row's own key needs none without a tenant.
          if guardable?(value) or value == :generated or
               (reference[:presence] == :optional and guarded == {:cont, {:ok, guards}}),
             do: guarded,
             else: {:halt, unguarded_foreign_key(reference.field)}
      end)
      |> case do
        {:ok, guards} -> {:ok, Enum.reverse(guards)}
        error -> error
      end
    end
  end

  # Where the `conditions` of associations take one key of the row to different tables,
  # they say which row it names. Below a parent that is the parent: its row must meet
  # those of an association that names its table. A write of a field that they read, but
  # not of the key, must leave a row that one of the associations finds. The adapter
  # checks the rows that it writes (Selecto.Write.ReferenceConditions).
  defp put_reference_conditions(
         %Command{operation: type} = command,
         operation,
         contract,
         context,
         opts
       )
       when type in [:insert, :update, :upsert] do
    written = Enum.map(command.assignments, &field_id(&1.field))
    keys = given_keys(type, command.assignments, contract, opts)

    contract
    |> conditional_keys(operation)
    |> Enum.filter(fn {field, associations} ->
      field in keys or
        Enum.any?(associations, fn {_association, _reference, conditions} ->
          Enum.any?(conditions, &(&1.left in written))
        end)
    end)
    |> Enum.reduce_while({:ok, []}, fn {field, associations}, {:ok, checks} ->
      case reference_condition(field, associations, operation, contract, context, opts) do
        {:ok, nil} -> {:cont, {:ok, checks}}
        {:ok, check} -> {:cont, {:ok, [check | checks]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, checks} ->
        with :ok <- named_row_tenant(command, contract),
             command = without_own_row(command, contract),
             {:ok, command} <- guard_given_tenants(command, operation, contract),
             {:ok, tenants} <- row_tenant_checks(command, operation, contract, context, opts) do
          command = without_row_guards(command)

          hidden = hidden_references(command, operation, contract, opts)

          case Enum.reverse(checks) ++ tenants ++ hidden do
            [] ->
              {:ok, command}

            checks ->
              metadata = Map.put(command.metadata, :reference_conditions, checks)
              {:ok, %{command | metadata: metadata}}
          end
        end

      error ->
        error
    end
  end

  defp put_reference_conditions(command, _operation, _contract, _context, _opts),
    do: {:ok, command}

  # Each new key of a to-one association to a table that states filters of its own: it may
  # not name a row that they leave out.
  defp hidden_references(command, operation, contract, opts) do
    schemas = domain_schemas(operation.domain)
    root = reference_root(operation, contract)
    from_above = if command.operation == :update, do: [], else: parent_key(opts)

    given =
      from_above ++
        for(
          %{field: field, value: value} <- command.assignments,
          value != {:literal, nil},
          do: field_id(field)
        )

    for {_name, association} <-
          Enum.sort_by(associations(contract.source), &to_string(elem(&1, 0))),
        is_map(association),
        owner_key = Core.map_value(association, :owner_key),
        related_key = Core.map_value(association, :related_key),
        field_name?(owner_key) and field_name?(related_key),
        field_id(owner_key) in given,
        is_nil(Core.map_value(association, :through)),
        target = association_target(schemas, Core.map_value(association, :queryable)),
        TableFilters.of(target) != [],
        # The `where` of an association says what is read by it, not what a key may name.
        is_nil(Core.map_value(target, :where_of_association)),
        association_cardinality(association, target, related_key, false) == :one do
      reference = %{
        relation: to_string(target_relation(target, root)),
        target_field: field_id(related_key),
        target: target
      }

      named =
        condition_target({association, reference, join_conditions(association)}, contract, nil)

      %{
        mode: :hidden,
        field: field_id(owner_key),
        own_key?: false,
        foreign_key?: false,
        associations: [Map.put(named, :filtered, target)]
      }
    end
  end

  defp associations(source) do
    case Core.map_value(source, :associations) do
      %{} = associations -> associations
      _none -> %{}
    end
  end

  # A new row of no tenant refers to no tenant's row.
  defp named_row_tenant(%Command{operation: type} = command, contract)
       when type in [:insert, :upsert] do
    command.metadata
    |> Map.get(:foreign_key_guards, [])
    |> Enum.filter(&several_tenants?/1)
    |> Enum.find_value(:ok, fn guard ->
      own = own_tenant_column(guard, field_id(guard.tenant_field), contract)
      assigned = own && assignment_for(command.assignments, own)

      if own && match?(%{value: value} when value != {:literal, nil}, assigned) == false do
        {:error,
         Error.new(
           :missing_tenant_scope,
           "the write must name the tenant of this row: what it refers to may be of another one",
           details: %{
             relation: command.relation,
             referenced: guard.relation,
             tenant_field: guard.tenant_field
           }
         )}
      end
    end)
  end

  defp named_row_tenant(_command, _contract), do: :ok

  # A new row may refer to itself, as a manager who has no other one: there is no stored
  # row to look for, and it has its own tenant.
  defp without_own_row(
         %Command{operation: type, metadata: %{foreign_key_guards: guards}} = command,
         contract
       )
       when type in [:insert, :upsert] do
    %{
      command
      | metadata: %{
          command.metadata
          | foreign_key_guards: Enum.reject(guards, &own_row?(&1, command, contract))
        }
    }
  end

  defp without_own_row(command, _contract), do: command

  defp own_row?(guard, command, contract) do
    key = field_id(guard.target_field)
    tenant = guard[:tenant_field] && field_id(guard.tenant_field)
    target = Enum.map(command.metadata[:conflict_target] || [], &field_id/1)

    with true <- guard[:presence] != :optional,
         true <- to_string(guard.relation) == to_string(command.relation),
         true <- is_nil(tenant) or own_tenant_column(guard, tenant, contract) == tenant,
         true <- command.operation == :insert or key in target,
         %{value: {:literal, value}} when not is_nil(value) <-
           assignment_for(command.assignments, guard.field),
         %{value: {:literal, ^value}} <- assignment_for(command.assignments, key) do
      true
    else
      _other_row -> false
    end
  end

  # The guard of a reference asks for the tenant that the write gives to the row. An upsert
  # may find a row of another one.
  defp guard_given_tenants(
         %Command{operation: type, metadata: %{foreign_key_guards: guards}} = command,
         operation,
         contract
       )
       when type in [:insert, :update] do
    given =
      for %{field: field, value: {:literal, value}} <- command.assignments,
          is_binary(value) or is_integer(value),
          into: %{},
          do: {field_id(field), value}

    guards
    |> Enum.reduce_while({:ok, []}, fn guard, {:ok, guards} ->
      case given_tenant(guard, given, operation, contract) do
        {:ok, tenant} -> {:cont, {:ok, [Map.merge(guard, tenant) | guards]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, guards} ->
        metadata = %{command.metadata | foreign_key_guards: Enum.reverse(guards)}
        {:ok, %{command | metadata: metadata}}

      error ->
        error
    end
  end

  defp guard_given_tenants(command, _operation, _contract), do: {:ok, command}

  defp given_tenant(guard, given, operation, contract) do
    with true <- several_tenants?(guard),
         column = field_id(guard.tenant_field),
         own when not is_nil(own) <- own_tenant_column(guard, column, contract),
         {:ok, value} <- Map.fetch(given, own),
         true <-
           guard.tenant_value == :row or
             to_string(value) in Enum.map(guard.tenant_value, &to_string/1) do
      reference_guard(operation, guard.relation, column, [value])
    else
      _unknown -> {:ok, %{}}
    end
  end

  # What the row itself says of its tenant is no value that a guard could bind: the check
  # beside it reads the row.
  defp without_row_guards(%Command{metadata: %{foreign_key_guards: guards}} = command) do
    metadata =
      case Enum.reject(guards, &(&1[:tenant_value] == :row)) do
        [] -> Map.delete(command.metadata, :foreign_key_guards)
        guards -> %{command.metadata | foreign_key_guards: guards}
      end

    %{command | metadata: metadata}
  end

  defp without_row_guards(command), do: command

  # A host that admits several tenants, or does not limit them, does not say which one a
  # row has. A reference is then checked in the tenant of the row that holds it. One
  # admitted tenant says it already.
  defp row_tenant_checks(command, operation, contract, context, opts) do
    command.metadata
    |> Map.get(:foreign_key_guards, [])
    |> Enum.filter(&several_tenants?/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn guard, {:ok, checks} ->
      case row_tenant_target(guard, operation, contract, opts) do
        {:ok, target} -> {:cont, {:ok, [row_tenant_check(guard, target) | checks]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, checks} -> parent_tenant_check(checks, operation, contract, context, opts)
      error -> error
    end
  end

  # A row below another one, both with a tenant column, has the tenant of that one.
  defp parent_tenant_check(checks, operation, contract, context, opts) do
    ownership = opts[:record_state_ownership]

    above =
      operation.limits.above
      |> List.last()
      |> then(&if &1, do: Enum.map(elem(&1, 0), fn column -> field_id(column) end), else: [])

    columns =
      for column <- if(ownership, do: tenant_columns(contract), else: []),
          relation = ownership.parent_command.relation,
          tenants = admitted_tenants(operation, contract, relation, column, context),
          # Nothing limits the write, and the row above belongs to no tenant.
          tenants == :several or (tenants == :row and above != []),
          do: column

    pairs =
      Enum.map(columns, &{&1, tenant_column_for(above, &1)})

    cond do
      pairs == [] ->
        {:ok, Enum.reverse(checks)}

      Enum.any?(pairs, &is_nil(elem(&1, 1))) ->
        unbound_reference(ownership.parent_command.relation, hd(columns))

      true ->
        guard = %{field: ownership.child_key, generated: true}

        target = %{
          relation: to_string(ownership.parent_command.relation),
          target_field: field_id(ownership.parent_key),
          conditions: [],
          pairs: pairs,
          key_per_tenant?: false,
          tenant: nil,
          above: nil,
          # The domain of the row above is not known here: a tenant column of either side
          # counts as text.
          relations: %{
            source: declared_columns(contract.source, columns),
            target: %{columns: %{}}
          }
        }

        {:ok, Enum.reverse([row_tenant_check(guard, target) | checks])}
    end
  end

  # What the host leaves a tenant column of the row: `:one` value, `:several`, or any
  # (`:row`). A limit that names no values may leave several.
  defp admitted_tenants(operation, contract, relation, column, context) do
    case reference_tenant(operation, contract, relation, column, context, {column, nil}) do
      {:ok, %{tenant_value: :row}} -> :row
      {:ok, tenant} -> if several_tenants?(tenant), do: :several, else: :one
      {:error, _unknown} -> :several
    end
  end

  defp several_tenants?(guard),
    do: is_list(guard[:tenant_value]) or guard[:tenant_value] == :row

  defp row_tenant_check(guard, target) do
    %{
      mode: :tenant,
      field: field_id(guard.field),
      own_key?: guard[:presence] == :optional,
      foreign_key?: false,
      generated?: guard[:generated] == true,
      associations: [target]
    }
  end

  # The referenced row of `guard`, compared with the tenant column of the row, or of the
  # nearest row above one that has none.
  defp row_tenant_target(guard, operation, contract, opts) do
    column = field_id(guard.tenant_field)
    schema = referenced_schema(operation.domain, guard.relation)

    target = %{
      relation: to_string(guard.relation),
      target_field: field_id(guard.target_field),
      conditions: [],
      pairs: [],
      key_per_tenant?: false,
      tenant: nil,
      above: nil,
      relations: %{source: %{columns: %{}}, target: declared_columns(schema, [column])}
    }

    case {tenant_columns(contract), own_tenant_column(guard, column, contract)} do
      {[], _none} ->
        with {:ok, above} <- tenant_above(guard.relation, column, operation, opts),
             do: {:ok, %{target | above: above}}

      {_columns, nil} ->
        unbound_reference(guard.relation, column)

      {_columns, own} ->
        relations = %{target.relations | source: declared_columns(contract.source, [own])}
        {:ok, %{target | pairs: [{own, column}], relations: relations}}
    end
  end

  defp referenced_schema(domain, relation) do
    [Core.map_value(domain, :source) | domain |> domain_schemas() |> Map.values()]
    |> Enum.find(%{}, fn schema ->
      is_map(schema) and
        SqlName.same_table?(to_string(relation_table(schema)), to_string(relation)) and
        not is_nil(Core.map_value(schema, :columns))
    end)
  end

  # The pair of the association says it, else the name, else that there is only one.
  defp own_tenant_column(guard, column, contract) do
    columns = tenant_columns(contract)
    associations = Core.map_value(contract.source, :associations)

    paired =
      for {_name, association} <- if(is_map(associations), do: associations, else: %{}),
          source = Core.map_value(association, :source_scope_key),
          field_name?(source) and field_name?(Core.map_value(association, :target_scope_key)),
          to_string(Core.map_value(association, :owner_key)) == field_id(guard.field),
          field_id(Core.map_value(association, :target_scope_key)) == column,
          field_id(source) in columns,
          uniq: true,
          do: field_id(source)

    case {paired, columns} do
      {[one], _columns} -> one
      {_none, columns} -> tenant_column_for(columns, column)
    end
  end

  defp tenant_column_for(columns, column) do
    cond do
      column in columns -> column
      match?([_one], columns) -> hd(columns)
      true -> nil
    end
  end

  # The way from a child without a tenant column up to the row that has one.
  defp tenant_above(relation, column, operation, opts) do
    parents = operation.limits.above |> Enum.reverse() |> Enum.map(&elem(&1, 0))

    opts[:record_state_ownership]
    |> tenant_path(parents, column, [])
    |> case do
      nil -> unbound_reference(relation, column)
      path -> {:ok, path}
    end
  end

  defp tenant_path(%{} = ownership, [columns | parents], column, path) do
    step = %{
      relation: to_string(ownership.parent_command.relation),
      key: field_id(ownership.parent_key),
      child_key: field_id(ownership.child_key)
    }

    case columns do
      [] ->
        tenant_path(ownership[:above], parents, column, [step | path])

      columns ->
        own = tenant_column_for(Enum.map(columns, &field_id/1), column)
        if own, do: %{steps: Enum.reverse([step | path]), column: own, target: column}
    end
  end

  defp tenant_path(_ownership, _parents, _column, _path), do: nil

  # The keys whose row the write names. A new row below a parent takes its key from there.
  # A declared foreign key may be given a value of its own: its guard asks for a row of its
  # own table only, and the conditions may take the same value to another table. Any other
  # key that is given has a guard for its one table, or none.
  defp given_keys(type, assignments, contract, opts) do
    foreign_keys = WriteContract.foreign_keys(contract)
    taken = parent_key(opts)
    from_above = if type in [:insert, :upsert], do: taken, else: []

    given =
      for %{field: field, value: value} <- assignments,
          value != {:literal, nil},
          field = field_id(field),
          Map.has_key?(foreign_keys, field),
          field not in taken and field not in root_primary_keys(contract),
          do: field

    from_above ++ given
  end

  defp parent_key(opts) do
    case opts[:record_state_ownership] do
      %{child_key: key} -> [field_id(key)]
      _none -> []
    end
  end

  # A write that is held to a tenant says to which table a key leads: each field that the
  # conditions compare is given as a value, or an update leaves it as it is stored. A new
  # row that leaves it out takes its declared constant default; an upsert does not write
  # that to the row that it finds. A key of NULL names no row. The new row of a primary key
  # that the tables share is held to the guard of each table.
  defp known_choices(%Operation{type: type} = operation, contract, assignments, opts)
       when type in [:insert, :update, :upsert] do
    choices =
      for {field, associations} <- conditional_keys(contract, operation),
          held_choice?(field, associations, operation, contract, opts),
          do: {field, choice_fields(associations, contract)}

    updated =
      if choices != [] and type == :upsert,
        do: operation.upsert_update_fields || upsert_update_fields(contract, assignments)

    defaults =
      for {field, compared} <- choices,
          new_row?(field, type, contract, assignments, opts),
          left <- compared,
          is_nil(assignment_for(assignments, left)),
          value = spec_value(WriteContract.field_spec(contract, left) || %{}, :default),
          is_binary(value) or is_number(value) or is_boolean(value),
          uniq: true,
          do: %{field: left, value: {:literal, value}}

    assignments = assignments ++ defaults

    Enum.find_value(choices, fn {field, compared} ->
      missing = unknown_choice({field, compared}, type, updated, contract, assignments, opts)
      if missing, do: unknown_choice_error(contract, field, missing)
    end) ||
      {:ok,
       if(defaults == [] or type == :insert,
         do: operation,
         else: %{operation | upsert_update_fields: updated}
       ), assignments}
  end

  defp known_choices(operation, _contract, assignments, _opts),
    do: {:ok, operation, assignments}

  defp unknown_choice({field, compared}, type, updated, contract, assignments, opts) do
    new? = new_row?(field, type, contract, assignments, opts)
    bound = opts |> Keyword.get(:graph_bound_fields, []) |> Enum.map(&field_id/1)
    stored = Enum.map(updated || [], &field_id/1)

    compared =
      if type != :update and own_key?(field, contract, opts),
        do: Enum.filter(compared, &(&1 in stored)),
        else: compared

    unless match?(%{value: {:literal, nil}}, assignment_for(assignments, field)) do
      Enum.find(compared, fn left ->
        case assignment_for(assignments, left) do
          nil -> new? or left in bound
          %{value: {kind, _value}} -> kind not in [:literal, :context]
          _unknown -> true
        end
      end)
    end
  end

  # Whether the write makes a row that names another one by the key.
  defp new_row?(field, type, contract, assignments, opts) do
    type != :update and not own_key?(field, contract, opts) and
      (field in parent_key(opts) or
         match?(%{value: value} when value != {:literal, nil}, assignment_for(assignments, field)))
  end

  defp own_key?(field, contract, opts),
    do: field in root_primary_keys(contract) and field not in parent_key(opts)

  # Whether the conditions choose the row of a key in a write that is held to a tenant. An
  # association without any that names the parent takes the row by its key alone.
  defp held_choice?(field, associations, operation, contract, opts) do
    references = Enum.map(associations, fn {_association, reference, _c} -> reference end)

    tenant_reference?(references, operation, contract) and
      (field not in parent_key(opts) or
         parent_associations(field, associations, opts[:record_state_ownership]) != [])
  end

  defp parent_associations(field, associations, ownership) do
    parent = {to_string(ownership.parent_command.relation), field_id(ownership.parent_key)}

    named =
      Enum.filter(associations, fn {_association, reference, _conditions} ->
        reference.field == field and {reference.relation, reference.target_field} == parent
      end)

    if Enum.any?(named, fn {_a, _reference, conditions} -> conditions == [] end),
      do: [],
      else: named
  end

  # The fields that the conditions compare. A tenant column has its value from the tenant.
  defp choice_fields(associations, contract) do
    fields =
      for {_a, _reference, conditions} <- associations, %{left: left} <- conditions, do: left

    Enum.uniq(fields) -- tenant_columns(contract)
  end

  defp unknown_choice_error(contract, field, missing) do
    {:ok, relation} = relation(contract)

    {:error,
     Error.new(
       :invalid_domain,
       "give #{missing} as a value: it says which table #{field} refers to",
       details: %{
         code: :foreign_key_condition_unknown,
         relation: relation,
         field: field,
         missing: missing
       }
     )}
  end

  # A child that a graph writes through an association is one that the association takes,
  # before the write and after it.
  defp associated(predicate, %Operation{type: type}, opts) when type in [:update, :delete],
    do: AssociationRows.narrow(predicate, opts[:association])

  defp associated(predicate, _operation, _opts), do: predicate

  defp put_association(%Command{operation: type} = command, association)
       when is_map(association) and type != :delete do
    check = %{mode: :child, association: %{association | given: nil}}
    metadata = Map.update(command.metadata, :reference_conditions, [check], &(&1 ++ [check]))
    %{command | metadata: metadata}
  end

  defp put_association(command, _association), do: command

  # By which columns an adapter finds a written row again to check it.
  defp put_written_key(%Command{metadata: %{reference_conditions: _}} = command, contract),
    do: %{
      command
      | metadata: Map.put(command.metadata, :written_key, root_primary_keys(contract))
    }

  defp put_written_key(command, _contract), do: command

  # The keys that `conditions` take to different tables, each with its associations, by
  # the primary key of a to-one target alone: a lookup by any other key does not say which
  # row the key names. One without conditions finds any row that has the key. The table of
  # a declared foreign key counts too.
  defp conditional_keys(contract, operation) do
    associations = Core.map_value(contract.source, :associations)

    with true <- is_map(associations),
         true <-
           WriteContract.foreign_keys(contract) != %{} or
             Enum.any?(associations, &(join_conditions(elem(&1, 1)) != [])) do
      schemas = domain_schemas(operation.domain)
      root = reference_root(operation, contract)

      associations
      |> Enum.sort_by(fn {name, _association} -> to_string(name) end)
      |> Enum.flat_map(fn {_name, association} ->
        case named_row(association, schemas, root) do
          nil ->
            []

          reference ->
            reference = declared_target(reference, operation, contract)
            [{association, reference, join_conditions(association)}]
        end
      end)
      |> Enum.group_by(fn {_association, reference, _conditions} -> reference.field end)
      |> Enum.filter(fn {field, named} ->
        declared = foreign_key_table(field, operation, contract)
        relations = Enum.map(named, fn {_a, reference, _c} -> reference.relation end)

        match?([_, _ | _], Enum.uniq(declared ++ relations)) and
          (declared != [] or conditions?(named))
      end)
      |> Enum.sort()
    else
      _none -> []
    end
  end

  defp conditions?(named),
    do: Enum.any?(named, fn {_association, _reference, conditions} -> conditions != [] end)

  # The declared foreign key says which tenant its table has, or that all tenants share it,
  # where the schema of the association says nothing.
  defp declared_target(%{tenancy: :undeclared} = reference, operation, contract) do
    spec = WriteContract.foreign_keys(contract)[reference.field]

    if [reference.relation] == foreign_key_table(reference.field, operation, contract) do
      case referenced_tenant_field(operation, contract, spec_value(spec, :references)) do
        {:tenant, field} ->
          target = Map.put(reference.target, :tenant_field, field)
          %{reference | tenancy: {:tenant, field}, target: target}

        :shared ->
          %{reference | tenancy: :shared}

        _unknown ->
          reference
      end
    else
      reference
    end
  end

  defp declared_target(reference, _operation, _contract), do: reference

  defp foreign_key_table(field, operation, contract) do
    with spec when is_map(spec) <- WriteContract.foreign_keys(contract)[field],
         references when is_map(references) <- spec_value(spec, :references),
         {:ok, relation} <-
           declared_relation(operation.domain, contract, spec_value(references, :relation)) do
      [to_string(relation)]
    else
      _none -> []
    end
  end

  defp join_conditions(association) when is_map(association),
    do: association |> Core.map_value(:conditions) |> Selecto.Domain.JoinConditions.normalize()

  defp join_conditions(_association), do: []

  # The row that a direct to-one association names by its target's primary key.
  defp named_row(association, schemas, root) when is_map(association) do
    owner_key = Core.map_value(association, :owner_key)
    related_key = Core.map_value(association, :related_key)
    target = association_target(schemas, Core.map_value(association, :queryable))
    table = target_relation(target, root) || association_table(association, root, schemas)

    with true <- field_name?(owner_key) and field_name?(related_key),
         false <- is_nil(table) or bridged?(association),
         false <- values_backed?(association, target),
         true <- references_primary_key?(association, target, table, root, schemas),
         :one <- association_cardinality(association, target, related_key, true) do
      %{
        field: field_id(owner_key),
        relation: to_string(table),
        table: table,
        target_field: field_id(related_key),
        tenancy: association_tenancy(association, target, table, root),
        target: reference_target(target, table, root, schemas) || %{}
      }
    else
      _other -> nil
    end
  end

  defp named_row(_association, _schemas, _root), do: nil

  defp reference_condition(field, associations, operation, contract, context, opts) do
    ownership = opts[:record_state_ownership]

    if is_map(ownership) and field_id(ownership.child_key) == field do
      parent_condition(field, associations, ownership, operation, contract, context)
    else
      with :ok <- one_target_by_type(field, associations, operation, contract),
           true <- conditions?(associations) || {:ok, nil},
           {:ok, named} <- condition_targets(associations, operation, contract, context),
           {:ok, named} <- targets_above(named, operation, opts),
           do: {:ok, reference_check(:stored, field, named, contract)}
    end
  end

  # A row that an association without `conditions` finds says nothing of the others: which
  # table the new values name is not known, as for a new key.
  defp one_target_by_type(field, associations, operation, contract) do
    references = Enum.map(associations, fn {_association, reference, _c} -> reference end)

    relations =
      foreign_key_table(field, operation, contract) ++ Enum.map(references, & &1.relation)

    plain? = Enum.any?(associations, fn {_a, _reference, conditions} -> conditions == [] end)

    if plain? and field not in root_primary_keys(contract) and
         tenant_reference?(references, operation, contract),
       do: ambiguous_reference(field, Enum.uniq(relations)),
       else: :ok
  end

  # An association without `conditions` that names the parent is met by its key alone.
  defp parent_condition(field, associations, ownership, operation, contract, context) do
    case parent_associations(field, associations, ownership) do
      [] ->
        {:ok, nil}

      associations ->
        # The write has just held this row to its tenant. Limits that name none here
        # are no reason to refuse it.
        case condition_targets(associations, operation, contract, context) do
          {:ok, named} ->
            {:ok, reference_check(:parent, field, Enum.map(named, &bound_target/1), contract)}

          {:error, _limits} ->
            named = Enum.map(associations, &condition_target(&1, contract, nil))
            {:ok, reference_check(:parent, field, named, contract)}
        end
    end
  end

  # The tenant of a row without a tenant column is that of the row above it.
  defp targets_above(targets, operation, opts) do
    Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, targets} ->
      if target.tenant && several_tenants?(target.tenant) do
        case tenant_above(target.relation, target.tenant.tenant_field, operation, opts) do
          {:ok, above} -> {:cont, {:ok, targets ++ [bound_target(%{target | above: above})]}}
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, targets ++ [target]}}
      end
    end)
  end

  # The tenant of the row itself is no value that the check could bind.
  defp bound_target(%{tenant: %{tenant_value: :row}} = target), do: %{target | tenant: nil}
  defp bound_target(target), do: target

  defp reference_check(mode, field, associations, contract) do
    %{
      mode: mode,
      generated?: false,
      field: field,
      own_key?: mode == :stored and field in root_primary_keys(contract),
      foreign_key?:
        mode == :stored and field not in root_primary_keys(contract) and
          Map.has_key?(WriteContract.foreign_keys(contract), field),
      associations: associations
    }
  end

  defp condition_targets(associations, operation, contract, context) do
    Enum.reduce_while(associations, {:ok, []}, fn {_a, reference, _c} = association,
                                                  {:ok, named} ->
      case condition_tenant(reference, operation, contract, context) do
        {:ok, tenant} ->
          {:cont, {:ok, named ++ [condition_target(association, contract, tenant)]}}

        error ->
          {:halt, error}
      end
    end)
  end

  # A row with a tenant column pairs it with the target's, as a read does. One without
  # is written for the tenants that the write is limited to. A target that declares no
  # tenant may be another tenant's row.
  defp condition_tenant(
         %{table: :undeclared, relation: relation},
         _operation,
         _contract,
         _context
       ),
       do: undeclared_relation(relation)

  defp condition_tenant(reference, operation, contract, context) do
    tenant_field = Core.map_value(reference.target, :tenant_field)

    cond do
      reference.tenancy == :undeclared and reference.field not in root_primary_keys(contract) and
          tenant_row?(operation, contract) ->
        undeclared_reference(reference)

      field_name?(tenant_field) and is_nil(root_tenant_field(contract)) ->
        reference_tenant(operation, contract, reference.relation, tenant_field, context)

      true ->
        {:ok, nil}
    end
  end

  defp condition_target({association, reference, conditions}, contract, tenant) do
    pairs = condition_pairs(association, reference.target, contract)
    {sources, targets} = Enum.unzip(pairs)

    %{
      relation: reference.relation,
      target_field: reference.target_field,
      conditions: conditions,
      pairs: pairs,
      key_per_tenant?:
        not match?([_], List.wrap(Core.map_value(reference.target, :primary_key) || :id)) or
          field_name?(Core.map_value(association, :source_scope_key)),
      tenant: tenant,
      above: nil,
      relations: %{
        source: declared_columns(contract.source, Enum.map(conditions, & &1.left) ++ sources),
        target: declared_columns(reference.target, Enum.map(conditions, & &1.right) ++ targets)
      }
    }
  end

  defp condition_pairs(association, target, contract) do
    [
      {Core.map_value(association, :source_scope_key),
       Core.map_value(association, :target_scope_key)},
      {root_tenant_field(contract), Core.map_value(target, :tenant_field)}
    ]
    |> Enum.filter(fn {source, target} -> field_name?(source) and field_name?(target) end)
    |> Enum.map(fn {source, target} -> {field_id(source), field_id(target)} end)
    |> Enum.uniq()
  end

  defp declared_columns(relation, fields) do
    columns = Core.map_value(relation, :columns) || %{}

    %{
      columns:
        for(
          {name, column} <- columns,
          to_string(name) in fields,
          into: %{},
          do: {to_string(name), column}
        )
    }
  end

  # An owner key that names one relation under a condition and another one
  # otherwise (a subject that is a customer or a vendor) has no single row to
  # prove: requiring all of them would refuse with a misleading cardinality,
  # and choosing one would leave the others unchecked. A write that no tenant
  # limits has no such guard.
  defp one_target_per_field(references, operation, contract) do
    references
    |> Enum.reject(&(&1[:presence] == :optional and not Map.has_key?(&1, :lookup?)))
    |> Enum.group_by(& &1.field)
    |> Enum.sort()
    |> Enum.find_value(:ok, fn {field, references} ->
      relations = references |> Enum.map(& &1.relation) |> Enum.uniq()

      if match?([_, _ | _], relations) and Enum.any?(references, & &1.conditional?) and
           tenant_reference?(references, operation, contract),
         do: ambiguous_reference(field, relations)
    end)
  end

  defp tenant_reference?(references, operation, contract) do
    tenant_row?(operation, contract) or
      Enum.any?(references, &match?({:tenant, _field}, &1.tenancy))
  end

  defp ambiguous_reference(field, relations) do
    {:error,
     Error.new(
       :invalid_domain,
       "a reference with conditions names several relations; declare its foreign key and conditions for each association",
       details: %{code: :foreign_key_relation_ambiguous, field: field, relations: relations}
     )}
  end

  defp association_reference(association, schemas, declared, root, assignments)
       when is_map(association) do
    owner_key = Core.map_value(association, :owner_key)
    related_key = Core.map_value(association, :related_key)
    target = association_target(schemas, Core.map_value(association, :queryable))
    table = target_relation(target, root) || association_table(association, root, schemas)

    with true <- field_name?(owner_key) and field_name?(related_key),
         field = field_id(owner_key),
         false <- declared?(declared, root, field, association),
         own_key? = field in root.primary_keys,
         value when value not in [nil, {:literal, nil}] <-
           reference_value(assignments, field, own_key? and root.creates?),
         false <- is_nil(table) or bridged?(association),
         false <- values_backed?(association, target),
         key? = references_primary_key?(association, target, table, root, schemas),
         false <- conditional?(association) and not key?,
         false <- own_key? and key? and root.same_key?.(field, value),
         lookup? = not (own_key? or key?),
         false <- lookup? and key_per_tenant?(association, target, root),
         # Two primary keys pair single rows, whatever the association says.
         true <-
           (own_key? and key?) or
             association_cardinality(association, target, related_key, key?) == :one,
         tenancy =
           if(table == :undeclared,
             do: :undeclared_relation,
             else: association_tenancy(association, target, table, root)
           ),
         true <-
           not own_key? or
             (shared_key?(related_key, target, table, tenancy, root, schemas) and
                not key_per_tenant?(association, target, root)) do
      reference = %{
        field: field,
        value: value,
        relation: to_string(table),
        target_field: field_id(related_key),
        tenancy: tenancy,
        relation_name: to_string(Core.map_value(association, :table)),
        conditional?: conditional?(association),
        pair: scope_pair(association, assignments)
      }

      cond do
        value == :generated -> Map.merge(reference, %{presence: :optional, generated: true})
        own_key? -> Map.put(reference, :presence, :optional)
        lookup? -> Map.merge(reference, %{presence: :optional, lookup?: true})
        true -> reference
      end
    else
      _not_a_reference -> nil
    end
  end

  defp association_reference(_association, _schemas, _declared, _root, _assignments), do: nil

  # Whether an update gives the row the key by which it finds it. A text may be stored in
  # another spelling than the filter's, so only a number or a declared uuid is the same.
  defp same_key?(%Operation{type: :update} = operation, contract, field, {:literal, value}) do
    uuid? = Map.get(portable_field_types(contract), field) in [:uuid, :binary_id]

    (is_integer(value) or (uuid? and is_binary(value))) and
      Enum.any?(operation.filters, fn filter ->
        case compiled_filter(filter) do
          [predicate] ->
            {:eq, {:field, field}, {:literal, value}} in top_level_conjuncts(predicate)

          _other ->
            false
        end
      end)
  end

  defp same_key?(_operation, _contract, _field, _value), do: false

  # Whether a join table is between the two rows, in either of its spellings.
  defp bridged?(association) do
    Enum.any?([:through, :join_through], &(not is_nil(Core.map_value(association, &1))))
  end

  # The value of the owner key. The database makes the key of a new row that has none.
  defp reference_value(assignments, field, created_key?) do
    case assignment_for(assignments, field) do
      %{value: value} -> value
      nil -> if created_key?, do: :generated
    end
  end

  # Whether a row's primary key is alone the primary key of a target with tenants, or of
  # one of which the domain does not say whose its rows are.
  # Beside the tenant's column, it names another row for each tenant.
  defp shared_key?(_related_key, _target, _table, :undeclared, %{owns?: true}, _schemas),
    do: false

  defp shared_key?(related_key, target, table, tenancy, root, schemas)
       when tenancy == :undeclared or elem(tenancy, 0) == :tenant do
    target = reference_target(target, table, root, schemas)
    key = (is_map(target) && Core.map_value(target, :primary_key)) || :id
    to_string(table) != root.relation and primary_key?(related_key, %{primary_key: key}, nil)
  end

  defp shared_key?(_related_key, _target, _table, _tenancy, _root, _schemas), do: false

  # An authored pair of the two tenant columns says that each tenant has its own
  # rows of the key, so another tenant's row of that key is not the one meant.
  defp key_per_tenant?(association, target, root) do
    source = Core.map_value(association, :source_scope_key)
    paired = Core.map_value(association, :target_scope_key)
    tenant = is_map(target) && Core.map_value(target, :tenant_field)

    field_name?(source) and field_name?(paired) and field_name?(tenant) and
      field_id(source) in root.tenant_fields and field_id(paired) == field_id(tenant)
  end

  # A declared foreign key settles the reference, unless it names no tenant and an
  # association without conditions pairs the row with the referenced one.
  defp declared?(declared, root, field, association) do
    Map.has_key?(declared, field) and
      (conditional?(association) or
         not (field in root.untenanted_keys and not is_nil(scope_pair(association, []))))
  end

  # The column of the row that `source_scope_key` pairs with the referenced one, and
  # the value that the write assigns it.
  defp scope_pair(association, assignments) do
    source = Core.map_value(association, :source_scope_key)

    if field_name?(source) and field_name?(Core.map_value(association, :target_scope_key)) do
      source = field_id(source)

      case assignment_for(assignments, source) do
        %{value: {:literal, value}} -> {source, value}
        _other -> {source, nil}
      end
    end
  end

  # The declared foreign keys whose referenced relation names no tenant.
  defp untenanted_keys(declared, operation, contract) do
    for {field, spec} <- declared,
        references = spec_value(spec, :references),
        is_map(references),
        referenced_tenant_field(operation, contract, references) == :undeclared,
        do: field_id(field)
  end

  # An association's `table:` fallback names a relation like a reference does: the root's, a schema's, or, with schemas declared, nothing known.
  defp association_table(association, root, schemas) do
    case Core.map_value(association, :table) do
      nil ->
        nil

      table ->
        name = to_string(table)

        matches =
          schemas
          |> Enum.filter(fn {key, schema} ->
            is_map(schema) and relation_name?(schema, key, name)
          end)
          |> Enum.map(fn {_key, schema} ->
            to_string(SelectoUpdato.WriteContract.relation_under(schema, root.source))
          end)

        matches = if name == to_string(root.table), do: [root.relation | matches], else: matches

        association_table_match(matches, root, name, table)
    end
  end

  # The association's target scope key, else the target schema's tenant
  # field, else the root's tenant field for a self-reference.
  defp association_tenancy(association, target, table, root) do
    cond do
      field_name?(Core.map_value(association, :target_scope_key)) ->
        {:tenant, field_id(Core.map_value(association, :target_scope_key))}

      field_name?(Core.map_value(target, :tenant_field)) ->
        {:tenant, field_id(Core.map_value(target, :tenant_field))}

      to_string(table) == root.relation and field_name?(root.tenant_field) ->
        {:tenant, field_id(root.tenant_field)}

      true ->
        unrecorded_tenancy(root.graph, to_string(table))
    end
  end

  defp association_reference_guard(%{tenancy: :shared} = reference, _d, _c, _ctx),
    do: {:ok, [Map.drop(reference, [:tenancy, :relation_name, :pair])]}

  defp association_reference_guard(
         %{tenancy: {:tenant, tenant_field}} = reference,
         operation,
         contract,
         context
       ) do
    guard = Map.drop(reference, [:tenancy, :relation_name, :pair])

    with {:ok, tenants} <-
           reference_tenants(operation, contract, guard, tenant_field, context, reference.pair),
         do: {:ok, Enum.map(tenants, &Map.merge(guard, &1))}
  end

  defp association_reference_guard(%{tenancy: :undeclared_relation} = reference, _d, _c, _ctx),
    do: undeclared_relation(reference.relation_name)

  defp association_reference_guard(
         %{tenancy: :undeclared} = reference,
         operation,
         contract,
         _context
       ) do
    if tenant_row?(operation, contract),
      do: undeclared_reference(reference),
      else: {:ok, []}
  end

  defp undeclared_reference(%{presence: :optional, relation: relation} = reference)
       when not is_map_key(reference, :lookup?) do
    {:error,
     Error.new(
       :invalid_domain,
       "another table has the same primary key, and the domain does not say whose its rows are: " <>
         "write \"ownership\": \"owned\" on the association if each belongs to the written row, " <>
         "tenant_field if the table has one, or a foreign key with \"tenant_field\": false " <>
         "if all tenants share it (its row must then exist before this one)",
       details: %{
         code: :foreign_key_tenant_scope_undeclared,
         field: reference.field,
         relation: relation
       }
     )}
  end

  defp undeclared_reference(reference) do
    {:error,
     Error.new(
       :invalid_domain,
       "a reference on a tenant-scoped write must declare the referenced relation's tenant field",
       details: %{
         code: :foreign_key_tenant_scope_undeclared,
         field: reference.field,
         relation: reference.relation,
         required: [:references, :tenant_field]
       }
     )}
  end

  defp association_target(_schemas, nil), do: nil

  defp association_target(schemas, queryable) do
    case Core.fetch_key(schemas, queryable) do
      {:ok, schema} when is_map(schema) ->
        schema

      _missing ->
        association_target_fallback(schemas, queryable)
    end
  end

  defp values_backed?(association, target) do
    not is_nil(Core.map_value(association, :values)) or
      (is_map(target) and not is_nil(Core.map_value(target, :values)))
  end

  # A filtered lookup (a non-empty `where` or `conditions`) by a key that is
  # not the target's primary key picks one of the rows matching the owner key
  # (a customer's option in one group, the price in effect on a date) rather
  # than the row it identifies: no guard. By the primary key, alone or beside
  # the target's tenant field, the owner key names one row, whatever the
  # conditions, and is guarded as without them; the guard does not check the
  # conditions.
  defp references_primary_key?(association, target, table, root, schemas) do
    target = reference_target(target, table, root, schemas)
    tenancy = association_tenancy(association, target, table, root)
    primary_key?(Core.map_value(association, :related_key), target, tenancy)
  end

  defp conditional?(association) do
    case {Core.map_value(association, :where), Core.map_value(association, :conditions)} do
      {where, _conditions} when is_map(where) and map_size(where) > 0 -> true
      {_where, [_ | _]} -> true
      _unconditional -> false
    end
  end

  # An undeclared primary key is `id`. A key of the tenant field that the guard
  # binds and the related key names one row of the tenant; the related key
  # beside any other column does not.
  defp primary_key?(related_key, target, tenancy) do
    related_key = field_id(related_key)

    key =
      ((is_map(target) && Core.map_value(target, :primary_key)) || :id)
      |> List.wrap()
      |> Enum.map(&if(field_name?(&1), do: field_id(&1)))

    case {key, tenancy} do
      {[^related_key], _tenancy} -> true
      {[tenant, ^related_key], {:tenant, tenant}} -> true
      {[^related_key, tenant], {:tenant, tenant}} -> true
      _lookup -> false
    end
  end

  # The declaration of the referenced relation; one named only by its table is
  # the root or the schema of that table.
  defp reference_target(target, _table, _root, _schemas) when is_map(target), do: target

  defp reference_target(_target, table, root, schemas) do
    if to_string(table) == root.relation do
      root.source
    else
      Enum.find_value(schemas, fn {_key, schema} ->
        if is_map(schema) and to_string(target_relation(schema, root)) == to_string(table),
          do: schema
      end)
    end
  end

  # An authored cardinality wins; otherwise an association to the target's
  # primary key, alone or beside its tenant field, is to-one. This decides the
  # guard only; reads infer cardinality by their own rule.
  defp association_cardinality(association, target, related_key, key?) do
    case Core.map_value(association, :cardinality) do
      value when value in [:one, "one"] ->
        :one

      nil ->
        target_key = (is_map(target) && Core.map_value(target, :primary_key)) || :id

        if key? or (field_name?(target_key) and field_id(target_key) == field_id(related_key)),
          do: :one,
          else: :many

      _cardinality ->
        :many
    end
  end

  defp field_name?(value) when is_boolean(value) or is_nil(value), do: false
  defp field_name?(value), do: Core.field_ref?(value)

  defp target_relation(relation, root) when is_map(relation),
    do: SelectoUpdato.WriteContract.relation_under(relation, root.source)

  defp target_relation(_relation, _root), do: nil

  defp relation_table(relation) when is_map(relation),
    do: Core.map_value(relation, :source_table) || Core.map_value(relation, :table)

  defp foreign_key_source(spec) do
    case spec_value(spec, :source) do
      nil -> :input
      :input -> :input
      "input" -> :input
      {:context, key} -> {:context, key}
      source when is_map(source) -> {:context, spec_value(source, :key)}
    end
  end

  defp assignment_for(assignments, field),
    do: Enum.find(assignments, &(field_id(&1.field) == field_id(field)))

  @doc false
  # a trusted engine tenant bounds every write on a domain
  # that declares `source.tenant_field`, with or without `writes.scope.tenant`,
  # and the bound column is that declared tenant_field.
  #
  #   * a single-column scope (scope field == tenant_field) is unchanged;
  #   * a two-column domain (scope field site_id) binds tenant_id instead. The
  #     site column is never bound to the engine value; it is pinned only by
  #     positive site conjuncts in trusted predicates (`:site_pin`
  #     ): the domain's required filters, the trusted tenant context's
  #     required filters and an enforced host query, never request filters;
  #   * a domain without a write scope binds tenant_field when a trusted
  #     tenant is present;
  #   * a graph child whose tenant_field is the root's scope column is not
  #     bound to the engine value: its site values must lie within the root's
  #     pinned site set, or the write is refused.
  @spec effective_tenant_contract(map(), Operation.t(), map(), keyword()) :: map()
  def effective_tenant_contract(contract, %Operation{} = operation, context, opts \\ []) do
    root = Keyword.get(opts, :graph_root_tenant)

    contract
    |> base_tenant_contract(operation, context, opts)
    |> graph_child_tenant_columns(root, context)
    |> held_tenant_columns(root, context)
  end

  # Where a write has more than one tenant column, each with the values that it is held
  # to, nil for none: those of its own table and, below a root, those of the root. What
  # the write refers to is held to all of them (reference_tenants/6).
  defp held_tenant_columns(contract, root, context) do
    pin = contract.scope[:site_pin] || %{}
    root = root || %{}
    bound = context[:tenant_id]

    held =
      [
        {get_in(contract.scope, [:tenant, :field]), bound && [bound]},
        {contract.scope[:root_tenant_column], bound && [bound]},
        {pin[:field], pin[:values]},
        {root[:field], bound && [bound]},
        {root[:site_field], root[:site_set]}
      ]
      |> Enum.filter(fn {field, _values} -> field_name?(field) end)
      |> Enum.map(fn {field, values} -> {field_id(field), values} end)
      |> Enum.uniq_by(&elem(&1, 0))

    if match?([_, _ | _], held),
      do: %{contract | scope: Map.put(contract.scope, :held, held)},
      else: contract
  end

  # A graph child is checked on every column that names one of the root's
  # tenant columns, whatever the child declares: the root
  # tenant_field column is bound to the trusted tenant, and the root scope
  # column is confined to the root's trusted site pin (refused without one).
  defp graph_child_tenant_columns(contract, nil, _context), do: contract

  defp graph_child_tenant_columns(contract, root, context) do
    contract
    |> drop_root_column_site_pin(root)
    |> child_site_column(root)
    |> child_tenant_column(root, context)
  end

  # A child's own scope column that is the root tenant column is bound as the
  # root tenant column, not pinned as a site.
  defp drop_root_column_site_pin(contract, %{field: field}) when is_binary(field) do
    case contract.scope[:site_pin] do
      %{field: site, child: false} ->
        if tenant_field?(site, field),
          do: %{contract | scope: Map.delete(contract.scope, :site_pin)},
          else: contract

      _ ->
        contract
    end
  end

  defp drop_root_column_site_pin(contract, _root), do: contract

  defp child_site_column(contract, %{site_field: site} = root) when is_binary(site) do
    if declares_field?(contract.source, site) do
      pin = %{field: site, values: root.site_set, child: true}
      %{contract | scope: Map.put(contract.scope, :site_pin, pin)}
    else
      contract
    end
  end

  defp child_site_column(contract, _root), do: contract

  defp child_tenant_column(contract, %{field: field}, context) when is_binary(field) do
    bound = get_in(contract.scope, [:tenant, :field])

    cond do
      is_nil(context[:tenant_id]) or not declares_field?(contract.source, field) ->
        contract

      not is_nil(bound) and tenant_field?(bound, field) ->
        contract

      is_nil(bound) ->
        tenant = %{field: field, required: true, satisfied_by: [:trusted_context]}
        %{contract | scope: Map.put(contract.scope, :tenant, tenant)}

      # The child keeps its own declared tenancy; the root tenant column is
      # bound to the trusted tenant as well.
      true ->
        %{contract | scope: Map.put(contract.scope, :root_tenant_column, field)}
    end
  end

  defp child_tenant_column(contract, _root, _context), do: contract

  defp declares_field?(relation, field),
    do: Enum.any?(Core.relation_fields(relation), &tenant_field?(&1, field))

  defp base_tenant_contract(contract, %Operation{} = operation, context, opts) do
    declared = map_value(contract.source, :tenant_field)
    scope_tenant = contract.scope[:tenant]
    root = Keyword.get(opts, :graph_root_tenant)

    cond do
      is_nil(declared) ->
        contract

      site_child?(root, declared) ->
        scope =
          contract.scope
          |> Map.delete(:tenant)
          |> Map.put(:site_pin, %{field: field_id(declared), values: root.site_set, child: true})

        %{contract | scope: scope}

      same_declared_scope?(scope_tenant, declared) ->
        contract

      is_map(scope_tenant) ->
        site = field_id(scope_tenant[:field])

        values =
          intersect_pins(
            trusted_site_values(operation, site),
            if(root && root.site_field == site, do: root.site_set)
          )

        scope =
          contract.scope
          |> Map.put(:tenant, Map.put(scope_tenant, :field, field_id(declared)))
          |> Map.put(:site_pin, %{
            field: site,
            values: values,
            child: false
          })

        %{contract | scope: scope}

      is_nil(context[:tenant_id]) ->
        contract

      true ->
        tenant = %{field: field_id(declared), required: true, satisfied_by: [:trusted_context]}
        %{contract | scope: Map.put(contract.scope, :tenant, tenant)}
    end
  end

  @doc false
  # The root's tenant columns and pinned site set (nil when unpinned), handed
  # to graph children.
  @spec graph_root_tenant(Operation.t(), map(), WriteContract.known() | nil) :: map() | nil
  def graph_root_tenant(%Operation{} = operation, context, known \\ nil) do
    # The root tenant column is source.tenant_field, else the write scope's
    # tenant field: a root tenanted only by
    # writes.scope.tenant still checks its children's tenant columns. For a root
    # that declares neither it is the column that the trusted tenant names.
    with {:ok, contract} <- compile_contract(operation.domain, known),
         declared when not is_nil(declared) <-
           map_value(contract.source, :tenant_field) ||
             get_in(contract.scope, [:tenant, :field]) ||
             trusted_tenant_column(context) do
      effective = effective_tenant_contract(contract, operation, context)
      pin = effective.scope[:site_pin] || %{}

      %{
        field: field_id(declared),
        site_field: Map.get(pin, :field),
        site_set: Map.get(pin, :values)
      }
    else
      _ -> nil
    end
  end

  defp trusted_tenant_column(context) do
    if context[:tenant_id], do: context[:tenant_field] || "tenant_id"
  end

  defp site_child?(nil, _declared), do: false

  defp site_child?(root, declared) do
    not is_nil(root.site_field) and tenant_field?(declared, root.site_field) and
      not tenant_field?(declared, root.field)
  end

  # Sites pinned by trusted predicates only: the domain's
  # required filters, the trusted tenant context's required filters, and a
  # query enforced as the host's trusted scope. Caller filters on the write
  # and ordinary query evidence never pin a site.
  defp trusted_site_values(%Operation{} = operation, field) do
    (List.wrap(Limits.Source.required(operation.domain, operation.limits)) ++
       Limits.trusted(Limits.guards(operation)) ++
       Limits.at(operation.limits, :store))
    |> site_values(field)
  end

  # The values every positive top-level conjunct on `field` admits (their
  # intersection), or nil when no conjunct pins it.
  defp site_values(filters, field) do
    filters
    |> Enum.flat_map(&site_conjunct_sets(&1, field))
    |> Enum.reduce(nil, &intersect_pins(&2, &1))
  end

  defp site_conjunct_sets({:and, filters}, field) when is_list(filters),
    do: Enum.flat_map(filters, &site_conjunct_sets(&1, field))

  defp site_conjunct_sets({filter_field, value}, field)
       when is_atom(filter_field) or is_binary(filter_field) do
    if filter_field not in [:or, :not] and tenant_field?(filter_field, field),
      do: site_value_set(value),
      else: []
  end

  defp site_conjunct_sets({filter_field, comparator, value}, field)
       when is_atom(filter_field) or is_binary(filter_field) do
    if tenant_field?(filter_field, field), do: site_value_set({comparator, value}), else: []
  end

  defp site_conjunct_sets(_filter, _field), do: []

  defp site_value_set({comparator, values})
       when comparator in [:in, "in"] and is_list(values) and values != [],
       do: [values]

  defp site_value_set({comparator, value}) when comparator in [:eq, "eq", :=, "="],
    do: site_value_set(value)

  defp site_value_set(values) when is_list(values) and values != [],
    do: if(Enum.all?(values, &scalar?/1), do: [values], else: [])

  defp site_value_set(value), do: if(scalar?(value), do: [[value]], else: [])

  defp scalar?(value), do: is_binary(value) or is_number(value)

  defp intersect_pins(nil, other), do: other
  defp intersect_pins(left, nil), do: left
  defp intersect_pins(left, right), do: Enum.filter(left, &(&1 in right))

  # A graph child on the root's scope column is confined to the root's pinned
  # site set; with no pinned set it cannot be bounded and is refused.
  defp bind_site_pin(filters, %{scope: %{site_pin: %{child: true, field: field, values: values}}}) do
    case values do
      nil -> site_scope_missing(field)
      [] -> tenant_mismatch(field)
      [value] -> {:ok, filters ++ [{field, value}]}
      values -> {:ok, filters ++ [{field, :in, values}]}
    end
  end

  # The trusted tenant says nothing of the site, which the domain requires too. Where
  # a trusted predicate names sites, that predicate limits the rows.
  defp bind_site_pin(_filters, %{scope: %{site_pin: %{field: field, values: nil}}}),
    do: site_scope_missing(field)

  defp bind_site_pin(filters, _contract), do: {:ok, filters}

  # under a trusted tenant, a write that sets the site column
  # (every insert or upsert, and an update assigning it) needs a trusted site
  # pin, and its value must lie inside the pinned set. An insert omitting the
  # site is filled only when exactly one site is pinned.
  defp pin_site_assignment(assignments, %Operation{type: type}, contract, context)
       when type in [:insert, :upsert, :update] do
    case contract.scope[:site_pin] do
      %{field: field, values: values} = pin ->
        if pin.child or not is_nil(context[:tenant_id]),
          do: check_site_assignment(assignments, type, field, values),
          else: {:ok, assignments}

      _ ->
        {:ok, assignments}
    end
  end

  defp pin_site_assignment(assignments, _operation, _contract, _context), do: {:ok, assignments}

  defp check_site_assignment(assignments, type, field, values) do
    assignment = Enum.find(assignments, &(field_id(&1.field) == field))

    cond do
      missing_update_assignment?(type, assignment) ->
        {:ok, assignments}

      is_nil(values) ->
        site_scope_missing(field)

      is_nil(assignment) and length(values) == 1 ->
        {:ok, assignments ++ [%{field: field, value: {:literal, hd(values)}}]}

      is_nil(assignment) ->
        site_scope_missing(field)

      valid_pinned_assignment?(assignment, values) ->
        {:ok, assignments}

      true ->
        tenant_mismatch(field)
    end
  end

  # Values Updato itself fills from trusted sources (the single trusted site
  # pin, a graph child's root tenant column) are governed autofill: written
  # whether or not the column is caller-insertable. A caller-supplied value
  # of the same column is checked like any other.
  defp governed_fill?(contract, %Operation{} = operation, field, value, context) do
    (single_pinned_site?(contract, field, value) or
       (tenant_field?(contract.scope[:root_tenant_column] || "", field) and
          value == context[:tenant_id])) and
      not caller_supplied?(operation, field)
  end

  defp caller_supplied?(%Operation{type: :update, changes: changes}, field),
    do: has_field?(changes, field)

  defp caller_supplied?(%Operation{attrs: attrs}, field), do: has_field?(attrs, field)

  defp has_field?(values, field) when is_map(values),
    do:
      Enum.any?(Map.keys(values), &((is_atom(&1) or is_binary(&1)) and tenant_field?(&1, field)))

  defp has_field?(_values, _field), do: false

  # A graph child that keeps its own tenancy but also stores the root tenant
  # column binds that column to the trusted tenant as well.
  defp root_tenant_assignment(assignments, %Operation{type: type}, contract, context)
       when type in [:insert, :upsert, :update] do
    field = contract.scope[:root_tenant_column]
    tenant_id = context[:tenant_id]

    if is_nil(field) or is_nil(tenant_id) do
      {:ok, assignments}
    else
      case Enum.find(assignments, &tenant_field?(&1.field, field)) do
        nil when type == :update -> {:ok, assignments}
        nil -> {:ok, assignments ++ [%{field: field_id(field), value: {:literal, tenant_id}}]}
        %{value: {:literal, ^tenant_id}} -> {:ok, assignments}
        _other -> tenant_mismatch(field)
      end
    end
  end

  defp root_tenant_assignment(assignments, _operation, _contract, _context),
    do: {:ok, assignments}

  defp bind_root_tenant_column(filters, contract, context) do
    case {contract.scope[:root_tenant_column], context[:tenant_id]} do
      {nil, _tenant_id} -> filters
      {_field, nil} -> filters
      {field, tenant_id} -> filters ++ [{field_id(field), tenant_id}]
    end
  end

  defp single_pinned_site?(contract, field, value) do
    case contract.scope[:site_pin] do
      %{field: site, values: [pinned]} -> tenant_field?(site, field) and pinned == value
      _ -> false
    end
  end

  defp site_scope_missing(field) do
    {:error,
     Error.new(:missing_tenant_scope, "site writes need a trusted site pin",
       details: %{field: field}
     )}
  end

  defp trusted_context(operation, opts) do
    execution_context = Keyword.get(opts, :context, %{})

    case Tenant.resolve_trusted_context(operation, execution_context) do
      {:ok, context} ->
        {:ok, context}

      {:error, conflict} ->
        invalidate_action_authorization(operation, conflict)

        {:error,
         Error.new(:tenant_mismatch, "Trusted tenant context is ambiguous",
           details: %{
             code: :conflicting_trusted_tenant_context,
             conflict: conflict
           }
         )}
    end
  end

  defp invalidate_action_authorization(%Operation{action_policy: policy}, conflict)
       when is_map(policy) do
    grant = map_value(policy, :authorization_grant)

    if grant do
      _ = ActionAuthorization.consume(grant, %{invalid_tenant_context: conflict})
    end

    :ok
  end

  defp invalidate_action_authorization(%Operation{}, _conflict), do: :ok

  defp spec_value(spec, key) when is_map(spec) do
    Map.get(spec, key) || Map.get(spec, Atom.to_string(key))
  end

  defp field_id(field) when is_atom(field), do: Atom.to_string(field)
  defp field_id(field) when is_binary(field), do: field
  defp tenant_field?(left, right), do: field_id(left) == field_id(right)

  # Whether a filter names a tenant column anywhere: every atom or string
  # in the term (filter keys, nested boolean groups, comparator tuples) is
  # compared with the tenant fields, bare or as a qualified name's last
  # segment. Over-matching only tightens the post-image.
  @doc false
  def reads_field?(filter, field), do: reads_tenant_field?(filter, [field])

  @doc false
  def reads_only_field?(filter, field), do: rename_column(filter, field, field) != :error

  defp reads_tenant_field?(_filter, []), do: false

  defp reads_tenant_field?(filter, tenant_fields) do
    filter
    |> term_names()
    |> Enum.any?(fn name ->
      Enum.any?(tenant_fields, fn field ->
        tenant_field?(name, field) or name |> String.split(".") |> List.last() == field
      end)
    end)
  end

  defp term_names(term) when is_binary(term), do: [term]

  defp term_names(term) when is_atom(term) and not is_nil(term) and not is_boolean(term),
    do: [Atom.to_string(term)]

  defp term_names(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.flat_map(&term_names/1)

  defp term_names(term) when is_list(term), do: Enum.flat_map(term, &term_names/1)

  defp term_names(%{__struct__: _}), do: []

  defp term_names(term) when is_map(term),
    do: Enum.flat_map(term, fn {key, value} -> term_names(key) ++ term_names(value) end)

  defp term_names(_term), do: []

  defp compile_nested_or_flat(operation, opts, known) do
    case NestedGraph.detect_nested(operation, known) do
      {:ok, contract, true} ->
        if map_size(Selecto.HostBindings.fields(operation.domain)) > 0,
          do:
            SharedContract.error(
              :unsupported_feature,
              "nested host-bound writes are unsupported"
            ),
          else: NestedGraph.compile_internal(operation, opts, {operation.domain, contract})

      {:ok, contract, false} ->
        if operation.reference_only == true do
          {:error,
           Error.new(
             :invalid_graph,
             "anchor update requires at least one nested relationship change"
           )}
        else
          # The contract was compiled from this operation's own domain, so it is
          # safe to reuse; the shared pipeline stays private so callers can never
          # inject a foreign contract.
          with :ok <- SelectoUpdato.ReadOnlySource.check(contract, operation.type),
               :ok <- SelectoUpdato.DeclaredFlags.flat(contract, operation.type) do
            do_compile_flat(operation, contract, opts, true)
          end
        end

      :error ->
        # Nested detection could not even compile the contract; let the flat
        # path surface the precise contract error.
        compile_flat_internal(operation, opts, known)
    end
  end

  defp put_post_image_guard(command, operation, predicates, key) do
    cond do
      predicates == [] ->
        {:ok, command}

      key == [] ->
        post_image_unavailable("guarded writes need the relation's primary key")

      operation == :update and Enum.any?(command.assignments, &moves_key?(&1, key, command)) ->
        post_image_unavailable("a scoped update cannot assign the row's key")

      true ->
        predicate =
          post_image_predicate(predicates)

        {:ok,
         %{
           command
           | metadata: Map.put(command.metadata, :post_image, %{predicate: predicate, key: key})
         }}
    end
  end

  defp post_image_predicate(predicates) do
    case Enum.uniq(predicates) do
      [single] -> single
      many -> {:and, many}
    end
  end

  defp restore_input_keys(values, normalized) do
    Map.new(values, fn {key, value} ->
      {key, Map.get(normalized, to_string(key), value)}
    end)
  end

  defp validate_values_reference(spec, value, field, relation, allowed) do
    if Enum.any?(allowed, &(to_string(&1) == to_string(value))) do
      {:cont, :ok}
    else
      {:halt,
       {:error,
        Error.new(:validation, "field must reference an available values relation entry",
          details: %{
            code: :write_foreign_key_violation,
            field: field_id(field),
            relation: relation,
            association: spec.association,
            value: value,
            allowed_values: allowed
          }
        )}}
    end
  end

  defp resolve_operation_returning(operation, operation_spec, domain_returning, contract) do
    case operation.action_policy do
      nil ->
        ceiling =
          if is_list(operation.returning) and not Core.has_key?(operation_spec, :returning),
            do: :all,
            else: domain_returning

        resolve_caller_returning(operation.returning, ceiling, contract)

      policy when is_map(policy) ->
        resolve_action_returning(operation, policy, contract)
    end
  end

  defp declares_choice?(column, reference) do
    Enum.any?([map_value(column, :choice_source), map_value(reference, :choice_source)], fn
      value when is_atom(value) -> not is_nil(value)
      value when is_binary(value) -> value != ""
      _ -> false
    end)
  end

  defp input_required_foreign_key(spec, context, acc, field) do
    case foreign_key_source(spec) do
      {:context, key} ->
        case Core.fetch_key(context, key) do
          {:ok, value} -> Map.put_new(acc, field_id(field), value)
          :error -> acc
        end

      :input ->
        acc
    end
  end

  defp portable_field_type(spec, types, field) do
    case map_value(spec, :type) do
      type when is_atom(type) or is_binary(type) -> Map.put(types, field, type)
      _type -> types
    end
  end

  defp declared_reference_guard(
         references,
         operation,
         contract,
         {assignment_field, value},
         context,
         guards,
         spec
       ) do
    with {:ok, relation} <-
           declared_relation(operation.domain, contract, spec_value(references, :relation)),
         false <-
           value == {:bound, {to_string(relation), field_id(spec_value(references, :field))}},
         guard = %{
           field: field_id(assignment_field),
           relation: relation,
           target_field: field_id(spec_value(references, :field))
         },
         {:ok, tenants} <-
           foreign_key_guard_scope(operation, contract, spec, references, context, guard) do
      {:cont, {:ok, tenant_guards(guard, tenants) ++ guards}}
    else
      true -> {:cont, {:ok, guards}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  # One guard for each tenant column of the referenced table.
  defp tenant_guards(guard, []), do: [guard]

  defp tenant_guards(guard, tenants),
    do: tenants |> Enum.map(&Map.merge(guard, &1)) |> Enum.reverse()

  defp association_guard_step(reference, operation, contract, context, guards) do
    case association_reference_guard(reference, operation, contract, context) do
      {:ok, own} -> {:cont, {:ok, Enum.reverse(own) ++ guards}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp association_table_match(matches, root, name, table) do
    case Enum.uniq(matches) do
      [one] ->
        one

      [] ->
        if String.contains?(root.relation, ".") and not String.contains?(name, "."),
          do: :undeclared,
          else: table

      _several ->
        :undeclared
    end
  end

  defp assignment_permission_step(contract, operation_type, field_id, field) do
    case field_write_denial(contract, operation_type, field_id) do
      nil ->
        :ok

      :unknown ->
        {:error,
         Error.new(:unknown_field, "field is not declared on the write source",
           details: %{field: field, operation: operation_type}
         )}

      reason ->
        {:error,
         Error.new(:write_field_not_writable, "field is not writable for this operation",
           details: %{field: field, operation: operation_type, reason: reason}
         )}
    end
  end

  defp assignment_value_step(
         operation_type,
         tenant_field,
         field_id,
         contract,
         operation,
         context,
         value,
         assignments,
         field
       ) do
    governed_insert? =
      operation_type == :insert and
        (tenant_field?(field_id, tenant_field) or
           governed_fill?(contract, operation, field_id, value, context))

    permission =
      if governed_insert?,
        do: :ok,
        else:
          assignment_permission_step(
            contract,
            if(operation.type == :upsert, do: :upsert, else: operation_type),
            field_id,
            field
          )

    with :ok <- permission,
         {:ok, value} <-
           Mutation.assignment(value, operation_type, contract, field_id, operation.domain),
         :ok <- assignment_shape(value, field_id, contract) do
      {:cont, {:ok, [%{field: field_id, value: value} | assignments]}}
    else
      error -> {:halt, error}
    end
  end

  defp assignment_shape({:literal, value}, field_id, contract) when not is_nil(value) do
    columns = Core.map_value(contract.source, :columns) || %{}

    column =
      Enum.find_value(columns, fn {field, spec} -> if to_string(field) == field_id, do: spec end)

    AssignmentShape.check(value, field_id, column)
  end

  defp assignment_shape(_value, _field_id, _contract), do: :ok

  defp assignment_tenant_result(operation, tenant_field, context, assignments) do
    case {operation, tenant_field, context[:tenant_id]} do
      {:insert, field, tenant_id} when not is_nil(field) and not is_nil(tenant_id) ->
        ensure_tenant_assignment(assignments, field, tenant_id)

      {:update, field, tenant_id} when not is_nil(field) and not is_nil(tenant_id) ->
        ensure_update_tenant_assignment(assignments, field, tenant_id)

      {:insert, field, _tenant_id} when not is_nil(field) ->
        {:error,
         Error.new(:missing_tenant_scope, "insert requires trusted tenant context",
           details: %{field: field}
         )}

      _ ->
        {:ok, assignments}
    end
  end

  defp predicate_result(predicates, operation, contract) do
    if predicates == [] do
      {:error,
       Error.new(
         :missing_predicate,
         "update and delete operations require a domain-governed filter"
       )}
    else
      case predicates ++ write_once_guards(operation, contract) do
        [predicate] -> {:ok, predicate}
        predicates -> {:ok, {:and, predicates}}
      end
    end
  end

  defp tenant_bound_filters(filters, field, tenant_id) do
    with :ok <- verify_tenant_filters(filters, field, tenant_id) do
      # Admitting equality and IN conjuncts are intersected into the bound
      # tenant.
      filters =
        Enum.reject(filters, fn
          {filter_field, _value} -> tenant_field?(filter_field, field)
          {filter_field, _comparator, _value} -> tenant_field?(filter_field, field)
          _filter -> false
        end)

      {:ok, filters ++ [{field, tenant_id}]}
    end
  end

  defp comparison_filter_step(field, comparator, value, filter, predicates) do
    case compile_comparison_filter(field, comparator, value) do
      {:ok, predicate} -> {:cont, {:ok, [predicate | predicates]}}
      :error -> {:halt, invalid_filter(filter)}
    end
  end

  defp association_target_fallback(schemas, queryable) do
    Enum.find_value(schemas, fn {key, schema} ->
      if to_string(key) == to_string(queryable) and is_map(schema), do: schema
    end)
  end

  defp same_declared_scope?(scope_tenant, declared) do
    is_map(scope_tenant) and tenant_field?(scope_tenant[:field], declared)
  end

  defp valid_pinned_assignment?(assignment, values) do
    match?({:literal, _}, assignment.value) and elem(assignment.value, 1) in values
  end

  defp missing_update_assignment?(type, assignment) do
    type == :update and is_nil(assignment)
  end

  defp authorization_grant_mismatch?(expected_grant, authorization) do
    is_nil(expected_grant) or map_value(authorization, :authorization_grant) != expected_grant
  end

  defp authorization_phase_mismatch?(execution_phase, authorization) do
    execution_phase in [:preview, :execute] and
      normalize_phase(map_value(authorization, :phase)) != execution_phase
  end

  defp normalize_assignment_value(value, updato_operation, field_id) do
    if Mutation.expression?(value),
      do: value,
      else: Domain.normalize_field_value(updato_operation.domain, field_id, value)
  end

  defp insert_admission_result(predicates, backend, contract) do
    case predicates do
      [] -> {:ok, nil}
      [predicate] -> admission(backend, predicate, contract)
      predicates -> admission(backend, {:and, predicates}, contract)
    end
  end
end
