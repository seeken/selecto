# 0.6.0 beta: errors, configuration and transaction migration

This 0.6.0 beta includes breaking error and construction changes. Install
core (including bundled SelectoUpdato), PostgreSQL adapter and API host together.

Replace direct construction:

```elixir
engine = Selecto.configure!(domain, MyApp.SelectoPool,
  adapter: SelectoDBPostgreSQL.Adapter)
```

For recoverable construction, use tagged results and the JSON loader:

```elixir
with {:ok, json} <- File.read("orders-domain.json"),
     {:ok, domain} <- Selecto.Domain.load_json(json),
     {:ok, engine} <- Selecto.configure(domain, MyApp.SelectoPool,
       adapter: SelectoDBPostgreSQL.Adapter) do
  scoped = Selecto.with_tenant(engine, 7)
  scoped |> Selecto.select(["id"]) |> Selecto.execute()
end
```

The host supervises the pool and supplies a valid domain declaring its tenant
field. `load_json/1` accepts schema 1 and schema 2 documents and returns the
runtime domain consumed by `configure/3`; the inspection/validation envelope
returned by `validate_json/1` is a separate result. JSON identifiers remain
strings, and the loader creates no atoms from them. Loading opens no connection.
`configure_registered/3` and
`configure_registered!/3` provide the same safe/bang choice for registries.
`from_ecto/3` retains its raising construction contract. Invalid built-in
programmer options raise `NimbleOptions.ValidationError`/`ArgumentError` in both
variants; adapter/provider extension options keep their existing passthrough.

Match `%Selecto.Error{code: :missing_tenant_scope}` at read, write, action,
configuration and transaction boundaries instead of matching a write-specific
struct or inspecting message text. `type` retains its prior family, and safe
`details` keep their established wire meaning. Known codes use a finite native
mapping; unknown external codes remain strings, without atom creation. The
legacy required-read wire spelling `tenant_scope_missing` maps to native
`:missing_tenant_scope` while its wire `details.code` is unchanged. Internal
compiler/adapter-port error structures are implementation details. Bang
construction and lazy stream failures raise `Selecto.Error` as well.
`SelectoUpdato.validate_domain/1` now returns the public error, and
`validate_domain!/1` raises that same error. `Selecto.Error.known_codes/0`
lists Selecto-owned atom codes; driver conditions such as
`"serialization_failure"` remain strings. `Selecto.Error.to_exception/1`
is deprecated: use `normalize/1` or raise an already-normalized error directly.

Use explicit rollback when your callback wants to abort:

```elixir
Selecto.transaction(scoped, fn tx ->
  case tx |> Selecto.write() |> SelectoUpdato.insert(%{"label" => "New"})
          |> SelectoUpdato.execute() do
    {:ok, receipt} -> receipt
    {:error, error} -> Selecto.rollback(tx, error)
  end
end)
```

`{:error, value}` returned by a callback alone is an ordinary callback value:
it commits and returns `{:ok, {:error, value}}`. A failed public operation on the
transaction engine marks its own scope failed, even if its error was ignored;
that transaction rolls back and returns its first typed refusal. A failed nested
transaction also marks its parent. Failures on unrelated engines and refusals
from configuration do not mark the transaction. Host raises,
throws and exits propagate unchanged after rollback. Commit is attempted once;
a timeout or connection loss does not cause a write to be replayed. If the
callback completed but the connection or timeout prevented a commit response,
code and type are `:transaction_outcome_unknown` and the details are
`%{transaction_state: :unknown}`: the write may have been saved. A `COMMIT` that the
database refuses, for example for a deferred foreign key, has the error of that refusal,
and nothing was saved. An explicit adapter unknown code is retained.

`Selecto.rollback(tx)` uses the default reason `:rollback`. A typed
`Selecto.Error` reason returns unchanged; other host terms return in
`details.reason`, with code `:rolled_back` and type `:transaction_rollback`.
These native host reasons are not a canonical wire payload.

Use the transaction engine and its streams only in its callback process and
lifetime. Selecto checks this before public I/O and whenever stream enumeration
starts or resumes. A typed stream failure marks that stream's transaction scope
before it is re-raised, so rescuing the exception cannot commit earlier writes. Native Postgrex/DBConnection cancellation releases
or discards the driver connection before reuse; lazy streams require adapter
support and own their cursor while enumerated. Halt streams through normal
Enumerable control flow so teardown runs. The host retains connection/pool
ownership. A transaction scope synchronously halts its outstanding suspended
streams before commit or rollback. Their finalizers run in the owning process;
escaped continuations remain refused and cannot reset a later query's guards.
A cleanup failure triggers rollback; an existing callback failure or refusal
keeps precedence. Transaction reads bypass the shared result cache even when
`cache: true` is requested: they see their own writes and cannot publish
uncommitted rows to later reads. No async facade or process-global driver
settings are introduced.

Transaction reads and registered execution hooks run in the owning callback
process, including metadata and aggregate reads. Selecto passes the remaining
deadline to the adapter and checks elapsed time on return. Prompt interruption
requires adapter/driver timeout support; adapters without it do not gain a hard
timeout from a separate task that cannot own the transaction.

Projection/filter composition, required/tenant predicates, exact native values,
canonical JSON/export bytes, write grants and command snapshots keep their
existing contracts. This migration does not remove importer copying.

Third-party transaction adapters must implement the optional `rollback/2` port
alongside `transaction/3` to support `Selecto.transaction/3`. The rollback port
must abort through the native driver and return the opaque reason unchanged
from its enclosing transaction only after cleanup. Adapters without both ports
receive `:unsupported_transaction` before the callback runs.
