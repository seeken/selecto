# Strict mode

Strict mode is an opt-in governance boundary for Selecto query consumers. It
allows a trusted application to assemble a domain dynamically and then limits
what a query built on it may do.

```elixir
selecto = Selecto.configure!(domain, connection, mode: :strict)
```

The domain does not have to come from a module or DSL. Literal maps, generated
maps, introspection adapters, and overlay composition are all valid inputs. The
boundary begins after extensions have been merged and structural validation has
succeeded.

## When to use it

Use strict mode when query callers—including UI builders, saved queries, APIs,
and AI tooling—must stay inside a governed domain:

```elixir
selecto =
  Selecto.configure!(domain, Repo,
    adapter: SelectoDBPostgreSQL.Adapter,
    mode: :strict
  )

selecto
|> Selecto.select(["id", "total", "customer.name"])
|> Selecto.filter({"total", {:gt, 100}})
|> Selecto.execute()
```

Strict mode requires domain validation, rejects query-authored raw SQL, and prohibits structural or
ad-hoc joins. Domain joins may be enabled without overrides, and advanced row
sources must be applied through named `domain.query_members` definitions.

Trusted SQL declared by the domain remains available by default, which lets a
governed domain hide brownfield compatibility expressions behind stable field
names. Pass `domain_sql: :forbid` to reject declared SQL as well. Strict mode is
a Selecto governance boundary, not a substitute for database roles or row-level
security.

## Guarantees

For a strict query, Selecto:

- requires domain validation and rejects `validate: false`;
- rejects `:raw_sql`, `:raw_sql_filter`, `:custom_sql`, and raw SQL subquery
  expressions supplied by the query caller;
- allows a domain join to be enabled but rejects source, key, condition, field,
  and join-type overrides;
- rejects joins that are absent from the domain;
- allows parameterized instances only for an existing domain join and only with
  its declared filter parameters;
- rejects direct CTE, LATERAL, VALUES, UNNEST, and subquery-join construction;
- allows those advanced sources through named `domain.query_members` without
  structural overrides; and
- rejects set operations and nested named-member queries that mix strict and
  permissive policies.

The policy is checked eagerly by public query APIs and again by the SQL builder.
The final check catches manually modified query state that bypasses the normal
functions.

Strict mode does not fingerprint or re-verify the configured domain: a trusted
host that edits the configuration after `configure/3` is outside the threat
model (certification specification 2.38 removed case D022).

## Domain-owned SQL

By default, `mode: :strict` uses `domain_sql: :declared`. Application-authored
SQL already present in the domain—such as a compatibility custom
column—remains usable through its governed field name. Query consumers still
cannot provide SQL.

For environments where even trusted domain SQL is prohibited:

```elixir
Selecto.configure!(domain, connection,
  mode: :strict,
  domain_sql: :forbid
)
```

That profile rejects explicit SQL-bearing domain entries such as SQL custom
columns and raw join conditions during configuration.

## Hand-built SQL and raw fragments

Text wholly the host's runs as the driver would run it, and a raw fragment
(`{:raw_sql, ...}`, `:raw_sql_filter`, `:custom_sql`) stays verbatim inside a
statement that otherwise keeps every guard. Both are the host's own code: **never
build them from end-user input.** Tenant scope depends on a `raw_sql_filter` being
well-formed: text that closes its own parenthesis escapes the scope.

## What strict mode is not

Strict mode is an application-level correctness and governance control. Code
running in the same BEAM can call a database adapter directly or deliberately
forge data structures, so strict mode is not a process sandbox. Use a
least-privilege database role, tenant scoping, and database row-level security
where the threat model requires them.
