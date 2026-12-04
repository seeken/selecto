# Multi-Tenant Usage Patterns for SelectoUpdato

Tenant identity comes from trusted host context. A client field alone is never
write authority. All examples require a configured Selecto engine and a domain
with an explicit `writes` contract.

## Shared tables

Declare `source.tenant_field` and `writes.scope.tenant.field`. Bind the verified
identity with `Selecto.with_tenant(engine, tenant_id)`; governed writes intersect
that identity with their own filters. Include the tenant field in unique keys
and conflict targets where the shared-table model requires it.

```elixir
engine
|> Selecto.with_tenant(tenant_id)
|> Selecto.write()
|> SelectoUpdato.filters([{"id", id}])
|> SelectoUpdato.update(attrs)
|> SelectoUpdato.execute()
```

## Schemas per tenant

PostgreSQL reads accept an attached structured context:

```elixir
engine
|> Selecto.with_tenant(%{prefix: "tenant_a", tenant_mode: :schema, required: true})
|> Selecto.select(["id"])
|> Selecto.execute()
```

The prefix must match `[A-Za-z_][A-Za-z0-9_]*`. Physical roots, associations,
query members and nested reads use separately quoted schema and relation names;
local CTE/VALUES names stay local. There is no session search-path change or
fallback to public for a missing schema. A different execution `prefix:` or a
conflicting declared relation schema refuses `tenant_prefix_mismatch`.
Execution-only prefixes require an attached context. Unsupported adapters,
retargets and host SQL fragments refuse with structured errors.

As in Perl, an attached read prefix **refuses portable writes** with
`unsupported_feature`, even if other write authority is present. This covers
insert, update, upsert, delete, Multi, prepared and nested writes and DirectWrite.
Prefix-routed query enforcement refuses `query_source_mismatch`. Prefix alone
never authorizes a write. An explicit `prefix:` on a write or raw adapter SQL
**refuses**; it does not select a write schema. An operation's engine and its
explicit target are both checked, and different attached read contexts refuse
`tenant_context_mismatch`. **Upgrade note:** this includes an operation built
from an untenanted engine and executed or previewed against a row-tenant target.
Attach the tenant before calling `Selecto.write/1`, or use an engine-independent
`SelectoUpdato.new(domain)` operation with the trusted target. Matching attached
row-tenant contexts continue to work.

Only routing positions count: attached engine/target contexts, execution
`prefix:`, and a `prefix` key inside `with_tenant`, `opts[:tenant]` or
`context[:tenant]`. Top-level `context.prefix` is host metadata. A write tenant
map containing a prefix builds normally, then execute/preview return a structured
`unsupported_feature` error. This deliberately differs from Perl, which ignores
prefix keys inside write tenant maps. Perl refuses **any** attached read context
on writes. Elixir continues to accept an attached row `tenant_id` context through
its existing governed row-tenant scope checks; this round does not change that
row-tenant behavior.

Declared table functions used as data sources must have a SQL name qualified
with exactly the attached prefix; bare or differently qualified names refuse
`unsupported_feature`. A matching schema is quoted as an identifier, preserving
mixed-case schemas just as physical table names do. Declared scalar
functions keep their declared names, qualified or unqualified: they are
computations. The host owns what a scalar function body reads.

For schema-scoped writes, configure a separate trusted domain with explicit
`source_schema` declarations and its own `writes` policy, without a read-prefix
context. Declare child relation schemas consistently for graph writes. Keep
ordinary row scope requirements when the domain declares them.

## Dedicated databases and verification

Resolve the trusted connection before configuring the engine. Use that engine
through the transaction and its reads/writes. A prefix still means schema routing;
it is never silently ignored because the database is dedicated.

The PostgreSQL integration suite uses colliding synthetic tables in public and
two tenant schemas. Read assertions identify tenant rows. Every refused write
checks all schemas remain unchanged. The shared `engine_api_tenant_prefix`
profile covers decisive read shapes and Perl-compatible update/delete refusals.
