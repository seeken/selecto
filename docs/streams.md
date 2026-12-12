# Streamed reads

`Selecto.execute_stream/2` executes a query as a database-backed stream for
incremental consumption. It returns `{:ok, stream}`, where the stream yields
`{row, columns, aliases}` tuples, or `{:error, error}`. Streaming needs an
adapter that implements `stream/4`; the function documentation lists the
options and the failure contract.

## Connection and clock ownership

PostgreSQL streams retain their database-clock sample and cursor on one
checked-out connection and transaction through enumeration, suspension and
early halt. Adapters can implement the optional `stream_scope/1` callback:
`:producer` permits an owned checkout, while `:caller` keeps an already
checked-out handle in its owning process.

For a producer-owned stream outside a transaction engine, each reduction
starts a fresh producer owned by the enumerating process, with a fresh clock
sample and cursor. Such a stream may outlive its opening process and be
reduced repeatedly; an unenumerated stream holds no checkout or producer.
Connection-free validation and compilation errors are returned when requested;
database sampling, cursor and read failures surface during enumeration.

A caller-scoped stream stays on its already checked-out handle in the owning
process. On a transaction engine, enumeration and resumed continuations stay
within that engine's process and lifetime.

See [read clocks](read_clocks.md) for how the sampled zone and date are used,
and the [context guide](db_context.md) for streams under a database row-policy
context.
