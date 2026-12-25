defmodule SelectoUpdato.ActionExecutionAdapter do
  @moduledoc """
  Host-owned execution boundary for planned domain actions.

  `SelectoUpdato.ActionPlanner` can produce a safe, non-executing action plan.
  Applying plans with collection operations requires application context that
  core Updato must not guess: actor authorization, tenant scoping, parent row
  loading, and relationship ownership checks. This module defines the adapter
  boundary for host apps to supply that behavior explicitly. This protocol keeps
  host diagnostic return values. When context carries a `:query_target` engine,
  calls validate its transaction ownership and record a normalized copy of any
  refusal on that scope; the application engine facade returns `Selecto.Error`.
  """

  alias SelectoUpdato.{ActionAuthorization, ActionPlan, Confirmation}

  @type context :: map()
  @type result :: {:ok, term()} | {:error, term()}
  @type resolution :: {:ok, module()} | {:error, term()} | :none

  @callback execute_action(ActionPlan.t(), context(), keyword()) :: result()
  @callback dry_run_action(ActionPlan.t(), context(), keyword()) :: result()

  @optional_callbacks dry_run_action: 3

  @doc """
  Resolve an action execution adapter from generated API config.

  Host apps provide `:action_execution_adapter` directly. Resolution never
  inspects an Ecto repository or application persistence configuration.
  """
  @spec for_config(map()) :: resolution()
  def for_config(%{} = config) do
    case map_value(config, :action_execution_adapter) do
      nil -> :none
      adapter -> validate_adapter(adapter)
    end
  end

  def for_config(_config), do: :none

  @doc """
  Execute a planned action through a host-provided adapter.

  For domain-backed actions, the adapter receives an authorized plan whose
  `operation_builder` is an executable `%SelectoUpdato.Operation{}` plus
  phase-bound `:action_authorization` evidence. Contract-only plans retain a
  `nil` operation builder but require the same registered provenance and
  authorization. Before authorization, action plans contain only an opaque
  planned-operation handle that raw write APIs cannot accept.
  Hosts that execute the authorized builder through `SelectoUpdato.execute/3`
  must pass this context through unchanged.

  If the domain requires a person's confirmation, `opts` needs
  `confirmed: %{by: name, token: token}` with the token of the review that `dry_run/4`
  gave (`SelectoUpdato.Confirmation`). The builder then carries what has to be compared, so
  an adapter that takes it apart and writes on its own goes without that comparison. The
  name is in the context, as `:confirmed_by`, and in `:action_audit`.
  """
  @spec execute(module(), ActionPlan.t(), context(), keyword()) :: result()
  def execute(adapter, plan, context, opts \\ [])

  def execute(adapter, %ActionPlan{} = plan, context, opts) when is_atom(adapter) do
    scoped_operation(context, fn ->
      with :ok <- ensure_adapter_callback(adapter, :execute_action),
           {:ok, authorized_plan, decision, grant} <-
             ActionAuthorization.authorize_and_issue(plan, :execute, context, opts) do
        context = put_action_context(context, authorized_plan, :execute, decision, opts)

        with_grant(grant, fn ->
          with {:ok, plan} <- Confirmation.admit(authorized_plan, context, opts),
               do: adapter.execute_action(plan, context, adapter_options(opts))
        end)
      end
    end)
  end

  def execute(adapter, %ActionPlan{}, context, _opts) do
    scoped_operation(context, fn -> invalid_adapter(adapter) end)
  end

  @doc """
  Dry-run a planned action through a host-provided adapter.

  If a person has to confirm the action, or with `review: true`, the result has the key
  `:review`: what to show them, and the token to hand back.
  """
  @spec dry_run(module(), ActionPlan.t(), context(), keyword()) :: result()
  def dry_run(adapter, plan, context, opts \\ [])

  def dry_run(adapter, %ActionPlan{} = plan, context, opts) when is_atom(adapter) do
    scoped_operation(context, fn ->
      with :ok <- ensure_adapter_callback(adapter, :dry_run_action),
           {:ok, authorized_plan, decision, grant} <-
             ActionAuthorization.authorize_and_issue(plan, :preview, context, opts) do
        context = put_action_context(context, authorized_plan, :preview, decision, opts)

        with_grant(grant, fn ->
          Confirmation.review(
            authorized_plan,
            context,
            opts,
            &adapter.dry_run_action(&1, context, adapter_options(opts))
          )
        end)
      end
    end)
  end

  def dry_run(adapter, %ActionPlan{}, context, _opts) do
    scoped_operation(context, fn -> invalid_adapter(adapter) end)
  end

  defp scoped_operation(context, callback) do
    engine = if is_map(context), do: map_value(context, :query_target)
    engine_operation(engine, callback)
  end

  defp engine_operation(%Selecto{} = engine, callback) do
    result = with :ok <- Selecto.Transaction.validate_scope(engine), do: callback.()
    Selecto.Transaction.observe(engine, result)
  rescue
    error in Selecto.Error ->
      Selecto.Transaction.observe(engine, {:error, error})
      reraise error, __STACKTRACE__

    error in Selecto.Builder.ScopeRefusal ->
      Selecto.Transaction.observe(engine, {:error, Selecto.Error.from_reason(error)})
      reraise error, __STACKTRACE__
  end

  defp engine_operation(_engine, callback), do: callback.()

  defp validate_adapter(adapter) when is_atom(adapter) do
    with :ok <- ensure_adapter_callback(adapter, :execute_action) do
      {:ok, adapter}
    end
  end

  defp validate_adapter(adapter), do: invalid_adapter(adapter)

  defp ensure_adapter_callback(adapter, callback) do
    if adapter_callback_exported?(adapter, callback) do
      :ok
    else
      unsupported(code_for_callback(callback), adapter, callback)
    end
  end

  defp invalid_adapter(adapter) do
    {:error,
     {:validation_error, "Action execution adapter must be a module.",
      %{
        code: :invalid_action_execution_adapter,
        adapter: inspect(adapter)
      }}}
  end

  defp unsupported(code, adapter, callback) do
    {:error,
     {:validation_error, "Action execution adapter does not support #{callback}.",
      %{
        code: code,
        adapter: inspect(adapter),
        callback: callback
      }}}
  end

  defp code_for_callback(:execute_action), do: :unsupported_action_execution_adapter
  defp code_for_callback(:dry_run_action), do: :unsupported_action_dry_run

  defp put_action_context(context, plan, phase, decision, opts) when is_map(context) do
    context
    |> put_authorized_identity(opts)
    |> put_capability_decision(decision)
    |> put_action_authorization(plan, phase, decision)
    |> maybe_put_action_audit(plan, phase, decision, opts)
    |> put_confirmed_by(confirmed_by(phase, opts))
  end

  # Never the word of whoever sent the context.
  defp put_confirmed_by(context, name) do
    context = Map.drop(context, [:confirmed_by, "confirmed_by"])
    if name, do: Map.put(context, :confirmed_by, name), else: context
  end

  defp put_authorized_identity(context, opts) do
    context
    |> maybe_put_identity(:actor, Keyword.get(opts, :actor))
    |> maybe_put_identity(:tenant, Keyword.get(opts, :tenant))
    |> maybe_put_identity(:tenant_id, Keyword.get(opts, :tenant_id))
    |> maybe_put_identity(:tenant_field, Keyword.get(opts, :tenant_field))
  end

  defp maybe_put_identity(context, _key, nil), do: context

  defp maybe_put_identity(context, key, value) do
    if is_nil(map_value(context, key)), do: Map.put(context, key, value), else: context
  end

  defp put_capability_decision(context, %{capability: nil}), do: context

  defp put_capability_decision(context, decision) when is_map(context) do
    Map.put(context, :capability_decision, SelectoUpdato.CapabilityDecision.to_map(decision))
  end

  defp put_action_authorization(context, %ActionPlan{} = plan, phase, decision) do
    decision = SelectoUpdato.CapabilityDecision.to_map(decision)

    Map.put(context, :action_authorization, %{
      action: plan.action,
      capability: plan.capability,
      phase: phase,
      status: decision.status,
      authorization_grant: action_authorization_grant(plan)
    })
  end

  defp action_authorization_grant(%ActionPlan{operation_builder: %{action_policy: policy}})
       when is_map(policy) do
    map_value(policy, :authorization_grant)
  end

  defp action_authorization_grant(%ActionPlan{} = plan), do: plan.authorization_grant

  # What a person confirmed is in the operation of the plan by now.
  defp adapter_options(opts), do: Keyword.drop(opts, [:confirmed, :review])

  defp with_grant(grant, callback) do
    callback.()
  after
    ActionAuthorization.revoke(grant)
  end

  defp maybe_put_action_audit(context, %ActionPlan{} = plan, phase, decision, opts) do
    if empty_audit?(plan.audit) do
      context
    else
      Map.put(context, :action_audit, action_audit_envelope(plan, phase, context, decision, opts))
    end
  end

  defp action_audit_envelope(%ActionPlan{} = plan, phase, context, decision, opts) do
    audit = map_or_empty(plan.audit)

    %{
      event: map_value(audit, :event),
      phase: phase,
      action: plan.action,
      capability: plan.capability,
      actor:
        audit_subject(
          audit_value(
            audit,
            :include_actor,
            map_value(context, :actor) || Keyword.get(opts, :actor)
          )
        ),
      tenant:
        audit_subject(
          audit_value(
            audit,
            :include_tenant,
            map_value(context, :tenant) || Keyword.get(opts, :tenant)
          )
        ),
      target: json_safe(audit_value(audit, :include_target, plan.target)),
      inputs: json_safe(audit_value(audit, :include_inputs, plan.inputs)),
      capability_decision: capability_decision_for_audit(decision),
      confirmed_by: confirmed_by(phase, opts),
      preview_id:
        audit_value(
          audit,
          :include_preview_id,
          json_safe(map_value(context, :preview_id) || Keyword.get(opts, :preview_id))
        ),
      metadata: json_safe(map_value(audit, :metadata)),
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == %{} end)
    |> Map.new()
  end

  defp audit_value(audit, key, value) do
    if truthy?(map_value(audit, key)), do: value
  end

  defp confirmed_by(:execute, opts) do
    case Keyword.get(opts, :confirmed) do
      %{} = given -> map_value(given, :by)
      _nobody -> nil
    end
  end

  defp confirmed_by(:preview, _opts), do: nil

  defp audit_subject(nil), do: nil
  defp audit_subject(%{id: id}), do: %{id: json_safe(id)}
  defp audit_subject(%{"id" => id}), do: %{"id" => json_safe(id)}
  defp audit_subject(value), do: json_safe(value)

  defp capability_decision_for_audit(%{capability: nil}), do: nil

  defp capability_decision_for_audit(decision) do
    SelectoUpdato.CapabilityDecision.to_map(decision)
  end

  defp adapter_callback_exported?(adapter, callback) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, callback, 3)
  end

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_value), do: %{}

  defp json_safe(value), do: SelectoUpdato.DomainContract.json_safe(value)

  defp empty_audit?(audit), do: audit in [nil, %{}]

  defp map_value(map, key) when is_map(map) and is_atom(key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end

  defp truthy?(value), do: value in [true, "true", 1, "1", true]
end
