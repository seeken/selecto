# Selecto

`selecto` is the core query engine in the Selecto ecosystem: an adapter-neutral
query builder for Elixir. It builds governed, composable SQL through an
explicitly configured database adapter, and its bundled `SelectoUpdato` modules
run governed writes and named actions.

A domain is one window onto the database: a root table, the joins that can be
followed from it, the fields it publishes and what may be written through it.
An application usually has several domains over the same tables, often one for
each thing that reads them: a LiveView screen, an HTTP API, an AI agent.

It gives you:

- domain-driven query configuration
- safe select/filter/group/order composition
- automatic join resolution from configured relationships
- aggregate and OLAP-style query support
- CTEs, lateral joins, and other advanced SQL shapes
- expression helpers and a named-function registry for reusable query AST
- governed inserts, updates, upserts, deletes and named actions

> Selecto 0.6.0 beta. Expect API changes before 1.0.

## How it fits together

- **The host owns the connection.** It passes a connection or supervised pool
  to Selecto. The core installs no database driver and sets no application
  default adapter.
- **A domain declares what may be read and written.** It is an Elixir map, or a
  JSON document loaded with `Selecto.Domain.load_json/1`. It names a root
  `source`, the related `schemas` and the `joins` that can be followed, the
  fields each publishes, the filters it requires and, under `writes` and
  `actions`, what may be changed.
- **An engine pairs a domain with a connection and an adapter.**
  `Selecto.configure/3` validates the domain by default and returns
  `{:ok, engine}`, or `{:error, %Selecto.Error{}}` when the domain or
  connection is refused; `Selecto.configure!/3` raises that error instead. The
  engine is a `%Selecto{}` struct. `Selecto.with_tenant/2` binds the host's
  authenticated tenant to it once.
- **Queries are pipelines on the engine.** `Selecto.select/2`,
  `Selecto.filter/2`, `Selecto.group_by/2`, `Selecto.order_by/2` and the other
  builder functions each take a `%Selecto{}` and return a new one. Field names
  such as `"customer.name"` are resolved against the domain, and the joins they
  need come from its configured relationships. `Selecto.to_sql/1` returns the
  SQL and its parameter list without running it; `Selecto.execute/2` runs it
  and by default returns `{:ok, {rows, columns, aliases}}`.
- **The default mode is `:permissive`.** Field names are checked against the
  domain, and its required filters, the tenant scope on its tables and the
  write contract always apply, but host code may still add raw SQL fragments
  and ad-hoc joins to a query. `mode: :strict` refuses those, so a query can use only what the
  domain declares; see [strict mode](docs/strict_mode.md).
- **Writes and actions run only where the domain allows them.**
  `Selecto.write/1` starts a governed write and `Selecto.action/2` a named
  domain action on the same engine; `SelectoUpdato` functions complete and
  execute them. Each write is validated against the domain's `writes`
  contract, and a domain without one refuses every write. An action must be
  declared by the domain; collection and event-stream actions also need a host
  execution adapter. `Selecto.transaction/3` runs a callback with an engine on
  one transaction.
- **Errors are typed.** Configuration, reads, writes, actions and transactions
  share one `%Selecto.Error{}` with `code`, `type` and `details` fields.

## Installation

Selecto requires Elixir `~> 1.18`. Add `selecto` and the adapter package your
app uses:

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
database driver.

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

## Core concepts

### Domains

A domain is an Elixir map. The Quick Start domain shows the basic parts:
`source` is the root table with its primary key, fields, typed columns and
associations; `schemas` holds the related tables; `joins` says how an
association is attached. Further sections declare required filters, named
functions, a query library, the `writes` contract and `actions`.

Domains can also be authored as JSON. `Selecto.Domain.load_json/1` returns
`{:ok, domain}` with the runtime domain that `Selecto.configure/3` consumes, or
`{:error, %Selecto.Error{}}`. `Selecto.Domain.check/2` checks an authored JSON
document offline; see the [offline domain check](docs/domain_check.md) for the
library, CLI and MCP contract.

At HTTP, LiveView, API, or other trust boundaries, pass an opaque domain name
and resolve the authored map from a server-owned registry with
`Selecto.configure_registered/3`. The registry must authorize each name using
server-owned context; choosing a name is not itself authorization. See the
[named domain registry](docs/engine_configuration.md#named-domain-registry).

The [domain specification](docs/domain_schema_v1.md) is the normative authored,
normalized, query, component, write, projection, validation, and governance
domain specification used by certification. [Developer contracts](docs/developer_contracts.md)
covers authored domain contracts, portable query libraries, component-facing
policy, capabilities, choice sources, published views, writes, and domain actions.

### Queries and expressions

Builder calls compose in call order. `Selecto.select/2` appends in order and
preserves duplicates; `Selecto.filter/2` ANDs filters in call order. Empty
append is a no-op. Use `replace_select/2` / `clear_select/1` and
`replace_filter/2` / `clear_filter/1` for explicit resets. Required domain
filters, recorded host predicates and trusted tenant scope survive every reset.
Clearing selection restores the configured initial selection. See
[native builder composition](docs/native_builder_migration.md).

Use `Selecto.Expr` when query structure is assembled dynamically in Elixir.
This fragment shows composition only; it assumes an engine `selecto` whose
domain has `status`, `total` and a `customer` join, and a `search` that may be `nil`:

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

- Related-row predicates use
  `Selecto.Expr.related_exists("orders", {"total", {:gt, 500}})` or portable
  `["exists", "orders", ["gt", "total", 500]]`; see `Selecto.RelatedRowFilter`
  and [related-row filters](docs/related_row_filters.md).
- [Join families](docs/join_families.md) describes join types and association
  `conditions`.
- [Portable query libraries](docs/query_library.md) covers named segments,
  projections, orderings, views, typed parameters, composition, and governance
  boundaries.
- Domains can register named database functions under `domain[:functions]`.
  Queries call scalar and predicate functions with `Selecto.udf/2` and table
  functions with `Selecto.udf_table/2`; see
  [function verification](docs/function_verification.md).

### Engines and adapters

`Selecto.configure/3` returns `{:ok, engine}` or
`{:error, %Selecto.Error{}}`. Use `configure!/3` for raising construction.
Invalid options and an unavailable adapter raise in both forms.
Third-party packages can implement the public `Selecto.DB.Adapter` behaviour
and use exactly the same path as the published adapters, without a change to
Selecto core. Adapters own their driver and connection semantics. Importing an
adapter must not open a connection or change a process-global default; the
host passes the connection input explicitly. [Adapters](docs/engine_configuration.md#adapters)
has an example and the adapter contract version.

Pass `mode: :strict` when query callers—including UI builders, saved queries,
APIs, and AI tooling—must stay inside a governed domain. Strict mode is a
Selecto governance boundary, not a substitute for database roles or row-level
security. See [strict mode](docs/strict_mode.md) for the complete contract.

A trusted application provider can derive a domain from another configuration
system and execute reads through that system; see
[configuration providers](docs/engine_configuration.md#configuration-providers).

### Writes

For governed writes, use the bundled `SelectoUpdato` modules and bind the
authenticated tenant once on the configured engine. The domain declares
`source.tenant_field` and the write/action grants. The example assumes such a
domain with a writable `name` field (the Quick Start domain declares neither),
an open `connection` and the host's `adapter` module:

```elixir
engine = Selecto.configure!(domain, connection, adapter: adapter) |> Selecto.with_tenant(8)
engine |> Selecto.write() |> SelectoUpdato.insert(%{name: "Test"}) |> SelectoUpdato.execute()
```

`SelectoUpdato` is the governed entry point for every write. Each execution
validates the operation against the domain's `writes` contract; a domain
without `writes.operations` fails every write with `:write_policy_missing`.
Use `SelectoUpdato.preview/1` to inspect SQL and bound values. `Selecto.transaction/3`
supplies a callback engine with the same domain, required predicates and tenant on the
adapter's transaction connection; call `Selecto.rollback/2` in the callback to abort.

- [SelectoUpdato overview](docs/updato/overview.md): operations, nested data,
  filters and tenant scope safety.
- [Integrating portable writes](docs/updato/integration_guide.md) and the
  [nested-write architecture](docs/updato/nested_write_architecture.md).
- [Field rules](docs/field-rules-authoring.md): Data Rules declared beside a
  writable field, relationship, or action input.

### Tenant scope

Reads, writes, `Selecto.action/2` drafts and `Selecto.transaction/3` callback
engines inherit the binding made by `Selecto.with_tenant/2`. No matching tenant
assignment or repeated field name is needed. A different typed identity or
contradictory required predicate refuses. Structured tenant contexts remain
available for prefix and advanced scope configuration; their obligations are
retained on later calls.

Three cases need the host's attention, and [tenant scope](docs/tenant_scope.md)
describes each: text comparison of host scope on MySQL and MariaDB, ad-hoc
joins (Selecto applies no tenant scope to an ad-hoc join's table), and raw SQL
fragments (tenant scope depends on a `raw_sql_filter` being well-formed).
Shared tables, schemas per tenant and dedicated databases are covered in
[multi-tenant usage patterns](docs/updato/multi_tenant_usage_patterns.md).

### Actions

Actions are named workflows over the write contract, declared under the
domain's `actions`. `Selecto.action/2` starts one on the engine;
`SelectoUpdato.target/2`, `SelectoUpdato.inputs/2`, `SelectoUpdato.preview/1`
and `SelectoUpdato.execute/1` complete it. The action and its inputs must be
declared by the domain. Preview and execution authorize separately. The default
execution adapter handles flat governed writes; collection and event-stream
actions require a host `action_execution_adapter`. See the
[developer action guide](docs/updato/developer_action_guide.md).

### Errors

Configuration, reads, writes, actions and transactions share one
`%Selecto.Error{}` struct. Match `code` for the refusal identity,
`type` for the error family and `details` for safe contextual information.
Selecto-owned codes are the atoms listed by `Selecto.Error.known_codes/0`;
unknown external codes remain strings. See the
[error and configuration guide](docs/error_configuration_migration.md), which
also covers transaction rollback.

## Databases

Database-specific behaviour lives in adapter packages such as
`selecto_db_postgresql`, `selecto_db_mysql`, `selecto_db_sqlite`, and others.
Adapter support exists across multiple databases, but PostgreSQL remains the
most complete path. This package does not include SQL Server support.

Notes that differ by database:

- Writes: the [write adapter protocol](docs/write_adapter_protocol.md) covers
  portable write ownership, versioned capability preflight, and the adapter
  support matrix.
- Read clocks: for a read with no zone set, PostgreSQL and DuckDB sample the
  session zone and date (PostgreSQL leaves the sample out when nothing in the
  read uses it); SQLite and UTC-only adapters use UTC
  ([read clocks](docs/read_clocks.md)).
- Tenant scope: on MySQL and MariaDB, Selecto compares host-scope text by its
  bytes instead of under the column's collation
  ([tenant scope](docs/tenant_scope.md)).
- Database row-policy context needs an adapter that supports it, which the
  PostgreSQL adapter does. Guarded native JSON collections are for PostgreSQL
  and SQLite. Both are listed below.

## Beyond the core

- **Read clocks.** `Selecto.as_of/2` accepts ISO dates, ISO timestamps and
  symbolic read dates such as `end_of_last_month`; `Selecto.timezone/2` sets
  the calendar zone. See [read clocks](docs/read_clocks.md).
- **Streamed reads.** `Selecto.execute_stream/2` returns `{:ok, stream}` for a
  database-backed stream. PostgreSQL streams keep their database-clock sample
  and cursor on one checked-out connection. See [streamed reads](docs/streams.md).
- **Database row-policy context.** Declare trusted role/setting allow lists with
  `Selecto.DBContext.configure!/3` (or tagged `configure/3`), then pass
  `db_context: [role: name, settings: map]` to reads, streams and governed
  writes. PostgreSQL applies it in library-owned transactions and verifies it
  in caller-owned ones; adapters without database-context support refuse it. See [the context guide](docs/db_context.md).
- **Telemetry.** Optional telemetry.v1 hooks preserve native `:telemetry`
  events and units, with host-owned SDK/export and a separate read-audit sink.
  Query text is disabled by default; only an explicit compiler proof can enable
  it. See [telemetry](docs/telemetry.md).
- **Canned search pages.** Authored search pages with promoted filters and
  exact facet counts are described in the [canned-page guide](guides/canned_pages.md).
  Their reusable LiveView host lives in `selecto_views`.
- **Governed lookups.** Canonical co-domain lookups and SQL-backed selection
  eligibility are documented in the [lookup guide](docs/governed-lookups.md).
  Runtime, adapter, and frontend claims remain profile-specific.
- **Nested composition contracts.** General owned-composition and shared/join
  relationship contracts are described in [`docs/nested_composition_contract.md`](docs/nested_composition_contract.md),
  including immutable consumer projections, compatibility, target certification,
  and migration from custom nested forms or APIs.
- **Guarded native JSON collections.** PostgreSQL and SQLite subselect maps may
  opt into a trusted `:guard` that bounds rows, scalar bytes and projected
  bytes. See [guarded JSON collections](docs/guarded_json_collections.md).
- **Governed imports and record editors.** `Selecto.Importer` inspects bounded
  CSV or TSV input and previews per-row insert, update, and action intents.
  Domains may publish reusable `editors`. See
  [imports and editors](docs/imports_and_editors.md).
- **Extensions.** Selecto supports extension packages through the `:extensions`
  key on domains. See [extensions](docs/engine_configuration.md#extensions).
- **Phoenix contexts.** `Selecto.Context` removes common boundary plumbing when a Phoenix
  context uses Selecto for reads and Selecto Updato for writes. See [contexts](docs/contexts.md).
- **Document sources (experimental).** See [document shapes](docs/document_shapes.md),
  [document source queries](docs/source_query_plans.md) and
  [governed document actions](docs/updato/document_actions.md).
- **Join and OLAP guides.** [Complex join patterns](guides/complex_join_patterns.md),
  [OLAP and hierarchical patterns](guides/olap_and_hierarchical_patterns.md)
  and [advanced usage](guides/advanced_usage.md).
- **Module layers.** [Architecture](docs/architecture_layers.md) explains the
  facade, `Selecto.Advanced.*` and `Selecto.Builder.*` layers.

## Ecosystem

Use `selecto` with companion packages when you need more than the core engine:

- `selecto_views` for the Phoenix LiveView Explorer UI
- `selecto_mix` for domain generation and installation tasks
- adapter packages such as `selecto_db_postgresql`, `selecto_db_mysql`, `selecto_db_sqlite`, and others
- `selecto_db_postgresql_postgis` for spatial/map extension support

Demos and tutorials:

- `selecto_livebooks` for guided notebooks
- `selecto_northwind` for tutorial-style examples
- `testselecto.fly.dev` for a hosted demo app

Related repos: `selecto_views`, `selecto_mix`, `selecto_db_postgresql_postgis` and `selecto_test`.

## Development and verification

Run the default suite with `mise exec -- mix test`. Database-backed suites must
use `@moduletag :requires_db`; they are excluded unless
`SELECTO_RUN_DB_TESTS=1` is set or `--include requires_db` is passed. A
transitional test may use `@moduletag :skip` only when it names a linked
tracking issue and the exact condition for re-enabling the test.
`scripts/check_readme_quick_start.sh` runs the Quick Start above in a fresh
consumer project against a disposable PostgreSQL database.

Selecto includes bounded formal-verification suites for tenant query scope and
provider/consumer domain compatibility. Run `mix selecto.verify`; see
[`docs/formal_verification.md`](docs/formal_verification.md) for the exact proof
boundary and JSON artifact support. `mix selecto.functions.verify --domain MODULE`
checks registered database-function signatures against a connected database; see
[function verification](docs/function_verification.md).

## Status

Current `0.6.0` beta scope:

- core query building is usable but not stable
- generator tasks for schemas and domains and the UI are intentionally outside this package and live in companion repos; `Selecto.EctoAdapter.schema_to_domain/2` derives a domain from an Ecto schema

`CHANGELOG.md` records each release, including the breaking changes for upgrades from 0.4.x.

## License

Licensed under the [MIT License](LICENSE).
