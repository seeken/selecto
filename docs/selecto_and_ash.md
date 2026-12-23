# Selecto and Ash (`selecto_ash`)

Ash is an Elixir application framework built around resources, actions, policies,
and data layers. Selecto is a portable database context described by runtime
data. The overlap is real: both can describe fields, relationships, capabilities,
and actions. The distinction is what an application needs to publish and change
at runtime.

| Concern | Ash | Selecto |
| --- | --- | --- |
| Primary authoring model | Compiled Elixir resources and Spark DSL extensions | Generated Domain plus overlays, published as runtime data |
| Application behavior | Resource actions, validations, policies, and application integrations | Host functions plus optional governed writes and named actions |
| Query surface | Application/resource operations | Runtime column selection, filters, joins, grouping, and reporting within a Domain |
| Distribution | Elixir application and its dependencies | A versioned Domain artifact consumed by supported runtimes and surfaces |
| Authorization | Ash policies enforced through Ash execution | Trusted host policy, tenant binding, and surface-specific capabilities |

This is a choice of boundary, not a ranking of framework quality. If Ash already
models the application's operations well, keep those resources and actions.
Ash's [policy guide](https://ash.hexdocs.pm/policies.html) describes its actor,
action, row-filtering, and field-policy model.

## One inspectable runtime artifact

The published Domain can be a single self-contained JSON artifact containing
the supported query/write/action contract. A reviewer or LLM inspecting that
artifact can see the published fields, relationship paths, descriptions, and
constraints without tracing the application's multi-file Spark macro and
extension chain. Ash also provides introspection; the point is the portable
artifact boundary, not an absence of introspection in Ash.

Use generated authoring inputs rather than maintaining a large JSON map by
hand. `mix selecto.gen.domain` and `Selecto.EctoAdapter.schema_to_domain/2`
derive a base; overlays hold deliberate application policy. With `selecto_ash`,
Ash resources can be that authoring source instead.

Schema-2 Domain documents have a computed canonical fingerprint. Legacy schema-1
domains may carry a producer-supplied fingerprint; core does not compute one for
them. Pin the published version and fingerprint when selecting a contract.
Neither a fingerprint nor a single file embeds database contents, executable
host callbacks, secrets, or authorization decisions. An agent receives the
approved consumer projection, not automatically the full internal artifact.
See [domain checking](domain_check.md) and the
[Domain specification](domain_schema_v1.md).

## Per-tenant changes are data

A trusted host can select a tenant-specific overlay at runtime, merge it with
a base Domain, validate the result, and configure a tenant-bound engine. For
example, some tenants might have extra reporting fields or a different approved
query library without compiling a new Elixir resource module for each tenant.

The host must authorize overlay selection and include the effective Domain
identity and tenant in caches. Overlay data is privileged configuration; letting
a request add a join, remove a redaction, or enable a write is a policy change.
Always bind authenticated tenant scope independently. A tenant-specific Domain
name is not proof of tenant membership.

This runtime flexibility trades compile-time checks for publication validation,
compatibility checks, and runtime refusals. It is useful when query shape is part
of the product. Static application queries can remain ordinary Ash, Ecto, or SQL.

## Portability has a defined boundary

Domain JSON is a portable intermediate representation. Supported language
runtimes can consume the same contract, and explicit SQL adapters choose the
database. Field identity, constraints, and query intent can travel without an
Elixir VM or Ash resource modules at the consumer.

Feature support still varies by runtime and database. PostgreSQL extensions,
arbitrary Elixir calculations, and host workflows do not become portable merely
by exporting metadata. Publish only the features the selected runtime/adapter
implements. A Domain export is not an export of the whole Ash application.

## Keep Ash policy when adding Selecto

`selecto_ash` derives Domains from Ash resources and offers policy-aware reads.
Its provider interface is documented in core's
[configuration guide](engine_configuration.md#configuration-providers).
The integration's [provider guide](https://github.com/seeken/selecto_ash/blob/main/PROVIDER_GUIDE.md)
defines its reporting and execution limits.

The critical distinction is execution: converting a resource to a Domain and
running raw SQL through an ordinary adapter does not automatically apply Ash
policies. Use the policy-aware integration path with the correct actor, tenant,
read action, and arguments. Do not substitute an unfiltered SQL read when the
integration refuses a feature.

`SelectoAsh.CapabilityResolver` bridges explicit resource/action mappings to
`Ash.can/3`. Ash resources and policies remain the authority. An indeterminate
check can be presented as conditional during preview; it is not unconditional
permission to execute. This bridge implements `Selecto.Capabilities.Resolver`;
it is not automatically interchangeable with the
`c:SelectoUpdato.CapabilityResolver.decide/3` action callback. A host connecting
those boundaries must map and enforce the action policy deliberately.

The integration can use already-authorized Ash records as an isolated SQLite
reporting snapshot for grouping, pivots, windows, and CTE reports. That provides
a way to preserve Ash read policies while adding exploratory SQL shapes, with
the cost and freshness limits of materializing a snapshot. It is not unrestricted
warehouse pushdown. The current companion documentation requires matching local
Selecto/SelectoAsh checkouts for the provider interface; its published dependency
range still excludes Selecto 0.6.0. Verify compatible releases before installing.

## Explorers, reporting, and MCP

Selecto is useful beside Ash when users need an operational Explorer, complex
ad-hoc SQL/OLAP reports, or MCP tools whose query shapes are chosen at runtime.
Keep Ash as the system of record for application actions and policy. Expose
only the supported reporting/query contract through Selecto, then opt into
specific write actions where the host has an execution boundary.

Agents submit structured intent against approved fields and operations. Strict
mode, authenticated tenant binding, redactions, row/byte/time budgets, and
fresh capability decisions limit that intent. Those controls do not sandbox
code running inside the same BEAM or replace Ash authorization and database
roles. See [production guardrails](production_guardrails.md).

If the application only needs its existing Ash actions and fixed read shapes,
another runtime contract may add unnecessary maintenance. If the query surface
must be runtime data shared by an Explorer, an API, and agents across language
boundaries, Selecto supplies that additional layer without requiring the host
to abandon Ash.
