# Selecto telemetry contract

Selecto emits vendor-neutral `:telemetry` events. Applications may attach any
compatible Elixir integration; Selecto has no required metrics, tracing, or
error-reporting vendor.

Canonical version 1 events use `[:selecto, :telemetry, ...]`. Every public
operation emits `:start` and exactly one observed `:stop` or `:exception` while
the owning BEAM process remains alive. Durations and system/monotonic times use
native time units. Missing measurements are omitted rather than reported as
zero.

The operation events are:

* `[:selecto, :telemetry, :operation, :start]`
* `[:selecto, :telemetry, :operation, :stop]`
* `[:selecto, :telemetry, :operation, :exception]`

Each database dispatch also emits the corresponding lifecycle under
`[:selecto, :telemetry, :adapter, ...]`. An adapter stop may include a row
count. The adapter event measures Selecto's adapter call; it does not claim to
separate driver queue, network, server, and decode time.

SQL compilation and result conversion emit lifecycles under `:compile` and
`:transform`. Cache-enabled execution emits one
`[:selecto, :telemetry, :cache, :lookup]` event with `count: 1` and the bounded
`cache_result` metadata value `:hit` or `:miss`.

Metadata contains only the versioned safe envelope: `schema_version`, an opaque
`operation_id`, `operation_kind`, adapter name, bounded `outcome` and
`error_category`, and the standard opaque `telemetry_span_context`. A successful
row-returning operation may include `row_count` on stop. IDs are correlation
fields and must not be metric tags.

SQL, parameters, result values, connection configuration, database error text,
tenant/user identifiers, and raw exceptions are excluded. Applications that
capture raised exceptions own that separate policy and must redact them for the
chosen error service.

Supported operation kinds include `execute`, `execute_with_metadata`, `count`,
`execute_one`, and `stream_open`. A stream-open success means a stream handle
was returned; it does not mean enumeration completed. Actual enumeration emits
`[:selecto, :telemetry, :stream, :start]` followed by `:stop` with
`stream_result: :completed/:cancelled`, or a sanitized `:exception`. Stop and
exception measurements include the number of rows delivered. An unconsumed or
suspended-and-abandoned stream has no false terminal event; consumers should
expire incomplete observations operationally.

Hosts may configure a module implementing
`Selecto.Telemetry.ContextProvider` under
`config :selecto, :telemetry_context_provider, MyProvider`. Selecto captures,
attaches, and detaches that optional context around its supervised task
boundaries. Callbacks must be local, fast, and must not perform network I/O.
Callback failures are isolated and do not change query behavior.

Legacy `[:selecto, :query, ...]` and `[:selecto, :cache, ...]` events remain for
compatibility. High-risk SQL text, cache keys, arbitrary analysis details, and
raw error terms are excluded from their default producers. Their names,
metadata, and units remain outside the canonical contract; new integrations
should consume canonical events only.

The packaged `priv/telemetry_events.json` file provides a machine-readable
inventory for tooling. Companion packages emit their own canonical namespaces,
including PostgreSQL transaction, Updato operation, Components action, Ledger,
and Operations gateway events.

## telemetry.v1 portable binding

`Selecto.Telemetry.Runtime` is an optional, local binding over these canonical
lifecycles. It adds no dependency. The host installs callbacks, SDK/bridge,
queued processors and exporter. Never subscribe to canonical and legacy events
for the same accounting. Native hooks retain native time units; portable spans
and histograms use `System.convert_time_unit/3` to seconds. `:adapter` maps to a
CLIENT execute span. Cache lookup projects the canonical point at zero duration.

```elixir
alias Selecto.Telemetry.Runtime
Runtime.scope(%{
  observer: &MyQueuedBridge.record/1,
  surface: "library",
  domains: %{"public_items" => approved_fingerprint},
  domain: "public_items", fingerprint: approved_fingerprint,
  fields: ["id"], tables: ["public_items"],
  profiles: ["selecto.read.v1"],
  audit: &MyAuditQueue.enqueue/1,
  audit_metadata: &MyHost.fresh_audit_metadata/0,
  validated_intent: value_free_authorized_projection
}, fn -> Selecto.execute(query) end)
```

The domain/fingerprint registry and field/table/profile lists are trusted host
configuration, never request metadata. The host sets `domain` and
`validated_intent` only after authorization and intent validation. The audit
metadata callback supplies fresh opaque `audit_id`, opaque `actor_ref` and UTC
`occurred_at`; optional `intent_hmac` is host-owned. Audit callbacks are independent
of trace sampling. They promise one attempt, with isolated failures, and no
storage guarantee. Streams attempt terminal audit only on completion, explicit
halt/cancellation or error. No audit is invented for a returned handle or
abandoned enumeration. The `Projection` module removes operands, unknown fields
and unknown profile names before delivery. Host scopes must not be included in
its public input projection.

Observer records are immutable span/metric maps. Start observations have
`state: "open"`; a bridge should track by span ID and finish on `state: "ended"`.
They contain only typed attributes. `enrich/2` accepts no arbitrary map, including
values disguised under recognized keys. Exceptions have bounded category/type;
raw messages, terms, stack traces, status descriptions and native opaque span
contexts never enter portable records. Histograms contain raw seconds. Metric
labels exclude IDs, domain aliases/fingerprints, summaries, query text and hashes.
A count scalar's portable cardinality is one; its native `row_count` remains
compatible. Delivery is recorded once at the read operation, incrementally for
streams, with affected write rows excluded. Unknown encoded bytes stay absent.

`Runtime.run/3`, `start/2`, `activate/2`, `finish/2`, `snapshot/1`, `resume/3` and
`release/1` support explicitly owned lifecycles. Hosts use typed `domain/3`,
`shape/2`, `database/4`, `fail/5`, `delivered/3`, `validated/2`, `write_result/3`,
`http_status/2` and `rpc_error/2`, rather than copying arbitrary metadata.
Manual asynchronous lifecycles must be released by their owner. `capture/0` and
`attach/2` capture/restore the process-local binding and W3C context; Selecto's
supervised tasks and lazy streams use them automatically, alongside the optional
`ContextProvider` capture/attach/detach callbacks. Unsupervised host tasks require
explicit capture. Suspended stream continuations retain their captured parent,
even after that parent ends and when resumed in another task. Abandonment leaves
an open span; no termination is fabricated.

`TraceContext.extract/1` validates W3C IDs, versions, flags, duplicate headers and
tracestate. `with_context/2` restores prior context on every completion path.
`inject/2` writes HTTP headers; `inject_mcp/2` writes `params._meta`. Stale context
and baggage are removed. MCP `params._meta` is the only MCP extraction carrier;
a valid metadata parent wins over ambient HTTP, which becomes a link. Invalid
context never rejects work. A valid unsampled context still supplies its trace
ID; metrics and audit remain active. Without an observer, no portable span is
exported. A host OTel `ContextProvider` supplies capture/attach/detach; its optional
bridge is responsible for enriching an already existing host HTTP span instead
of exporting a second server span. `Boundary.http/6` also reuses an active
Selecto HTTP boundary.

Query text is absent by default. `capture_query_text: true` admits only a
`QueryText` compiler proof, rechecked against the host's public field/table
registries before observer delivery. The native read dispatcher reconstructs a
small plain public projection grammar and compares exact compiler output;
filtered, computed, nested, limited, raw or otherwise unknown native forms omit
text. The explicit small compiler also supports a bound equality placeholder.
No regex redaction or literal substitution is used, and writes never capture SQL.
`Runtime.tenant_alias(canonical_identity_bytes, secret_key, public_key_id)` produces
a keyed HMAC-SHA256 alias. Only a host-enabled `tenant_hash` alias is recorded,
never the identity or key, and never as a metric label.

`Selecto.Telemetry.Write` wraps public Updato preview/execute including preflight.
Preview success counts `previewed`. An observed owned PostgreSQL transaction
success counts `committed`; native transaction failure with unknown durability
is not guessed to be a rollback. Hosts with other adapters call the typed
terminal hook only at the actual commit/rollback/replay owner. A savepoint release
is not a commit. MCP durable execution additionally observes acknowledged outer
commit, known rollback and successful no-dispatch replay at their real owners.
SDK export and durable audit delivery remain host responsibilities.

The deterministic corpus command is:

```sh
TMPDIR=/Volumes/SelectoCompatRAM/tmp MIX_ENV=test mise exec -- mix compile
TMPDIR=/Volumes/SelectoCompatRAM/tmp MIX_ENV=test mise exec -- mix run --no-compile scripts/telemetry-observations.exs
```

Its JSON Lines contain only observations and paired test evidence. The adapter
reads `id`/`scenario`, never expected verdicts. The separate protocol oracle owns
certification. Passing covers only the finite synthetic corpus, not arbitrary
SQL, adapters, database semantics, export, audit persistence or schedules.
