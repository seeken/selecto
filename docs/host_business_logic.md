# 80% Declarative Queries, 20% Host Business Logic

PostgREST, Hasura, Graphile, and OData make common database operations accessible
through declarative interfaces. The difficult question is what happens when an
order approval also needs eligibility checks, a shipping API, an audit event,
and a background job. That work still needs application code.

Selecto runs inside the host application. Use its Domain for the published
fields, relationships, query rules, write constraints, and named actions. Keep
arbitrary branching, service clients, retries, and workflow state in Elixir.
There is no requirement to turn that last 20% into webhook ping-pong or stored
procedures. Database constraints and procedures remain useful when the database
is the right enforcement boundary; they are not the only extension point.

Reads are the entry point. Writes and actions are opt-in: an application can
keep its ordinary mutations in Ecto and use Selecto only for explorers and MCP.

## Walkthrough: approve an order and request fulfillment

Assume a generated orders Domain with stored columns `id`, `tenant_id`,
`status`, `balance_cents`, and `fraud_hold`, and `source.tenant_field: :tenant_id`.
The example adds a small host-owned overlay. These are native Elixir Domain
values, not user-submitted policy:

```elixir
approval_overlay = %{
  tenant_required: true,
  writes: %{
    operations: %{update: %{enabled: true, require_filter: true}},
    fields: %{
      id: %{updatable: false},
      tenant_id: %{updatable: false},
      status: %{updatable: true}
    },
    transitions: %{
      status: %{
        "pending" => ["approved"],
        "approved" => ["fulfillment_requested"]
      }
    },
    scope: %{tenant: %{required: true, field: :tenant_id, sources: [:context]}}
  },
  capabilities: %{
    "orders.approve" => %{label: "Approve order", operations: [:action], action: :approve},
    "orders.request_fulfillment" => %{
      label: "Request fulfillment",
      operations: [:action],
      action: :request_fulfillment
    }
  },
  actions: %{
    approve: %{
      type: :transition,
      scope: :row,
      target: :order,
      capability: "orders.approve",
      preconditions: [{:eq, :balance_cents, 0}, {:eq, :fraud_hold, false}],
      transition: %{field: :status, from: "pending", to: "approved"},
      execution: %{
        kind: :updato,
        operation: :update,
        set: %{status: "approved"}
      }
    },
    request_fulfillment: %{
      type: :transition,
      scope: :row,
      target: :order,
      capability: "orders.request_fulfillment",
      inputs: %{idempotency_key: %{type: :string, required: true}},
      preconditions: [{:eq, :balance_cents, 0}, {:eq, :fraud_hold, false}],
      transition: %{field: :status, from: "approved", to: "fulfillment_requested"},
      execution: %{
        kind: :updato,
        operation: :update,
        set: %{status: "fulfillment_requested"}
      }
    }
  }
}

domain = Selecto.Config.Overlay.merge(base_domain, approval_overlay)
```

Both status changes are declared actions on purpose. `writes.transitions` is a
state graph that the action planner enforces: an action's `transition` must be
one of its edges, and its `from` state and preconditions become part of the
mutation predicate. A flat `Selecto.write/1` update does not consult
`writes.transitions`, action preconditions, or the capability resolver. With
`status` updatable, a flat update can set any status on any row its own filter
and tenant scope admit. Do not publish flat updates of a governed state field
to callers; route every state change through its action.

The host execution adapter receives an authorized action plan. It executes the
provided operation without changing its sealed contents, then persists the
application's delivery intents:

```elixir
defmodule Example.FulfillmentAdapter do
  @behaviour SelectoUpdato.ActionExecutionAdapter

  @impl true
  def execute_action(plan, context, opts) do
    with {:ok, result} <-
           SelectoUpdato.execute(
             plan.operation_builder,
             context.query_target,
             Keyword.put(opts, :context, context)
           ),
         :ok <- context.persist_effects.(context.query_target, plan, context) do
      {:ok, result}
    end
  end
end
```

`Example.FulfillmentAdapter` is application code. `persist_effects` is an
explicit host callback with the contract `(transaction_engine, authorized_plan,
context) -> :ok | {:error, reason}`. It must insert durable outbox/event and job
intents using that engine's transaction connection, never another pool checkout.
The adapter-specific handle is available through
`Selecto.Runtime.Context.connection(transaction_engine)`. The callback must
honor any configured database context as well. Its tables, payloads, uniqueness
constraints, and delivery workers belong to the application; Selecto does not
invent an outbox or a queue.

Now combine the read, the two named actions, and the host callback:

```elixir
engine =
  domain
  |> Selecto.configure!(connection,
    adapter: SelectoDBPostgreSQL.Adapter,
    mode: :strict
  )
  |> Selecto.with_tenant(tenant_id)

# actor comes from host authentication, including tenant membership.
resolver = fn request, context, _opts ->
  context.actor.tenant_id == context.tenant_id and
    request.capability in context.actor.capabilities
end

action_opts = [
  capability_resolver: resolver,
  action_execution_adapter: Example.FulfillmentAdapter,
  context: %{actor: actor, persist_effects: persist_effects}
]

Selecto.transaction(engine, fn tx ->
  eligible =
    tx
    |> Selecto.select(["id", "status"])
    |> Selecto.filter({"id", order_id})
    |> Selecto.filter({"status", "pending"})
    |> Selecto.filter({"balance_cents", 0})
    |> Selecto.filter({"fraud_hold", false})

  with {:ok, _order} <- Selecto.Context.one(eligible, keys: :strings),
       {:ok, _approval} <-
         tx
         |> Selecto.action(:approve)
         |> SelectoUpdato.target(%{id: order_id})
         |> SelectoUpdato.execute(action_opts),
       {:ok, fulfillment} <-
         tx
         |> Selecto.action(:request_fulfillment)
         |> SelectoUpdato.target(%{id: order_id})
         |> SelectoUpdato.inputs(%{idempotency_key: request_id})
         |> SelectoUpdato.execute(action_opts) do
    fulfillment
  else
    {:error, reason} -> Selecto.rollback(tx, reason)
  end
end, [])
```

The host supplies `connection`, `tenant_id`, `actor`, `order_id`, `request_id`,
and the persistence callback. Here `actor` has a `tenant_id` and a list of
capability strings in `capabilities`. The resolver is consulted for both
actions, because both declare a capability. The same adapter runs both plans,
so `persist_effects` receives the approval plan and the fulfillment plan and
decides what each one records. Do not expose this function as an
unauthenticated mutation endpoint.

`Selecto.Context.one/2` returns one map or an error. That read gives the host a
useful eligibility result, but it is not a lock and it is not what protects the
write. Each action carries its own `from` state and preconditions in its
mutation predicate, so an order that stopped being `pending`, gained a balance,
or was put on fraud hold after the read is not approved.

If the host does keep a flat update for a field outside any state graph, put
its eligibility into the statement with `SelectoUpdato.enforce_query/2` and
`SelectoUpdato.expected_cardinality/2`, and authorize the caller in host code:
a flat write checks neither `writes.transitions` nor action capabilities.
`enforce_query/2` does not turn arbitrary SQL into write eligibility. Joins
used by filters, related-row `EXISTS`, aggregates, and other unsupported row
sources are refused; projection, ordering, and pagination do not define the
guarded write set. See
[query-enforced writes](updato/overview.md#query-enforced-writes) for the exact
boundary. Cross-row invariants may need constraints, locks, or an appropriate
isolation level supplied by the host and adapter.

## One connection, explicit failure, durable side effects

The host owns connection configuration and lifetime. `Selecto.transaction/3`
asks the selected database adapter to open a transaction and passes a scoped
engine into the callback. Reads, writes, and the action above use that engine
and therefore the same transaction connection. Do not reconfigure from the
original pool inside the callback or send `tx` to a Task: it belongs to the
callback process and lifetime.

A normal callback return value is opaque, including an `{:error, reason}`
tuple. Explicit `Selecto.rollback/2` aborts on host failures. Failed public
operations on the scoped engine also mark the transaction failed, even when
their errors are ignored. On success the example returns `{:ok, fulfillment}`
only after commit; transaction failures return `{:error, %Selecto.Error{}}`.
The code `:transaction_outcome_unknown` means that the connection was lost while
the transaction was being saved: the changes may be there. Look before you
repeat them.

A database rollback cannot retract a shipping API call, an emitted event, or a
job already enqueued elsewhere. Persist delivery intents with the business
change, then let host workers call external APIs, publish events, and dispatch
jobs after commit. Give each effect a durable idempotency identity, retry policy,
and reconciliation path. An action input called `idempotency_key` alone does
not implement deduplication. This is ordinary host orchestration without a
chain of synchronous webhooks; external delivery still has distributed-system
failure modes.

The adapter intentionally has no preview callback. Requests for preview refuse
until the host implements a non-mutating `dry_run_action/3`. Preview and execute
are separate authorization phases; a previous preview is not execution authority.
Capabilities are checked only for actions that declare them, so publish a
capability on every action requiring actor policy.

## In-process application versus independent MCP replicas

In-process callers can invoke ordinary application modules and pass host
callbacks directly. A separately deployed `selecto_mcp` replica cannot execute
an Elixir function merely because a Domain JSON document names a workflow.
Deploy the host `action_execution_adapter` and policy resolver with that
gateway, or route the approved operation to a host endpoint/callback with its
own authentication, idempotency, and transaction boundary.

An HTTP hop to the host does not share the gateway's database transaction.
Keep the whole database mutation and outbox insertion within one owning
service. Every replica must use compatible action code and Domain versions;
loading new Domain data does not install modules or external API credentials.

Domain JSON carries the portable constraints and action contract. Service-call
ordering, conditional branches, compensation, and retries stay in deployed
host code. See [the action guide](updato/developer_action_guide.md) and
[production guardrails](production_guardrails.md) for the surrounding boundaries.
