# Portable write adapter protocol

This document describes the Selecto 0.6.0 beta portable write contract.
The `SelectoUpdato` modules below are bundled inside core Selecto.

## Ownership

`selecto_updato` validates domain-governed intent and emits a database-neutral
`Selecto.Write.Command`, `Batch`, or `Graph`. Core `selecto` validates that
portable value, validates the adapter's versioned capability report, and fails
before dispatch if the adapter cannot preserve every requested semantic. The
configured `selecto_db_*` adapter owns SQL generation, bound parameters, the
native driver, connection affinity, transactions, returning values, logical
affected-row normalization, and rollback.

## Governed execution boundary

Every write executes through the governed entry point. `selecto_updato`
validates the exact command, batch, or graph against the governing domain's
`writes` contract each time it executes, then issues a single-use
`Selecto.Write.Authorization` bound to exactly that payload and passes it to
`Selecto.Write.execute/3` (or returns it from its preparation for
`Selecto.Write.execute_prepared/3`). The authorization is opaque, valid once,
valid only for that payload, and valid only in the issuing process; only the
governed entry point can issue one.

`Selecto.Write.execute/3`, `Selecto.Write.execute_prepared/3`, and every
adapter's `execute_write/3` and `execute_prepared_write/3` refuse a write
without a matching authorization with `:ungoverned_write`, before any
statement runs. An adapter's `execute_write/3` calls
`Selecto.Write.Authorization.require_for/2` and delegates to
`execute_write_unsafe/3`; `execute_prepared_write/3` wraps the preparation with
`Selecto.Write.Authorization.governed_preparation/1` and delegates to
`execute_prepared_write_unsafe/3`.

The `*_unsafe` functions (`Selecto.Write.execute_unsafe/3`,
`Selecto.Write.execute_prepared_unsafe/3`, and the adapter callbacks of the
same names) skip domain governance. They exist for trusted tooling and adapter
tests only. Application code, request handlers, examples, and READMEs use
`SelectoUpdato`.

A domain without `writes.operations` fails every write with
`:write_policy_missing`; a domain without `writes.fields` fails every write
except a delete the same way. There is no permissive mode. Previews need no
authorization because they never execute; `SelectoUpdato.preview/3` runs the
same governance pipeline as execution.

No layer requires an Ecto Repo, schema, changeset, or application Ecto
configuration. An adapter may offer an optional integration, but native driver
connections remain sufficient.

```text
domain policy -> selecto_updato -> Selecto.Write value + authorization
                                      |
                              selecto preflight
                                      |
                              selecto_db adapter (consumes authorization)
                                      |
                          native driver and database
```

## Versioned capabilities

Every write adapter reports `protocol_version: 1`. Core derives requirements
from the concrete write value:

- a command requires its operation and operation-specific returning when used;
- a batch also requires transactions and atomic batch execution;
- a graph also requires transactions and graph execution, plus generated keys
  for bindings and operation-specific returning for requested root results.

Missing or incompatible capability metadata returns a structured
`Selecto.Write.Error` before the adapter preview or execution callback runs.
The code is `:write_capability_missing`, `:write_protocol_mismatch` for another
protocol version, or `:write_not_supported` for an adapter without the callback.
`affected_rows` always means logical rows matched and authorized by the
governed command, not a database's physical changed-byte count.

Execution failures cross the portable boundary only as sanitized adapter and
reason categories. Driver exception structs, connection handles, SQL text, and
bound values are not retained in `Selecto.Write.Error.details`; adapters should
add portable constraint codes deliberately rather than forwarding driver data.

### A failed COMMIT

An adapter that owns the transaction of a write separates two failures of `COMMIT`:

- The database refused it, for example for a deferred foreign key or a serialization
  failure. Roll back, and return the error that the same refusal has at a statement.
  `COMMIT` answered with `ROLLBACK` is a failure too.
- There is no definite answer: the connection was lost, a time limit passed, or the error
  does not say what became of the transaction. Return
  `Selecto.Write.Error.transaction_outcome_unknown/0`, do not use the connection again
  and never repeat the write. When in doubt, this is the answer.

A connection that is lost before `COMMIT` was sent is an ordinary failure. In a transaction
of the host the adapter sends no `COMMIT`, and a lost `RELEASE SAVEPOINT` is an ordinary
connection error. `transaction/3` may return the driver's error of a `COMMIT`:
`Selecto.transaction/3` gives a connection error or time limit after the callback the same
code.

### Prepared candidate-state writes

An adapter that reports `prepared_candidate_state: true` implements the
optional `execute_prepared_write/3` callback. It opens the transaction first
and supplies the trusted preparation function with a loader accepting either
`%Selecto.Write.CandidateRequest{}` and returning
`%Selecto.Write.CandidateState{}`, or `%Selecto.Write.RecordRequest{}` and
returning `%Selecto.Write.RecordState{}`. The record form names one scoped
root update predicate and its required fields; PostgreSQL locks and loads
exactly one root row before Updato merges stored values with submitted changes.
For a nested child, the request's `ownership` names the parent's command, its key
and the child's key to it. The loader must find the parent by that command's
predicate first and look the child up under its key, or answer that no row matches:
a child of any other parent is neither read nor locked.
The adapter then validates the resulting portable command, batch, or graph
against its capability report, executes it, installs committed effects, and
commits or rolls back.

The PostgreSQL loader compiles the scoped parent command predicate, requires
exactly one parent, locks it with `FOR UPDATE`, and loads the child rows through
the Domain-authored relationship key in deterministic identity order. It asks
for one row beyond the finite bound so overflow rejects rather than truncates.
Two prepared candidate writers for the same parent therefore serialize, and
the second loader observes the first writer's committed state. Optimistic child
fields remain in the emitted write predicate; a stale value causes exact
cardinality failure and transaction rollback.

This capability also covers a prepared governed nested update or delete whose
portable graph carries `membership_parent_lock`. PostgreSQL locks that graph's
scoped root before execution even if its rules never invoke the candidate
loader. That gives graph-backed full-set, replacement, append, delete, link,
and unlink forms the same membership mutex as candidate writers. Raw portable
graphs, direct SQL, and other bypassing writers remain outside this guarantee.
Database-native constraints remain a separate strategy and capability claim.

### Document shape refinements

The experimental single-document action profile attaches a typed
`Selecto.Write.DocumentMutation` to `Command.metadata.document`. The existing
identified-element increment and the root scalar-patch profile are separate;
they cannot be mixed in one command.
`DocumentMutation.capabilities/0` preserves the original required capability
list. `capabilities/1` also derives requirements from the mutation's optional
`shape_features`, which defaults to `[]` for existing shapes.

An approved release with any root or child scalar-array refinement contributes
`"scalar_array"` through `ShapeRelease.features/1`. Updato carries that exact
list into the governed mutation; core then requires `:document_scalar_array`
from the write adapter. The adapter must compare the declared features with
the actual approved release and preserve those shape checks atomically. This
closes a compatibility gap for writes targeting newer shapes; it grants no new
write operation or writable path. Unknown or duplicate feature names are invalid.

### Root scalar patches and selected postimages

A root patch contains 1–8 exact portable entries:

```elixir
[
  %{op: :set, path: ["title"], value: "Updated"},
  %{op: :unset, path: ["schedule", "due_at"]}
]
```

`DocumentMutation.root_patch?/1` identifies this profile without granting its
validity. `validate/1` rejects additional entry keys, unsafe paths, duplicate or
overlapping paths, and writes overlapping identity, tenant, version, or receipt
storage. `scalar_value?/1` accepts UTF-8 strings of at most 16,384 bytes,
integer53, booleans, canonical ObjectIds, and null. Floats, arbitrary objects,
arrays, native structs, and the Missing sentinel are outside this profile.
`scalar_value_bytes/1` returns `{:ok, bytes}` for valid values: raw string bytes
or canonical JSON bytes for the other scalars. Set values total at most 65,536
bytes; unset contributes zero. Tagged set values require the `"object_id"`
shape feature even when the selectors are strings.

Core derives `:document_set` and `:document_unset` from actual entries. The
existing `capabilities/0` result, mutation struct fields, deterministic increment
hashes, and receipt encoding remain unchanged. Root patches use `returning:
:none` or 1–16 distinct safe string field IDs, in authored order. They reject
`:all`, empty lists, and native paths. Returning a list derives both
`:document_postimage` and `{:returning, :update}`, even if the caller supplies
no required capabilities. Existing element returning remains subject to the
adapter's previously unsupported profile.

The action layer resolves published root fields and verifies explicit write and
returning grants. It also protects discriminator and server-managed paths,
requires nullable fields for set-null and missing-preserve fields for unset,
and enforces each declared scalar type. The adapter must verify these policies,
require existing plain-object intermediate parents, validate both the complete
original and candidate document including owned-object refinements, and apply
the patch, version, receipt, and durable effects in one conditional atomic write.
This portable core contract alone does not prove that a database implements it.

`Selecto.Write.DocumentPostimage` validates the persisted `receipt.postimage`
cells. The ordered projection contains exact string-keyed entries:

```elixir
projection = [
  %{"id" => "title", "type" => "string", "nullable" => false, "missing" => "reject"},
  %{"id" => "due_at", "type" => "string", "nullable" => true, "missing" => "preserve"}
]

cells = [
  %{"field" => "title", "present" => true, "value" => "Updated"},
  %{"field" => "due_at", "present" => false}
]
```

Projection types are string, integer, boolean, or object_id. Every cell has
exactly the displayed keys; a present null includes `"value" => nil`, while
an absent cell has no value key. `validate(cells, projection)` returns `:ok`
or a sanitized write error. `decode/2` returns `{:ok, [row_map]}`, converting
absent cells to `Selecto.Document.Missing` and preserving null and ObjectId tags.
The row map uses the projection's field IDs.

`budget(cells)` returns `{:ok, bytes}` for syntactically valid cells, including
valid cells whose budget exceeds the limit. The conservative formula is 64 plus
256 per cell, plus six times each field ID's UTF-8 bytes, plus six times each
string value's UTF-8 bytes. `validate/2` and `decode/2` require at most 16,384.
This bounds JSON escaping without depending on the adapter's JSON implementation.
The adapter must enforce it before committing. Replays decode the originally
persisted cells, including after later successful edits; a separate read of the
current document is not an equivalent result.

## Default-branch capability matrix

This table summarizes the executable `write_capabilities/1` reports and suites
in this workspace; the maps in adapter code are the source of truth.

| Adapter | Flat writes | Returning | Atomic batch | Generated-key graph | Native upsert strategy |
| --- | --- | --- | --- | --- | --- |
| PostgreSQL | yes | `RETURNING` | yes | yes | conflict upsert; PostgreSQL 17 MERGE for eligible sync |
| DuckDB | yes | `RETURNING` | yes | yes | `ON CONFLICT`; ordered graph fallback |
| SQLite | yes | SQLite 3.35+ | yes | SQLite 3.35+ | `ON CONFLICT` |
| SQL Server | yes | `OUTPUT` | yes | yes | `MERGE WITH (HOLDLOCK)` |
| MariaDB | yes | no portable arbitrary returning | yes | no | `ON DUPLICATE KEY UPDATE`; one declared target only |
| MySQL | yes | no | yes | no | `ON DUPLICATE KEY UPDATE`; one declared target only |

MariaDB and MySQL reject graph or returning requests rather than constructing a
weaker multi-statement imitation. DuckDB reports MERGE availability for
diagnostics but does not advertise portable MERGE execution because its current
prepared driver path cannot bind MERGE parameters safely.

MySQL and MariaDB accept upsert only when Updato metadata proves that the domain
declares one matching conflict target. Their native syntax cannot name a target
constraint, so zero- or multi-target contracts fail closed rather than risk
activating the update arm through a different unique index.

For every adapter, a tenant-scoped Updato domain must include its tenant field
in each upsert conflict target. The trusted tenant value is also an insert
assignment, so both conflict selection and the insert arm remain tenant-bound.

## Verification boundary

Core's bounded `selecto.write_capability_preflight.v1` model checks 30 finite
states and 90 invariants. It proves fail-closed dispatch only within that model.
It does not prove SQL, drivers, database engines, triggers, constraints,
transactions, concurrency, or external side effects.

DuckDB and SQLite have local live execution tests. PostgreSQL retains its
separate live matrix. SQL Server, MariaDB, and MySQL currently have compiler and
callback suites in this workspace; their external-service concurrency and
trigger matrices remain release gates.
