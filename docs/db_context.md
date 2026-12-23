# Database row-policy context

Selecto carries a role and setting strings to PostgreSQL row-level security
policies. The host authenticates callers and verifies tokens. Selecto does not
parse JWTs or grant tenant authority from a request setting.

Declare trusted configuration when constructing a runtime for an existing pool:

```elixir
runtime = Selecto.DBContext.configure!(SelectoDBPostgreSQL.Adapter, pool,
  allowed_roles: ["app_user"],
  allowed_settings: ["app."],
  db_context: :required,
  tenant_binding: %{setting: "app.tenant_id"})

query = domain
  |> Selecto.configure!(runtime)
  |> Selecto.with_tenant(7) # source.tenant_field must be declared
  |> Selecto.select(["id"])

context = [role: "app_user", settings: %{"app.tenant_id" => "7"}]
{:ok, {rows, columns, aliases}} = Selecto.execute(query, db_context: context)
{:ok, stream} = Selecto.execute_stream(query, db_context: context, max_rows: 100)
Enum.to_list(stream)

operation = query |> Selecto.write() |> SelectoUpdato.filters([{"id", 1}])
  |> SelectoUpdato.update(%{name: "changed"})
SelectoUpdato.execute(operation, db_context: context)
```

For direct adapter runtime reads and streams, use
`Selecto.DBContext.execute(runtime, sql, params, options)` and
`Selecto.DBContext.stream(runtime, sql, params, options)`. These entry points
perform the same backend and required-context refusals before adapter dispatch.

The PostgreSQL adapter's `connect/1` also accepts these four trusted options
alongside Postgrex connection options. With declarations it returns a
`Selecto.Runtime.Context`; pass it directly to `Selecto.configure!/2`.
`Selecto.DBContext.configure!/3` does not open or own a host pool.
Connection options passed to `Selecto.configure!/3`, including `pool: true`,
accept the same declarations; core retains them before constructing the pool.
For direct `ConnectionPool.start_pool/2`, construct the pool first and wrap
`{:pool, pool_ref}` with `Selecto.DBContext.configure!/3`. Declarations
remain attached when rebinding an engine with `Selecto.with_runtime_connection/2`.

Nothing is allowed by default. Roles match exactly. Settings match exact names
or prefixes ending in `.`, using ASCII case folding for declarations, requests
and binding names. Colliding request aliases are refused; role names stay exact. The reserved settings `role`,
`session_authorization`, `transaction_read_only`, `statement_timeout`, and
`client_encoding` are always refused, including case variants. Values must be
UTF-8 setting strings without NUL; JSON is encoded explicitly by the caller.
Empty or missing context under `:required` refuses reads, streams and governed
writes before dispatch. The default is `:optional`. Context reads bypass result
caching so each execution evaluates the database policy. Context does not alter
compiled query/cache identity.

Tenant binding requires equality with an independently trusted engine tenant.
Missing, malformed or differing values refuse `db_context_tenant_mismatch`.
A write needs that tenant on its root as well: a table whose policy reads a tenant
column declares it as `tenant_field`, and one that all tenants share has
[`writes.scope.shared`](tenant_scope.md#a-table-that-all-tenants-share).
JSON settings support a dotted object path:

```elixir
runtime = Selecto.DBContext.configure!(SelectoDBPostgreSQL.Adapter, pool,
  allowed_roles: ["authenticated"],
  allowed_settings: ["request.jwt.claims"],
  tenant_binding: %{setting: "request.jwt.claims", path: "app_metadata.tenant_id"})
context = [role: "authenticated",
  settings: %{"request.jwt.claims" => Jason.encode!(verified_claims)}]
```

This is also a Supabase configuration example. The host supplies already
verified claims, declares only the roles it needs, and grants the login role
permission to SET those roles. Use unnamed application prepared statements
when required by a transaction-mode pooler such as Supavisor. In policies,
`(select auth.uid())` permits evaluation once per statement where appropriate.
There is no Supabase-specific library behavior.

## Transaction ownership

The PostgreSQL adapter checks `DBConnection.status/1` on the checked-out handle,
including a host's raw BEGIN. Ecto uses its checked-out connection/transaction
state. A library-owned read begins READ ONLY unless its generated query locks
rows; it applies context in its first parameterized SELECT and rolls back.
A write begins at READ COMMITTED, admits context before protected-state loading
or DML, and commits or rolls back. Single, batch, graph, prepared and built-in
action writes share this boundary. Streams pin one physical connection until
exhaustion or close and roll back; close abandoned streams promptly.

Inside a caller-owned transaction, Selecto reads `current_user` and every
supplied setting with `current_setting(name, true)` and refuses
`db_context_mismatch` before dispatch. It never sets role/settings there or ends
the caller's transaction. A requested statement timeout shares the admission
SELECT, is armed only on a match, and is restored afterwards. `Selecto.transaction/3` also admits its context before invoking its callback:
an existing host transaction is checked before callback writes or savepoints.
Pass execution context explicitly to each nested read/write; a different request
is checked against the active transaction and refused. A Postgrex
transaction handle can stream synchronously on its owning process with a
matching context. The host must retain the handle and keep its context unchanged
through enumeration. Pool-based streams in caller transactions retain their
existing refusal because their producer cannot safely borrow the caller's handle.

Role admission rejects superuser, BYPASSRLS, nonexistent roles and unavailable
SET-role permission. Settings-only contexts also require a safe effective role.
A bounded cache retains successful checks per configuration and physical holder;
its SQL still compares the live backend PID and session login before accepting a
hit. Reconstruct runtimes after changing role attributes or grants. A safe role
can still own a table and bypass its policy unless FORCE ROW LEVEL SECURITY is
set: use separately owned protected tables and appropriate grants.

## Refusals, privacy and exchanges

Adapters without an implemented transaction-local row-policy mapping (including
SQLite, MySQL, MariaDB, DuckDB, SQL Server and Oracle) refuse nonempty context with
`unsupported_feature`; required omissions refuse `db_context_required`.
Use `Selecto.DBContext.configure!/3` for their trusted declarations.
Other codes are `invalid_db_context`, `db_context_role_refused`,
`db_context_tenant_mismatch`, `db_context_mismatch`, and sanitized
`db_context_refused`. Admission failures omit SQL, setting values, claims,
connection strings and raw database diagnostics.

Portable telemetry may emit only `selecto.db_context.role`; read audit may emit
only `db_context_role`. Settings never enter those records.

Postgrex cannot bind parameters in a multi-command BEGIN/SELECT query. The
adapter sends BEGIN followed by one bound admission SELECT; no request value is
interpolated. Setting names and values use two text arrays, so adding settings
adds no exchanges. Generated reads normally run bare and need a transaction
frame when context is requested. Native socket-send tests measure these costs;
the work report records reads, writes, streams and caller transactions.
The DX profiles certify the enumerated synthetic fixtures, not authentication,
arbitrary policies, every pooler or concurrent host mutation.

## Admission on inspection paths

`Selecto.DBContext.configure/3` returns `{:ok, runtime} | {:error, error}`;
`configure!/3` returns the runtime and raises on invalid declarations. Unknown
or duplicate declaration keys and duplicate request keyword keys refuse
`invalid_db_context`. An optional `role: nil` behaves like an omitted role.

Trusted declarations may also be passed in the third argument to
`Selecto.configure/3`. Declare them in one place: supplying declarations both
there and on the connection/runtime refuses `invalid_db_context`.

`Selecto.explain/2`, `explain_analyze/2`, write/action previews, and dry runs
perform the same required-context, backend and tenant admission as execution.
Pass `db_context:` to explain and preview calls explicitly. A dry run without
execution options refuses when context is required; use `preview/3` with options.
Preview metadata/state reads run on a pinned connection under context. Owned
preview transactions roll back; borrowed ones verify before catalog access and
preserve host work. A tenant binding also refuses an absent context in optional
mode.

Adapters enforcing execution deadlines run reads in the caller process,
including metadata/count/sum and reads with hooks or caching, so Ecto transaction
ownership remains intact. PostgreSQL raw adapter calls cannot supply undeclared
`db_context:`; wrap the connection with `configure!/3` first. Direct declared
runtime transactions and previews validate their context too.

Ecto admission uses its pinned Postgrex handle so private setup binds never
reach the Ecto query logger or telemetry. The fallback disables both logging and
query events. Normal application query telemetry remains available. The role
cache is supervised, uses 1,024 fixed ETS slots with concurrent reads/writes,
and skips caching if DBConnection's physical-holder layout is unrecognized;
SQL admission still verifies the live login and backend identity.
