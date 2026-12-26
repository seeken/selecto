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
read connection's session zone. `default_timezone:` goes to `Selecto.execute/2` and
`SelectoUpdato.execute/3`; `Selecto.configure/3` refuses it. PostgreSQL and DuckDB sample
`SELECT current_setting('TimeZone'), CURRENT_DATE` once per read. PostgreSQL
leaves it out when nothing in the read uses its zone or today. Without a
trusted clock, this sampled date supplies today. SQLite and UTC-only adapters
use UTC; a non-IANA session zone falls back to UTC. A sampling error fails the
read. An explicit zone or host default uses the host instant when no `clock:`
is configured.

Streamed reads keep their clock sample and cursor together; see
[streamed reads](streams.md). Database row-policy context is described in the
[context guide](db_context.md).

## Instants

The effective zone of a read is its `Selecto.timezone/2`, else the host's
`default_timezone:`, else the session's. On databases without zones it is UTC.

- A `DateTime` and text with `Z` or an offset name the same instant in every
  zone.
- A column that holds seconds or milliseconds since 1970 is an instant too. A
  bound between two whole ones keeps its fraction.
- Text without a zone, a `NaiveDateTime` and a `Date` (midnight) that meet an
  instant are readings in the effective zone: in filters, `between`, `in`,
  `case`, `coalesce`, `nullif`, typed literals and casts to `utc_datetime`. An
  ambiguous local time is the later of the two, and one that a clock change
  skips is read with the offset before the change, as PostgreSQL does.
- In `hours_between` and `fractional_days_between`, a date is the instant at which its
  day starts: its first midnight, or the clock change that skips midnight. A local time
  beside a date is read in the effective zone too.
- A `date` or a time without a zone holds no instant. A filter on one refuses text
  with an offset, a final `Z` included, in reads and in writes. Give the text without an offset.
- The exception is a plain filter on a column with `storage: :naive_utc`: such a
  value is compared with the column as it is stored, that is as UTC.
- A filter on a `:datetime` or `:timestamp` column takes text with an offset, as one on an
  instant does. In Perl, Go and TypeScript these types are times without a zone, and such
  a filter is refused. In a domain that several runtimes load, write `naive_datetime` or
  `utc_datetime`.
- A date or text made from an instant is in the effective zone. The text has an
  offset, as in PostgreSQL's own cast, unless everything it is made of is stored
  without a zone.

MySQL, MariaDB and SQLite cannot convert between zones. With a query zone other
than UTC they refuse a cast of an instant to a date or text, a cast to
`utc_datetime` and a duration in hours or fractional days from or to a date. MySQL and
MariaDB refuse such a duration from or to a time without a zone too. Values that the query
binds are converted before they are sent.
They end at "9999-12-31 23:59:59", so that reading keeps its digits west of UTC.

On PostgreSQL and DuckDB these rules hold wherever an instant goes:

- The default of `lag` and `lead` and a `Selecto.qualify/2` value are read in the
  effective zone, and the default takes the form of the column it stands in for.
- Joins, set operations and the steps of a recursive query that pair a column
  with a zone and one with `storage: :naive_utc` compare instants. PostgreSQL
  joins two columns that are stored alike as they are, so their indexes serve.
- A value made only of columns without a zone is returned without one, as those
  columns are.
- A column of a CTE or a subquery is the kind of instant that the query inside
  selects.

Grouping by an instant groups instants, also in a query with a zone. Grouping by
its date, text or format groups what is shown: the two 01:30 of the hour that
repeats in autumn are one group.

### Updates and deletes

A write chooses the rows that a read of the same filter shows. Its filters follow
the rules above: a value without an offset is a reading in the zone of the query
given to `SelectoUpdato.enforce_query/2`, else the host's `default_timezone:`
option (UTC with `timezones: "utc"`), else the session's, and stored UTC on a column
with `storage: :naive_utc`.

Text inside the hour that repeats in autumn names the later pass, in reads and
writes alike. Give a `DateTime` or text with an offset to name the other.

A date or time that a write assigns is stored as the instant that the same value
names in a filter, so the row is found again with it. The host's
`default_timezone:` applies; a write has no query zone. An epoch column holds
whole units, so a time with a part of one is refused, in writes and in filters. Host-bound `created_at` and
`modified_at` columns hold the database's current instant.

#### Rows stored by earlier versions

Versions up to 0.6.0 stored some assigned times wrongly. Nothing in the row tells, so
choose the rows by who wrote them and when, try the statement on a copy, and run
it once.

- DuckDB, columns with `storage: :naive_utc`, written by a session outside UTC: the
  session's local time was stored. The same holds on PostgreSQL for host-bound
  `created_at` and `modified_at` columns. With the zone of that session:

  ```sql
  UPDATE orders SET created_at = (created_at AT TIME ZONE 'America/Denver') AT TIME ZONE 'UTC'
  WHERE ...
  ```

  A time in the hour that repeats in autumn may come out an hour off. To find such
  rows, compare the column with one that was right, such as a `TIMESTAMPTZ` that
  the same write filled.
- PostgreSQL, columns with `storage: :naive_utc` that were given a `DateTime` in
  another zone: its local digits were stored. The same statement repairs them, with
  the zone of the `DateTime`.
- SQLite, text that was assigned as given. Reads and filters of a declared
  date-time column take every ISO 8601 form, so this is only for one form in the
  table. It drops fractions of a second:

  ```sql
  UPDATE orders SET created_at = strftime('%Y-%m-%dT%H:%M:%S', created_at)
  WHERE created_at LIKE '%Z' OR created_at LIKE '% %' OR created_at GLOB '*[+-]??:??'
  ```
- MySQL and MariaDB, epoch columns in seconds, in a session in UTC. Multiply by 1000
  for milliseconds:

  ```sql
  UPDATE orders SET paid_at = UNIX_TIMESTAMP(CAST(paid_at AS DATETIME))
  WHERE paid_at >= 19000101000000
  ```

### Filters of the host

`required_filters`, `Selecto.Tenant.host_filter/2`, `require_tenant_filter/2,3`
and the filters of `with_tenant/2` belong to the host. A zone that the caller
names with `Selecto.timezone/2` does not move them: their values without an
offset, date shortcuts and `on` periods go by the host's `default_timezone:`,
else the session's zone.

Not converted: a column of an outer query in a correlated subquery. Cast one side
to `utc_datetime` there.
