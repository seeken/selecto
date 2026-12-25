# Production Query Guardrails, Trust Boundaries & Schema Evolution

A Domain constrains what a query surface can ask for. The host still owns
authentication, tenant selection, database credentials, resource budgets, and
deployment policy. Put those decisions at the boundary where a request becomes
a configured query, not in browser parameters or agent-supplied metadata.

## Start with generated authoring inputs

Use `mix selecto.gen.domain` from `selecto_mix` to derive a starting Domain from
Ecto schemas or a database catalog, then keep customizations in overlays. For
example, in a host application that owns `MyApp.Sales.Order`:

```sh
mix selecto.gen.domain MyApp.Sales.Order
```

The direct Elixir equivalent starts from the real schema module:

```elixir
base =
  MyApp.Sales.Order
  |> Selecto.EctoAdapter.schema_to_domain(joins: [])
  |> put_in([:source, :tenant_field], :tenant_id)

domain =
  Selecto.Config.Overlay.merge(base, %{
    tenant_required: true,
    redact_fields: [:internal_cost]
  })
```

This assumes those stored columns exist. Review the generated result and the
fully merged policy. Raw Elixir maps and JSON are the **compiled portable IR**
of the database context, not a requirement to hand-author a catalog. You can
also author overlays with `Selecto.Config.OverlayDSL`; see
[Domain DSL evaluation](https://github.com/seeken/selecto/blob/main/docs/domain_dsl_evaluation.md) for trade-offs and the
`Selecto.Domain.DSL` design evaluation. JSON loading validates portable data;
it does not execute application modules or install database extensions.

## Trusted host code and untrusted query intent

Core `Selecto.configure/3` defaults to `mode: :permissive`. That default supports
trusted application-authored queries, including raw SQL escape hatches and
ad-hoc joins. It makes existing host code flexible, but it is not a safe default
for arbitrary UI, API, saved-query, or MCP input.

At those entrypoints, require strict mode and authenticated tenant binding:

```elixir
engine =
  domain
  |> Selecto.configure!(connection,
    adapter: SelectoDBPostgreSQL.Adapter,
    mode: :strict
  )
  |> Selecto.with_tenant(authenticated_tenant_id)
```

Treat that as a host integration requirement, not a claim that every companion
or direct engine call changes the core default. `tenant_required: true` makes
missing scope a refusal. Obtain the scalar tenant ID from authenticated server
state and verify membership before configuration. Never let a request select
its own tenant just by supplying a filter. Genuinely shared, tenantless reference
data needs a separately reviewed entrypoint.

Strict mode rejects query-authored raw SQL and undeclared structural changes;
advanced sources must use approved named Domain query members. It still allows
trusted SQL declared in the Domain by default. Add `domain_sql: :forbid` when
the deployment must also prohibit declared SQL. Same-process application code
can call a driver directly: this is a query boundary, not a BEAM sandbox.
See [security defaults & trust boundaries](https://github.com/seeken/selecto/blob/main/docs/security_defaults_and_boundaries.md)
(including the line-cited `:mode` / `tenant_required` audit across core and
companion entrypoints), [strict mode](strict_mode.md), and
[tenant scope](tenant_scope.md).

## Scope and visibility

- **`required_filters`:** Put mandatory host/Domain predicates in required
  scope, not in replaceable user filters. `Selecto.with_tenant/2` binds the
  tenant and carries its obligation into reads, writes, and actions. Required
  filters survive ordinary caller filter replacement. They do not authenticate
  the actor or establish database privileges.
- **Tenant indexes and joins:** On large shared tables, evaluate indexes with
  the tenant key leading the frequently used equality/range/order keys, such
  as `(tenant_id, created_at, id)`. Include tenant correlation on relationships
  and use tenant-aware uniqueness/foreign keys where appropriate. SQL predicate
  text order does not force PostgreSQL's access path; check real plans and data
  distribution before choosing index order.
- **`redact_fields`:** Exclude internal columns from the public query contract
  and projection. A name may be an atom or a string; one that no field declares
  fails the configuration. The domain's own list takes the path of a joined field
  (`"buyer.email"`) and withholds that path only; to withhold a column wherever its
  relation is joined, list it in the relation's `redact_fields`. Apply redactions to the effective Domain before giving it
  to a surface; avoid publishing sensitive descriptions, saved queries, or
  unredacted raw artifacts alongside it. Redaction does not remove data from
  the database or prevent trusted host code from accessing it.
- **Write/action policy:** Publish only explicitly enabled mutations and named
  actions. Resolve actor capabilities freshly for execution, not only preview.
  Keep read-only entrypoints read-only when writes are unnecessary.

## Bound the work and the response

| Control | Where to enforce it | What it does not bound |
| --- | --- | --- |
| `max_limit` | Server-owned `selecto_views` options and API/MCP intent parsing | Rows scanned before LIMIT, aggregate input, or nested collection size |
| `max_export_rows` | Explorer export configuration, with an export authorizer | Bytes per row or the cost of computing the export |
| Query complexity | Core execution, where `analyze_complexity` is on by default; host policy for allowed shapes | The optimizer's actual cost, locks, skew, or table size |
| Response byte budget | MCP/surface serialization and bounded result consumption | A strict ceiling on database wire traffic or driver buffers |
| Time budget | Database statement timeout, driver deadline, and request deadline | Automatic cancellation by every adapter just because the caller timed out |
| Request/concurrency budget | Host/gateway rate limits, bounded pools, and admission control | Cost of a single permitted query |

`max_limit` and `max_export_rows` are surface controls, not universal
`Selecto.configure/3` options. Configure them on the component/endpoint that
parses query intent, and reject attempts to raise them through request data.
Give export jobs separate concurrency and time limits. A one-row JSON aggregate
can exceed a byte budget even with a tiny root limit.

Core's `analyze_complexity` is an execution option, not a function of
`Selecto`. It is enabled by default: execution skips the
check only when the caller passes `analyze_complexity: false`. Do not pass
that at untrusted boundaries, and do not let request data set it:

```elixir
Selecto.Performance.ComplexityAnalyzer.analyze(query, max_joins: 5)
Selecto.explain(query, analyze: false)
Selecto.execute(query, timeout: 5_000)
```

A query that passed `Selecto.Tenant.require_read_boundary/2` can have a limit of its own:
`Selecto.configure!(domain, connection, public_read_timeout: 5_000)`. On MySQL and MariaDB that
is the default, `0` switches it off, and running out of time is `:query_timeout`.

These limits also end the wait for a server that does not answer, whose connection can be gone
without an error. The pool then closes that connection and makes another one. On PostgreSQL
`Selecto.execute/2` waits five seconds longer than its `timeout:`, which is 30 seconds by default,
and returns `:timeout_error`. On MySQL and MariaDB it waits one second longer than its `timeout:`
and returns the same error. Without a `timeout:` it returns `:connection_error` after 16 seconds
there, under the driver's own 15 seconds.

On these three databases a `timeout:` limits the whole call, also the statement that first asks for
the columns of a table, and also a write: `SelectoUpdato.execute(operation, selecto, timeout: 5_000)`
or `SelectoUpdato.new(selecto, timeout: 5_000)`. On PostgreSQL the limit of the transaction counts
for a write in a transaction that the caller opened.

The first call returns heuristic analysis or a complexity refusal; it does not
install that particular `max_joins` policy on later calls. Enforce the host's
chosen analysis result before dispatch or configure the core analyzer policy.
The normal execution check can warn or block complex shapes. It is not a
cost-based optimizer and does not prove that an accepted query is cheap.

`Selecto.explain/2` gives an actual database plan through the selected adapter.
Review representative tenants and production-like distributions for scans,
join estimates, sorts, and spills. `analyze: true` runs the query; use it only
where execution is appropriate. Keep plans and bound parameter values out of
public responses and sensitive logs. PostgreSQL planning itself can evaluate
expressions, so even a plain EXPLAIN belongs behind the database read boundary.

`selecto_mcp` supplies bounded reads and transport budgets. Its PostgreSQL lane
uses a read-only, statement-timeout transaction and measures public JSON-safe
rows before retaining them. That bounds retained gateway output; Postgrex can
already have decoded a batch before a byte refusal. An integrated callback or
different adapter must provide its own supported read/deadline boundary.
`selecto_views` supplies row/export controls; the host must also provide byte,
time, and concurrency limits rather than assuming all MCP controls apply to a
LiveView automatically.

## Pair application scope with database scope

Use least-privilege PostgreSQL roles and RLS as defense-in-depth. Keep explorer
credentials read-only, grant mutation roles only the operations they need, and
avoid roles that bypass RLS. Set authenticated database context transactionally
when policies depend on it; never leak session state between pooled requests.
The [database-context guide](db_context.md) describes the explicit context
boundary and refusals when an adapter cannot enforce it.

RLS protects row access at the database. Selecto also constrains the query
surface, public fields, shapes, and actions before execution. Neither replaces
indexes, timeout configuration, catalog review, or host authentication. Test
both tenant isolation and refusal behavior using the actual runtime database
role, including joins and exports. Review aggregation grain separately; see
[fan-out and workload tiering](workload_tiering_duckdb.md).

## Expand/contract Domain versions without an application redeploy

An already deployed host can load a new supported Domain document as data:

```elixir
{:ok, v1} = Selecto.Domain.load_json(File.read!("domains/orders-v1.json"))
{:ok, v2} = Selecto.Domain.load_json(File.read!("domains/orders-v2.json"))
```

These are application contract versions, not Domain format `schema_version`
values. Both files may use schema 2. Schema-2 fingerprints are computed from
canonical Domain data; legacy schema-1 identity may be producer-supplied. Pin
an immutable publication/version and fingerprint, not a mutable filename alone.

1. **Expand storage first.** Add the column/table/index or compatibility view,
   migrate/backfill it, and retain everything v1 still references.
2. **Publish v2 separately.** Validate the JSON, review its effective fields and
   policy, compare it with the migrated catalog, and register an immutable v2
   alongside v1. Loading valid JSON alone does not check the live catalog.
3. **Resolve per integration.** Keep older clients and saved queries pinned to
   v1; opt new clients into v2. Bind caches, consumer artifacts, and capability
   metadata to the effective version, fingerprint, and tenant.
4. **Observe and contract.** Migrate remaining consumers, retire v1 explicitly,
   then remove obsolete storage. A removed column breaks a pinned v1 just as
   readily as any other SQL client.

This is zero-redeploy evolution only for data changes the running runtime,
adapter, registry, and surfaces already understand. New executable callbacks,
unsupported format features, database migrations, credentials, and extension
installation need their own deployment. A long-lived engine does not reload
itself when a JSON file changes; the host must resolve/configure the new version
deliberately. The policy for who may publish or select v2 remains host-owned.

## Catalog drift belongs in migration CI

Keep two checks separate. Offline `Selecto.Domain.check/2` and
`Selecto.Domain.load_json/1` validate the document and references within it.
They do not contact PostgreSQL. A catalog-drift check must connect to the
migrated database and compare every still-published Domain's expectations.

On migration PRs, have CI create a disposable PostgreSQL instance, apply the
migrations and required extensions, then compare v1 and v2 against
`information_schema`/`pg_catalog`: relations, physical column mappings, type
compatibility, keys and association uniqueness, declared functions, and named
constraints. Include required indexes and RLS/role configuration in the
operational checks. Run representative parameterized queries under the actual
restricted role. Keep the catalog comparison small and fail on missing or
incompatible declarations; review additive drift rather than assuming it is a
breaking change.

The existing helper fetches a PostgreSQL column catalog in one query:

```elixir
{:ok, catalog} =
  Selecto.Domain.CatalogDrift.fetch_postgres_catalog(connection, schema: "public")

Selecto.Domain.CatalogDrift.check(v1, catalog)
Selecto.Domain.CatalogDrift.check(v2, catalog)
```

The helper reads `pg_catalog`, so tables, partitioned tables, views,
materialized views, and foreign tables in that schema are all in the catalog.
It checks tables, stored columns, and type families only. Computed columns are
skipped. A relation that declares `source_schema` matches a `"schema.table"`
key before the bare table name, so merge per-schema catalogs under qualified
keys when a Domain spans schemas. A `bigint` declaration requires 64-bit
storage, and a type the checker cannot classify is reported as incompatible.

Each check returns `{:ok, report}` or `{:error, report}`. CI must fail when any
still-published version returns drift. To reuse a captured catalog in another
job, serialize that table-to-column/type map as JSON and run:

```sh
mix selecto.domain.drift --domain domains/orders-v1.json --catalog catalog.json --json
mix selecto.domain.drift --domain domains/orders-v2.json --catalog catalog.json --json
```

The task fails with a nonzero exit status on drift or invalid input. It uses the
supplied snapshot and does not connect to the database. Refresh that snapshot
from the migrated schema in the same CI run; a checked-in stale snapshot defeats
the check.

This helper checks declared table/column existence and storage-type families,
allowing extra catalog columns and tables. It does not check constraints,
precision, nullability, indexes, RLS, function signatures, or all semantic type
conversions. It also does not resolve arbitrary computed expressions or field
remappings into physical columns. Add host checks for those declarations and
the separate obligations above. The built-in
fetcher scopes to one schema; multi-schema Domains need an explicitly matched
catalog representation and host collection strategy.

Generation from today's catalog does not prove that yesterday's pinned contract
still works. Preserve published artifacts and exercise them against the migrated
schema. For static backend callers in TypeScript, Go, JVM, and .NET that want
compile-time typo protection over the same Domain JSON, wire
[typed field constants & DTO generation](typed_field_constants.md) into the
same CI job. See [offline Domain checks](domain_check.md) and
[function verification](function_verification.md) for the other pieces.
