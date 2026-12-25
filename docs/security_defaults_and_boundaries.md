# Security Defaults, Trust Boundaries & Entrypoint Audit

This document states Selecto's exact security boundary, separates read-only adoption from opt-in governed writes, and records a **line-cited code audit** of `:mode` (`:permissive` vs `:strict`) and `tenant_required` defaults across `selecto` and its external-facing companion packages.

---

## 1. Read-only first: keep your ORM for normal OLTP CRUD

Selecto is **not** an ORM replacement.

- **Zero-friction entry point (read-only):** Keep Ecto, Drizzle, Kysely, `sqlc`, or hand-written SQL for normal OLTP CRUD and static application queries. Use Selecto for dynamic read surfaces where the query shape is part of the product — interactive Explorers (`selecto_views` / `<selecto-explorer>`), exports, reporting APIs, and governed `/mcp` agent tools.
- **Fail-closed writes by default:** A domain without an explicit `writes` section refuses **every** mutation with `:write_policy_missing` (`lib/selecto/domain/write_contract.ex:14,104`). There is no permissive write mode. Read-domain introspection (`Selecto.EctoAdapter.schema_to_domain/2` or `mix selecto.gen.domain`) never grants write permission.
- **Opt-in governed writes & actions (`SelectoUpdato`):** Only when you deliberately want UI row actions, bulk workflows, or approval-gated MCP mutations do you declare `writes` + `actions` + `capabilities` in an overlay, keeping host-specific side effects and workflows in your own application code (see [80% declarative queries, 20% host business logic](host_business_logic.md)).

---

## 2. Host-vs-untrusted security boundary

Selecto distinguishes two very different callers:

1. **Trusted in-process host code** (your Elixir application modules, background jobs, migrations, internal analytics scripts).
   - Core `Selecto.configure/3` defaults to `mode: :permissive` so trusted application code can use raw SQL fragments, ad-hoc joins, and dynamic CTEs when needed.
   - Code running inside the same BEAM node can already call `Postgrex` or `MyApp.Repo` directly; Selecto is a **query governance boundary**, not a BEAM process sandbox.
2. **Untrusted / external query boundaries** (browsers, LiveView Explorers, HTTP/SPA APIs, saved-query loaders, and AI agents over MCP).
   - Every external boundary **MUST** operate fail-closed:
     - `mode: :strict` (rejects query-authored `:raw_sql`, `:raw_sql_filter`, `:custom_sql`, ad-hoc joins, join overrides, and direct CTE/LATERAL/VALUES/UNNEST sources; requires domain validation; optionally `domain_sql: :forbid`).
     - Mandatory authenticated tenant scope (`Selecto.with_tenant/2` + `tenant_required: true` on multi-tenant domains, or `Selecto.Tenant.require_read_boundary/2`).
     - Least-privilege database roles (read-only role for read surfaces) and PostgreSQL RLS underneath where supported, as defense-in-depth.

---

## 3. Code audit: `:mode` and `tenant_required` across `selecto/lib/`

Audited directly against `selecto` source (`0.6.x`):

| Module / Entrypoint | Exact location | Default `:mode` | `tenant_required` / tenant enforcement | Verdict |
| --- | --- | --- | --- | --- |
| `Selecto.Policy` | `lib/selecto/policy.ex:44,57,70-71` | `:permissive` (`domain_sql: :declared`) | N/A (policy struct) | **Expected** — low-level policy default for trusted host callers; strict rejects `validate: false` (`:57-63`). |
| `Selecto.configure/3`, `configure!/3` | `lib/selecto.ex:211-250`, `lib/selecto/configuration.ex:76,137` | `:permissive` | Enforced only when `tenant_required: true` (or context/opts sets `required: true`) | **Expected for trusted host**; callers at untrusted boundaries MUST pass `mode: :strict` and `with_tenant/2`. |
| `Selecto.configure_registered/3`, `configure_registered!/3` | `lib/selecto.ex:325-383` | **`:permissive`** (inherits `Policy.new!/3`) | Rejects `validate: false` (`:371-373`), validates contract, does not force tenant unless domain sets `tenant_required: true` | **Pre-1.0 gap** — designed specifically for HTTP/LiveView/API trust boundaries (`docs/engine_configuration.md:64`), yet still defaults to `:permissive` if caller omits `mode: :strict`. |
| `Selecto.EctoAdapter.configure/3` | `lib/selecto/ecto_adapter.ex:74-83` | `:permissive` (forwards `:mode` if passed) | Not inferred; `schema_to_domain/2` (`:100-135`) does not set `tenant_field` or `tenant_required` | **Expected** — Ecto schemas do not declare tenant metadata; host overlays must add `tenant_field` + `tenant_required: true`. |
| `Selecto.Context` (`all/2`, `one/2`, `take_attrs/2`, `write_one/2`) | `lib/selecto/context.ex:43-70,88-105` | Inherits caller's `%Selecto{}` | Explicitly does not infer authorization/tenant scope (`:13-15`) | **Expected** — thin formatting/allowlist helper over caller's configured engine. |
| `Selecto.Tenant.tenant_required?/2` | `lib/selecto/tenant.ex:345-366` | N/A | Defaults to `false` unless `opts[:require_tenant]`, context `:required`, domain `:tenant_required`/`:require_tenant`, or `tenant_mode` requires it | **Important nuance** — declaring `source.tenant_field` alone does **not** trigger `tenant_required?/2` on direct `Selecto.execute/1`; set `tenant_required: true` explicitly on every multi-tenant domain! |
| `Selecto.Tenant.tenant_boundary/2` & `require_read_boundary/2` | `lib/selecto/tenant.ex:864-913` | N/A | **Fail-closed:** whenever `source.tenant_field` is declared, requires a bound trusted tenant or host tenant conjunct (`:missing_tenant_scope` otherwise), even if `tenant_required` was omitted | **Strong** — enforces tenant presence on every public surface that calls it. |
| `Selecto.CannedPage.Planner.build/3` | `lib/selecto/canned_page/planner.ex:6-15` | Does not check `Policy.strict?/1` | **Fail-closed:** calls `Selecto.Tenant.require_read_boundary/2` (`:13-14`) | **Good (tenant); minor gap (strict)** — browser input only fills promoted controls, never raw SQL, but asserting `strict?` closes defense-in-depth. |
| `Selecto.CoDomain.plan/5` & `lookup/5` | `lib/selecto/co_domain.ex:34-39,100-103` | Does not check `Policy.strict?/1` | **Fail-closed:** calls `Selecto.Tenant.require_read_boundary/2` (`:36,102`) | **Good (tenant); minor gap (strict)** — enforces tenant scope before lookup planning. |
| `Selecto.Domain.WriteContract` | `lib/selecto/domain/write_contract.ex:14,104` | **No permissive mode** | Requires explicit `writes.operations` & `writes.fields` | **Fail-closed** — refuses all mutations with `:write_policy_missing` by default. |
| `SelectoUpdato.Tenant.tenant_required?/2` & `SelectoUpdato.PortableCommand` | `lib/selecto_updato/tenant.ex:132-152,321-345`; `lib/selecto_updato/portable_command.ex:2488-2498` | N/A | `tenant_required?/2` defaults to `false` unless `writes.scope.tenant.required`, context `:required`, or domain `tenant_required: true` is set, while `PortableCommand` requires a trusted tenant whenever `writes.scope.tenant` is declared (even without `required: true`, `:missing_tenant_scope`) | **Host must declare `tenant_required: true`** or `writes.scope.tenant` on every multi-tenant write domain. |

---

## 4. External / untrusted companion surfaces audit

For a complete end-to-end boundary view, we also audited the companion packages that expose Selecto to browsers, HTTP clients, and AI agents:

| Companion surface | Exact location | Strict mode enforced? | Tenant boundary enforced? | Status |
| --- | --- | --- | --- | --- |
| **`selecto_mcp`** (Gateway, Explorer, Integrated, Updato preview/exec) | `selecto_mcp/lib/selecto_mcp/gateway/selecto.ex:801,836`; `explorer.ex:88,134`; `integrated.ex:196,231-234`; `publication.ex:92-114`; `mutation_previewer/updato_postgresql.ex:147`; `mutation_execution_adapter/updato_postgresql.ex:217` | **Yes — forced `mode: :strict`** (and integrated mode rejects permissive host engines with `:invalid_contract`) | **Yes — fail-closed** (publication refuses domains that omit explicit `tenant_required: true/false`; `with_tenant/2` + `apply_tenant_scope/1` enforced) | **Fail-closed exemplar** |
| **`selecto_spa_api`** (`SelectoSpaApi.SelectoExecutor`) | `selecto_spa_api/lib/selecto_spa_api/selecto_executor.ex:77,368-387` | **Not asserted** on host-supplied `%Selecto{}` (SPA protocol itself only accepts structured JSON intents, not raw SQL) | **Yes — fail-closed** via `Selecto.Tenant.require_read_boundary/1` (`:373-380`) | **Pre-1.0 hardening item:** assert `Selecto.Policy.strict?/1` (or opt-out flag for tests) |
| **`selecto_views`** (`SelectoViews.Explorer` / `SelectoViews.Config.new!/2`) | `selecto_views/lib/selecto_views/explorer.ex:49-56`; `config.ex:84-113` | **Not asserted** on host-supplied `%Selecto{}` | **Not asserted** (`Config.new!/2` does not call `Selecto.Tenant.require_read_boundary/2`) | **High-priority pre-1.0 fix** — hosts today MUST pass `mode: :strict` + `Selecto.with_tenant/2` (and set `tenant_required: true` on the domain) |
| **`@selecto/cloudflare`** (`createSelectoWorkerGateway`) | `selecto-cloudflare/src/worker/gateway.ts:144-162` | **Yes** — `@selecto/typescript` `Domain.parse(doc, strict = true)` (`selecto-typescript/src/domain.ts:989`) has no raw-SQL escape hatch in SPA/MCP handlers | Binds `tenantId` when `tenantField && ctx.tenantId !== undefined` (`:158-160`); relies on domain `tenant_required: true` if `ctx.tenantId` is omitted | **Pre-1.0 hardening item:** fail closed with 403/400 in `buildTenantScopedEngine` whenever `tenantField` is declared and `ctx.tenantId === undefined` |

---

## 5. Pre-1.0 security defaults checklist

Before tagging `1.0`, close every remaining fail-open edge at untrusted boundaries while preserving ergonomics for trusted in-process Elixir callers:

- [ ] **`selecto` — `Selecto.configure_registered/3`:** Default `mode` to `:strict` (allowing explicit `mode: :permissive` only when a trusted caller opts out), since named domain registries are explicitly documented as HTTP/LiveView/API trust boundaries (`lib/selecto.ex:370-383`).
- [ ] **`selecto` — `Selecto.Domain` / `Selecto.Tenant`:** Emit a validation warning (or require explicit `tenant_required: true | false` in Schema v2 / strict mode) whenever `source.tenant_field` is declared without `tenant_required`, matching `selecto_mcp`'s publication rule so an author cannot accidentally declare `tenant_field` and still execute an unscoped direct read.
- [ ] **`selecto` — `Selecto.CannedPage.Planner` & `Selecto.CoDomain`:** Require `Selecto.Policy.strict?/1` (or provide a strict-by-default check) alongside `Selecto.Tenant.require_read_boundary/2`.
- [ ] **`selecto_views` — `SelectoViews.Config.new!/2`:** Call `Selecto.Tenant.require_read_boundary/2` on the supplied `%Selecto{}` and refuse permissive engines by default (`allow_permissive: false` default) so mounting `<.live_component module={SelectoViews.Explorer} ... />` fails closed even if a LiveView forgot `mode: :strict` or `Selecto.with_tenant/2`.
- [ ] **`selecto_spa_api` — `SelectoSpaApi.SelectoExecutor`:** Assert `Selecto.Policy.strict?/1` alongside its existing `require_read_boundary/1` check.
- [ ] **`@selecto/cloudflare` — `buildTenantScopedEngine`:** Reject requests with missing `ctx.tenantId` whenever the target domain declares `source.tenant_field` (even if `tenant_required` was omitted from the JSON).

Until those pre-1.0 items land, follow this exact checklist at every host boundary:

```elixir
# 1. Declare BOTH source.tenant_field AND tenant_required: true on multi-tenant domains.
# 2. Configure with mode: :strict (and domain_sql: :forbid if zero domain SQL is required).
# 3. Bind authenticated tenant identity from server-side auth before passing to any surface.
engine =
  MyApp.Domains.Orders.domain()
  |> Selecto.configure!(MyApp.Repo,
    adapter: SelectoDBPostgreSQL.Adapter,
    mode: :strict
  )
  |> Selecto.with_tenant(authenticated_tenant_id)
```

See also [strict mode](strict_mode.md), [tenant scope](tenant_scope.md), [database row-policy context](db_context.md), and [production guardrails](production_guardrails.md).
