# PostgreSQL + DuckDB Workload Tiering, Adapter Capabilities & 1:N Fan-Out

Multiple adapters let the host put a workload on the database suited to it.
They do not require reducing every database to the smallest common SQL subset.

| Workload | Database | Operational boundary |
| --- | --- | --- |
| Live operational reads and governed writes | PostgreSQL | Current state, indexes, transactions, constraints, RLS, and extension-specific SQL |
| Cold or heavy analytical queries over exported data | DuckDB | A separately refreshed snapshot, with its own CPU, memory, and freshness budget |
| Local, embedded, or offline reads | SQLite | A local database and the capabilities of its installed adapter/runtime |

PostgreSQL remains the most complete operational path. Use its extension
adapters for PostGIS, pgvector, and TimescaleDB where the workload needs them.
Selecto does not make those PostgreSQL features available in DuckDB or SQLite.
Extension installation, version compatibility, function registration, indexes,
and execution plans still matter.

## Keep the Domain; change the execution target

An orders Domain can describe the same logical fields and relationships on live
PostgreSQL and on an exported DuckDB snapshot. A host with both adapter packages
installed configures them explicitly:

```elixir
live =
  domain
  |> Selecto.configure!(postgres_connection,
    adapter: SelectoDBPostgreSQL.Adapter,
    mode: :strict
  )
  |> Selecto.with_tenant(tenant_id)

analytics =
  domain
  |> Selecto.configure!(duckdb_connection,
    adapter: SelectoDBDuckDB.Adapter,
    mode: :strict
  )
  |> Selecto.with_tenant(tenant_id)
```

The exact same Domain, Explorer UI, and MCP tools can serve those logical
queries when each target provides the declared relations, types, and required
capabilities. The host selects the engine before execution. There is no
automatic cross-database join, replication, workload router, or shared
transaction. Configure the Explorer/MCP deployment for the chosen target and
publish only operations supported by that target. Adapter-bound MCP artifacts
must be regenerated/certified for the target; swapping a connection does not
make a PostgreSQL publication valid for DuckDB.

The host owns the export pipeline. Preserve tenant keys, relationship keys,
type semantics, and deletion handling. Publish a snapshot timestamp and use a
consistent snapshot when a report spans multiple related tables. Explain the
freshness trade-off in the UI. Never use yesterday's analytical eligibility
result as authority for today's operational write.

A PostgreSQL-only Domain expression may require a target-specific overlay or a
separate published Domain. An identical portable contract is useful; identical
SQL, plans, extension behavior, or feature coverage is not promised. Analytical
targets should normally use read-only credentials and omit write/action tools.

## Capabilities are explicit

Adapters implement the public `Selecto.DB.Adapter` boundary and advertise
features through `supports?/1`. For example, these are real feature identifiers:

```elixir
SelectoDBDuckDB.Adapter.supports?(:window_functions)
SelectoDBDuckDB.Adapter.supports?(:grouping_sets)
SelectoDBPostgreSQL.Adapter.supports?(:lateral_join)
```

The host can inspect capabilities before offering a query feature. Compiler
and execution paths that require a capability refuse unsupported operations;
a missing declaration is not permission to approximate the operation. Writes
also have their own adapter capability/preflight requirements. A read feature
declaration does not establish write support or transaction semantics.

An adapter's `supports?/1` is its declaration, not a probe of every server's
installed extensions. Verify the concrete adapter/database combination and
test required SQL shapes. Keep unsupported features out of the surface or
return a clear refusal. Do not silently drop a filter, flatten a collection,
or rewrite an operation into one with different semantics. See
[adapter configuration](engine_configuration.md#adapters) and the
[write protocol](write_adapter_protocol.md).

## 1:N joins change the grain

Suppose an order has a total of 100, three line items, and two payments. A flat
join from orders to both collections produces six rows. Summing the order
total gives 600. Summing line amounts repeats each line twice; summing payments
repeats each payment three times. This is a chasm trap, not a parameterization
or SQL-injection problem.

Declare association cardinality accurately, including `cardinality: :many`.
When an association declares no cardinality, the compiler treats it as to-many
if it has a to-many type (`has_many`, `many_to_many`), a join table, or a
`related_key` that is not the target's primary key; `belongs_to`, `has_one`,
or an explicit `cardinality: :one` is taken at its word.
A compiler cannot discover a lying to-one declaration from metadata alone.
Enforce actual key uniqueness in the database and inspect generated joins.
Neither `DISTINCT` on the final result nor `SUM(DISTINCT total)` is a general
repair: two different orders can legitimately have the same total.

### Filter by children without expanding the root

For a customers Domain with a declared `orders` association:

```elixir
customers
|> Selecto.filter(Selecto.Expr.related_exists("orders", {"total", {:gt, 500}}))
|> Selecto.select(["id", "name"])
```

`Selecto.Expr.related_exists/2` compiles a correlated `EXISTS` predicate: a
semi-join test of membership. Three qualifying orders still contribute one
customer. Tenant and association policies apply inside the predicate. This
does not repair a separate outer join that already expands customers. See
[related-row filters](related_row_filters.md), including its current UI grammar
limits; not every native expression is exposed by every filter builder.

### Return children as a nested collection

For an orders Domain with a declared `lines` association:

```elixir
orders
|> Selecto.select(["id", "total"])
|> Selecto.subselect(["lines.product_name", "lines.quantity"])
```

`Selecto.subselect/2` aggregates related values into a correlated collection
instead of repeating the parent for each child. The selected adapter must
support the requested collection format. A nested collection also needs a size
budget: one root can contain many thousands of children. It is a result-shaping
tool, not a universal aggregation strategy for every multi-fact report.

### Ratios and flat aggregate guards

`Selecto.RatioMeasures` validates declared ratios of numeric sum operands. It
rejects operand paths crossing a to-many association, read the same way the
compiler reads a join (declared or inferred, as described above), as well as
unavailable or non-aggregatable operands. A ratio's operands therefore sit on
the root or on to-one paths. That prevents publishing a ratio whose operand
path already fans out its owner. It does not synthesize symmetric aggregates
for arbitrary outer joins or infer a missing fact-table grain. When a query
selects a ratio while a flat to-many join is active, strict mode applies the
guard below to both of its sums.

Strict mode refuses a flat `SUM`/`AVG` whenever an active to-many join is not
on the aggregated field's own join path, returning
`:fanout_aggregate_refused`. A to-many join is harmless only to values that
live on it or below it. With `items` and `payments` both to-many from orders
and `team` to-one:

| Query | Result |
| --- | --- |
| `SUM(total)` with `items` joined | Refused: root rows repeat per item |
| `SUM(team.total)` with `items` joined | Refused: the to-one sibling repeats too |
| `SUM(items.amount)` with `payments` joined | Refused: sibling-fact chasm trap |
| `SUM(items.amount)`, `items` the only to-many branch | Allowed |
| `MIN`, `MAX`, `COUNT(DISTINCT ...)` | Allowed: repetition does not change them |

The compiler checks the resolved flat joins, including joins introduced by
filters or ordering, and reads aggregates in the selection, filters, grouping,
ordering, and `Selecto.window_function/4` (a windowed `SUM`/`AVG` reads the
same repeated rows). It sees through aliases, aggregate `FILTER` forms,
generic `{:func, ...}` selectors, atom case (`{:SUM, ...}`), CASE
specifications, computed values, and custom columns whose `select` is itself
an aggregate. An operand it cannot place on a join fails closed while a
to-many join is active: a JSON path is attributed to the column it starts
from, and raw SQL or an unknown name is refused. Merely declaring an unused
association does not activate the refusal; correlated `related_exists`
predicates and subselect collections do not expand the flat root.

That refusal prevents silent double-counting for these shapes by requiring a
different query; it does not deduplicate an aggregate. Permissive mode retains
ordinary SQL behavior. The guard has limits:

- It counts declared joins only. Rows multiplied by `Selecto.unnest/3` or by
  a lateral join (`Selecto.lateral_join`) are not treated as fan-out, so an
  aggregate beside either is not refused.
- It does not read the text of opaque Domain SQL in a join or query member,
  and nested queries are checked at their own boundary, not the outer one.
- It trusts cardinality metadata and cannot validate it against stored data.
- `COUNT(*)` and other aggregates outside `SUM`/`AVG` are not refused.

Aggregate each fact independently before joining when the requested grain
needs it, and publish approved pre-aggregated query members. Keep a regression
fixture with multiple children on each side of every exposed multi-fact report.

For multi-fact warehouse BI, Malloy and LookML's symmetric-aggregate machinery
is purpose-built for aggregate locality and fan-out. Malloy documents those
semantics in its [aggregate guide](https://docs.malloydata.dev/documentation/language/aggregates.html).
Selecto's operational query context, nested collections, and conservative
checks do not replace that modeling system. Choose the tool whose grain and
aggregation rules match the reporting problem.

See [production guardrails](production_guardrails.md) for query budgets,
execution plans, tenant indexes, and trust boundaries.
