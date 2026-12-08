# Selecto

Optional telemetry.v1 hooks preserve native `:telemetry` events and units, with host-owned SDK/export and a separate read-audit sink. Query text is disabled by default; only an explicit compiler proof can enable it. See [telemetry](docs/telemetry.md).

As of the breaking 0.6.0 beta, `Selecto.select/2` appends in order and preserves
duplicates; `Selecto.filter/2` ANDs filters in call order. Empty append is a no-op.
Use `replace_select/2` / `clear_select/1` and `replace_filter/2` / `clear_filter/1`
for explicit resets. Required domain filters, recorded host predicates and trusted
tenant scope survive every reset. Clearing selection restores the configured
initial selection. See [native builder migration](docs/native_builder_migration.md).

The 0.6.0 beta also makes `configure/3` return `{:ok, engine}` or
`{:error, %Selecto.Error{}}`. Use `configure!/3` for raising construction.
Reads, writes, actions and transactions share `%Selecto.Error{code, type, details}`;
unknown external codes remain strings. See the
[error and configuration migration](docs/error_configuration_migration.md).

Authored search pages with promoted filters and exact facet counts are described
in the [canned-page guide](guides/canned_pages.md). Their reusable LiveView host
lives in `selecto_views`.

Canonical co-domain lookups and SQL-backed selection eligibility are documented
in the [lookup guide](docs/governed-lookups.md). Runtime, adapter, and frontend
claims remain profile-specific.

General owned-composition and shared/join relationship contracts are described
in [`docs/nested_composition_contract.md`](docs/nested_composition_contract.md),
including immutable consumer projections, compatibility, target certification,
and migration from custom nested forms or APIs.

> Selecto 0.6.0 beta. Expect API changes before 1.0.

Selecto includes bounded formal-verification suites for tenant query scope and
provider/consumer domain compatibility. Run `mix selecto.verify`; see
[`docs/formal_verification.md`](docs/formal_verification.md) for the exact proof
boundary and JSON artifact support.

`selecto` is the core query engine in the Selecto ecosystem.

You describe your data as *domains*. A domain is one window onto the database:
a root table, the joins that can be followed from it, the fields it publishes
and what may be written through it. An application usually has several domains
over the same tables, often one for each thing that reads them: a LiveView
screen, an HTTP API, an AI agent.

It gives you:

- domain-driven query configuration
- safe select/filter/group/order composition
- automatic join resolution from configured relationships
- aggregate and OLAP-style query support
- CTEs, lateral joins, and other advanced SQL shapes
- expression helpers and a named-function registry for reusable query AST

## Bound read clocks

`Selecto.as_of(query, value)` accepts ISO dates, ISO timestamps and symbolic
read dates. Set a calendar zone with `Selecto.timezone/2` before compiling.

Symbolic read dates (protocol 4.10.0) are `yesterday`, `end_of_last_week`,
`end_of_last_month`, `end_of_last_quarter` and `end_of_last_year`. Tokens are
case sensitive and accept no padding. They resolve once before compilation,
using the effective zone and resolved today. Weeks start on Monday. Every
relative filter, computed now, age,
calendar bucket and nested/set branch then uses that resolved date; absolute
bounds and write clocks retain their existing meaning.

Execution entry points resolve the zone and date after database-context setup
and reuse the dated query for every compilation. Their trusted `clock:` option accepts a `DateTime`,
a zero-arity function returning one, or an ISO instant string.

Library hosts can call `Selecto.ReadClock.resolve(query, clock)` before branching
or compiling to freeze a token against a trusted `DateTime` or zero-arity clock
function. For connection defaults, call `Selecto.ReadClock.prepare(query, opts)`
before branching; it returns `{:ok, prepared}` or an error. `ReadClock.tokens/0`
lists the supported tokens. Resolution retains the original token for API metadata.

An omitted zone uses the trusted `default_timezone:` execution option, then the
read connection's session zone. PostgreSQL and DuckDB sample
`SELECT current_setting('TimeZone'), CURRENT_DATE` once per read. PostgreSQL
leaves it out when nothing in the read uses its zone or today. Without a
trusted clock, this sampled date supplies today. SQLite and UTC-only adapters
use UTC; a non-IANA session zone falls back to UTC. A sampling error fails the
read. An explicit zone or host default uses the host instant when no `clock:`
is configured. Prepared queries retain their date across counts, exports and
nested/set branches. Materialized reads retain the sample's transaction checkout
and database context. `ReadClock.prepare/2` is an inspection helper that returns
the original runtime handle; integrations executing several reads should use
`ReadClock.with_read/3` to compile and execute inside the owning scope.
Writes retain their real clock.

## SQL Server support

SQL Server support was removed from this package.

## Ecosystem

Use `selecto` with companion packages when you need more than the core engine:

- `selecto_views` for the Phoenix LiveView Explorer UI
- `selecto_mix` for domain generation and installation tasks
- adapter packages such as `selecto_db_postgresql`, `selecto_db_mysql`, `selecto_db_sqlite`, and others
- `selecto_db_postgresql_postgis` for spatial/map extension support

## Installation

Add `selecto` and the adapter package your app uses:

```elixir
def deps do
  [
    {:selecto, ">= 0.6.0 and < 0.7.0"},
    {:selecto_db_postgresql, ">= 0.6.0 and < 0.7.0"}
  ]
end
```

Adapter selection is explicit. Import the adapter package and pass its module
to `Selecto.configure/3`; importing `selecto` does not install or initialize a
database driver. Third-party packages can implement the public
`Selecto.DB.Adapter` behaviour (contract version
`Selecto.DB.Adapter.contract_version/0`), return that value from
`adapter_contract_version/0`, and use exactly the same path without a change to
Selecto core:

```elixir
selecto =
  Selecto.configure!(domain, connection,
    adapter: Acme.SelectoDB.AnalyticsAdapter
  )
```

Adapters own their driver and connection semantics. Importing an adapter must
not open a connection or change a process-global default; the host passes the
connection input explicitly.

## Quick Start

In a fresh Mix project, add the two dependencies above and run `mix deps.get`.
Set `PGHOST`, `PGPORT`, `PGUSER`, and `PGDATABASE` for a disposable PostgreSQL
database (`PGPASSWORD` is optional), then run the following blocks in order in
`iex -S mix` or save them together in a script and run `mix run script.exs`.
No Ecto Repo or application default adapter is required.

Open a host-owned connection and create synthetic temporary tables. These
fixtures disappear when the connection closes:

```elixir
{:ok, connection} =
  Postgrex.start_link(
    hostname: System.fetch_env!("PGHOST"),
    port: System.fetch_env!("PGPORT") |> String.to_integer(),
    username: System.fetch_env!("PGUSER"),
    password: System.get_env("PGPASSWORD"),
    database: System.fetch_env!("PGDATABASE")
  )

Postgrex.query!(connection, "CREATE TEMP TABLE customers (id integer PRIMARY KEY, name text)", [])
Postgrex.query!(connection, "CREATE TEMP TABLE orders (id integer PRIMARY KEY, total numeric(10,2), customer_id integer, created_at timestamp)", [])
Postgrex.query!(connection, "INSERT INTO customers VALUES (1, 'Acme')", [])
Postgrex.query!(connection, "INSERT INTO orders VALUES (1, 50.00, 1, '2026-01-01'), (2, 150.00, 1, '2026-01-02')", [])
```

Define a domain:

```elixir
domain = %{
  name: "Orders",
  components: %{query_params: false},
  source: %{
    source_table: "orders",
    primary_key: :id,
    redact_fields: [],
    fields: [:id, :total, :customer_id, :created_at],
    columns: %{
      id: %{type: :integer},
      total: %{type: :decimal},
      customer_id: %{type: :integer},
      created_at: %{type: :utc_datetime}
    },
    associations: %{
      customer: %{queryable: :customers, field: :customer, owner_key: :customer_id, related_key: :id}
    }
  },
  schemas: %{
    customers: %{
      source_table: "customers",
      primary_key: :id,
      redact_fields: [],
      associations: %{},
      fields: [:id, :name],
      columns: %{
        id: %{type: :integer},
        name: %{type: :string}
      }
    }
  },
  joins: %{
    customer: %{type: :star_dimension, display_field: :name}
  }
}
```

`components.query_params` is canonical UI metadata. It defaults to `true`;
compatible component packages use `false` to keep sensitive explorer state out
of browser URLs.

Build and run a query:

```elixir
selecto = Selecto.configure!(domain, connection, adapter: SelectoDBPostgreSQL.Adapter)

{:ok, {rows, columns, aliases}} =
  selecto
  |> Selecto.select(["id", "total", "customer.name"])
  |> Selecto.filter([{"total", {:gt, 100}}])
  |> Selecto.order_by(["created_at"])
  |> Selecto.execute()

# rows is [[2, Decimal.new("150.00"), "Acme"]].
GenServer.stop(connection)
```

## Engine Tenant and Writes

For governed writes, use the bundled `SelectoUpdato` modules (see
`docs/updato/overview.md`) and bind the authenticated tenant
once on the configured engine. The domain declares `source.tenant_field` and
the write/action grants:

```elixir
engine = Selecto.configure!(domain, connection, adapter: adapter) |> Selecto.with_tenant(8)
engine |> Selecto.write() |> SelectoUpdato.insert(%{name: "Test"}) |> SelectoUpdato.execute()
```

Reads, writes, `Selecto.action/2` drafts and `Selecto.transaction/3` callback
engines inherit that binding. No matching tenant assignment or repeated field
name is needed. A different typed identity or contradictory required predicate
refuses. Structured tenant contexts remain available for prefix and advanced
scope configuration; their existing obligations are retained on later calls.

### Host scope on MySQL and MariaDB

MySQL and MariaDB compare text under the column's collation, so under the
default collations `'t1'` also matches `'T1'` and `'t1 '`. Selecto compares
host scope by the stored bytes there, as PostgreSQL and SQLite do. Host scope
is the declared tenant columns plus filters installed through one of:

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

### Ad-hoc joins and tenant scope

An ad-hoc join, `Selecto.join(selecto, id, source: "table", ...)`, carries no
domain metadata, so Selecto applies no tenant scope to its table: under
`Selecto.with_tenant/2` the root is filtered and the joined table is not. The
host must filter the joined table itself, or use a join declared on the domain,
whose tables the tenant scope covers. A `join_subquery` keeps the inner query's
own tenant scope and its domain's required filters.

## Configuration Providers

A trusted application provider can derive a domain from another configuration
system and execute reads through that system. For example, with the matching
`selecto_ash` integration:

```elixir
Selecto.configure!(MyApp.Blog.Post, MyApp.Repo,
  provider: SelectoAsh,
  adapter: SelectoDBPostgreSQL.Adapter,
  actor: current_user,
  tenant: tenant
)
|> Selecto.select(["title"])
|> Selecto.execute()
```

Providers implement `Selecto.Configuration.Provider`: `configure/2` supplies
the domain, core configuration options, and opaque execution context;
`execute/3` returns the normal Selecto row result. `execute_one/2` also uses the
provider. Optional provider callbacks handle metadata, counts, projection sums,
and streaming; missing callbacks return structured errors. Strict governance
is checked before dispatch. Each provider defines its query capabilities and
enforces its authorization.
Existing domain-map configuration continues to use the SQL executor.

## Strict Mode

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
security. See [`docs/strict_mode.md`](docs/strict_mode.md) for the complete
contract.

### Hand-built SQL and raw fragments

Text wholly the host's runs as the driver would run it, and a raw fragment
(`{:raw_sql, ...}`, `:raw_sql_filter`, `:custom_sql`) stays verbatim inside a
statement that otherwise keeps every guard. Both are the host's own code: **never
build them from end-user input.** Tenant scope depends on a `raw_sql_filter` being
well-formed: text that closes its own parenthesis escapes the scope.

## Named Domain Registry

At HTTP, LiveView, API, or other trust boundaries, pass an opaque domain name
and resolve the authored map from a server-owned registry:

```elixir
defmodule MyApp.SelectoDomains.OrdersDomain do
  use Selecto.Domain.Registry, id: "orders"

  def domain, do: %{...}
end

selecto =
  Selecto.configure_registered!("orders", Repo,
    adapter: SelectoDBPostgreSQL.Adapter,
    registry: MyApp.SelectoDomains.OrdersDomain,
    domain_context: %{actor: current_actor, tenant: current_tenant},
    mode: :strict
  )
```

A registry may instead implement the `fetch/2` callback from
`Selecto.Domain.Registry` for multiple domains. Registry results are validated,
`validate: false` is rejected, and
`Selecto.domain_ref/1` returns provenance without embedding the authored map.
The registry must authorize each name using server-owned context; choosing a
name is not itself authorization.

## Expression Helpers

Use `Selecto.Expr` when query structure is assembled dynamically in Elixir:

```elixir
alias Selecto.Expr, as: X

query =
  selecto
  |> Selecto.filter(
    X.compact_and([
      X.eq("status", "active"),
      X.when_present(search, &X.case_insensitive_like("customer.name", "%#{&1}%")),
      X.gte("total", 100)
    ])
  )
  |> Selecto.select([
    X.field("id"),
    X.field("customer.name"),
    X.as(X.count("*"), "row_count")
  ])
```

For lighter authoring, Selecto also ships macro and sigil support. See `docs/expression_dsl.md` for the detailed guide.

## Named Functions (UDF Registry)

Selecto domains can register named database functions under `domain[:functions]`.

That lets you reuse typed scalar, predicate, and table-function definitions instead of scattering raw SQL fragments through your code.

```elixir
domain = %{
  # ...
  functions: %{
    "name_lower" => %{
      kind: :scalar,
      sql_name: "lower",
      returns: :string,
      allowed_in: [:select, :order_by],
      args: [%{name: :value, type: :string, source: :selector}]
    }
  }
}

query =
  selecto
  |> Selecto.select([
    "name",
    Selecto.Expr.as(Selecto.udf("name_lower", ["name"]), "normalized_name")
  ])
```

UDF-backed custom columns are also supported through `custom_columns[*].select`.

Registered function arguments are type-checked when Selecto can infer their
types. Functions with database overloads can declare an `overloads` list; each
entry supplies `args` and `returns` and may override `sql_name`. Selecto rejects
known type mismatches and ambiguous overloads before generating SQL. This is a
Selecto contract check, not proof that the connected database provides the
declared function or overload.

Adapters can optionally verify a resolved signature against a connected
database without executing the function:

```elixir
Selecto.verify_function(selecto, "similarity", ["name", "Acme"],
  call_site: :select,
  mode: :strict
)
```

The adapter must both advertise `supports?(:function_verification)` and
implement `verify_function/3`. It receives a protocol-versioned signature
request without the runtime argument values. `:warn` returns explicit
unsupported or indeterminate evidence; `:strict` fails unless the adapter
reports `:database_resolved`. Core ships the contract and dispatcher, but a
connected implementation remains adapter-owned;
`selecto_db_postgresql` implements catalog plus non-executing parse/describe
verification.

To verify every registered signature and optionally archive deterministic JSON,
provide a module that returns a configured Selecto value:

```elixir
defmodule MyApp.SelectoDomain do
  def selecto do
    Selecto.configure!(MyApp.Domain.domain(), MyApp.Repo,
      adapter: SelectoDBPostgreSQL.Adapter
    )
  end
end
```

```sh
mix selecto.functions.verify --domain MyApp.SelectoDomain
mix selecto.functions.verify --domain MyApp.SelectoDomain \
  --strict --output tmp/selecto-functions.json
```

The task reports every overload in stable function-ID/signature order and
omits timestamps from the JSON artifact. Warn mode collects finite failure or
unsupported evidence without failing the command. `--strict` writes the
artifact first, then fails unless every signature is `:database_resolved`.
Both text and JSON state that connected resolution does not prove function
semantics or arbitrary database behavior.

See [`docs/function_verification.md`](docs/function_verification.md) for the
complete registry, PostgreSQL type-mapping, diagnostics, CLI-provider, and
evidence-boundary guide.

## Extensions

Selecto supports extension packages through the `:extensions` key on domains.

Example with PostGIS:

```elixir
domain = %{
  # ...
  extensions: [Selecto.Extensions.PostGIS]
}
```

Use extensions when a package needs to contribute domain metadata, overlay DSL, adapter type mapping, or companion-package integrations.

## Governed imports and record editors

`Selecto.Importer` consumes the canonical `imports` section to inspect bounded
CSV or TSV input, normalize declared mappings, and preview per-row insert,
update, and action intents. Hosts provide request-scoped key resolution and
trusted values. The importer never opens a database connection or executes a
write; every previewed intent still passes through the ordinary governed write
or action layer.

Domains may publish reusable `editors` whose fields must be public root fields
enabled by `writes.fields` for update. A `detail_actions` entry of type
`record_editor` binds an editor to a governed row target. `Selecto.FieldPolicy`
then resolves those profiles into hidden, read-only, editable, or action-backed
states without replacing execution-time authorization.

## Status

Current `0.6.0` beta scope:

- core query building is usable but not stable
- Related-row predicates use `Selecto.Expr.related_exists("orders", {"total", {:gt, 500}})` or portable `["exists", "orders", ["gt", "total", 500]]`; see `Selecto.RelatedRowFilter`.
- adapter support exists across multiple databases, but PostgreSQL remains the most complete path
- schema/domain generation and UI are intentionally outside this package and live in companion repos

## Demos And Tutorials

- `selecto_livebooks` for guided notebooks
- `selecto_northwind` for tutorial-style examples
- `testselecto.fly.dev` for a hosted demo app

## Developer Guides

- `docs/developer_contracts.md` for authored domain contracts, portable query
  libraries, component-facing policy, capabilities, choice sources, published
  views, writes, and domain actions.
- `docs/query_library.md` for named segments, projections, orderings, views,
  typed parameters, composition, and governance boundaries.
- `docs/write_adapter_protocol.md` for portable write ownership, versioned
  capability preflight, and the adapter support matrix.
- `docs/domain_schema_v1.md` for the normative authored, normalized, query,
  component, write, projection, validation, and governance domain
  specification used by certification.
- `docs/expression_dsl.md` for dynamic expression helpers, macros, and sigils.
- `docs/strict_mode.md` for governed query construction.

## Testing

Run the default suite with `mise exec -- mix test`. Database-backed suites must
use `@moduletag :requires_db`; they are excluded unless
`SELECTO_RUN_DB_TESTS=1` is set and `--include requires_db` is passed. A
transitional test may use `@moduletag :skip` only when it names a linked
tracking issue and the exact condition for re-enabling the test.

## Related Repos

- `selecto_views`
- `selecto_mix`
- `selecto_db_postgresql_postgis`
- `selecto_test`

### Guarded native JSON collections

PostgreSQL and SQLite subselect maps may opt into a trusted `:guard` with
`:max_rows`, `:max_scalar_bytes` and `:max_projected_bytes` positive integers.
Use `format: :json_agg`, explicit primary-key ordering and `limit: max_rows + 1`.
`:text_fields` can select declared collection fields as JSON strings for stable
integer/decimal codecs. Nested children and cursors are excluded in this mode.

The renderer materializes only cap+1 scalar rows, then a SQL CASE checks count,
scalar UTF-8 byte sizes and a conservative six-times-source-bytes JSON projection
before any JSON constructor or aggregation. Guard rejection returns SQL NULL;
callers must refuse it, never treat it as an empty collection. A successful empty
collection returns `[]`. Guarded single-field collections contain objects, like
multi-field collections. Existing unguarded subselect behavior is unchanged.
The canonical nested-detail API uses this option after scalar parent lookahead.

## Database row-policy context

Declare trusted role/setting allow lists with `Selecto.DBContext.configure!/3` (or tagged `configure/3`), then
pass `db_context: [role: name, settings: map]` to reads, streams and governed
writes. PostgreSQL applies it in library-owned transactions and verifies it in
caller-owned ones; other backends refuse it. See [the context guide](docs/db_context.md).

## License

Licensed under the [MIT License](LICENSE).

PostgreSQL streams retain their database-clock sample and cursor on one checked-out
connection and transaction through enumeration, suspension and early halt. Adapters
can implement the optional `stream_scope/1` callback: `:producer` permits an owned
checkout, while `:caller` keeps an already checked-out handle in its owning process.

Each reduction starts a fresh producer owned by the enumerating process, with a
fresh clock sample and cursor. A stream may outlive its opening process and be
reduced repeatedly; an unenumerated stream holds no checkout or producer.
Connection-free validation and compilation errors are returned when requested;
database sampling, cursor and read failures surface during enumeration.

Authored JSON documents: see [offline domain check](docs/domain_check.md) for the library, CLI and MCP contract.
