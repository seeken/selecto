# Tenant scope

Tenant identity comes from trusted host context. This guide covers binding it
on the engine and the cases where the scope needs the host's attention.

## Binding the tenant on the engine

For governed writes, use the bundled `SelectoUpdato` modules (see the
[SelectoUpdato overview](updato/overview.md)) and bind the authenticated tenant
once on the configured engine. The domain declares `source.tenant_field` and
the write/action grants. The example assumes such a domain with a writable
`name` field, an open `connection` and the host's `adapter` module:

```elixir
engine = Selecto.configure!(domain, connection, adapter: adapter) |> Selecto.with_tenant(8)
engine |> Selecto.write() |> SelectoUpdato.insert(%{name: "Test"}) |> SelectoUpdato.execute()
```

Reads, writes, `Selecto.action/2` drafts and `Selecto.transaction/3` callback
engines inherit that binding. No matching tenant assignment or repeated field
name is needed. A different typed identity or contradictory required predicate
refuses. Structured tenant contexts remain available for prefix and advanced
scope configuration; their obligations are retained on later calls.

Shared tables, schemas per tenant and dedicated databases are covered in
[multi-tenant usage patterns](updato/multi_tenant_usage_patterns.md).

## Host scope on MySQL and MariaDB

MySQL and MariaDB compare text under the column's collation, so under the
default collations `'t1'` also matches `'T1'` and `'t1 '`. Selecto compares
host-scope text by its `utf8mb4` bytes there, so it matches exactly, as on
PostgreSQL and SQLite; integer, decimal, binary, boolean and temporal columns
already compare exactly. Host scope is the declared tenant columns plus
filters installed through one of:

- domain or query `required_filters`, or `Selecto.Tenant.require_tenant_filter/2,3`;
- `Selecto.with_tenant/2` (the tenant and a context's `required_filters`);
- `Selecto.Tenant.require_read_boundary/2`, which records every filter the
  query already holds when it accepts the boundary (the API engine handler,
  generated APIs, co-domain lookups and canned pages call it before applying
  request input);
- `Selecto.Tenant.mark_host_scope/1`.

A bare `Selecto.filter/2` on direct engine use still counts as host scope for
permission decisions (a tenant boundary, carried tenants across shared hops,
retarget scope), but on a column that is not a declared tenant column it
compiles with the server's collated comparison. A host that pins a site or
scopes a tenantless domain with `Selecto.filter/2` and needs exact matching
must use one of the mechanisms above.

## Ad-hoc joins and tenant scope

An ad-hoc join, `Selecto.join(selecto, id, source: "table", ...)`, carries no
domain metadata, so Selecto applies no tenant scope to its table: under
`Selecto.with_tenant/2` the root is filtered and the joined table is not. The
host must filter the joined table itself, or use a join declared on the domain,
whose tables the tenant scope covers. A `join_subquery` keeps the inner query's
own tenant scope and its domain's required filters.

## Raw fragments

Tenant scope depends on a `raw_sql_filter` being well-formed: text that closes
its own parenthesis escapes the scope. See
[hand-built SQL and raw fragments](strict_mode.md#hand-built-sql-and-raw-fragments).
