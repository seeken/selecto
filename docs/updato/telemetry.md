# SelectoUpdato telemetry

SelectoUpdato emits vendor-neutral canonical operation spans at
`[:selecto_updato, :telemetry, :operation, :start/:stop/:exception]`. Metadata
uses Selecto's version 1 safe envelope and identifies `:execute` or `:dry_run`
as `operation_kind`. Returned errors finish with a bounded outcome and error
category. SQL, write inputs, row data, and raw errors are excluded.

Legacy `[:selecto_updato, :execute, ...]` and `:dry_run` spans remain during the
migration period. New integrations should consume only canonical events to
avoid duplicate counts.

The optional telemetry.v1 binding now wraps the public preview/execute boundary,
including preflight, with distinct `write_preview` and `write_execute` operation
kinds and child phase lifecycles. Canonical Updato event names and native units
remain unchanged. Preview counts only `previewed`/rejected/error. A write terminal
counter is emitted once at the phase owner, never for affected rows or each SQL
statement. Owned PostgreSQL commit, MCP outer commit/known rollback and successful
no-dispatch replay use explicit terminal observations; unknown outcomes do not
invent committed/rolled_back results. See [core telemetry](../telemetry.md).
