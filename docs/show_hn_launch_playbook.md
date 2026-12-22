# Show HN Launch Playbook (Draft for Review)

This playbook prepares a focused, honest Show HN launch centered on **one concrete flagship** (`@selecto/cloudflare`) and ready-to-paste technical answers for predictable HN objections.

> **Positioning guardrail:** Keep the launch mental model strictly **`Domain -> Explorer + 1-RT SQL + MCP`**. Do **not** introduce unrelated security/auth subsystems, extra repos, or hype language. Lead with a concrete problem every multi-tenant Cloudflare/SQL developer recognizes immediately.

---

## 1. Show HN Title Options

Pick one (short, concrete, zero marketing fluff):

1. **Recommended:**
   `Show HN: Selecto for Cloudflare – One schema contract -> Explorer UI, 1-RT tenant SQL, and /mcp`
2. **Problem-first alternative:**
   `Show HN: Governed multi-tenant queries, Explorer UI, and /mcp for Cloudflare D1 and DO SQLite`
3. **Minimal alternative:**
   `Show HN: @selecto/cloudflare – Domain contract -> <selecto-explorer>, 1-RT SQL, and /mcp for D1/DO/Hyperdrive`

**Submission URL:** `https://github.com/seeken/selecto-cloudflare` (with the live WASM + D1/DO demo link right at the top of the README: `https://selecto-cloudflare-live-demo.seeken.workers.dev`).

---

## 2. Top Comment (Post Immediately After Submitting)

```text
Hi HN — I built Selecto, and I'm sharing `@selecto/cloudflare` (0.6.0 beta, MIT) today as the fastest way to try the model in a browser or on Workers.

Live demo (runs locally in SQLite WASM by default at 0ms, with a toggle to real Cloudflare D1 and per-tenant Durable Object SQLite):
https://selecto-cloudflare-live-demo.seeken.workers.dev

Why I built this:

If you build multi-tenant SaaS or internal tools on Cloudflare Workers, two things get painful fast:

1. D1 and Durable Objects SQLite have no native SQL Row-Level Security (RLS) or database roles. Every table screen, CSV export, API route, and AI tool has to remember the exact same `WHERE tenant_id = ?`, composite tenant join guards, and redacted-column exclusions. One forgotten predicate in a new route leaks cross-tenant rows or internal columns.
2. Hyperdrive pools Postgres in transaction/statement mode, where wrapping every read in `BEGIN; SET LOCAL ...; SELECT; COMMIT;` adds extra round trips. Selecto compiles stateless, 1-RT parameterized SQL with tenant predicates and join guards baked directly into the statement.

How it works (`Domain -> Explorer + 1-RT SQL + MCP`):

You declare a JSON Domain contract (root table, allowed joins, published fields, `redact_fields`, and `tenant_field`). Your Worker authenticates the request however you already do (session cookie, JWT, Cloudflare Access), binds `tenantId` once, and one gateway serves three things from that exact same contract:

- Compiled 1-RT parameterized SQL over D1, Durable Objects SQLite, Hyperdrive Postgres, or SQLite WASM.
- `/api/selecto/*` + a drop-in `<selecto-explorer>` web component (column picker, filters, joins, aggregates, charts, CSV/JSON exports, saved views).
- A governed Remote MCP server (`POST /mcp`) for Claude Code / Cursor / Gemini / local models.

"Never give LLMs SQL":

The `/mcp` endpoint never gives an agent database credentials or a raw SQL tool. Agents call `list_domains`, `describe_domain` (where redacted columns like `internal_note`, `tax_id`, and `unit_cost_cents` do not exist in the catalog), `validate_query`, and `run_query` with structured JSON intents (columns, typed filter ops, sort, limit). The gateway enforces `maxRows`/response budgets and compiles parameterized SQL with mandatory `tenant_id = ?` and composite `s0.tenant_id = j_customer.tenant_id` join guards before SQLite/Postgres ever sees a statement.

In the live demo there's a "Try to Break It" panel where you can attempt to select redacted root or joined columns, filter for another tenant's `tenant_id`, pass SQL injection strings, or exceed `maxRows` — and inspect either the exact compiled SQL or the fail-closed refusal.

What this is NOT:

- Not an ORM replacement. Keep Drizzle, Kysely, Ecto, or `sqlc` for static OLTP CRUD. Selecto pays for itself when the query shape itself is part of the product (user-configured tables/exports/pivots, or UI + AI agents querying the same multi-tenant data without drifting).
- Not a replacement for DB-level defense-in-depth where available. On Postgres, keep least-privilege DB roles and RLS underneath; your app still owns auth and tenant identity.

Status: `0.6.0` beta, MIT licensed. Happy to answer questions on the SQL compiler, tenant join guards, or where this breaks down.
```

---

## 3. Prepared Responses to Predicted HN Objections

### A. "Why not just use Postgres RLS + SQL views?"

```text
Two reasons — one architectural, one specific to SQLite/edge:

1. On Cloudflare D1 and Durable Objects SQLite, native SQL RLS and DB roles don't exist at all. You have to enforce tenant isolation and column redaction in the query compilation layer, and doing it ad-hoc in every route/export/agent handler is where leaks happen.
2. Even on Postgres (where you *should* keep RLS and least-privilege roles underneath as defense-in-depth!), SQL views are static projections trapped in migrations. They don't prune unused joins when a user only picks two root columns, don't govern dynamic filters, aggregates, row/byte budgets, or choice lists, and on Hyperdrive/PgBouncer statement pooling you want stateless 1-RT parameterized queries rather than 4-RT `BEGIN; SET LOCAL ...; SELECT; COMMIT;` round trips on every read.

Selecto sits above the DB to govern the dynamic query, Explorer UI, and MCP surface from one contract — not to replace RLS where your database supports it.
```

### B. "Aren't you just reinventing an ORM / why would I replace Drizzle or Ecto?"

```text
Don't replace your ORM! Read-only dynamic queries are the zero-friction entry point.

Keep Drizzle, Kysely, `sqlc`, or Ecto for normal OLTP CRUD and fixed, compile-time queries. Selecto is for the part ORMs are awkward at: runtime column pickers, ad-hoc filters/joins, aggregates/pivots, CSV exports, and MCP tools where the caller chooses the query shape at runtime and you need every surface locked to the same tenant and redaction rules.

Writes and named actions are strictly opt-in (a domain without an explicit `writes` section refuses every mutation with `write_policy_missing` — there is no permissive write mode). You can use Selecto purely read-only alongside your existing ORM forever.
```

### C. "Bus factor, `0.6.0` beta, and why are there so many language repos on your GitHub?"

```text
Fair question — let me be completely upfront about that.

Selecto is `0.6.0` beta and currently solo-maintained. Because the Domain contract is plain JSON (with a shared JSON conformance test suite and 121-pattern SQL query atlas), I built ports across several languages to pressure-test whether the contract was genuinely portable rather than accidentally tied to Elixir idioms.

In practice, there are two clear tiers:

- **Tier-1 flagships (actively targeted for production adoption):**
  - TypeScript / Cloudflare (`@selecto/typescript` + `@selecto/cloudflare`)
  - Elixir / Phoenix (`selecto` + `selecto_views` + `selecto_mcp`)
- **Experimental / conformance ports (Go, JVM, .NET, Python, Rust, etc.):** Kept honest by the shared Domain JSON schema and conformance fixtures, not claiming equal ecosystem polish or hand-maintained parity on every UI widget.

The shared JSON contract + conformance harness is what makes the core engine maintainable by one person — the domain spec, SQL expectations, and security refusal cases are tested from one shared suite rather than re-invented per repo. Still, it is `0.6.0` beta and APIs are settling before `1.0`, so I'm explicit about that up front.
```

### D. "Never give LLMs SQL — what stops prompt injection from bypassing tenant scope or reading hidden columns?"

```text
Three concrete boundaries:

1. **No SQL tool exists.** The `/mcp` server exposes structured intents (`list_domains`, `describe_domain`, `run_query`, `validate_query`) — an agent can only submit field names, typed filter operators (`eq`, `neq`, `gt`, `gte`, `lt`, `lte`, `in`), sort directions, and a row limit. There is no raw SQL input.
2. **Redacted columns don't exist in the published contract.** Columns in `redact_fields` are stripped from `describe_domain` and rejected by the query planner before SQL is ever compiled — both on the root table (`internal_note`) and across joins (`product.unit_cost_cents`).
3. **Tenant scope is server-bound, never prompt-supplied.** `tenantId` comes from your Worker's auth (`resolveContext`), not from MCP tool arguments. Every compiled query injects `WHERE "s0"."tenant_id" = ?` AND composite join guards (`ON "s0"."customer_id" = "j_customer"."id" AND "s0"."tenant_id" = "j_customer"."tenant_id"`). If a prompt-injected agent adds a filter `tenant_id = 8` while authenticated as tenant 7, the compiled SQL is `WHERE tenant_id = 7 AND tenant_id = 8` (0 rows) — it can never widen scope.

Combined with `maxRows`, response byte ceilings, and read-only DB credentials, prompt injection can only read rows the authenticated caller was already authorized to see.
```

### E. "Hand-writing giant JSON/map schemas looks verbose, and string field names aren't type-safe"

```text
Agreed on both counts — raw JSON/maps are the **compiled portable IR**, not what you should hand-author in a real app:

- In Elixir, `mix selecto.gen.domain` or `Selecto.EctoAdapter.schema_to_domain/2` derives the base domain from your existing schemas/catalog, and you keep small overlays (`Selecto.Config.OverlayDSL`) for redactions, tenant scope, and display rules.
- For static backend callers in TypeScript, Go, Java/Kotlin, or C#, you can generate compile-time typed field constants and row DTOs straight from the validated Domain JSON in CI (omitting `redact_fields` from the generated types), while `<selecto-explorer>` and `/mcp` keep full runtime dynamism over the exact same JSON file.
- And in migration CI, `mix selecto.domain.drift` checks every published Domain JSON against the migrated database catalog so column renames fail CI instead of failing in production.
```

---

## 4. Pre-Launch GitHub & Live-Demo Checklist (For Chris)

Complete these checks **before** posting to HN:

### Visibility: Flip the 6 Private Repos Public

Verify these 6 repositories under `github.com/seeken` are set to **Public** before submitting (so links in READMEs and replies never 404):

- [ ] `seeken/selecto-cloudflare` *(Show HN submission target)*
- [ ] `seeken/selecto-typescript` *(core TS engine used by `@selecto/cloudflare`)*
- [ ] `seeken/selecto_views` *(Elixir Phoenix LiveView Explorer)*
- [ ] `seeken/selecto_mcp` *(Elixir MCP gateway)*
- [ ] `seeken/selecto_ash` *(Ash integration referenced in `selecto` README)*
- [ ] `seeken/selecto_spa_vue` *(Vue SPA companion)*

### GitHub Profile Hygiene

- [ ] Pin **only flagship repos** on `github.com/seeken` (`selecto-cloudflare`, `selecto-typescript`, `selecto`, `selecto_views`, `selecto_mcp`, `selecto-protocol` — avoid pinning experimental ports so visitors immediately see the Tier-1 focus).
- [ ] Verify the live demo URL (`https://selecto-cloudflare-live-demo.seeken.workers.dev`) loads cleanly in an incognito browser, SQLite WASM boots fast, and both the D1 / DO SQLite toggles and "Try to Break It" governance probes work as described.
- [ ] Verify `README.md` in `selecto-cloudflare` and `selecto` contain **zero** broken links to private repos, **zero** inflated verification claims (stick to concrete tests, fuzzing, and bounded state-space checks), and **zero** distracting side-quests outside `Domain -> Explorer + 1-RT SQL + MCP`.
- [ ] Verify Cloudflare Workers / D1 / DO rate limits and free/paid tier quotas on the live demo Worker so HN traffic spikes stay inside the in-browser SQLite WASM default without surprise billing or 503s.
