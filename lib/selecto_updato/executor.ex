defmodule SelectoUpdato.Executor do
  @moduledoc false

  alias Selecto.Domain.WriteContract, as: DomainWriteContract
  alias Selecto.Domain.WriteScope
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Write.{RecordRequest, SharedContract}
  alias Selecto.Write.UniqueKeys
  alias SelectoUpdato.{Error, GovernedWrite, Limits, Operation, PortableCommand, QueryEnforcement}

  @execute_event [:selecto_updato, :execute]
  @dry_run_event [:selecto_updato, :dry_run]

  @spec execute(Operation.t(), Selecto.t() | term(), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def execute(operation, selecto, opts \\ [])

  def execute(%Operation{} = operation, %Selecto{} = selecto, opts) do
    opts = Operation.with_timeout(opts, [operation])

    with :ok <- SelectoUpdato.Confirmation.for_action(opts),
         do:
           Selecto.Rule.Budget.with_scope(fn ->
             Selecto.Executor.with_call_limit(opts, fn ->
               execute_scoped(operation, selecto, opts)
             end)
           end)
  end

  def execute(%Operation{}, _target, _opts) do
    {:error,
     Error.new(
       :configured_selecto_required,
       "Updato writes require a configured Selecto value with a write-capable adapter"
     )}
  end

  # A trusted engine tenant attached to the target Selecto bounds the write
  # like an execution-context tenant. It must name the domain's
  # declared tenant_field and agree with any execution-context tenant.
  # Its required filters limit nested children. Those and the host's other limits
  # on the engine also limit the operation itself where it wasn't built from the
  # engine's query, as in a batch or a direct write.
  @doc false
  @spec bind_engine_tenant(Operation.t(), Selecto.t(), keyword()) ::
          {:ok, Operation.t(), keyword()} | {:error, Error.t()}
  def bind_engine_tenant(%Operation{} = operation, %Selecto{} = selecto, opts) do
    limits = Limits.Source.engine(selecto, operation.domain)
    filters = Limits.at(limits, :match)

    with {:ok, shared?} <- shared_table(operation),
         :ok <- SelectoUpdato.Tenant.ensure_options_bind(operation, opts),
         :ok <- QueryEnforcement.same_db_context(operation, selecto),
         {:ok, opts} <- engine_tenant_opts(operation, selecto, opts),
         :ok <- required_tenant(operation, selecto, opts),
         definitions = QueryEnforcement.field_definitions(filters, selecto),
         :ok <- QueryEnforcement.same_fields(definitions, filters, operation.domain),
         {:ok, limits} <- bindable_tenant(shared?, operation, selecto, limits, opts) do
      limits = Limits.bind_engine(operation.limits, limits, Limits.guards(operation))

      {:ok, %{operation | limits: limits},
       Keyword.put(opts, :graph_limits, Limits.Source.graph(selecto))}
    end
  end

  # Only the domain that is written says that all tenants share its table.
  defp shared_table(%Operation{domain: domain}) do
    with {:error, message} <- WriteScope.shared(domain) do
      {:error, Error.new(:invalid_domain, message, details: %{path: [:writes, :scope, :shared]})}
    end
  end

  # A tenant id that the root cannot take, as it declares no tenant, limits no row of
  # the root, whether the engine, the operation, the context or the options bring
  # it. A write is refused, as a read is, unless the root has the tenant's column, or
  # it inserts and the tenant's required filters govern it.
  # One that changes rows is refused unless the host limits the root to values of
  # that column that include the tenant, and it is then held to the tenant's rows.
  # An insert changes no row, but it may not give that column another tenant.
  # A table that all tenants share has no column for a tenant, and needs none.
  defp bindable_tenant(true, _operation, _selecto, limits, _opts), do: {:ok, limits}

  defp bindable_tenant(false, operation, selecto, limits, opts) do
    tenants = [
      Selecto.Tenant.tenant(selecto),
      SelectoUpdato.Tenant.tenant(operation),
      SelectoUpdato.Tenant.execution_context_tenant(Keyword.get(opts, :context, %{})),
      SelectoUpdato.Tenant.normalize_context(Keyword.get(opts, :tenant)),
      %{tenant_id: Keyword.get(opts, :tenant_id), tenant_field: Keyword.get(opts, :tenant_field)}
    ]

    governed? = Enum.any?(tenants, &(is_map(&1) and List.wrap(&1[:required_filters]) != []))

    if root_tenant(operation) do
      {:ok, limits}
    else
      Enum.reduce_while(tenants, {:ok, limits}, fn
        %{tenant_id: id} = tenant, {:ok, limits} when not is_nil(id) ->
          field = to_string(tenant[:tenant_field] || "tenant_id")

          case unbound_tenant(operation, limits, governed?, field, id) do
            :ok -> {:cont, {:ok, limits}}
            {:limit, filter} -> {:cont, {:ok, Limits.tenant(limits, filter)}}
            error -> {:halt, error}
          end

        _none, acc ->
          {:cont, acc}
      end)
    end
  end

  defp unbound_tenant(operation, limits, governed?, field, id) do
    {sets, _rest} = Selecto.Tenant.column_conditions(Limits.at(limits, :match), field)

    cond do
      not root_column?(operation, field) and
          (operation.type != :insert or not governed?) ->
        unbindable(field)

      not root_column?(operation, field) ->
        :ok

      Enum.any?(sets, fn set -> not Enum.any?(set, &same_id?(&1, id)) end) ->
        tenant_refusal(
          "the host limits #{field} to values that leave out the tenant",
          :host_limit_excludes_tenant,
          field
        )

      operation.type == :insert ->
        if Enum.any?(inserted(operation, field), &(not is_nil(&1) and not same_id?(&1, id))),
          do:
            tenant_refusal(
              "the insert gives #{field} another tenant",
              :inserts_other_tenant,
              field
            ),
          else: :ok

      sets == [] ->
        unbindable(field)

      true ->
        {:limit, {field, id}}
    end
  end

  defp unbindable(field) do
    {:error,
     Error.new(
       :missing_tenant_scope,
       "the tenant is not bindable to the root of the write; declare #{field} as " <>
         "the root's tenant_field, limit the root by it with host_filter/2 or, if all " <>
         "tenants share the table, set writes.scope.shared in its domain",
       details: %{
         code: :missing_tenant_scope,
         reason: :tenant_field_not_on_root,
         tenant_field: field
       }
     )}
  end

  defp root_column?(%Operation{domain: domain}, field) do
    source = (is_map(domain) && Map.get(domain, :source)) || %{}

    Enum.any?(
      List.wrap(Map.get(source, :fields)) ++ Map.keys(Map.get(source, :columns) || %{}),
      &(to_string(&1) == field)
    )
  end

  defp same_id?(value, id), do: to_string(value) == to_string(id)

  defp inserted(%Operation{attrs: attrs}, field) do
    for row <- List.wrap(attrs),
        is_map(row),
        {key, value} <- row,
        to_string(key) == field,
        do: value
  end

  defp tenant_refusal(message, reason, field) do
    {:error,
     Error.new(:tenant_mismatch, message,
       details: %{code: :tenant_mismatch, reason: reason, tenant_field: field}
     )}
  end

  # The column on which the root takes a tenant: its tenant_field, else the field of
  # its writes.scope.tenant.
  defp root_tenant(%Operation{domain: domain} = operation) do
    declared_tenant_field(operation) ||
      case is_map(domain) && SelectoUpdato.WriteContract.tenant_scope(domain) do
        %{} = scope -> Map.get(scope, :field, :tenant_id)
        _none -> nil
      end
  end

  @doc false
  def engine_tenant_opts(%Operation{} = operation, %Selecto{} = selecto, opts) do
    engine = Selecto.Tenant.tenant(selecto) || %{}
    tenant_id = Map.get(engine, :tenant_id)
    engine_field = Map.get(engine, :tenant_field) || "tenant_id"
    # A root that declares no tenant has children that do.
    declared = declared_tenant_field(operation) || engine_field
    context = Keyword.get(opts, :context, %{})
    # Read the context tenant the way the trusted-context resolver does, so a
    # tenant nested under :tenant counts as present and is not injected twice.
    context_tenant =
      execution_context_tenant_id(context)

    cond do
      is_nil(tenant_id) ->
        {:ok, opts}

      to_string(engine_field) != to_string(declared) ->
        {:error,
         Error.new(:missing_tenant_scope, "the engine tenant does not name the tenant field",
           details: %{field: declared}
         )}

      is_nil(context_tenant) ->
        {:ok,
         Keyword.put(
           opts,
           :context,
           inject_engine_tenant(context, tenant_id, declared, operation)
         )}

      context_tenant == tenant_id ->
        {:ok, opts}

      true ->
        {:error,
         Error.new(:tenant_mismatch, "Trusted tenant sources do not agree",
           details: %{code: :conflicting_trusted_tenant_context}
         )}
    end
  end

  # The injected tenant carries the operation tenant's field (the declared field
  # when the operation has no tenant), so injection never makes two agreeing
  # tenants conflict on the field alone. The engine's own field was checked
  # against the declared one above; the tenant ids are still compared exactly.
  defp execute_scoped(%Operation{} = operation, %Selecto{} = selecto, opts) do
    opts = PortableCommand.public_options(opts)

    with :ok <- readonly_source(operation),
         :ok <- Selecto.Tenant.Prefix.write_operation(operation, selecto, opts),
         {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         :ok <-
           SharedContract.preflight(
             operation,
             Selecto.AdapterSupport.adapter_name(selecto.adapter)
           ) do
      case bind_engine_tenant(operation, selecto, opts) do
        {:ok, operation, opts} -> do_execute(operation, selecto, opts)
        {:error, _error} = error -> error
      end
    end
  end

  # Refused before a prepared write reads protected state: a read-only source
  # reaches no SQL at all. The compiler refuses it again for every other route.
  defp readonly_source(%Operation{} = operation),
    do: SelectoUpdato.ReadOnlySource.check_operation(operation)

  defp inject_engine_tenant(context, tenant_id, declared, operation) do
    field =
      case operation
           |> SelectoUpdato.Tenant.tenant()
           |> SelectoUpdato.Tenant.normalize_context() do
        %{tenant_field: field} when not is_nil(field) -> field
        _tenant -> declared
      end

    context
    |> Map.put(:tenant_id, tenant_id)
    |> Map.put(:tenant_field, field)
  end

  defp declared_tenant_field(%Operation{domain: %{} = domain}) do
    source = Map.get(domain, :source, Map.get(domain, "source")) || %{}
    Map.get(source, :tenant_field, Map.get(source, "tenant_field"))
  end

  defp declared_tenant_field(_operation), do: nil

  defp do_execute(%Operation{} = operation, %Selecto{} = selecto, opts) do
    operation = SelectoUpdato.Tenant.apply_execution_scope(operation, opts)

    compile_opts =
      opts
      |> Keyword.put(:action_phase, :execute)
      |> Keyword.put(:storage_backend, Selecto.AdapterSupport.adapter_name(selecto.adapter))

    telemetry_span(@execute_event, operation, fn ->
      SelectoUpdato.ColumnCatalog.scoped(fn ->
        do_execute_scoped(operation, selecto, compile_opts, opts)
      end)
    end)
  end

  # One execute is one write transaction: one catalog scope and one contract.
  defp do_execute_scoped(operation, selecto, compile_opts, opts) do
    capabilities = write_capabilities(selecto)
    known = values_contract(operation)

    with :ok <- ensure_native_rule_support(operation, known, selecto, capabilities),
         {:ok, result} <-
           execute_write(operation, known, selecto, capabilities, compile_opts, opts) do
      {:ok, envelope(result, operation, opts)}
    else
      {:error, %Selecto.Write.Error{} = error} ->
        error = from_write_error(UniqueKeys.normalize(error, operation.domain))
        {:error, named_move(error, operation)}

      {:error, %Selecto.Error{} = error} ->
        {:error, error}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  # Every step of a write that carries values needs its contract. A write
  # without values (a delete) can be refused before any step does, so its
  # contract is left to the step that needs it. The payload is not read here:
  # a key the later steps refuse must reach them.
  defp values_contract(%Operation{type: :delete}), do: nil
  defp values_contract(%Operation{domain: domain}), do: DomainWriteContract.known(domain)

  defp execute_write(operation, known, selecto, capabilities, compile_opts, opts) do
    prepared? = prepared_candidate_write?(operation, known, selecto, capabilities, opts)

    compile_opts =
      SelectoUpdato.ColumnCatalog.options(compile_opts, operation, selecto, prepared?)

    if prepared? do
      # The capability flags are bound here, before the adapter opens its
      # transaction: a probe through `selecto.connection` from inside the
      # preparation would check out a second pool connection while the
      # transaction holds one (a deadlock at pool size 1).
      protected_upsert? = protected_upsert_candidates?(capabilities)
      native_candidates? = native_rule_candidates?(capabilities)

      prepare = fn protected_state_loader ->
        # The protected loader also serves nested child rows whose own domain
        # rules need prior record state, even when the root does not.
        prepared_opts =
          compile_opts
          |> Keyword.put(:candidate_state_provider, protected_state_loader)
          |> Keyword.put(:record_state_provider, protected_state_loader)
          |> Keyword.put(:rule_candidate_provider, protected_state_loader)
          |> Keyword.put(:upsert_candidate_provider, protected_state_loader)
          |> Keyword.put(:protected_upsert_candidates?, protected_upsert?)
          |> Keyword.put(:native_rule_candidate?, native_candidates?)
          |> Keyword.put(:protected_rule_transaction?, true)

        prepared_opts =
          if PortableCommand.requires_prepared_record_state?(operation, known) do
            Keyword.put(prepared_opts, :require_protected_record_state, true)
          else
            prepared_opts
          end

        # Governance runs inside the adapter's transaction against the
        # protected state; only then does the write get its authorization.
        prepare_candidate_write(operation, known, prepared_opts)
      end

      # The preparation returns its own authorization; one supplied by the
      # caller is never forwarded.
      Selecto.Write.execute_prepared(
        selecto,
        prepare,
        Keyword.drop(opts, [:candidate_state_provider, :authorization])
      )
    else
      execute_unprepared(operation, known, selecto, compile_opts, opts)
    end
  end

  defp prepared_candidate_write?(operation, known, %Selecto{adapter: adapter}, capabilities, opts) do
    native = native_rule_candidates?(capabilities)

    required_native =
      native and
        requires_native_candidate?(operation, known)

    (required_native or
       (not Keyword.has_key?(opts, :candidate_state_provider) and
          not Keyword.has_key?(opts, :record_state_provider))) and
      (required_native or SelectoUpdato.NestedGraph.nested?(operation, known) or
         PortableCommand.requires_prepared_record_state?(operation, known)) and
      is_atom(adapter) and Code.ensure_loaded?(adapter) and
      function_exported?(adapter, :execute_prepared_write, 3)
  end

  # Probes the adapter once per operation, outside any adapter transaction.
  # `selecto.connection` is the pool, so this must never run inside a
  # prepared-write callback.
  defp write_capabilities(%Selecto{adapter: adapter, connection: connection}) do
    with true <- is_atom(adapter) and Code.ensure_loaded?(adapter),
         true <- function_exported?(adapter, :write_capabilities, 1),
         capabilities when is_map(capabilities) <- adapter.write_capabilities(connection) do
      capabilities
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  defp native_rule_candidates?(capabilities),
    do: Map.get(capabilities, :native_rule_candidates, false) == true

  defp protected_upsert_candidates?(capabilities),
    do: Map.get(capabilities, :protected_upsert_candidates, false) == true

  defp ensure_native_rule_support(operation, known, %Selecto{adapter: adapter}, capabilities) do
    sqlite? = sqlite_adapter?(adapter)

    cond do
      operation.type == :upsert and
        PortableCommand.requires_prepared_record_state?(operation, known) and
          not protected_upsert_candidates?(capabilities) ->
        {:error,
         Error.new(
           :unsupported_operation,
           "Required upsert data rules need an adapter-owned protected branch strategy",
           details: %{code: :upsert_rule_strategy_unsupported}
         )}

      sqlite? and not native_rule_candidates?(capabilities) and
          required_domain_rules?(operation.domain, operation.type, known) ->
        {:error,
         Error.new(
           :unsupported_operation,
           "SQLite cannot establish a protected native rule candidate",
           details: %{code: :native_rule_candidates_unsupported}
         )}

      true ->
        :ok
    end
  end

  defp required_domain_rules?(domain, operation, known \\ nil) do
    case DomainWriteContract.compile(domain, known) do
      {:ok, contract} ->
        SelectoUpdato.RuleValidation.requires_storage_candidate?(operation, contract) or
          Enum.any?(contract.relationships, fn {_name, relationship} ->
            child = Map.get(relationship, :domain, Map.get(relationship, "domain"))

            is_map(child) and
              Enum.any?([:upsert, :delete], &required_domain_rules?(child, &1))
          end)

      _ ->
        false
    end
  end

  @spec execute_in_transaction(Operation.t(), Selecto.t(), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def execute_in_transaction(operation, selecto, opts \\ [])

  def execute_in_transaction(%Operation{} = operation, %Selecto{} = selecto, opts) do
    execute(operation, selecto, opts)
  end

  def execute_in_transaction(%Operation{}, _target, _opts) do
    {:error,
     Error.new(
       :configured_selecto_required,
       "Updato writes require a configured Selecto value with a write-capable adapter"
     )}
  end

  @spec preview(Operation.t(), Selecto.t(), keyword()) ::
          {:ok, Selecto.Write.Preview.t()} | {:error, Error.t()}
  def preview(%Operation{} = operation, %Selecto{} = selecto, opts \\ []) do
    opts = PortableCommand.public_options(opts)

    with :ok <- SelectoUpdato.Confirmation.for_action(opts),
         :ok <- readonly_source(operation),
         :ok <- Selecto.Tenant.Prefix.write_operation(operation, selecto, opts),
         {:ok, opts} <- Selecto.DBContext.prepare(selecto, opts),
         {:ok, operation, opts} <- bind_engine_tenant(operation, selecto, opts),
         known = DomainWriteContract.known(operation.domain),
         :ok <- preview_collection_rules(operation, known) do
      Selecto.DBContext.preview(selecto, opts, fn scoped, opts ->
        do_preview(operation, known, scoped, opts)
      end)
    end
  end

  # A domain without a contract is refused by the compiler below.
  defp preview_collection_rules(_operation, nil), do: :ok

  defp preview_collection_rules(operation, {_domain, contract}) do
    if operation.type in [:update, :upsert] and
         SelectoUpdato.RuleValidation.protected_collection_rules?(contract, operation.type),
       do:
         {:error,
          Error.new(:validation, "Protected collection preview requires execution state",
            details: %{code: :required_data_rule_pending}
          )},
       else: :ok
  end

  defp do_preview(%Operation{} = operation, known, %Selecto{} = selecto, opts) do
    operation = SelectoUpdato.Tenant.apply_execution_scope(operation, opts)

    compile_opts =
      opts
      |> Keyword.put(:action_phase, :preview)
      |> Keyword.put(:storage_backend, Selecto.AdapterSupport.adapter_name(selecto.adapter))

    capabilities = write_capabilities(selecto)

    result =
      with :ok <- ensure_native_rule_support(operation, known, selecto, capabilities),
           do: preview_write(operation, known, selecto, capabilities, compile_opts, opts)

    case result do
      {:error, %Selecto.Write.Error{} = error} -> {:error, from_write_error(error)}
      other -> other
    end
  end

  defp preview_write(operation, known, selecto, capabilities, compile_opts, opts) do
    prepared? =
      prepared_candidate_write?(operation, known, selecto, capabilities, opts) and
        function_exported?(selecto.adapter, :preview_prepared_write, 3)

    compile_opts =
      SelectoUpdato.ColumnCatalog.options(compile_opts, operation, selecto, prepared?)

    if prepared? do
      protected_upsert? = protected_upsert_candidates?(capabilities)
      native_candidates? = native_rule_candidates?(capabilities)

      prepare = fn loader ->
        prepared_opts =
          compile_opts
          |> Keyword.put(:candidate_state_provider, loader)
          |> Keyword.put(:record_state_provider, loader)
          |> Keyword.put(:rule_candidate_provider, loader)
          |> Keyword.put(:upsert_candidate_provider, loader)
          |> Keyword.put(:protected_upsert_candidates?, protected_upsert?)
          |> Keyword.put(:native_rule_candidate?, native_candidates?)

        PortableCommand.compile_internal(operation, prepared_opts, known)
      end

      prepare = Selecto.Write.Capabilities.prepared(capabilities, prepare)
      selecto.adapter.preview_prepared_write(selecto.connection, prepare, opts)
    else
      compile_opts = put_review_reader(compile_opts, operation, selecto, opts)

      with {:ok, command, context} <-
             PortableCommand.compile_internal(operation, compile_opts, known) do
        write_opts =
          opts |> Keyword.delete(:candidate_state_provider) |> Keyword.put(:context, context)

        Selecto.Write.preview(selecto, command, write_opts)
      end
    end
  end

  # An adapter without prepared previews reads the row that a person has to see on its own,
  # and does not lock it. The action's data rules look at the same row.
  defp put_review_reader(compile_opts, %{confirmation: nil}, _selecto, _opts), do: compile_opts

  defp put_review_reader(compile_opts, _operation, %{adapter: adapter} = selecto, opts) do
    if function_exported?(adapter, :execute_prepared_write, 3) and
         function_exported?(adapter, :load_record_state, 3) do
      Keyword.put(compile_opts, :record_state_provider, fn
        %RecordRequest{} = request ->
          adapter.load_record_state(selecto.connection, %{request | lock: false}, opts)
      end)
    else
      compile_opts
    end
  end

  @spec dry_run(Operation.t(), Selecto.t()) :: {:ok, term()} | {:error, Error.t()}
  def dry_run(%Operation{} = operation, %Selecto{} = selecto) do
    telemetry_span(@dry_run_event, operation, fn -> preview(operation, selecto) end)
  end

  def dry_run(%Operation{}, _target) do
    {:error,
     Error.new(:configured_selecto_required, "dry runs require a configured Selecto value")}
  end

  @spec dry_run_result(Operation.t(), Selecto.t()) ::
          {:ok, Selecto.Write.Preview.t()} | {:error, Error.t()}
  def dry_run_result(operation, selecto), do: dry_run(operation, selecto)

  @spec build_write_plan(Operation.t(), Selecto.t()) ::
          {:ok, Selecto.Write.Command.t() | Selecto.Write.Graph.t()} | {:error, Error.t()}
  def build_write_plan(%Operation{} = operation, %Selecto{} = selecto) do
    # Inspection follows execution: the target's engine tenant and the trusted
    # execution scope apply.
    with :ok <- readonly_source(operation),
         {:ok, operation, opts} <- bind_engine_tenant(operation, selecto, []),
         operation = SelectoUpdato.Tenant.apply_execution_scope(operation, opts),
         {:ok, command, _context} <- PortableCommand.compile_internal(operation, opts),
         do: {:ok, command}
  end

  def build_write_plan(%Operation{}, _target) do
    {:error,
     Error.new(:configured_selecto_required, "write planning requires a configured Selecto value")}
  end

  defp envelope(result, operation, opts) do
    if Keyword.get(opts, :result) == :envelope do
      %{operation: operation.type, data: result, meta: %{portable?: true}}
    else
      result
    end
  end

  # A write that gives a stored row a tenant may have found no row for that reason.
  defp named_move(%Error{type: :cardinality_mismatch} = error, %{type: type} = operation)
       when type in [:update, :upsert] do
    source = Core.map_value(operation.domain, :source) || %{}
    tenant = to_string(Core.map_value(source, :tenant_field))
    given = Map.keys(operation.changes || operation.attrs || %{})

    if Enum.any?(given, &(to_string(&1) == tenant)) do
      %{
        error
        | message:
            error.message <>
              "; one possible reason is that the row belongs to another tenant: a write never " <>
              "moves a row, the host does that with its own SQL, or with a domain that does not " <>
              "declare the tenant"
      }
    else
      error
    end
  end

  defp named_move(error, _operation), do: error

  defp from_write_error(error), do: Error.new(error.type, error.message, details: error.details)

  defp telemetry_span(event, operation, fun) do
    Selecto.Telemetry.span_for(
      [:selecto_updato, :telemetry, :operation],
      %{operation_kind: List.last(event)},
      fn ->
        :telemetry.span(event, %{operation: operation.type}, fn ->
          telemetry_result(fun)
        end)
      end
    )
  end

  defp telemetry_result(fun) do
    case fun.() do
      {:ok, result} -> {{:ok, result}, %{status: :ok}}
      {:error, error} -> {{:error, error}, %{status: :error}}
    end
  end

  defp execute_unprepared(operation, known, selecto, compile_opts, opts) do
    if PortableCommand.requires_prepared_record_state?(operation, known) and
         is_nil(operation.confirmation) do
      unread_row(operation)
    else
      with {:ok, command, context} <-
             PortableCommand.compile_internal(operation, compile_opts, known) do
        write_opts =
          opts |> Keyword.delete(:candidate_state_provider) |> Keyword.put(:context, context)

        GovernedWrite.execute(selecto, command, write_opts)
      else
        # The columns that the check needs may be missing for that reason.
        error ->
          if Selecto.Executor.out_of_time?(),
            do: {:error, Selecto.Executor.call_timeout(opts)},
            else: error
      end
    end
  end

  # The adapter cannot read the stored row that this write has to be checked against.
  defp unread_row(%Operation{type: :update, row_revision: nil}) do
    {:error,
     Error.new(
       :unsupported_operation,
       "a data rule applies to the stored row, and the adapter cannot read it",
       details: %{code: :required_data_rule_pending}
     )}
  end

  defp unread_row(_operation) do
    {:error,
     Error.new(
       :unsupported_operation,
       "required upsert data rules need an adapter-owned protected branch strategy",
       details: %{code: :upsert_rule_strategy_unsupported}
     )}
  end

  # The tenants and trusted filters that bind a write's root, for `tenant_required`.
  defp required_tenant(%Operation{domain: domain} = operation, selecto, opts) do
    if Selecto.Tenant.domain_requirement(domain || %{}) == {:ok, true} do
      engine = Selecto.Tenant.tenant(selecto)
      context = SelectoUpdato.Tenant.execution_context_tenant(Keyword.get(opts, :context, %{}))
      option = SelectoUpdato.Tenant.normalize_context(Keyword.get(opts, :tenant))
      tenants = [SelectoUpdato.Tenant.tenant(operation), engine, context, option]

      filters =
        Map.get(selecto.set || %{}, :required_filters, []) ++
          SelectoUpdato.Tenant.requested_required_filters(operation, opts) ++
          Enum.flat_map(tenants, &List.wrap(&1 && &1[:required_filters]))

      SelectoUpdato.Tenant.ensure_required_tenant(
        domain,
        [%{tenant_id: Keyword.get(opts, :tenant_id)} | tenants],
        filters
      )
    else
      :ok
    end
  end

  defp execution_context_tenant_id(context) do
    case SelectoUpdato.Tenant.execution_context_tenant(context) do
      %{} = tenant -> Map.get(tenant, :tenant_id)
      nil -> nil
    end
  end

  defp prepare_candidate_write(operation, known, prepared_opts) do
    case PortableCommand.compile_internal(operation, prepared_opts, known) do
      {:ok, write, context} ->
        GovernedWrite.prepared(write, context)

      {:error, %Error{} = error} ->
        {:error, Selecto.Write.Error.new(error.type, error.message, details: error.details)}
    end
  end

  defp requires_native_candidate?(operation, known) do
    case DomainWriteContract.compile(operation.domain, known) do
      {:ok, contract} ->
        SelectoUpdato.NestedGraph.nested?(operation, known) or
          SelectoUpdato.RuleValidation.requires_storage_candidate?(operation.type, contract)

      _ ->
        false
    end
  end

  defp sqlite_adapter?(adapter) do
    is_atom(adapter) and Code.ensure_loaded?(adapter) and
      function_exported?(adapter, :name, 0) and adapter.name() == :sqlite
  end
end
