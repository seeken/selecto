# Read clocks

`Selecto.as_of(query, value)` binds a date to all relative reads in a query.
It accepts ISO dates, ISO timestamps and symbolic read dates. Set a calendar
zone with `Selecto.timezone/2` before compiling. Writes retain their real
clock.

## Symbolic read dates

Symbolic read dates (protocol 4.10.0) are `yesterday`, `end_of_last_week`,
`end_of_last_month`, `end_of_last_quarter` and `end_of_last_year`. Tokens are
case sensitive and accept no padding. They resolve once before compilation,
using the effective zone and resolved today. Weeks start on Monday. Every
relative filter, computed now, age, calendar bucket and nested/set branch then
uses that resolved date; absolute bounds and write clocks keep their own
meaning.

`Selecto.ReadClock.tokens/0` lists the supported tokens. Resolution retains the
original token for API metadata.

## Execution and trusted clocks

Execution entry points resolve the zone and date after database-context setup
and reuse the dated query for every compilation. Their trusted `clock:` option
accepts a `DateTime`, a zero-arity function returning one, or an ISO instant
string.

Prepared queries retain their date across counts, exports and nested/set
branches. Materialized reads retain the sample's transaction checkout and
database context.

## Library hosts

Library hosts can call `Selecto.ReadClock.resolve(query, clock)` before
branching or compiling to freeze a token against a trusted `DateTime` or
zero-arity clock function. For connection defaults, call
`Selecto.ReadClock.prepare(query, opts)` before branching; it returns
`{:ok, prepared}` or an error.

`ReadClock.prepare/2` is an inspection helper that returns the original runtime
handle; integrations executing several reads should use `ReadClock.with_read/3`
to compile and execute inside the owning scope.

## Omitted zones

An omitted zone uses the trusted `default_timezone:` execution option, then the
read connection's session zone. PostgreSQL and DuckDB sample
`SELECT current_setting('TimeZone'), CURRENT_DATE` once per read. PostgreSQL
leaves it out when nothing in the read uses its zone or today. Without a
trusted clock, this sampled date supplies today. SQLite and UTC-only adapters
use UTC; a non-IANA session zone falls back to UTC. A sampling error fails the
read. An explicit zone or host default uses the host instant when no `clock:`
is configured.

Streamed reads keep their clock sample and cursor together; see
[streamed reads](streams.md). Database row-policy context is described in the
[context guide](db_context.md).
