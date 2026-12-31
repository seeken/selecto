# Selecto

Most query trouble does not start with a difficult SQL query. It starts with a perfectly reasonable request: *"Can we add the customer name to this list?"* Then finance wants the same screen grouped by month, ops wants a region filter, the CSV export drifts six months later, and an AI agent wants to query the same tables over MCP.

Before long, a codebase full of copied query modules has five definitions of "active order", three subtly different joins, and one forgotten `tenant_id` check in a background report.

**Selecto** is a governed database context layer built around a single reviewable **domain** — a root table, the joins that can be followed from it, the fields it publishes (and redacts), mandatory tenant scope, and optional write/action contracts. From that one portable contract, you handle complex database work with far less code across Phoenix LiveView Explorers (`selecto_views`), HTTP APIs, exports, and AI agents (`selecto_mcp`).

> **Status:** `0.6.0` beta. APIs are still settling before `1.0`.

## Why not just use Ecto, or SQL views + Postgres RLS?

- **Ecto (or `sqlc` / typed query builders):** Keep them for normal OLTP CRUD and static, app-owned queries whose shape is known at compile time. Selecto's zero-friction entry point is **read-only** dynamic querying where **the query shape itself is part of the product** — runtime column pickers, dynamic filters, groupings, pivots, charts, multi-tenant reporting, or AI tools locked to one contract. Derive a starting domain directly from existing Ecto schemas or database catalogs with `mix selecto.gen.domain` or `Selecto.EctoAdapter.schema_to_domain/2` + small overlays (`Selecto.Config.OverlayDSL`); writes and named actions (`SelectoUpdato`) are strictly opt-in.
- **SQL views + RLS:** Views are static projections trapped in migrations. They don't prune unused joins when a caller asks for two root columns, don't govern dynamic filters, redactions, choice sources, or query budgets, and are painful to maintain alongside application code (especially for writes). Keep PostgreSQL Row-Level Security and least-privilege DB roles underneath as defense-in-depth, and let Selecto govern the query, UI, API, and agent layer above them.
- **Zero-redeploy schema evolution:** Domains can be exported and loaded as plain, versioned JSON (`Selecto.Domain.load_json/1`). When a table evolves, publish a new domain artifact to your apps or gateways without recompiling or redeploying — older integrations stay pinned to the previous contract until they update.

**Security boundary:** Query governance is one layer, not your entire security model. Your application still owns authentication, authorization, and tenant identity — pair Selecto with least-privilege database roles and PostgreSQL Row-Level Security.

## How it fits together

- **Your app owns the connection.** Pass a connection or supervised pool to `Selecto.configure/3` with an explicit adapter module. Core `selecto` installs no database driver and sets no global default.
- **A domain is compiled, portable IR.** Derive base domains from Ecto/DB schemas with `mix selecto.gen.domain` or `Selecto.EctoAdapter.schema_to_domain/2` and keep rules in small overlays (`Selecto.Config.OverlayDSL`), or load a portable JSON contract with `Selecto.Domain.load_json/1` (validated offline via `Selecto.Domain.check/2`). Raw Elixir maps and Domain JSON are the compiled portable IR — not a hand-authoring requirement.
- **Bind tenant scope once.** `Selecto.with_tenant/2` binds your authenticated tenant to the engine for reads, writes, actions, and transactions — including derived-table `RIGHT`/`FULL` joins and `join_through` bridges.
- **Strict mode for untrusted callers.** Core `Selecto.configure/3` defaults to `:permissive` for trusted in-process Elixir callers; pass `mode: :strict` (plus `tenant_required: true` + `Selecto.with_tenant/2`) at every UI, API, saved-query, or AI boundary to fail closed against undeclared fields, raw SQL fragments, and ad-hoc joins. Both modes refuse a withheld column. See [strict mode](docs/strict_mode.md) and [security defaults & trust boundaries](https://github.com/seeken/selecto/blob/main/docs/security_defaults_and_boundaries.md).
- **Opt-in writes and named actions.** A domain without a `writes` contract refuses every mutation (`:write_policy_missing`). When enabled, `Selecto.write/1` and `Selecto.action/2` run governed mutations through bundled `SelectoUpdato`, while bespoke business workflows stay in your host language inside the same transaction (`Selecto.transaction/3`).
- **Typed errors.** Refusals return `%Selecto.Error{}` with stable atom `code` values (`Selecto.Error.known_codes/0`).

## Installation

Selecto requires Elixir `~> 1.18`. Add `selecto` and the database adapter you use:

```elixir
def deps do
  [
    {:selecto, ">= 0.6.0 and < 0.7.0"},
    {:selecto_db_postgresql, ">= 0.6.0 and < 0.7.0"}
  ]
end
```

## Quick Start

In a real application you derive the base domain from Ecto or your database (`mix selecto.gen.domain` or `Selecto.EctoAdapter.schema_to_domain/2`) and keep rules in small overlays (`Selecto.Config.OverlayDSL`), or load a versioned JSON file with `Selecto.Domain.load_json/1`. Below, the compiled IR map is written inline so you can paste the whole snippet into `iex -S mix` against a disposable PostgreSQL database (`PGHOST`, `PGPORT`, `PGUSER`, `PGDATABASE`; `PGPASSWORD` optional).

Seed two tenants into session-local temporary tables:

```elixir
{:ok, connection} =
  Postgrex.start_link(
    hostname: System.fetch_env!("PGHOST"),
    port: System.fetch_env!("PGPORT") |> String.to_integer(),
    username: System.fetch_env!("PGUSER"),
    password: System.get_env("PGPASSWORD"),
    database: System.fetch_env!("PGDATABASE")
  )

Postgrex.query!(connection, "CREATE TEMP TABLE customers (id integer PRIMARY KEY, tenant_id integer NOT NULL, name text NOT NULL)", [])
Postgrex.query!(connection, "CREATE TEMP TABLE orders (id integer PRIMARY KEY, tenant_id integer NOT NULL, customer_id integer NOT NULL, total numeric(10,2) NOT NULL, internal_cost numeric(10,2) NOT NULL, created_at timestamp NOT NULL)", [])
Postgrex.query!(connection, "INSERT INTO customers VALUES (1, 7, 'Acme'), (2, 8, 'Other Tenant')", [])
Postgrex.query!(connection, "INSERT INTO orders VALUES (1, 7, 1, 50.00, 30.00, '2026-01-01'), (2, 7, 1, 150.00, 90.00, '2026-01-02'), (3, 8, 2, 999.00, 400.00, '2026-01-03')", [])
```

Define a governed domain with tenant isolation, a redacted column, and a `customer` join — then query it in `mode: :strict`:

```elixir
alias Selecto.Expr, as: X

domain = %{
  name: "Orders",
  source: %{
    source_table: "orders",
    primary_key: :id,
    tenant_field: :tenant_id,
    fields: [:id, :tenant_id, :customer_id, :total, :internal_cost, :created_at],
    redact_fields: [:internal_cost],
    columns: %{
      id: %{type: :integer},
      tenant_id: %{type: :integer},
      customer_id: %{type: :integer},
      total: %{type: :decimal},
      internal_cost: %{type: :decimal},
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
      tenant_field: :tenant_id,
      fields: [:id, :tenant_id, :name],
      redact_fields: [],
      columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}, name: %{type: :string}},
      associations: %{}
    }
  },
  joins: %{
    customer: %{type: :left}
  }
}

engine =
  domain
  |> Selecto.configure!(connection, adapter: SelectoDBPostgreSQL.Adapter, mode: :strict)
  |> Selecto.with_tenant(7)

query =
  engine
  |> Selecto.select([X.field("id"), X.field("total"), X.as("customer.name", "customer")])
  |> Selecto.filter(X.gt("total", 100))
  |> Selecto.order_by(["created_at"])

# Inspect exact parameterized SQL (includes automatic JOIN + tenant_id = $1):
{sql, params} = Selecto.to_sql(query)

# Execute as maps (use Selecto.execute/1 when you want tabular {rows, columns, aliases}):
{:ok, orders} = Selecto.Context.all(query)
# => [%{id: 2, total: Decimal.new("150.00"), customer: "Acme"}]
# Tenant 8's $999 order is automatically excluded.

# Redacted columns are withheld from the published surface (selecting one fails before SQL runs):
redacted = Selecto.field(engine, "internal_cost")
# => nil

GenServer.stop(connection)
```

## One domain, multiple surfaces: Explorer UI & MCP

The point of declaring a domain once is what it unlocks without writing another query layer.

### 1. Drop-in Phoenix LiveView Explorer (`selecto_views`)

Pass the exact same strict, tenant-bound `%Selecto{}` engine to `SelectoViews.Explorer`:

```elixir
defmodule MyAppWeb.OrdersLive do
  use MyAppWeb, :live_view

  def mount(params, _session, socket) do
    selecto =
      MyApp.Domains.Orders.domain()
      |> Selecto.configure!(MyApp.Repo, adapter: SelectoDBPostgreSQL.Adapter, mode: :strict)
      |> Selecto.with_tenant(socket.assigns.current_tenant_id)

    {:ok, assign(socket, selecto: selecto, params: params)}
  end

  def render(assigns) do
    ~H"""
    <.live_component
      module={SelectoViews.Explorer}
      id="orders-explorer"
      selecto={@selecto}
      params={@params}
      options={[
        title: "Orders",
        default_limit: 25,
        max_limit: 100,
        query_params: true
      ]}
    />
    """
  end
end
```

That single component gives users interactive Detail tables, Aggregate & Pivot views (`ROLLUP`/`CUBE`/`GROUPING SETS`), Chart.js graphs with drilldowns back to rows, saved queries, full-result CSV/XLSX exports, and domain-declared row actions — while the browser can never submit SQL, pick `internal_cost`, or cross tenants.

### 2. Governed AI Agents over MCP (`selecto_mcp`)

Publish the same portable Domain JSON to `selecto_mcp`, and AI agents get structured discovery (`describe_domain` with caller-filtered `explorer_features`) and governed query execution (`validate_query` / `run_query`) — without ever receiving database credentials or a raw SQL tool:

```json
{
  "domain": "orders",
  "explorer": {
    "format": "selecto.explorer-query",
    "format_version": 1,
    "query": {
      "group_by": ["customer.name"],
      "select": [
        "customer.name",
        {"field": "total", "aggregate": "sum", "alias": "revenue"}
      ],
      "order_by": [{"field": "revenue", "direction": "desc"}],
      "limit": 25
    }
  }
}
```

MCP enforces trusted tenant identity, redacted-field hiding, row/byte/time budgets, and optional opt-in mutations through a preview → approval → sealed-plan → idempotent-receipt lifecycle.

### 3. Query depth & multi-language portability

For deep SQL capabilities — CTEs, lateral joins, window functions, nested `subselect` collections, time-aware queries (`Selecto.as_of/2`, `Selecto.timezone/2`), ranked full-text search, guarded actions, and Explorer DataFrames — see **`selecto_livebooks`** (runnable notebooks) and the **Selecto Query Atlas** (121 SQL patterns verified across Elixir, Go, JVM, .NET, Python, Perl, Rust, TypeScript, C/C++, and more).

## Dynamic query composition

Use `Selecto.Expr` for runtime-assembled filters and selectors, or `Selecto.ExprMacros` / `~SELECTO` for lighter Elixir-native authoring (see [expression DSL](docs/expression_dsl.md)):

```elixir
alias Selecto.Expr, as: X

query =
  engine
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

For reusable named segments, projections, orderings, and views stored as portable data, see [portable query libraries](docs/query_library.md).

## Governed writes and tenant scope

When a domain declares `source.tenant_field` and a `writes` policy, bind the authenticated tenant once on the engine:

```elixir
engine =
  Selecto.configure!(domain, connection, adapter: SelectoDBPostgreSQL.Adapter)
  |> Selecto.with_tenant(8)

engine
|> Selecto.write()
|> SelectoUpdato.insert(%{name: "Test"})
|> SelectoUpdato.execute()
```

Reads, writes, `Selecto.action/2`, and `Selecto.transaction/3` callbacks all inherit the bound tenant. Use `SelectoUpdato.preview/1` to inspect SQL and bound values before committing, or `SelectoUpdato.enforce_query/2` to turn a Selecto read eligibility query into an atomic write precondition.

## Guides & documentation

- **Technical positioning & production:** [80% declarative queries, 20% host business logic](docs/host_business_logic.md), [PostgreSQL + DuckDB workload tiering and fan-out](docs/workload_tiering_duckdb.md), [Selecto and Ash](docs/selecto_and_ash.md), [production guardrails and schema evolution](docs/production_guardrails.md), [typed field constants & DTO generation](docs/typed_field_constants.md).
- **Domains & contracts:** [domain specification](docs/domain_schema_v1.md), [developer contracts](docs/developer_contracts.md), [Domain DSL evaluation](https://github.com/seeken/selecto/blob/main/docs/domain_dsl_evaluation.md), [offline domain check](docs/domain_check.md), [named domain registry](docs/engine_configuration.md#named-domain-registry).
- **Queries & SQL shapes:** [expression DSL](docs/expression_dsl.md), [join families](docs/join_families.md), [related-row filters](docs/related_row_filters.md), [portable query libraries](docs/query_library.md), [complex joins](guides/complex_join_patterns.md), [rollups, pivots & hierarchical patterns](guides/olap_and_hierarchical_patterns.md), [read clocks](docs/read_clocks.md), [streamed reads](docs/streams.md).
- **Governance & multi-tenancy:** [security defaults & trust boundaries](https://github.com/seeken/selecto/blob/main/docs/security_defaults_and_boundaries.md), [strict mode](docs/strict_mode.md), [tenant scope](docs/tenant_scope.md), [database row-policy context](docs/db_context.md), [function verification](docs/function_verification.md), [telemetry](docs/telemetry.md).
- **Writes, actions & imports:** [SelectoUpdato overview](docs/updato/overview.md), [nested writes](docs/updato/nested_write_architecture.md), [field rules](docs/field-rules-authoring.md), [developer action guide](docs/updato/developer_action_guide.md), [confirmation by a person](docs/confirmation.md), [imports and editors](docs/imports_and_editors.md), [Phoenix contexts](docs/contexts.md).
- **Architecture & errors:** [module layers](docs/architecture_layers.md), [error and configuration guide](docs/error_configuration_migration.md), [adapters](docs/engine_configuration.md#adapters), [write adapter protocol](docs/write_adapter_protocol.md).

## Companion packages

- **`selecto_views`** — Phoenix LiveView Explorer UI (tables, pivots, charts, exports, canned search pages, dashboards)
- **`selecto_mcp`** — Independently deployable Model Context Protocol gateway for governed agent queries and approved mutations
- **`selecto_mix`** — Mix generators for deriving domains from Ecto schemas or databases, overlays, and docs/diagrams
- **`selecto_ash`** — Derive Selecto domains from Ash resources and bridge `Ash.can/3` capability checks
- **`selecto_livebooks`** — Runnable Livebook workbooks covering queries, tenant reads, actions, and Explorer DataFrames
- **Adapters** — `selecto_db_postgresql` (most complete path), `selecto_db_sqlite`, `selecto_db_mysql`, `selecto_db_mariadb`, `selecto_db_duckdb`, and PostgreSQL extensions such as `selecto_db_postgresql_postgis`

## Testing, fuzzing, and state-space checks

Use `mise run test:fast` for everyday changes. It runs the same offline query
validation, SQL parameter, tenant and write authorization tests as branch and
pull request CI. `mise run test` still runs the wider suite without live services.

The 48-hour run on beep uses `mise run test:full`. This enables every ExUnit
database suite and runs both bounded checks, even if ExUnit fails. Supply
disposable PostgreSQL, MySQL and MariaDB instances with `SELECTO_POSTGRES_HOST`
and `SELECTO_POSTGRES_PORT`, and the corresponding `SELECTO_MYSQL_*` and
`SELECTO_MARIADB_*` settings. Set each server's `_USER`, `_PASSWORD` and
`_DATABASE` as needed. SQLite runs in memory by default. Check out
`../selecto-protocol` or set `SELECTO_PROTOCOL_PATH` so the fixture comparisons
run. Manual CI retains `mix precommit` and the performance checks.

Selecto leans on several complementary layers of automated testing:

- **Unit, security, and live database suites:** `mix test` covers SQL generation, strict mode, tenant isolation, and SQL-injection regressions (`test/sql_injection_regression_test.exs`). Database-backed suites are tagged `@moduletag :requires_db` and run against an ephemeral RAM-disk PostgreSQL (`mise run pg:ram:start`, `mise run test:db`, `mise run check:readme`, then `mise run pg:ram:stop`). For another server, set `SELECTO_RUN_DB_TESTS=1`, `SELECTO_POSTGRES_HOST` and `SELECTO_POSTGRES_PORT`; `SELECTO_POSTGRES_USER`, `_PASSWORD` and `_DATABASE` are optional. Without a host and a port these tests fail before they connect.
- **Property tests (`StreamData`):** `test/property/` generates randomized query specs and operations to verify deterministic `to_sql/1` output, parameter/placeholder alignment, builder immutability, predictable rejection of invalid fields, and deterministic registered-function type resolution.
- **Domain parser fuzzing:** `MIX_ENV=test SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE=1 mix run scripts/fuzz_domain_check.exs 60000` runs 60,000+ deterministic scalar/container mutations against the JSON domain checker and loader to verify fail-closed verdicts, parity, and fingerprint stability.
- **Bounded exhaustive state-space checks:** `mix selecto.verify` and `mix selecto_updato.verify` exhaustively evaluate finite state matrices and short API traces across tenant scope, strict/permissive composition, contract compatibility, and write/capability boundaries, exiting non-zero with reproducible counterexamples (see [state-space check scope](docs/formal_verification.md)).
- **Live SQL function signature checks:** `mix selecto.functions.verify --domain MODULE` validates registered SQL function signatures against a live database.

## License

Licensed under the [MIT License](LICENSE).

`selecto`, `selecto_views`, `@selecto/typescript`, and `@selecto/cloudflare` are MIT-licensed; the optional offline browser sync package (`selecto-browser-domain-store`) uses `LicenseRef-O-Saasy`.
