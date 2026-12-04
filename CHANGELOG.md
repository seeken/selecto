## 0.6.0 alpha — unified engine errors and configuration (unreleased)

- Refuse callback-built nested prefixes during SQL generation without additional builder calls; quote matching table-function schemas and return structured errors for malformed write tenants. Prefix write refusals retain `details.code`.
- Upgrade note: an operation built from an untenanted engine and executed or previewed against a row-tenant target now refuses `tenant_context_mismatch`. Attach the tenant before `Selecto.write/1`, or build an engine-independent operation with `SelectoUpdato.new(domain)` and supply the trusted target.
- Check engine-bound writes against both read contexts; retain write tenant prefixes for structured refusal, preserve host context metadata, enforce table-function schemas and avoid unprefixed discovery callbacks.
- Qualify PostgreSQL tenant-prefix reads across physical relations; preserve local CTE/VALUES names. Validate identifiers and refuse conflicting schemas, unsupported adapters, retargets and host SQL. Match Perl prefix write and query-enforcement refusals; preserve prefix cache separation.

## Unreleased: field rules

Field-local rules and normalization now lower at Domain load into canonical
Data Rules v1. Write-field validators are deprecated aliases; unsupported
aliases and unenforced declarations refuse at load. Aliases apply to complete
candidates, including unchanged values. Decimal type accepts exact integers and
decimal strings and refuses floats. Normalization runs once per location before
all conditions; result envelopes include message keys, obligations and explain
rows. See [the authoring guide](docs/field-rules-authoring.md).


- `order_by/2` accepts the alias of one selected output, such as a
  `text_search_rank/3` `:as` or `as(count(), "total")`, when no field has that
  name. The ordering uses the selected expression, never the alias text, and an
  ordering term that is selected with bound parameters sorts by its select-list
  position. The PostgreSQL rank without a configuration now binds its search
  text instead of inlining it as a literal.

- Add declared database row-policy context for reads, streams and governed writes,
  required/optional admission, tenant binding and unsupported-backend refusals.
  PostgreSQL applies context transaction-locally and verifies caller-owned state;
  telemetry and audit expose only the selected role. See `docs/db_context.md`.

- Fix database context admission on EXPLAIN, previews, raw adapter requests and
  Ecto caller transactions with hooks or metadata. Reject ambiguous declarations;
  add tagged `DBContext.configure/3` and raising `configure!/3`, accept optional
  nil roles, and preserve role-only write telemetry.

- Add optional telemetry.v1 observer/metric/audit binding, W3C task/stream context, typed privacy boundaries, compiler-proven query-text opt-in and explicit write phases. Canonical event names and native units remain compatible.

- Breaking: domain action targets for an integer primary key are checked at
  planning. An integer or canonical base-10 string in the signed 64-bit range,
  or an integral float or `Decimal` within +/-(2^53 - 1), normalizes to the
  integer in the plan's target, key filter and bulk duplicate check
  (`[2, "2"]` is a duplicate); float-form numbers beyond 2^53 - 1, booleans,
  fractions,
  non-canonical strings, out-of-range values, lists and maps refuse with
  `invalid_action_target` before any SQL. They used to reach the database,
  which decided (a boolean can bind as 1). A wrapped target whose key is missing or
  `nil` refuses with `action_scope_mismatch` (it compiled to `IS NULL`, or was
  `invalid_action_target` when the key was absent); a `nil` bulk id is
  `invalid_action_target`. Certification cases D082-D083. An integer key is
  one of the contract's integer key spellings, with case, a `(n)` group and
  `signed`/`unsigned`/`zerofill` ignored (`int`, `int(11)`, `bigint unsigned`,
  `int8`, `serial2`, `id`, DuckDB `hugeint`, ...; query classes unchanged), and
  the check also covers event-stream action targets (a missing row target is
  `action_scope_mismatch`) and intent primary-key filter values (spec 4.3.1).
- Breaking: `Selecto.configure/3` returns tagged results; use `configure!/3`
  where construction should raise. Registered configuration has the same pair.
- Add `Selecto.Domain.load_json/1` using the closed canonical JSON parser.
- Reads, bundled write/action execution, configuration and transactions expose
  `%Selecto.Error{code, type, details}`. Bang construction and lazy stream
  refusals raise this same exception. Unknown external codes remain strings;
  error normalization never interns external input.
- Add `Selecto.rollback/2`. Callback values alone do not imply rollback; an
  observed failed engine operation does. Host callback exception/throw/exit
  identity propagates after adapter rollback; commit outcomes are never replayed.
- Transaction engines are confined to their callback process and lifetime.
- Raised DBConnection transaction checkout failures return a sanitized typed
  refusal. A raised connection failure after callback completion reports
  `:commit_outcome_unknown`; host-raised driver exceptions retain their identity.
- Converted parser, identifier and UUID refusals preserve the original exception
  stack while retaining their existing public error identity and message.
- Canonical wire codes, details and export encodings retain their prior mapping.
  The native `:missing_tenant_scope` code also identifies the legacy read wire
  spelling `:tenant_scope_missing`, which remains in `details.code`.
- See [migration guide](docs/error_configuration_migration.md). Coordinate the
  unreleased core/bundled writes, PostgreSQL adapter and API host release.

## Unreleased join families and association conditions

- Fixed: `Selecto.Executor` failed to compile on Elixir 1.18 with OTP 28
  (`cannot escape #Reference`), because a module attribute held compiled
  regexes inside a list of tuples. The quoted-identifier patterns are now
  built by a function.
- Fixed: a write against a Selecto with an engine tenant was refused with
  `tenant_mismatch` (`:conflicting_trusted_tenant_context`) when the
  execution context carried the same tenant nested under `:tenant` with a
  non-default `tenant_field`. The engine check now reads the context tenant
  as the trusted-context resolver does, and an injected engine tenant carries
  the operation tenant's field, so agreeing tenants no longer conflict on the
  field alone. Disagreeing tenant ids are still refused, now before compile.
- Association `conditions` (engine_join_conditions, domain_contract_export
  1.5.0): up to 8 `%{left, op, right, open}` comparisons of an owner field
  with a target field (eq, ne, lt, lte, gt, gte; one type family per pair;
  ordering operators on numbers, dates and times only; `open` (boolean or
  0/1) also matches a NULL right side). They are ANDed after the key
  equality in every join (left, inner, right, full, star dimension, tagging,
  hierarchy ON), nested joins, subselect correlations and related
  collections; text eq/ne compare exactly on MySQL and MariaDB. Refused with
  `:invalid_join_conditions` on through and values associations and on
  redacted, computed or undeclared fields. `contract_json/1` exports each
  `open` as a JSON boolean. A conditioned association, like one with a
  non-empty `where`, is a filtered lookup: write-side foreign-key guards skip
  it (before, an association with `where` was guarded).
- Breaking, removed: the `cross_join`, raw-SQL `lateral_join` and
  `conditional_join` (`custom_sql` condition) join types, snowflake
  `normalization_joins` lists (declare nested associations), and the
  `materialized_path` and `closure_table` hierarchies (use a recursive query
  member). Each reports `:unsupported_join_type` in `validate/1` and
  `validate_json/1`. `Selecto.configure/3` returns
  `{:error, %Selecto.Error{code: :invalid_domain}}`; `configure!/3` raises
  that same public error. `query_members.laterals` and the association
  `join_strategy: :lateral_lookup` stay. `Selecto.EnhancedJoins`, the OLAP
  and tagging SQL builders and the materialized-path dialect callback are
  gone.
- Unknown join types now refuse on the native path too (they used to render
  as LEFT JOIN or fall into an advanced builder); a JSON `type` string is
  never turned into a new atom.
- Native join sugar normalises onto the shared families: `dimension` is a
  `star_dimension` with `display_field` = `dimension`; `self_join` is an
  ordinary left association join; `full_outer_join` is `type: :full`;
  `snowflake_dimension` without a normalization list is a star dimension.
- Security: star dimension, tagging and hierarchy joins used to drop the
  association `where` and the tenant pair from ON; every join now renders
  the association's own ON (key, `conditions`, scope keys, tenant pair,
  carried tenant, `where`). A star dimension takes an alias, and a
  tenant-scoped star dimension pairs tenants.
- RIGHT and FULL joins of a tenant-paired target bind the target's tenant
  field to the engine tenant inside the derived table (as Perl does), typed
  like the root's tenant filter.
- `join_through`/`join_keys` (and `tagging`) associations are `through`
  contracts: `join_keys` are required (no table-name inference), and
  `source_scope_key`, `through_scope_key`, `target_scope_key` (all three or
  none) and `through_where` scope the bridge. Ecto `through` lists refuse
  an unknown or nested-through segment.
- The adjacency-list hierarchy stays, on PostgreSQL only (other adapters
  refuse with `unsupported_feature` before any SQL is sent): `parent_field`
  and `id_field` must be target fields, the recursive CTE keeps every target
  column with quoted identifiers, the association `where` confines its anchor
  and step, the step stays within one tenant, and the join's ON is the
  association's.

## Unreleased domain contract export

- Add `Selecto.Domain.validate_json/1`, the canonical JSON v1 parser: it is
  `validate/1` with the seven key tables of specification 4.1.0
  (domain_contract_export 1.4.0) closed. Any other key at the top level, on
  the root source, a schemas relation, an association, its `through` or a
  join, a non-object `through`, and a join type outside left, inner,
  star_dimension, right and full refuse with code `:invalid_domain` and a
  `reason`. `contract_keys/0` now returns those seven tables (top_level,
  source, relation, association, join, through, join_types) instead of
  `:any`. `validate/1` and native atom-map authoring keep Selecto's own join
  families and keys.
- `fts5_index` on a schemas relation refuses in `validate/1` and
  `validate_json/1` with `:invalid_domain`, reason `:fts5_index_not_root`
  (before: `:invalid_fts5_index`).
- An ordinary association join's `type: :inner` (or `"inner"`) now renders
  INNER JOIN; the configured join used to drop the type and render LEFT JOIN.

- Add `Selecto.Domain.contract_json/1`: a domain's (or configured query's)
  string-keyed canonical contract with JSON booleans at its flag positions
  (portable truth test: `false`, `nil`, `0`, `""`, `"0"` are false), data
  untouched, never a host's required filters; idempotent through RFC 8785
  encoding and validation. Add `Selecto.Domain.contract_keys/0` (the parser's
  recognised top-level sections; `:any` where it keeps no key table).
  Parsing, validation and fingerprints are unchanged (specification 4.1.0,
  `domain_contract_export`).
- Column-level `redacted` (DC004): a column whose `redacted` flag holds, on the
  root source or a schema, is withheld exactly like a `redact_fields` entry
  (`Selecto.configure/3` folds it into the relation's withheld list; the
  authored domain and its contract keep the flag). New
  `Selecto.Domain.redacted_fields/1`.
- Behaviour change: domain flags follow the portable truth test everywhere
  core reads them (`Selecto.Domain.flag?/1`, `flag/3`): `internal: 1`,
  `hidden: 1`, `redacted: 1` withhold, `filterable: 0`/`sortable: 0`/... refuse
  that use, `nullable: 1` is nullable, `readonly: 1` is read-only (field
  policy). Before, non-boolean values were read as false (or ignored).
- `Selecto.configure/3` no longer raises `KeyError` when a source or schema
  leaves out `redact_fields` (it defaults to `[]`).
- New recognised top-level keys (Perl's): `associations` and `jsonb_schemas`
  (opaque metadata, any JSON value, kept in the contract), `tenant_required`
  and `require_tenant` (validated: a boolean or 0/1, and the two must agree;
  0/1 is now read as a boolean by `Selecto.tenant_required?/2` and
  `SelectoUpdato.tenant_required?/2`). An association's `join_strategy` is
  validated (`lateral_lookup` on a direct association, else
  `:invalid_association_join_strategy`); it is a plan hint and the ordinary
  join is planned.



## Unreleased SQL Server extraction

- Move SQL Server lowering and regressions to the optional private selecto_db_sqlserver package; retain public version1 dialect hooks and fail clearly for missing adapter modules.

## 0.6.0 - Unreleased (breaking native builder composition)

- `select/2` appends in order and preserves duplicate selectors and aliases.
  Its former `Enum.uniq` was convenience behavior, not a governance/SQL-validity
  requirement; there is no Elixir exception to native builder contract 1.0.0.
- `filter/2` keeps ordered AND composition, including repeated caller predicates.
  Use `replace_select/2`, `clear_select/1`, `replace_filter/2`, `clear_filter/1`
  for explicit caller-clause resets. Empty append is a no-op; clearing restores
  the existing configured default. Required, host and tenant predicates survive.
- Complete-intent, canned-page and member projections use explicit replacement.
# Selecto Library Changelog

## Unreleased

- Computed-column shorthand (`Selecto.Domain.Shorthand.Computed`): a root
  column's `computed` may be `%{kind: :temporal_delta, from:, to:}` (whole
  calendar days between two date or datetime fields; `unit` may only be
  `day`) or `%{kind: :bucket, field:, buckets: [%{label:, min:, max:}],
  otherwise:}` (labelled inclusive numeric ranges that may not overlap, at
  most 50). `Selecto.Domain.normalize/1` and `Selecto.configure/3` replace
  each with the `expression` column it stands for, so the normalized domain
  carries the expansion; an invalid declaration is an `:invalid_computed_value`
  domain error, and `configure/3` refuses it even with `validate: false`.
  Value expressions gain `["days_between", start, end]` (integer; the
  `:days_between` `Selecto.Dialect.ComputedValue` fragment each dialect
  renders) and case conditions accept the variadic `["and", f, f, ...]` /
  `["or", ...]` spelling. Computed values now type-check fields one
  association away and refuse an association field the schema does not have.
- Bucket kind `:month_ranges`: calendar months ago (0 is the current month),
  with the same inclusive range rules as the other range kinds.
- `Selecto.execute/2` compiles a read once; it compiled it three times (for
  the relation names its text holds, for what the compile says of that text,
  and to run it). The statement is compiled after the adapter's
  `prepare_read/2`, inside the compile span as before, and that compile
  serves what the compile says of the text and the statement that runs when
  the options that reach the compiler are empty and the complexity check is
  on; with compiler options, or `analyze_complexity: false`, a read compiles
  twice. A read is compiled for the relation names its text holds only when
  they are needed before the adapter has prepared it: when it defines a CTE or
  VALUES list, or an adapter asks (`Selecto.Executor.read_scopes/1`, as the
  PostgreSQL adapter does for a domain that declares schemas); such a read
  compiles twice. Preparing a read no longer walks the domain:
  `Selecto.configure/3` indexes the domain's relation names and declared
  schemas (`Selecto.Domain.Relations`, at `config.domain_relations`) and
  whether the domain carries text that is not a plain name
  (`config.domain_text`); a query whose domain is no longer the one indexed is
  walked as before. Refusals, the generated/raw mark, the options an adapter
  receives and the compile span's events and measurements are unchanged, but
  for a read refused for the size of its filters after it compiled, which now
  emits the compile span of that compile. One PostgreSQL point read:
  11,089 function calls to 4,676, three compiles to one.
- An adapter that enforces the read deadline itself (`supports?(:execute_timeout)`)
  now also receives `selecto_default_timeout: true` when the caller gave no
  `:timeout` and the remaining time is Selecto's 30 second default. Nothing
  changes for callers; the PostgreSQL adapter uses it to send a server
  `statement_timeout` only for reads that asked for a deadline (user ruling
  2026-11-20).
- Add an opt-in PostgreSQL/SQLite subselect guard that bounds child count, scalar
  bytes and projected JSON before constructing or aggregating child JSON. A NULL
  sentinel signals overflow; empty complete collections remain `[]`. Optional
  text projections preserve declared integer/decimal codecs. Unguarded behavior
  and native relationship/tenant policy are preserved.


- Segments give safe access to withheld fields (certification specification
  3.2): a segment filter may name a redacted source field when the values it
  compares the field with are fixed by its definition (literals and field
  references); one that compares a redacted field with a `{:param, id}` stays
  unresolvable. `Selecto.QueryLibrary.parameterized_fields/2` lists the fields
  segments compare with parameters, for hosts that withhold fields.
- `Selecto.Expr.normalize/1` reads a lone `{:not_null, field}` or
  `{:is_null, field}` in a keyword-shaped list as the unary null check.

## V 0.5.0 - Adapter-Neutral Governance and Event Contracts

- **SelectoUpdato ships inside `selecto`.** The `SelectoUpdato.*` modules,
  `mix selecto_updato.verify`, the write documentation (`docs/updato/`), and
  the native integration suites (`integration/updato/`) moved here from the
  `selecto_updato` package, with module names and telemetry events unchanged.
  `Selecto.Application` now supervises `SelectoUpdato.ActionAuthorization`;
  the `:selecto_updato` OTP application and `SelectoUpdato.Supervisor` are
  gone. Remove `:selecto_updato` from a host's deps when upgrading: listing
  both defines the modules twice. The package's earlier history is in
  `docs/updato/changelog.md`.
- `Selecto.configure/3` and `configure_registered/3` accept a domain schema 2
  document (string keys, `"schema_version" => 2`). It must pass the schema 2
  rules, even with `validate: false`, and is configured as its runtime form,
  `Selecto.Domain.SchemaV2.to_runtime/1`: the version 1 form with atom
  structural keys, `tenant` mapped to `source.tenant_field` and
  `writes.scope.tenant`, tenant pins leading `required_filters`, column
  descriptions kept, and the computed fingerprint as `domain_fingerprint` (a
  registered domain's reference carries it). An Elixir-authored map with the
  atom key `schema_version: 2` is read as authored, as before.

- Field descriptions (certification specification 3.1): a column (root or a
  related schema's) and a `components.filter_choices` entry take an optional
  `description`, plain text of 1-1000 code points that is not only whitespace,
  with no control character other than a line feed. `Selecto.Domain.validate/1`
  and the runtime domain validator refuse any other value
  (`:invalid_column_description`, `:invalid_filter_choice_description`).
  `Selecto.Domain.field_description/2` and `filter_choice_description/2` read
  them by field path.

- SQLite's double rule models SQLite's own read of a number (19 significant
  digits, cut, then converted): a Decimal refuses only when that read is an
  infinity (its cut at or past 1.797693134862315808e308) or 0.0 for a nonzero
  value (its cut at or below 2.470328229206232720e-324). Values just under
  the overflow bound bind again and store the largest double, as before.
- A :uuid filter or write value of 16 bytes is a raw UUID (BINARY(16) or
  BLOB storage, as Ecto's MyXQL adapter keeps UUIDs) and binds as given, in
  reads and writes, as before. The :uuid write rule also checks values the
  write takes from its context.
- An adapter declaring `:uuid_cast_compare` (no shipped adapter declares it yet) compares a :uuid filter
  as a UUID: the value binds as its canonical text inside
  `Selecto.SQL.TypedParam`, whose placeholder the adapter renders with its
  cast; the parameter list holds the plain text.
- `join_parameterize` ON-clause filters compare through TypedOperator, as
  WHERE filters do, so a Decimal operand renders for its operator class (MySQL
  rounded a bare range operand to the column's scale, MariaDB rounded a bare
  value into an indexed key; both before this branch too). A JSON operation's
  filter comparison does the same.
- `TypedOperator.write_operand/4`: write compilers render a write
  predicate's Decimal operand as the adapter renders the same read
  comparison, so a write touches the rows its read returns.
- The bind rules refuse only values a database gets wrong, measured live; a
  value main stored or compared correctly works as it did. MySQL and MariaDB
  refuse a Decimal needing more than nine 9-digit words (past 81 integer
  digits, or 72 after the point); Decimal.div results and other long
  fractions bind and compare exactly. SQLite refuses only a Decimal that
  overflows a double or a nonzero one that underflows to 0 (1e308 and
  4.9e-324 bind; integral 19-digit values, shortest forms of doubles and
  20-digit TEXT decimals work). Writes refuse only non-finite values (and
  years past 9999): the server rounds to the column's scale as before. Years
  0..9999 bind. A decimal or float field's numeric text, and a UUID field's
  text, are checked and bind as given, so a TEXT column declared :decimal and
  upper-case or 32-hex UUID storage compare as they did, in reads and writes
  alike; text written to a `:uuid` field must read as a UUID (rule
  `uuid_text`, for adapters that store UUIDs as text). A nested fragment's
  `?` is found however the adapter wraps a value.
- New optional adapter callback `comparison_operand/2`: the adapter renders
  the Decimal operand of Selecto's own generated comparisons by operator
  class (`:equality` for `=` and IN; `:inequality` for `<>` and NOT IN;
  `:range` for `<`, `<=`, `>`, `>=` and BETWEEN), and may refuse a value no
  rendering compares exactly (`Selecto.SQL.ParamValues.refusal!/3`). Host SQL
  text and `{:param, _}` markers are never rewritten. MySQL renders ranges as
  `(? + 0)`; MariaDB every comparison of a value up to 38 fraction digits.
- A filter value its field cannot hold refuses `invalid_filter_value` instead
  of comparing as something else: text in a decimal or float field that is no
  finite number (NaN, Infinity, "abc"; MySQL and SQLite compared it as 0),
  a map or tuple in a numeric field, a Decimal no double holds compared with a
  float field, text in a text field that is invalid UTF-8 or holds a NUL, and
  date or datetime text that reads as no date (no longer an ArgumentError
  quoting the value). A decimal or float field's text binds as the number
  it reads as; a date field's text must read as a date. On adapters that
  compare UUIDs as text, a UUID in any text form binds as given and text that
  is no UUID refuses.
  `Selecto.SQL.ParamValues` holds the per-dialect rules adapters apply before
  binding, in reads and writes. Marker iodata holding an element with no SQL text form
  (a map, tuple or pid) refuses typed.
- A failure while an `execute_stream` stream is enumerated raises
  `Selecto.Error.Refused` carrying the type, message and details the
  non-stream entry points return for the same failure
  (`Selecto.Error.stream_failure/2`, used by the adapters); a failure while
  the stream opens (a parameter the driver cannot encode) returns that same
  error instead of one quoting the driver's message.
- `Selecto.Performance.ComplexityAnalyzer` counts joins again for a LATERAL,
  unnest or table-function join the adapter cannot render, and for a ROLLUP an
  adapter renders whole (`render_rollup/2`, as SQLite does), instead of raising;
  so `execute_with_metadata` and the other guarded entry points answer a valid
  SQLite rollup as `Selecto.execute` does. An adapter without rollup rendering
  or datetime formatting refuses typed (`unsupported_feature`) instead of
  raising `ArgumentError`. A value the adapter's `parameter_placeholder/2`
  cannot bind refuses `parameter_unbindable`, and an integer field's text
  value that is not an integer refuses `invalid_filter_value`, typed through
  every execute entry point. Marker iodata is checked as the text `finalize`
  renders for every element (atoms, nil and Decimals too).
- A nested fragment's bare `$n` whose param the adapter renders wrapped
  (DuckDB's Decimal as `(SELECT CAST($n AS DECIMAL(38,s)))`) refuses
  `placeholder_count_mismatch` in a set member, CTE body or subquery, instead
  of binding the statement's own `$n`. An integer element of marker iodata
  is read as the text it renders (`["CAST($", 1, ...]` is `$1`). A SQL shape
  the adapter cannot render (unnest and table-function laterals, collection,
  JSON, window, text-search and aggregate-FILTER fragments, NULL placement
  that cannot be expressed) raises `Selecto.Builder.ScopeRefusal` carrying the
  adapter's error (its type and details, plus `reason`), typed through every
  execute entry point; an unnest, table-function or JSON-table lateral refuses
  as every lateral refusal does (`query_enforcement`, reason
  `lateral_unsupported`). Direct builder
  calls that raised `RuntimeError` for these raise `ScopeRefusal` with the same
  message.
- A read resolves and checks only the relations its compiled statement names
  (`Selecto.Executor.prepare_read/1`). A domain's declared joins the query does
  not use (association joins, non-association `source:` joins, through,
  junction and closure tables) are no longer resolved by the adapter nor
  counted by the CTE/VALUES name rule: a join to a table missing from this
  environment, or named like a list the query defines, no longer refuses a
  read that does not use it. A join the query selects, filters, orders or
  groups on, or that a subselect reads, still counts. `prepare_read/1` compiles
  the statement once more before the adapter prepares it, unless every query
  of the statement names no relation but its root: measured on a loaded host,
  about +45–80µs on simple reads and +200–270µs (about 12%) on a CTE with an
  IN subquery.
- One rule decides CTE and VALUES names on every adapter, checked once per
  statement before it compiles (`Selecto.Executor.prepare_read/1`). A name a
  query reads is a reference to a CTE or VALUES list at two places only: a
  query's root, when its domain declares no `source_schema` and the query
  defines a list of that name itself (or, for a CTE body, one visible where the
  body sits), which is how to select from a CTE; and an ad-hoc join naming a
  visible list. Every other name is a table: joined schemas, through tables,
  declared non-association joins (`non_assoc: true, source: ...`), closure and
  junction tables, and every table of a query the statement embeds (a filter or
  CASE subquery, `{:exists, query}`, `{:subquery, ...}`, any %Selecto{} in a
  spec the builder compiles), a subquery or LATERAL join, a set member, a
  recursive base or step, or a retarget origin. A table named like a list
  defined anywhere in the statement refuses with `cte_name_collision`; one name
  defined at two places with different definitions refuses with
  `cte_name_redefined`, unless the two sit in different members of one set
  operation, each compiled with its own WITH (MariaDB rejects a WITH inside a
  set operand as a syntax error). Definitions compare by the SQL their bodies
  compile to. A raw CTE (`{:raw_cte, sql, params}`, a binary or iodata with
  `{:param, value}` markers) must be plain
  `name [(columns)] AS [NOT] [MATERIALIZED] (...)` definitions, read the way its
  adapter lexes them (Selecto.Builder.RawCte): every name counts, its bodies are
  the host's own text (R68), and text that does not parse to the end refuses
  with `raw_cte_unparsed`. Refused everywhere: a backslash in a string literal,
  non-ASCII names, SEARCH/CYCLE clauses, a RECURSIVE prefix, a trailing comma;
  outside PostgreSQL, dollar quotes and nested block comments; on MySQL and
  MariaDB, `#` comments, `--` not followed by whitespace, `/*!` and `/*M!`
  comments and "double quotes" (ANSI_QUOTES is not known); on SQLite, Tcl-style
  `$x(...)`, `@x(...)`, `:x(...)` and `#x(...)` parameters (plain `:x`, `@x`
  and `$x` parameters read). A `--` comment ends at a
  carriage return on PostgreSQL and DuckDB and at a newline elsewhere; text a
  dialect-neutral reader cannot tell refuses. A non-ASCII byte is an identifier
  character, so a `$` after it opens no dollar quote. A raw CTE's params must
  bind exactly the placeholders of its text, in the statement's dialect (`$n`
  on PostgreSQL and DuckDB, every `n` from 1 to the number of params; `?` on
  MySQL, MariaDB and SQLite, one per param; none outside literals without
  params, where `$1` or `?` in a string, comment, dollar quote or quoted name
  stays text; no params beside `{:param, value}` markers; with params, none
  in a literal nor of another syntax); otherwise it refuses with
  `raw_cte_params_mismatch` instead of raising or binding a value of the
  statement around it. A `$n` may repeat. Rebinding a nested query's compiled
  text (a subquery, LATERAL or retarget fragment) rewrites placeholders only
  outside strings, comments, dollar quotes and quoted names (DuckDB's and
  PostgreSQL's `E'...'` read backslash escapes). Where a backslash in a string
  reads differently under the session's mode (PostgreSQL
  standard_conforming_strings; MySQL and MariaDB NO_BACKSLASH_ESCAPES and
  ANSI_QUOTES), the fragment is read under every mode, and one whose
  placeholders do not sit at the same places under all of them refuses typed
  (`placeholder_ambiguous`) rather than leave a placeholder unbound or rebind
  a literal. A nested fragment, given with params or without (`{:exists, sql}`,
  `{:subquery, :in, sql}`, `{field, comp, {:subquery, agg, sql}}`, a nested
  query's raw filter, a set-operation member, a `with_cte` or
  `with_recursive_cte` body, iodata with `{:param, value}` markers, whose text
  may then hold no placeholder of its own), refuses typed (`placeholder_count_mismatch`) instead of
  raising ArgumentError or binding a value of the statement around it when its
  code holds a placeholder its own params do not bind: on PostgreSQL and DuckDB
  a `$n` above its params; on SQLite, MySQL and MariaDB a `?` count that
  differs from them, and any `?` without params. A set member's or CTE body's
  own `$n` binds its own params, as when it runs alone. A LATERAL join the
  adapter cannot render refuses typed (`lateral_unsupported`) instead of
  raising RuntimeError. Block
  comments nest on DuckDB as on PostgreSQL, and on both a string segment that
  continues an `E'...'` across whitespace holding a newline reads escapes too.
  A placeholder the binding cannot number refuses typed
  (`placeholder_unsupported`) when any session mode reads it as code: `$0`,
  `$00`, `$01` and `$1_0` (PostgreSQL reads `$01` as `$1`; DuckDB reads `$0`
  as the next parameter), on DuckDB a `?` or `$name`, and on SQLite a numbered
  or named parameter (`?NNN`, `:x`, `@x`, `$x`). Every execute entry point (`execute`,
  `execute_one`, `execute_with_metadata`, `execute_count_with_metadata`,
  `execute_projection_sum_with_metadata`, `execute_stream`) and `explain`
  return such a compile refusal as `{:error, %Selecto.Error{}}`, as do
  `Selecto.Livebook.run/3` and `run_shape/3`,
  `Selecto.Performance.Hooks.with_hooks/3` and `Selecto.Performance.QueryAnalyzer`;
  `Selecto.to_sql/2` and `gen_sql/2` still raise it.
  A query the statement compiles without an adapter of its own (a subquery
  join's) is read in the statement's dialect. Names compare case-insensitively
  on every adapter, which refuses some names a case-keeping MySQL would tell
  apart. A CTE or VALUES list's name is written unquoted when it is plain
  (letters, digits and underscores, not starting with a digit, and in any case
  not a word PostgreSQL, MySQL 8.4, MariaDB 11.4, SQLite or DuckDB reserves), in
  its definition and in every root and join naming it, so PostgreSQL folds it as
  it folds the host's own SQL naming it. On PostgreSQL a list name is spelled
  as Selecto always spelled it there: one it left unquoted that another
  dialect now reserves (`Rank`, `First`, `Json`) is quoted folded (`"rank"`);
  one it always quoted (`Order`, `Key`, `Text`) or that PostgreSQL reserves
  (`With`, `Desc`) is quoted as written; a reference to a raw CTE's unquoted
  name is quoted folded, as PostgreSQL reads the raw text. Other adapters
  quote reserved names as written. Other names, and a raw CTE's quoted names,
  are quoted as written. A list root or an ad-hoc join's source whose name an
  identifier cannot hold refuses with `invalid_identifier`. Query members a
  domain declares but the read does not use are not checked. An adapter that
  resolves relations (PostgreSQL) refuses a root list named like a relation on
  the session's search_path; elsewhere such a root reads the list. A query a
  filter or CASE embeds missing its required tenant refuses typed
  (`tenant_scope_missing`) instead of raising. Statements that used a list named
  like a table read elsewhere now refuse, including some PostgreSQL and MySQL
  answered. This replaces `later_cte_reads/2`, `scope_collisions/1` and
  MariaDB's `nested_cte_shadowing`; a raw CTE no longer raises `BadMapError`.
- The CTEs Selecto generates for itself start with `__selecto_` and are named by
  their content: a values-backed schema's by its id, fields and rows, a
  hierarchy, materialized-path or closure-table join's by its id and definition
  (source and closure table, columns, depth and path settings, declared schema).
  Two closure joins with one id over different closure tables (in a root and a
  CTE body, or in two union members) get two names; on MariaDB the body read the
  root's. Every generated name fits 63 characters (a longer id is cut); MySQL and
  MariaDB failed on a values list whose id passed about 40 characters.
- A CTE whose body is a set operation compiles again: since the body's own CTEs
  were emitted, it raised `ArgumentError` ("unsupported post-set mutations")
  on every adapter.
- `Selecto.Executor.read_queries/1` also lists the queries a CTE (`with_cte/3,4`,
  `with_recursive_cte/3`) and a LATERAL join build. `read_scopes/1` gives each
  with the CTE and VALUES names visible at its position and the queries enclosing
  it, and `own_relations/1` its own tables, so an adapter resolves each query
  under its own declarations.
- A CTE body's own CTEs are emitted as a `WITH` inside the body; they were
  dropped, so the body read the real table of that name and lost its scope. A
  copy of a statement CTE in a body is left to the statement only where the body
  already sees it on every adapter: emitted before the body in the statement's
  `WITH`, which orders user CTEs by their dependencies (MySQL does not show a
  body a later CTE even under `WITH RECURSIVE`). Otherwise the body emits its own
  copy. A body's copy of the statement's VALUES list is left to the statement.
- A values-backed schema's CTE is named by its id and a digest of its rows, so a
  nested query's list of the same id and other rows can no longer be hidden by an
  enclosing one.
- A recursive CTE whose base or recursive query defines its own CTE or VALUES list
  refuses on every adapter (`recursive_cte_nested_with`): the nested `WITH` would
  scope over the whole `UNION`, or follow `UNION ALL`, which no dialect parses.
- `read_scopes/1` follows the emitted SQL: a retargeted query's origin is nested
  in the target, and a target CTE or VALUES list named like a table the origin
  reads refuses with `cte_name_collision`; a CTE body sees its query's VALUES
  lists and join-generated CTEs; each entry lists the `roots` whose declared
  schema its tables take (a retarget target's origin among them).
- A renamed plain field in a nested query (`{:field, name, alias}` or `as:`) no
  longer raises from `List.to_string`: the nested SQL carries no alias, so the
  subquery join registers the field's own name, and a reference to the alias
  fails as an unknown field.
- Documented: an ad-hoc join's table gets no tenant scope (R76).
- `Selecto.Executor.domain_relations/1` also returns the tables ad-hoc joins name
  (`Selecto.join/3` with `source:`; a CTE or VALUES list the statement defines is
  no table) and the relations of the
  query a `join_subquery` carries, which `read_queries/1` lists. PostgreSQL
  refused an ad-hoc join on a public table as `relation_unresolved`, and a
  subquery join's tables went unresolved, so under a host path that diverged it
  read the host's table.
- A read reaches an adapter stamped `selecto_generated` only when the compile
  proved every part of it: text is hand-built otherwise. Builders pass text they
  do not resolve through `Provenance.reference/1`, `{:ref, ...}`, join `on:`
  sides and operators, conditional joins, lateral functions, tagging, hierarchy
  and OLAP configuration included; join and schema configuration is walked whole.
- The internal generated-filter tag carries a per-VM secret: it cannot be
  reached through `Selecto.filter/2`.
- A statement Selecto built that carries a host fragment stays generated: its
  relations, filters and tenant scope keep their pin and guards, and only the
  fragment is verbatim. An adapter tells it from text wholly the host's by
  `selecto_raw_sql`.
- An adapter that enforces the deadline (`supports?(:execute_timeout)`) gets it in
  the task path too, with time to end the read: a shutdown no longer abandons a
  read on a connection the host holds. A cancel reports `query_canceled`.

- Expose native composed segment filters and declared ordering entries for host
  inspection. Parameter placeholders remain intact, and configured query filters
  and required host policy are kept separate from declaration data.

- Keep repeated root/nested lookup names in separate execution namespaces;
  preserve root ownership, complete field paths and unambiguous local aliases.
- Host predicate inspection with `include_engine_tenant: false` also omits
  predicates materialized by applying engine tenant context. Explicit domain
  or host required predicates remain independent authority; normal read and
  write confinement is unchanged. This prevents a scalar tenant attachment
  from implicitly opting a public API into tenant writes.
- Graph materializer: a delete-missing cleanup command carries its node's
  `bound_scope` marker, so adapters apply the bound-scope delete contract to
  it (w3exrev17).

- Fixed: a query member selection with `"as"` and `"field"` but neither
  `"value"` nor `"aggregate"` raised a CondClauseError when the domain was
  configured without validation; it is now the same refusal validation
  gives ("selection needs :value or a supported :aggregate").

- MySQL and MariaDB: a query member's GROUP BY also groups every text or
  unknown key by its utf8mb4 bytes (an aliased or expression key included),
  so a member CTE no longer merges 't1', 'T1' and 't1 ' (1 -> 11 -> 111).
  Lateral member correlations are host identity pairs (exact by bytes when
  either side may hold text), and a join whose owner-side key a host
  predicate reads pairs exactly.
- PostgreSQL: a query-member lateral keeps its declared output aliases
  (`lat.s` resolved to nothing and the query failed).

- `Selecto.DB.WriteAdapter` gains the optional `column_catalog/2` callback:
  a table's catalog column types for SelectoUpdato's verified candidate
  check (query_enforced_scalar v2).

- MySQL and MariaDB: a computed value column named by a host predicate is
  host scope over its CASE WHEN conditions (at any depth, through the
  computed columns it reads): their `=`, `<>`, `IN` and `NOT IN` leaves
  compare exactly by declared type, so `flag = 'y'` over
  `CASE WHEN org_key = 't1' ...` no longer admits 'T1' or 't1 '. Caller
  filters stay plain.
- A computed column of a joined schema (`a.is_s1`) resolves its expression
  against its join: field references are qualified to the join at
  configure. Before, it raised "Field 'site' not found" on every adapter.

- Retarget onto an association confined by a `where` policy re-applies the
  policy to the target rows, on every adapter (PostgreSQL and SQLite
  included). The context correlates on the target key alone, so with keys
  repeating across the policy's scopes a retarget returned rows the join
  excludes. Only retargets whose last hop declares `where` change.
- MySQL and MariaDB: association `where` policies (joins, collections,
  through bridges, retarget targets) are host scope. Each policy equality
  compares by its column's declared type in the confined relation: known
  text by utf8mb4 bytes, known non-text plainly, undeclared or unrecognised
  types (and undeclared bridge tables) guarded by the column's collation.
  Before, only declared tenant/site column names compared exactly.
- MySQL and MariaDB: a computed predicate column named by a host predicate
  (required filters, trusted context, engine binding, host scope recorded at
  intake) is host scope over its body: the body's `=`, `<>`, `IN` and
  `NOT IN` leaves compare exactly by their declared types, through nested
  computed predicates. A caller filter on the computed column stays plain.

- MySQL and MariaDB: host scope recorded at intake compares exactly.
  `Selecto.Tenant.require_read_boundary/2` records the filters the query
  holds when it accepts the boundary (`set.host_filtered`), so a host's
  `Selecto.filter` scope read through the API, a co-domain lookup's `:scope`
  (`Selecto.Tenant.host_filter/2`) and a canned page's dataset filters
  (result, total and facet queries) compare exactly; request filters applied
  afterwards stay plain. `Selecto.Tenant.mark_host_scope/1` records a
  host-assigned query's filters (SelectoComponents uses it). Column-vs-column
  comparisons and join key pairs beside a tenant column decide from both
  sides' declared types.
- Known limitation: on direct engine use a bare `Selecto.filter/2` still
  counts as host scope for permission decisions (tenant boundary, carried
  tenants, retarget scope) but compiles plain on a column that is not a
  declared tenant column. Hosts that need exact site pins or tenantless
  scopes on MySQL/MariaDB use required filters, `require_tenant_filter`,
  `with_tenant`, `require_read_boundary`, `host_filter` or
  `mark_host_scope`.

- MySQL and MariaDB: host-installed predicates compare exactly at any depth.
  This covers the domain and query required filters, the trusted context's
  required filters and the engine tenant binding. Every `=`, `<>`/`!=`,
  `IN` and `NOT IN` anywhere in their AND/OR/NOT tree takes the exact form,
  even on a domain without tenant_field, and `<>`/`NOT IN` become NOT of the
  exact equality, as on PostgreSQL. A field is matched as written, so
  `person.name` never makes the root `name` exact, and is judged by its own
  declared type. The caller's own filters are not host scope.
- Column types are classified three ways, after normalising the type name
  (lowercase; strip any `(...)` suffix and any charset or collate clause;
  Ecto parameterized types and Ecto.Enum are recognised).
  - Known text compares by converted bytes. The normalised names are:
    string; text, tinytext, mediumtext and longtext; char, character,
    nchar, national char and national character; varchar, char varying,
    character varying, nvarchar and national varchar; citext; clob; enum;
    set. A name that merely contains "char" or "text" (`charge_amount`,
    `context_ts`) is guarded, not text.
  - Known non-text compares plainly: numeric, boolean, temporal, json/map
    and binary types.
  - Everything else is guarded, and the server decides: undeclared columns,
    uuid, and custom or unrecognised types. The form is
    `(col = ? AND (COLLATION(col) = 'binary' OR <bytes>))`, and column pairs
    are plain only when both sides have a binary collation.
  - Before this, temporal columns compared by their text form, so
    `TIME(6) = '10:00:00'` matched nothing and a host `<>` on `TIMESTAMP(3)`
    admitted every row.
- A through association whose source or target scope key is not a declared
  field of its relation is refused at configure. A retarget no longer falls
  back to the target's key alone, which read other scopes' rows on every
  backend.
- A trusted context whose `tenant_id` its own required filters exclude now
  raises a typed `Selecto.PolicyViolation` (`:tenant_scope_mismatch`), not a
  RuntimeError at execution.
- An unbound retarget onto a scope-key-confined relation no longer returns
  target rows whose scope key is NULL. This matches the join, which never
  pairs a NULL scope.


- `with_tenant/2` with a map whose `required_filters` come without a
  `tenant_id` now applies those filters. They were silently ignored and the
  read returned every row.


- Adapters declaring `:uuid_text_storage` (MySQL and MariaDB, which map UUIDs
  to CHAR(36) text or MariaDB's native UUID type) bind a UUID filter value in
  its string form instead of the 16-byte binary. Text-stored UUID tenants were
  unreadable before.


- Retarget onto a relation confined by scope keys now identifies each target
  row by its primary key and the last hop's target-side scope keys. This
  covers authored direct or through scope keys on a target that declares no
  tenant_field. Before, the context selected only the primary key and the
  outer query correlated on the key alone. When ids repeat across scopes,
  tenant t7 read t8's rows through `retarget`, for both strategies, one hop
  or several, on every backend. The context now selects `pk` plus the scope
  keys. `:in` matches the whole tuple (`(pk, key) in (select ... from
  (context))`), and `:exists` correlates on every column. The context's own
  joins pair the earlier hops. On MySQL and MariaDB each text key also
  compares its stored bytes. Retargets without scope keys compile exactly as
  before, so PostgreSQL and SQLite SQL changes only for scope-key-confined
  retargets.


- MySQL and MariaDB: scope-key pairs that decide tenant identity now compare
  exactly when either column may hold text, by each column's own declared
  type. This covers direct scope keys, the tenant pair, and the root -> bridge
  and bridge -> target scope keys of through associations. An undeclared
  relation or column counts as text. Before, the choice went by column name,
  so an INT root tenant paired with a VARCHAR target scope (for example
  `org_code`) compared numerically, and tenant 7 reached targets scoped
  `'07'`, `'7 '`, `' 7'` and `'7e0'` on joins, collections and retargets.
  Columns declared integer on both sides keep the plain comparison.
- UUID tenant and site columns (`:uuid`, `:binary_id`) compare by their stored
  bytes, without CONVERT: `CAST(col AS BINARY) = CAST(? AS BINARY)`. That is
  exact for BINARY(16) and for CHAR(36)/VARCHAR text storage alike, so
  `'A0EE...'` and a trailing-space UUID no longer match `'a0ee...'`. A filter
  on a column with a declared type uses that type rather than the name's
  declarations across the domain.


- `:invalid_session` (a MySQL-family session refused by the adapter's
  per-call check) survives driver-error normalization, so hosts can tell it
  from other database errors.


- MySQL and MariaDB compare tenant and site columns exactly (adapters
  declaring `:exact_tenant_compare`). Under their default case-insensitive
  collations, and PAD SPACE ones, tenant `'t1'` used to match `'T1'` and
  `'t1 '` rows. Every such comparison now also compares the utf8mb4 bytes:
  `(col = ? AND CAST(CONVERT(col USING utf8mb4) AS BINARY) = CAST(? AS BINARY))`,
  with the column-vs-column and IN-list forms alike. That covers root and
  required tenant predicates, IN lists, `!=`, references, carried tenants
  across shared hops (including retarget origin subqueries), association
  tenant pairs and scope keys, join keys, join filters, association policies
  and subselect filters. A column takes the form when its name is a tenant or
  site column the domain declares and no declaration types it as a non-text
  value. PostgreSQL, SQLite and the other adapters compile byte-identically.
  The bound value is bound twice, in SQL-text order.
- A native `WITH ROLLUP` returns no row on empty input, where PostgreSQL
  returns the grand total. Adapters declaring `:rollup_without_empty_total`
  (MySQL, MariaDB) now get that row from a UNION ALL branch, with dimensions
  NULL and GROUPING markers all ones. Ordering and LIMIT/OFFSET apply to the
  union by output position. The union is ordered as PostgreSQL orders a
  rollup: an explicit ASC puts NULL keys last, DESC puts them first, and a
  bare term puts them first. A rollup whose shape the branch cannot express
  (expressions over dimensions, windows, subselects, ordering on an unselected
  value) keeps the native statement.
- `:data_violation` and `:lock_timeout` are kept as driver error categories.


- SQLite now places NULLs as PostgreSQL does: last for an unqualified ASC and
  first for an unqualified DESC. Previously SQLite used its own default, which
  is the reverse. Explicit `:asc_nulls_first`/`:desc_nulls_last` and friends
  are unchanged. This covers top-level ORDER BY (a leading
  `CASE WHEN x IS NULL ...` term), window ORDER BY inside `OVER (...)`, and
  bounded collection ordering and its cursors. Set-operation ORDER BY uses
  native `NULLS FIRST/LAST` on the projected position, because a compound
  SELECT rejects a CASE term. On a live connection, such a query needs SQLite
  3.30.0 or later, read via the provider's `connection_capabilities/1`. A
  provider that is older or cannot report its version is refused
  (`unsupported_feature: :null_ordering`). Compile-only contexts render the
  native syntax. PostgreSQL and other adapters' SQL is unchanged.
  - Behaviour change: on SQLite, ordering a ROLLUP query by a computed
    (non-column, non-aggregate) grouped key with plain `:asc`/`:desc` is now
    refused (`unsupported_feature: :null_ordering`) instead of rendering a
    plain sort, as on MySQL and MariaDB. A set-operation ORDER BY on a
    `{:raw_sql, ...}` key with plain `:asc`/`:desc` now gets a CASE term,
    which SQLite rejects at execution in a compound SELECT.
  - Known gap: `json_order_by/2` on SQLite still renders a bare ASC/DESC and
    therefore sorts NULLs first ascending, unlike the other ORDER BY keys in
    the same clause.

- Scalar `with_tenant/2` resolves `source.tenant_field`, preserves typed tenant
  identity and refuses conflicting bindings or required predicates. Structured
  compatibility calls retain existing obligations instead of clearing them.
- Add optional Updato-backed `write/1` and `action/2` entry points and an
  adapter-owned `transaction/3` callback with inherited engine context.

- Native LATERAL subqueries name each projection by its output alias for
  adapters declaring `:lateral_projection_aliases` (MySQL), so the outer query
  can read `matched.order_id` for `X.as("id", "order_id")`.
- Adapter-declared collection hooks: per-parent limits through a correlated
  derived rowset (`:correlated_derived_table`) or a limited JSON aggregate
  (`:json_agg_limit`), a full-frame windowed ordered JSON aggregate
  (`:windowed_json_agg`, read with `LIMIT 1`), json_each-style rowsets rendered
  by the dialect (`:json_table_rowset`), and PostgreSQL NULL placement for
  unqualified ASC/DESC (`:postgresql_null_order`). PostgreSQL and SQLite SQL
  is unchanged.
- MySQL and MariaDB association key casts use the dialect's computed-value
  cast (no `CAST(... AS TEXT)`).
- An ORDER BY whose NULL placement repeats the expression no longer uses a
  select-list position (`1 IS NULL` tested the literal). The placement term
  never names an output alias (MySQL resolves identifiers inside an ORDER BY
  expression against FROM columns first, which would read a same-named hidden
  column). Under GROUP BY every non-aggregate key (columns, upper(), coalesce
  with a literal, extract, `?`-bearing expressions) is tested as
  `MIN(expression)`, which MySQL's ONLY_FULL_GROUP_BY admits, and a selected
  key keeps its position as the sort key; with ROLLUP a plain grouped column
  is tested directly and any other key is refused (`unsupported_feature`).
  A native lateral child whose output alias contains `?` is refused as a
  validation error before any SQL (the finalized child is re-bound by
  placeholder position). The same placement covers window ORDER BY, JSON
  ORDER BY, ordering by position, and set-operation ORDER BY (the operands
  then name their projections `selecto_projection_<n>`, the only names a set
  result can be ordered by); a window direction it cannot place is refused.
- Host-applied tenant filters scope shared-hop joins like required ones, and
  a tenant predicate with no positive conjunct (under OR or NOT, or a range)
  cannot cross a shared hop (refused with `missing_tenant_scope`). A trusted
  tenant is a write boundary with or without `writes.scope.tenant` (lesson 47).

- Always pair tenant fields in association joins. When both relations declare
  `tenant_field`, the tenant equality is ANDed into flat joins, through-bridge
  joins and correlated collections in addition to any authored scope keys, so
  authored `region_id` keys no longer drop tenant pairing (lesson 41). Two-column
  roots pair by name; unpairable tenant fields and advanced join kinds that
  cannot render the pair are refused with `invalid_domain`.
- Bind an attached trusted tenant onto the root of every read (execute,
  stream, to_sql, retarget contexts and members), not only reads that called
  `apply_tenant_scope/2`; a disagreeing required tenant filter is
  `:tenant_scope_mismatch` (decision 43).
- Carry a scoped root's tenant across untenanted hops: a tenant relation joined
  through a shared intermediate is paired with the root's tenant column, and a
  retarget onto a shared relation (or a two-column domain's scope column)
  carries the admitted tenant set onto later joins and members (lesson 41b).
  Two-column domains pair tenant columns by name at every hop and in
  retargeted domains; the engine tenant binds only `source.tenant_field`
  (decision 41c).
- Bind the engine tenant only onto a DECLARED root tenant_field (a shared root
  with a same-named column, or a context naming another column, is refused),
  carry it into `query_filters/2` so query-scoped writes keep it, and
  intersect it with required tenant conjuncts (refusing one that excludes
  it). Recognise `{:eq, v}`, `{:=, v}` and `{"=", v}` tenant conjuncts, refuse
  a scoped read whose scope cannot be carried, carry a retarget origin's
  admitted values as a subquery, and pair tenants in `join_through`
  many-to-many joins and collections (review follow-ups to lessons 41-43).
- A trusted tenant on a shared root (no tenant field) is a typed
  `:missing_tenant_scope` refusal from `tenant_boundary/2`, `validate_scope/2`,
  execution and retarget, instead of an unknown-field failure (lesson 42).

- Preserve numeric and textual kinds for portable `type.is` predicates.
  Numeric strings remain text; exact numeric rules still accept their declared
  decimal-string operands. Genuine numeric values retain decimal membership,
  and scalar structs such as Decimal or Date do not become portable objects.
- Refuse portable evaluator resource exhaustion even for advisory rules.
  Oversized subjects, expensive conditions/logical branches and shared
  normalizer budgets cannot authorize a write. Ordinary advisory validation
  failures and successful normalization retain their behavior.
- Count portable text length in Unicode scalars, and replace native backtracking
  rule patterns with a bounded ASCII Thompson matcher. Report `evaluation_limit`
  for excessive state expansion or depleted work, without changing patterns.
- Share a finite work budget across a record's bindings, normalizers, conditions,
  logical branches, paths, collection operations and exact numeric arithmetic.
  Check input before normalization; a false condition or passing `any` branch
  cannot conceal a resource refusal. Preserve exact collection sums beyond the
  caller's Decimal precision and refuse oversized operands before conversion.
- Mark the pre-existing unavailable-PostgreSQL pool test `requires_db` so
  service-excluded suites do not attempt a connection to `invalid.local`.

- Add optional whole-query `render_rollup/2` adapter lowering and a structured
  joined-query composition port. Validate query policy before rendering and keep
  global bind finalization, aliases and join metadata; native ROLLUP is unchanged.

- Update the test-only Postgrex lock to patched 0.22.4.

- Repair the complete quality and Dialyzer gates with contracts matching the
  existing query, importer and formatted-result APIs, opaque set construction,
  tracked documentation extras, and removal of stale baseline filters. Direct
  configured LATERAL sources use the governed source normalizer; JSON Unix
  dates now represent UTC midnight rather than failing date conversion.

- Computed-value casts and JSON text extraction are rendered by the adapter's
  optional `render_computed_value/2` dialect callback, including casts used by
  literals, concatenation and division. PostgreSQL requires the companion
  adapter implementation; missing renderers fail closed. Closed expressions
  without those fragments use the adapter's existing quoting and parameters.
- Query-member runtime identifiers use the bounded identifier interner. Its
  global lock now has a process-specific requester, so concurrent initialization
  and atom creation obey the fixed VM-lifetime budget.
- The production-boundary audit permits only three exact historical input-type
  alias lines; native SQL and altered alias lines remain forbidden.

- Performance: `Selecto.execute/2` (and `execute_one/2`) do less per call;
  results, errors, tenant and complexity checks and telemetry events are
  unchanged.
  - The complexity check no longer builds the query a second time: the query
    is compiled once before the check, which reads the joins the compile
    resolved, and execution reuses that SQL. The `[:selecto, :telemetry,
    :compile]` span is therefore emitted before the legacy
    `[:selecto, :query, :complexity_analyzed]` event, not after it.
  - A complexity warning is logged once per query shape (compiled SQL text)
    instead of on every execution, at the same level and with the same text.
    `config :selecto, :complexity_warning_log, :every_call` restores the old
    behavior. `execute_with_metadata`, count, projection sum and streams still
    log on every call.
  - Adapters may declare `supports?(:execute_timeout)` when `execute/4`
    enforces a `timeout: ms` option. Queries then run in the calling process
    with the remaining time passed as `:timeout`, instead of in a task whose
    result is copied back (about 7 ms on a 5,000 × 20 result); a query past
    the timeout returns the same timeout error. Registered performance hooks
    or `cache: true` keep the task. See `Selecto.DB.Adapter`. Work that ends
    on the deadline's millisecond counts as timed out, so a driver timer that
    fires on the deadline still yields the timeout error.
  - Execute option schemas are compiled once, not on every call.
  - The performance hooks table is created at application start, so it no
    longer belongs to (and disappears with) the first process that used
    hooks, and a task no longer leaves hook entries behind.

- Security: close the ungoverned-write boundary. Writes execute only through
  the governed entry point, `SelectoUpdato`.
  - `Selecto.Write.execute/3`, `Selecto.Write.execute_prepared/3` and every
    adapter's `execute_write/3` and `execute_prepared_write/3` refuse a write
    without a `Selecto.Write.Authorization` for exactly that command, batch or
    graph, with `{:error, %Selecto.Write.Error{type: :ungoverned_write}}`. An
    authorization is opaque, single-use, bound to its payload, local to the
    issuing process, and issued only by `SelectoUpdato`.
  - `Selecto.Write.execute_unsafe/3`, `Selecto.Write.execute_prepared_unsafe/3`
    and the optional adapter callbacks `execute_write_unsafe/3` and
    `execute_prepared_write_unsafe/3` keep the raw path for trusted tooling and
    adapter tests only. A governed prepared write's preparation returns
    `{:ok, write, context, authorization}`.
  - `Selecto.Domain.WriteContract.compile/1` returns `:write_policy_missing`
    (previously `:write_not_declared`) for a domain without
    `writes.operations`. A contract now compiles without `writes.fields`, and
    `require_write_policy/2` refuses every operation but a delete with
    `:write_policy_missing` until the fields are declared. A registry that
    enables no operation compiles and executes nothing. There is no
    permissive mode.
  - The canonical examples declare the write tenancy of their references:
    `work_items` owners carry `tenant_field: :tenant_id`, and
    `camp_registrations.cabin_id` is a declared foreign key to the shared
    `camp_cabins` relation (`references.tenant_field: false`).

- `utc_datetime` columns accept `storage: :naive_utc` for zone-less
  timestamps that hold UTC, matching the Perl and Ruby cores.
  `Selecto.Domain.validate/1` and `Selecto.DomainValidator` reject `storage`
  on any other column type, on a computed column, or with any other value
  (`:invalid_column_storage`). The Elixir runtime does not compile query time
  zones, so the key has no SQL effect yet. Documented under "Instant Storage"
  in `docs/domain_schema_v1.md`.
- Security: harden the read path against the adversarial scenarios in the
  vault plan `selecto-adversarial-api-and-backend-test-scenarios`.
  - Data query members (CTE, recursive CTE and lateral) over a schema that
    declares `tenant_field` carry the root's tenant conditions as the root
    stands when it is compiled; a scoped root without a tenant condition fails
    with a `Selecto.PolicyViolation` of type `:missing_tenant_scope`.
  - Recursive CTEs whose recursive query joins the CTE are bounded at
    `max_depth` levels (default 100, at most 10000) through a trailing
    `selecto_depth` column. `max_depth` and `cycle_detection` are honored
    instead of dropped, and fail when the recursive query cannot carry them.
    Recursive data members accept `max_depth`.
  - Query-contract fields marked `internal` are no longer filterable unless
    the column sets `filterable: true` or a declared query filter names them.
  - `starts_with`, `text_contains` and the new `{:ends_with, text}` filter
    match literal text on every dialect: `[` is escaped as well as `%`, `_`
    and `!`. `Selecto.Expr.ends_with/2` builds `{:ends_with, text}` instead of
    an unescaped `{:like, "%" <> text}`.
  - Database and driver errors returned by `execute/2`, the metadata, count,
    projection sum and stream variants carry a fixed message and `details`
    with `category`, `sqlstate`, `recoverable?` and the `reason` kind, never
    SQL, parameters, server detail, constraint or column names, connection
    options or exit reasons (`Selecto.Error.from_driver/2`).
  - `execute_with_metadata/2`, `execute_count_with_metadata/2` and
    `execute_projection_sum_with_metadata/3` apply the complexity check and
    task timeout of `execute/2`; `execute_stream/2` applies the complexity
    check before it opens.
  - `Selecto.gen_sql/2` enforces the tenant scope as `to_sql/2` does unless
    `validate_tenant: false` is given.
  - `Selecto.Expr.normalize/1` normalizes nested `:and`, `:or` and `:not`
    groups once; it re-normalized every child per level, so a filter nested
    n deep cost O(2^n) (30 nested `not`s took about ten seconds).
  - Foreign-key `references.tenant_field` is validated: a field of the
    referenced relation, or `false`/`nil` for a relation shared by every
    tenant. The domain schema documents it and the write semantics of
    `immutable`, `write_once` and `server_managed`.

- Rebuild `Selecto.retarget/3` to the portable `query_retarget` 1.1.0
  semantics (certification specification 2.22.0). A retarget now returns a
  query configured on a domain rooted at the target relation, named by a join
  id (`:orders`) or a dotted join path (`"attendees.orders"`). The earlier
  query becomes the context: the result is the distinct target rows its
  joined read reaches under every filter kind and its required filters, so a
  filter on a join of the path constrains that join. Selections, filters,
  grouping, ordering, pagination, and subselects added afterwards resolve
  against the target and its own joins, and ORDER BY, GROUP BY, and LIMIT are
  no longer dropped. `:strategy` is `:in` (default) or `:exists`; the `:join`
  and `:cte` strategies and `:preserve_filters` are removed, so required and
  tenant filters can no longer be switched off. A target that declares
  `tenant_field` carries the root tenant condition or fails closed with
  `:missing_tenant_scope`. The domain `retarget` section's `targets` form an
  allow-list and `default_target` must be one of them. Errors raise
  `Selecto.Retarget.Error` with a `:code`. `post_retarget_filter/2` filters
  the target and requires a retargeted query, `pre_retarget_filter/2` adds to
  the context, `reset_retarget/1` returns the origin query, and
  `query_filters/2` refuses a retargeted query so it cannot scope writes.
  `Selecto.Builder.Retarget` is removed.

- Add the tenant boundary of certification specification 2.19.0.
  `Selecto.Tenant.tenant_boundary/2` and `require_read_boundary/2` check a
  domain that declares `source.tenant_field` for a trusted tenant (attached with
  `with_tenant/2`; for writes only under `writes.scope.tenant` on that field) or
  a positive tenant conjunct in the trusted host scope, as defined by the new
  public `tenant_conjunct?/2`. `Selecto.CannedPage.plan/3`, `run/3`,
  `Selecto.CoDomain.plan/5` and `lookup/5` now fail with
  `missing_tenant_scope` without one, and AND a trusted tenant into their
  queries. Direct `Selecto.execute/2` reads and domains without `tenant_field`
  are unchanged.

- Fix a race when concurrent first pooled queries start the connection-pool
  runtime lazily: `Selecto.ConnectionPool.Runtime.ensure_started/0` now waits
  until the pool registry and manager supervisor are ready, instead of
  returning as soon as the runtime name is registered. Previously some callers
  raised `ArgumentError` (`unknown registry` / `not a key that exists in the
  table`) or exited with `:noproc`. `Selecto.ConnectionPool.Runtime` now has
  public docs, `child_spec/1` for hosts that supervise it explicitly, and
  `ready?/0`.

- Resolve custom-column aliases in window expressions, including cycle detection.

- Add `Selecto.Configuration.Provider` for host-owned source definitions and
  provider execution through `Selecto.execute/2` and `execute_one/2`.
  Optional provider callbacks handle metadata, counts, sums, and streams, with
  strict governance validation before dispatch.

- `Selecto.Expr.text_contains/2` builds a literal substring filter
  (`LIKE '%value%' ESCAPE '!'`) with `%`, `_`, and `!` in the value escaped,
  matching the query contract's text `contains` comparator. `contains/2`
  remains JSON/array containment.
- Query members may be declared as portable data (`Selecto.QueryMembers.Data`):
  `ctes`, recursive `ctes` (`kind: :recursive`, `base`, `step`, `step_join`),
  and `laterals` whose queries are rooted at a relation in the domain's own
  `schemas` and written as `select`/`filter`/`group_by`/`order_by`/`limit` data.
  A recursive step may read the previous level with `["previous", column]`.
  The named member APIs (`with_cte/2`, `with_lateral/2`) execute them; function
  members are unchanged. The same data runs in the Perl runtime.

- JSON containment (`{field, {:json_contains, map}}`) accepts `:jsonb`
  columns as well as `:json`.
- `Selecto.unnest/3` registers its columns against the table function's own
  column names: selecting the alias reads `alias.value`, and the
  `alias_ordinality` column reads the requested ordinality column. Previously
  both compiled to identifiers the generated `AS alias(value, ordinality)`
  clause did not define.

- Canonical associations may omit `field`: configuration derives it from the
  association key, so a domain that validates also configures. An explicit
  `field` is preserved for existing domains.

- Added governed computed value columns (`computed: %{kind: :expression}`): a
  closed, typed value AST (`field`, typed `literal`, `coalesce`, `case`,
  arithmetic, `cast`, `json_text`, `lower`, `upper`, `concat`) shared with the
  native Perl runtime. Expressions are validated with the canonical contract,
  type-checked against declared root column types, compiled with bound
  literals and JSON path segments, and may cross associations. PostgreSQL only;
  other adapters fail closed.

- Documented and validated explicit write-only source associations backed by a
  complete `write.domain`, without granting query or join capability.
- Accepted option-free `%Regex{}` values in portable legacy `{:format, regex}`
  validators and converted supported patterns to canonical `text.pattern`
  rules without treating the regex struct as an unsafe write fragment.

- Added the database-native `Selecto.DB.SubscriptionPublisher` boundary and a
  fail-closed preflight for gap-free Domain Subscription snapshot/change feeds.

- Added approved collection access-pattern metadata for constrained
  Firestore-style collection queries, with explicit scope, tenant, identity,
  stable ordering, filter fields, index identity, and finite document/page bounds.

- Added approved physical source namespaces and explicit JSON-number semantics,
  with digest-bound cursors, normalized declared integer fields and capability
  gates. Added strict value-free native statistical inference evidence that
  requires authored selection before draft or drift processing.

- Added bounded document scalar set/unset contracts and ordered receipt
  postimages, with explicit missing/null cells, portable scalar and size bounds,
  and operation-derived write capabilities. Legacy increment hashes are preserved.

- Added explicitly authored ObjectId fields with canonical portable values, typed
  identities, predicates, signed cursors and results, atomic path validation, and
  release-wide query/write capability gates. Native inference remains separate.

- Added optional owned one-to-one object relations with inherited parent identity,
  explicit zero-or-one results, whole-parent validation, shared adapter fixtures,
  and release-wide query/write capability requirements. Drift recognizes object
  fields while keeping conditional child requiredness explicitly inconclusive.

- Added explicitly granted, bounded scalar-array contains/any/all predicates
  for strings, exact integers and booleans, with complete-array type validation
  and release-wide query/write capability requirements for shape refinements.

- Added explicitly granted root count and integer sum/min/max source queries,
  with bounded input, exact arithmetic, and one-row normalized results.

- Added an experimental document source seam with reviewed ShapeReleases,
  bounded structural inference, typed query plans, signed tenant-bound cursors,
  and explicit missing/null values. MongoDB and SQLite JSON control adapters
  consume the public source-query behavior independently.
- Added typed single-document action mutation and receipt contracts while
  retaining the existing write capability and authorization boundary.

- Added validated co-domain declarations, host-scoped governed lookups, and
  SQL-backed boolean predicate columns for action selection eligibility.
- Selection eligibility is presentation metadata, not a replacement for
  atomic action preconditions. Lookup execution requires adapter support.

### 0.5.0 baseline

#### Breaking
- Raised the package version to `0.5.0` and the coordinated adapter baseline to
  `0.5.0`.
- Removed heuristic automatic retargeting. Applications must now opt in with
  the explicit, validated `Selecto.retarget/3` API.
- Removed the redundant `json_extract_path`, `json_extract_path_text`, and
  unused `json_insert` operation names. Use `json_extract`,
  `json_extract_text`, and `json_set` in the reduced portable JSON contract.
- Removed implicit PostgreSQL adapter selection, `postgrex_opts`, the in-core
  `Selecto.DB.PostgreSQL` implementation, and PostgreSQL-named JSONB helpers.
- Replaced the PostgreSQL-named `:ilike` and `:to_char` query forms with
  portable `:case_insensitive_like` and `:datetime_format` intent.
- Native database types now require explicit adapter scoping; portable domains
  should use canonical JSON, collection, text-search, and temporal types.

#### Changed
- Database execution, placeholders, native type/error normalization, dialect
  fragments, hierarchy paths, pooling, streaming, transactions, query
  analysis, and benchmark behavior now cross explicit adapter ports.
- Dynamic subqueries and set operations retain source-adapter provenance when
  rebinding finalized placeholders for a different target adapter.
- Date/time extraction and formatting, normalized text, finite buckets, and
  case-insensitive comparisons now cross typed dialect ports and fail closed
  when the configured adapter has no implementation.
- `mix selecto.verify` now runs with an adapter-neutral verification probe.

#### Removed
- Removed unused Mneme test scaffolding, no-op query-monitoring calls, an
  unreachable helper expression, and obsolete internal audit ledgers.

#### Added
- Added portable domain query libraries with `defsegment`, `defprojection`,
  `defordering`, and `defview` authoring, typed segment parameters, nested
  projection shapes, runtime application helpers, and domain-contract
  validation.
- Added recursive projection composition and portable segment boolean algebra
  with AND, OR, NOT, NOR, and binary XOR combinators.
- Added `Selecto.Domain.Registry`, `Selecto.configure_registered/3`, and opaque
  domain references for resolving validated domains through a server-owned
  registry and authorization context at request boundaries.
- Added `Selecto.Context` helpers for atom-safe map reads, single-record
  context semantics, allowlisted parameter normalization, and portable
  write-result unwrapping without adding Phoenix or Ecto dependencies.
- Added canonical `components` UI metadata and preserved it in the UI domain
  projection, including the `query_params` state-exposure policy consumed by
  component packages.
- Added normalized registered-function signatures with optional overloads,
  overload-specific SQL names and return types, known Selecto type validation,
  non-null argument declarations, and deterministic structured resolution
  evidence.
- Added protocol-versioned function-verification requests and normalized
  reports, an optional adapter `verify_function/3` callback gated by the
  `:function_verification` capability, and explicit `:off`, `:warn`, and
  fail-closed `:strict` policies. Verification requests never include runtime
  argument values.
- Added `mix selecto.functions.verify --domain MODULE` with optional `--strict`
  policy and byte-stable timestamp-free JSON output. The task reports every
  registered overload in deterministic order and embeds the connected-proof
  boundary in both text and JSON evidence.
- Added schema-versioned `events` domain contracts with typed payload fields,
  required and nullable flags, enum and list validation, and an explicit
  additional-fields policy.
- Added validated `:event_stream` action metadata for aggregate and bounded-
  context identity, stream-id derivation, expected-version consistency, and
  declared possible events. Core governs this contract without deciding
  commands or appending events.

#### Fixed
- Removed the Timex runtime dependency from date-range helpers so current
  Phoenix applications can use Gettext 1.x without a dependency conflict.
- CTE dependency validation now rejects malformed, missing, duplicate, and
  circular references distinctly, and emits acyclic CTEs in stable dependency
  order.
- JSON operation validation now enforces required arguments, portable shapes,
  and clause compatibility; extraction comparisons now compile to bound filter
  parameters instead of a bare JSON expression.
- Registered function calls now reject known argument type mismatches and
  ambiguous overloads before SQL generation while preserving permissive
  handling for expressions whose type cannot yet be inferred.

## V 0.4.14 - SQL Construction and Tenant Derivation Hardening
--------------------------------------------------------------

#### Security
- Replaced interpolated JSONB path keys, JSON operator keys, containment
  payloads, and array-membership values with escaped literals or bound
  parameters, closing quote-based SQL injection paths.
- Restricted `ANY` and `ALL` array comparisons to an explicit operator
  allowlist, safely quoted `VALUES` CTE aliases, and validated dynamic window
  and recent-subfilter intervals before SQL construction.
- Made `to_sql/2` enforce required tenant scope by default, with an explicit
  `validate_tenant: false` escape hatch for trusted diagnostic derivation.

## V 0.4.13 - Versioned Portable Write Adapter Contract
------------------------------------------------------

#### Added
- Added protocol-versioned write capability validation and command-derived
  preflight for operations, atomic batches, generated keys, graphs, and
  operation-specific returning support.
- Added dialect-neutral graph materialization, delete-missing command, and root
  result helpers for use by every database adapter.

#### Fixed
- Defined `affected_rows` as logical matched and authorized rows rather than
  database-specific physical changed-byte counts.
- Reject missing, incompatible, or overstated adapter capabilities before any
  preview or execution callback can mutate data.
- Kept the bounded query-safety model explicitly connection-free, including
  PostgreSQL rollup-version detection, so proof runs cannot dispatch network I/O.
- Sanitized adapter failure details into portable adapter/reason categories so
  driver structs, connections, SQL, and bound values cannot leak through the
  Updato error boundary.

## V 0.4.12 - Fail-Closed Write and Publication Boundaries
---------------------------------------------------------

#### Added
- Added colocated domain write authoring through `source.columns.*.write` and
  `source.associations.*.write`, normalized into the existing canonical
  `writes.fields` and `writes.relationships` contract.
- Added deterministic bounded event-trace checking with reproducible portable
  counterexamples, plus governed query-composition and write-authority
  non-escalation proof suites.

#### Security
- Kept missing colocated `write` metadata read-only and made duplicate
  colocated/canonical write declarations fail closed instead of resolving by
  precedence.
- Rejected atom/string aliases within canonical write-operation and write-field
  registries, and rejected duplicate normalized assignment and returning
  identifiers at the portable command boundary.
- Validated and quoted every qualified relation, generated index, and column
  identifier used by view publication and materialized-view refresh.
- Extended strict domain SQL rejection to string-keyed raw and custom SQL
  metadata.
- Tightened UDF authorization so a declaration permits calls only at its exact
  `allowed_in` query site.
- Made set results fail closed for structural query mutations after `UNION`,
  `INTERSECT`, or `EXCEPT`; only further set chaining and outer ordering or
  pagination remain supported, with an independent SQL-build integrity check.
- Rejected mismatched or ambiguous row-tenant filters, conflicting tenant
  context aliases and overrides, execution-prefix substitution, and set
  operations whose operands carry different row identities or schema prefixes.

#### Fixed
- Replaced per-configuration pool atoms with deterministic Registry `:via`
  names, validated managed-resource liveness before reuse, retired stale
  managers, and stopped pools without supervisor restarts or linked-owner
  shutdowns.
- Cleared prepared-statement cache entries when a pool manager or direct pool
  stops, preventing dead pool PIDs from retaining stale preparation flags.
- Made set-operation SQL generation return the same list-shaped alias metadata
  as standard queries and corrected the public `gen_sql/2` contract.
- Corrected portable write execution contracts to include the ordered result
  list returned for atomic batches as well as single command/graph results.
- Preserved colliding atom/string map keys, real `struct` fields, improper
  lists, and invalid UTF-8 binaries in bounded proof artifacts through one
  shared JSON-portable encoder.
- Preserved explicitly activated dynamic joins even when no selected, filtered,
  grouped, or ordered field references them, so root-only queries cannot
  silently omit semantically significant inner or governed subquery joins.
- Repaired the PostgreSQL test harness to honor `SELECTO_POSTGRES_*` settings
  and the current structured execution result.
- Made Dialyzer blocking in CI with a location-specific, unused-filter-checked
  baseline for legacy findings; new warnings and obsolete filters now fail CI.

#### Changed
- Extended bounded verification with normalized write-registry collision states.
- Made CI install locked dependencies, reject documentation warnings, verify
  Hex package contents, and run bounded verification plus compile-cycle checks
  through `mix precommit`.
- Bumped the package version to `0.4.12`.

## V 0.4.11 - Portable Atomic Write Graphs
---------------------------------------------------------

#### Added
- Added adapter-neutral `Selecto.Write.Graph`, relation nodes, path-addressed
  rows, and generated-value bindings for atomic nested writes.
- Added graph validation for topology, required returning fields, generated-key
  override prevention, portable field types, sync identity, ownership
  predicates, and raw-SQL rejection.
- Extended the database write-adapter contract and `Selecto.Write` dispatcher
  to accept validated atomic graphs without adding a database dependency to
  core Selecto.

#### Changed
- Extended write-relationship contract validation for allowed operations,
  child domains, parent and child keys, identity fields, sync strategy, and
  delete-missing policy.
- Made portable command and graph validation fail closed for deeply nested
  raw-SQL markers and malformed graph structs instead of raising from the
  validator boundary.
- Bump package version to `0.4.11`.

## V 0.4.10 - Portable Query and Write Contracts
---------------------------------------------------------

#### Added
- Added column-local `default_grouping` and `default_aggregate` hints and
  preserved them through compiled columns and query-contract projection, so
  analytic clients can derive shared Aggregate and Graph defaults without
  adding metric or visualization registries to the Domain.

#### Security
- Restricted portable write commands and domain operation declarations to
  insert, update, upsert, and delete; retired operation ids now fail closed.
- Added reusable, non-mutating write-adapter conformance fixtures for all four
  operations plus atomic batch previews.

#### Changed
- Bump package version to `0.4.10`.

#### Fixed
- Preserved and globally renumbered bind parameters across UNION, INTERSECT,
  and EXCEPT operands for PostgreSQL-, SQL Server-, and question-mark-style
  adapters.
- Compiled outer set-operation ordering against selected output positions so
  composed `order_by`, limit, and offset clauses do not reference an
  operand table alias that is out of scope.

## V 0.4.9 - Elixir Anti-pattern Hardening
---------------------------------------------------------

#### Security
- Added a VM-lifetime bounded identifier interner for adapters and tooling that
  must preserve Selecto's atom-keyed domain contracts.

#### Changed
- Query complexity limits are now explicit per-call options with library
  defaults instead of global application-environment configuration.
- Replaced the SQL formatter's eight-argument parser recursion with an explicit
  parser-state map.
- Bump package version to `0.4.9`.

## V 0.4.8 - Bounded Formal Verification
---------------------------------------------------------

#### Security
- Added bounded-exhaustive verification for required query scope and fixed a
  fail-open path where an attached tenant id could satisfy validation before it
  had been applied as a required SQL filter.

#### Changed
- Added `mix selecto.verify`, JSON proof artifacts, a reusable bounded model
  checker, and exhaustive provider/consumer compatibility verification.
- Added package documentation for the exact bounded proof guarantees and
  remaining relational-equivalence boundary.
- Bump package version to `0.4.8`.

## V 0.4.7 - Runtime Safety and Execution Reliability
---------------------------------------------------------

#### Security
- Prevented query aliases, result metadata, dynamic joins, CTE names, subfilter
  paths, retarget targets, and Ecto-derived identifiers from creating unbounded
  runtime atoms. Atom-keyed result modes now reuse existing atoms and preserve
  unknown names as strings.
- Hardened SQL identifier quoting and documented `raw_sql` selectors and filters
  as trusted application-authored escape hatches that must not receive
  untrusted input.

#### Fixed
- Removed linked-task and raw-process fallbacks when the Selecto task supervisor
  is unavailable, preserving supervised execution semantics.
- Simplified query execution error handling so adapter failures remain
  structured while internal programming exceptions are no longer mislabeled as
  database failures.
- Fixed query-complexity rejection so rejected queries stop before execution.
- Made non-strict published-surface projection return diagnostics without
  failing, replacing a previously ineffective `strict: false` branch.

#### Changed
- Reworked hot select, CASE, grouping, and UNNEST accumulators to avoid
  quadratic list appends while preserving SQL and parameter ordering.
- Added strict production atom auditing to `mix precommit` and enabled Dialyzer
  on normal CI as a non-blocking baseline job while existing warnings are
  reduced.
- Added regression coverage for atom-table safety, struct field resolution,
  supervised tasks, identifier escaping, complexity rejection, and contract
  strictness.
- Bump package version to `0.4.7`.

## V 0.4.6 - Coordinated 0.5 Compatibility Guidance
---------------------------------------------------------

#### Changed
- Updated release guidance for the coordinated Selecto ecosystem point release,
  keeping current `0.4` lower bounds available while allowing companion
  packages to advertise the `0.5` compatibility line.
- Bump package version to `0.4.6`.

## V 0.4.5 - Presentation Metadata and Livebook Query Validation Fixes
---------------------------------------------------------

#### Added
- Added normalized presentation metadata helpers via `Selecto.Presentation`, so
  column display semantics such as measurements, temporal storage/display
  behavior, and formatted values can be described consistently from domain
  metadata.

#### Fixed
- Fixed raw and recursive CTE parameter preservation so CTE SQL with placeholders
  keeps its params through final query assembly.
- Fixed post-retarget filter validation so target-root fields such as
  `"quantity"` validate after `retarget(:order_items)`.
- Fixed `join_subquery/4` field exposure for expression macro selectors such as
  `{:field, "order_number"}`, allowing joined subquery aliases to validate in
  `select/2` and `order_by/2`.

#### Changed
- Bump package version to `0.4.5`.

## V 0.4.4 - UUID Filter Coercion and Dependency Refresh
---------------------------------------------------------

#### Fixed
- Fixed SQL filter coercion for `:uuid` and `:binary_id` fields so equality and
  list-style query predicates dump UUID values before execution, preventing
  Postgrex encode errors when UUID-backed primary keys or filter columns are
  queried with string inputs.
- Updated stale SQLite JSON containment regression coverage to match the current
  adapter behavior instead of expecting an unsupported-operation exception.

#### Changed
- Refreshed direct and transitive dependencies, including `timex`, `gettext`,
  `ecto_sql`, `postgrex`, `telemetry`, `nimble_options`, `stream_data`,
  `benchee`, `ex_doc`, `dialyxir`, and `mneme`.
- Bump package version to `0.4.4`.

## V 0.4.3 - Published Views, Source Metadata, and Validation Expansion
---------------------------------------------------------

#### Fixed
- Fixed aliased joins whose `source` points at a registered CTE so joined CTE
  fields resolve like ordinary join fields in `select`, `filter`, `group_by`,
  and `order_by`, with early validation for missing explicit CTE sources.
- Added regression coverage for manual and multi-CTE alias joins in core tests
  plus DuckDB-specific coverage for joined-CTE null filtering.
- Expanded eager validation into helper/builder query surfaces so window specs,
  UNNEST/JSON rowset helpers, and JSON/array helper builders now reject invalid
  field references before SQL generation, with matching regression coverage.
- Completed the composable expression follow-up surface with `group_by/1`
  macro support, and documented the shipped v1 design around a single
  `Selecto.Expr` module plus the filter-only uppercase `~SELECTO` sigil.
- Formalized root/source `source_kind` and `readonly` metadata for table-,
  view-, and materialized-view-backed domains, with domain validation coverage
  for valid and invalid view-source configs.
- Added `published_views` domain metadata plus `Selecto.ViewPublisher.validate/2`
  so Selecto-authored view contracts can validate stable aliased output columns
  and reject runtime-param queries before any DDL tooling is introduced.
- Added `Selecto.ViewPublisher.build_sql/2` and DDL builders for `CREATE VIEW`
  and `CREATE MATERIALIZED VIEW`, so validated published view specs can compile
  into stable SQL and publication DDL without runtime side effects.
- Added `Selecto.ViewPublisher.refresh/5` and `refresh_sql/2` helpers for
  materialized-view publication workflows, including support for concurrent
  refresh SQL where the adapter allows it.
- Added optional published-view `indexes` metadata plus generated index SQL
  suggestion helpers so materialized-view publication can carry explicit
  follow-up indexing guidance without forcing runtime side effects.
- Bump package version to `0.4.3`.

## V 0.4.2 - Expression DSL and Adapter Feature Expansion
---------------------------------------------------------

#### Added
- Added eager query-field validation through `Selecto.QueryValidator`, so core
  query-building APIs now reject invalid field references before SQL generation.
- Added focused regression coverage for eager validation across selectors,
  filters, ordering, grouping, dynamic columns, CTE references, and subquery
  placeholder binding.
- Added a composable expression layer with `Selecto.Expr`, including helper
  constructors for filters, selectors, ordering, window specs, and JSON select
  operations that normalize into Selecto's existing query AST.
- Added `Selecto.ExprMacros.where/1`, `Selecto.ExprMacros.select/1`, and the
  uppercase `~SELECTO` sigil for an initial Elixir-AST-based expression DSL,
  with focused coverage for helper composition and diagnostics.
- Added shared text-search helpers across adapters, including multi-field search
  helpers, capability alias normalization, and adapter-specific PostgreSQL,
  MySQL, and SQLite search modes/ranking support.
- Added expanded adapter-specific SQL support for JSON reads, lateral-style
  correlated reads, window aggregates, subselect aggregation, and registered
  UDFs across the PostgreSQL/MySQL/SQLite/MSSQL paths.

#### Changed
- Updated `Selecto.Query` to validate field references eagerly in `select/2`,
  `filter/2`, `pre_retarget_filter/2`, `post_retarget_filter/2`, `order_by/2`,
  and `group_by/2` while preserving build-time SQL validation as a safety net.
- Updated `Selecto.Query` to normalize helper-shaped inputs before validation so
  `Selecto.Expr` values can flow through the standard query-building APIs
  without adding a separate execution path.
- Updated text-search configuration handling to share mode/alias behavior across
  adapters while documenting the macro-free expression pipeline alongside the
  AST-backed DSL entry points.

#### Fixed
- Fixed eager validation for advanced field references, expanded list-filter
  placeholder handling, and corrected `VALUES` / recursive CTE SQL generation
  for MySQL-like and MSSQL adapters.
- Bumped package version to `0.4.2`.

## V 0.4.1 - Nested Subselect Correlation Fix
---------------------------------------------------------

#### Changed
- Fixed subselect correlation to honor explicit nested join paths when multiple
  relationship chains target the same schema, preventing repeated-schema paths
  from collapsing into the same `EXISTS` / `json_agg(...)` SQL.
- Added support for preserving `join_path` metadata on subselect configs so
  upstream builders can pass exact ancestry into SQL compilation.
- Bumped package version to `0.4.1`.

## V 0.4.0 - External Adapter Architecture
---------------------------------------------------------

#### Added
- Added baseline DuckDB external adapter coverage in core adapter tests and
  test-only optional dependency wiring for `selecto_db_duckdb`.
- Added `mix selecto.bench` to compare Selecto SQL generation against Ecto and
  break the cost down into build, clause, and orchestration stages for ongoing
  performance work.
- Added `retarget` as the preferred public name for query-root retargeting,
  including new `Selecto.Retarget`, `Selecto.Builder.Retarget`, and
  `Selecto.AutoRetarget` modules plus deprecated `pivot` compatibility wrappers.

#### Changed
- Reduced SQL builder overhead across select, where, order, from, and parameter
  finalization paths, and used the new benchmark to profile the remaining
  joined-query hotspots.

- Moved database adapter support to app-owned external packages, including the
  new `selecto_db_postgresql` reference path and companion packages for SQLite,
  MySQL, MariaDB, and MSSQL.
- Routed PostgreSQL execution, pooling, diagnostics, streaming, and query
  analysis through adapter hooks so core `selecto` no longer owns in-core DB
  adapter implementations.
- Clarified installation and migration docs to require explicit `selecto_db_*`
  dependencies in consumer applications.
- Renamed pre/post-pivot query state and filter APIs to `retarget` terminology
  while preserving backward compatibility for legacy `pivot` keys and helpers.

- Clarified cross-database adapter documentation to distinguish baseline adapter
  support from advanced feature parity, including more explicit README guidance
  for non-PostgreSQL backends and future external adapters such as DuckDB.
- Began extracting SQLite support into the external `selecto_db_sqlite` package
  and moved the shared `Selecto.DB.Adapter` contract toward a standalone
  package.
- Began extracting MySQL support into the external `selecto_db_mysql` package
  and updated core tests/docs to validate the external adapter path.
- Began extracting MariaDB support into the external `selecto_db_mariadb`
  package and updated core tests/docs to validate the external adapter path.
- Began extracting MSSQL support into the external `selecto_db_mssql` package
  and updated core tests/docs to validate the external adapter path.
- Began extracting PostgreSQL support into the external
  `selecto_db_postgresql` package and updated docs/tests toward the external
  adapter default.
- Moved `Selecto.DB.Adapter` into core `selecto` so consumer installs no longer
  pull adapter packages just to access the shared contract.
- Removed direct adapter package dependencies from core and replaced them with
  test-only adapter stubs so `selecto` stays adapter-agnostic at install time.
- Updated subselect alias and field quoting to use adapter-owned identifier
  quoting, fixing MSSQL subselect SQL generation.
- Added MSSQL-specific `{:to_char, ...}` SQL compilation for common datetime
  formats (`YYYY-MM-DD`, `YYYY-MM`, `YYYY`, `YYYY-WW`, `YYYY-Q`, `MM`, `DD`,
  `D`, `HH24`) so formatter selectors compile to SQL Server-compatible
  expressions instead of PostgreSQL `to_char(...)` syntax.
- Expanded MSSQL pagination coverage with datetime-format compilation
  expectations to guard cross-adapter SQL generation behavior.
- Updated adapter migration and support-level documentation to list DuckDB as a
  shipped external adapter package.

## V 0.3.16 - Overlay Safety, Detail Actions, and SQL Alias Reliability
---------------------------------------------------------

#### Added
- Added safe overlay association handling plus overlay-driven detail action
  support for `iframe_modal` and `live_component` actions.

#### Changed
- Refactored SQL subquery compilation to generate unique aliases and improve
  pagination query reliability.
- Raised the minimum supported Elixir version to `1.18`.
- Bumped package version to `0.3.16`.

## V 0.3.15 - Join Label Resolution Hardening
---------------------------------------------------------

#### Changed
- Updated joined-column label naming in `Selecto.Schema.Column` to always prefer
  assigned join/field names (`:name` or `"name"`) before falling back to
  `humanize/1`.
- Hardened assigned-name resolution so `nil` does not bypass fallback handling,
  and added regression coverage for atom-assigned names.
- Bumped package version to `0.3.15`.

## V 0.3.14 - Join Label Name Fallback Fix
---------------------------------------------------------

#### Added
- Added focused regression coverage in `test/selecto_schema_column_test.exs`
  for joined-column display labels honoring join config names across
  atom/string join keys.

#### Changed
- Updated `Selecto.Schema.Column` join label resolution to honor join config
  `:name`/`"name"` before falling back to `humanize(join)` when building
  joined column display names.
- Added atom/string join-key lookup fallback when resolving join metadata for
  display labels.
- Bumped package version to `0.3.14`.

## V 0.3.13 - Overlay Join/Schema DSL and OLAP Key Mapping Fixes
---------------------------------------------------------

#### Added
- Added `defjoin/2` and `defschema/2` to `Selecto.Config.OverlayDSL` so
  overlays can define top-level `joins` and `schemas` entries without
  replacing entire sections.
- Added overlay merge coverage and DSL tests for additive/deep merge behavior
  across `joins` and `schemas`.
- Added OLAP regression coverage ensuring `:star_dimension` and
  `:snowflake_dimension` joins honor explicit `owner_key`/`my_key`, including
  a snowflake normalization-chain case.

#### Changed
- Updated `Selecto.Config.Overlay.merge/2` to deep-merge top-level `joins` and
  `schemas` the same way query-member registries are merged.
- Updated OLAP join SQL generation to prefer explicit
  `dimension_key`/`owner_key` and `my_key` when building ON clauses instead of
  defaulting to `<join>_id = <alias>.id`.
- Bumped package version to `0.3.13`.

## V 0.3.12 - Package Metadata and Documentation Links
---------------------------------------------------------

#### Changed
- Updated package metadata description to better reflect Selecto's core query
  capabilities (joins, CTEs, OLAP, and hierarchical patterns).
- Added package links for SQL pattern references and the hosted demo
  (`https://seeken.github.io/selecto-sql-patterns`,
  `https://testselecto.fly.dev`).
- Bumped package version to `0.3.12`.

## V 0.3.11 - Subquery Parameter Binding Reliability
---------------------------------------------------------

#### Added
- Added focused regression coverage for parameterized subquery predicates in
  `test/subquery_param_binding_regression_test.exs`.
- Expanded `Selecto.Builder.Sql.Where` tests to cover placeholder binding for
  parameterized `IN` and `EXISTS` subquery filters.

#### Changed
- Updated SQL WHERE compilation so parameterized subquery predicates
  (`{:subquery, :in, ...}`, `{:subquery, :any|:all, ...}`, and
  `{:exists, ..., params}`) now convert inline `$n` placeholders into iodata
  param markers before final SQL parameterization.
- Fixed placeholder/param ordering so subquery predicate params are preserved in
  `Selecto.to_sql/1` output and no longer collide with outer-query parameters.
- Bumped package version to `0.3.11`.

## V 0.3.10 - CTE/VALUES Auto-Join and Syntax Cleanup
---------------------------------------------------------

#### Added
- Added CTE auto-join shortcuts and join inference for `with_cte/4`,
  `with_recursive_cte/5`, and `with_ctes/3`.
- Added `with_values/3` join shortcuts so inline `VALUES` clauses can be
  attached as joins with inferred fields.

#### Changed
- Removed legacy bracket field notation fallbacks and standardized joined-field
  path handling around dot notation.
- Removed legacy filter/literal selector fallback paths to keep query
  normalization behavior explicit and predictable.
- Bumped package version to `0.3.10`.

## V 0.3.9 - OTP Runtime and Execution Hardening
---------------------------------------------------------

#### Added
- Added supervised application boot via `Selecto.Application`, including
  managed task and connection-pool runtime children.
- Added typed public option validation via `Selecto.OptionsValidator`
  (`NimbleOptions`) for configure/execute/SQL-format/diagnostic entry points.
- Added query execution telemetry spans (`[:selecto, :query, :execution, ...]`)
  with stop metadata for status, row count, and error type.
- Added focused tests for option validation, telemetry span lifecycle coverage,
  and counter-backed cache stats behavior.

#### Changed
- Hardened query cache lifecycle with idempotent startup, safe fallback behavior
  when cache process is unavailable, ETS fast-path reads, and immediate
  post-write visibility.
- Moved query-cache hot stats paths to `:counters` for lower contention under
  high read/write load.
- Reworked connection pool manager lifecycle around
  `Registry + DynamicSupervisor` with adapter-aware pool naming.
- Replaced process-dictionary runtime state in hooks/pool transient flows with
  ETS-backed process-scoped storage for safer cross-process behavior.
- Bumped package version to `0.3.9`.

## V 0.3.8 - Property Testing and Tagging Hardening
---------------------------------------------------------

#### Added
- Added StreamData-backed property testing scaffolding under
  `test/property/`, including deterministic SQL generation checks,
  builder immutability checks, invalid-field failure-path checks, and an
  opt-in PostgreSQL-backed property suite.
- Added property-testing run documentation to the README, including
  `:requires_db` execution guidance and optional PostgreSQL env overrides.

#### Changed
- Updated tagging SQL builder paths to preserve many-to-many join metadata,
  improving compatibility for domains that rely on relationship metadata
  during tagging resolution.
- Updated tagging behavior/tests for Northwind-oriented scenarios in
  `Selecto.Builder.Sql.Tagging`.
- Bumped package version to `0.3.8`.

## V 0.3.7 - Cross-DB Baseline Expansion and PG18 Rollup Gating
---------------------------------------------------------

#### Added
- Added `test/cross_db_baseline_test.exs` with adapter-tagged baseline
  execution checks for PostgreSQL, MySQL, MariaDB, MSSQL, and SQLite.
- Expanded cross-DB baseline checks with adapter-executed query-shape coverage
  for select/filter/order/group/pagination paths.
- Added dedicated cross-database CI baseline jobs in
  `.github/workflows/ci.yml` for PostgreSQL, MySQL, MariaDB, MSSQL, and
  SQLite.
- Added concrete `Exqlite`-backed connect/execute support in
  `Selecto.DB.SQLite` (with structured fallback when dependency is unavailable).

#### Changed
- Updated CI dialyzer invocation to use current Dialyxir CLI behavior
  (`mix dialyzer` without deprecated `--halt-exit-status`).
- Stopped tracking generated Dialyzer PLT artifacts under `priv/plts/` and
  updated gitignore rules so CI/build environments generate fresh compatible
  PLTs per runtime.
- Updated `mneme` dependency to be available in `:dev` and `:test` so
  `mix format --check-formatted` works in CI when formatter imports dep rules.
- Added test-only adapter driver dependencies (`myxql`, `tds`, `exqlite`) to
  support cross-database baseline integration runs.
- Updated adapter stream capability errors to include structured
  `unsupported_feature: :stream` details when adapters do not support
  streaming.
- Updated ROLLUP ORDER BY compatibility behavior to auto-disable `rollupfix`
  wrapping on PostgreSQL 18+ while preserving wrapper safety for older
  PostgreSQL versions.
- Bumped package version to `0.3.7`.

## V 0.3.6 - Usage Rules and Multi-Tenant Plan Expansion
---------------------------------------------------------

#### Added
- Added `usage-rules.md` with concise guidance for agentic workflows and
  automated rule aggregation tooling.
- Expanded `docs/plans/multi_tenant_usage_patterns.md` with concrete
  implementation phases, API sketches, cross-package coordination points, and
  phase-level acceptance criteria.
- Added first-class tenant helpers in `Selecto.Tenant` and top-level API
  delegates (`with_tenant/2`, `tenant/1`, `apply_tenant_scope/2`,
  `require_tenant_filter/2|3`) for runtime tenant scoping.
- Added runtime tenant coverage tests for context normalization, required
  filters, SQL generation, and execution option prefix merging.
- Added explicit database adapter modules under `Selecto.DB.*`
  (`PostgreSQL`, `MySQL`, `MariaDB`, `MSSQL`, `SQLite`) plus shared
  `Selecto.DB.Adapter` behavior.
- Added prioritized delivery roadmap at
  `docs/plans/prioritized_delivery_roadmap.md`.
- Added `Selecto.execute_stream/2` and `Selecto.Executor.execute_stream/2` for
  incremental row consumption, with PostgreSQL cursor-backed streaming for
  direct connections and adapter `stream/4` integration support.
- Added stream-contract coverage for unsupported contexts (`:pool`,
  `:ecto_repo`, and adapters without `stream/4`) and receive-timeout behavior
  for stalled cursor producers.
- Added/expanded subfilter join-path resilience for via joins, including
  top-level case-insensitive `AND` parsing, reordered predicate selection, and
  deduplication of duplicate join steps.
- Added compound subfilter join-path batch resolution in registry flows to
  reduce repeated resolution overhead and improve consistency.
- Added first-class multi-arg function selector support via `{:func, ...}` DSL,
  including distinct/filter options and alias handling in select builder paths.
- Added explicit adapter stream capability contract expectations in execution
  paths (`supports?(:stream)` + `stream/4`) with validation coverage.

#### Changed
- Clarified tenant-isolation recommendations for shared-table, schema-prefix,
  dedicated database, and hybrid deployment models.
- Updated query/filter pipelines and SQL WHERE compilation to include runtime
  `set.required_filters` alongside domain required filters, with deduping.
- Updated execute paths (`execute/2`, `execute_with_metadata/2`,
  `execute_one/2`) to inject tenant-derived `:prefix` when no explicit prefix
  option is provided.
- Updated SQL param placeholder resolution to use adapter module
  `placeholder/1` when available.
- Replaced legacy `Selecto.Adapters.PostgreSQL` references in connection pool
  setup with `Selecto.DB.PostgreSQL`.
- Completed pooled execution success handling in `Selecto.Executor` for
  connection-pool execution paths and improved generic adapter pool startup
  behavior to fail safely for unsupported adapters.
- Updated default `execute/2` path to route through
  `Selecto.Performance.Hooks.with_hooks/3`, including hook propagation across
  timeout task boundaries and tenant-aware cache key namespacing.
- Added tenant scope policy helpers (`tenant_required?/2`,
  `validate_scope/2`, `ensure_scope!/2`) and wired fail-fast validation into
  execute paths and `query_filters/2` derivation by default.
- Improved Ecto `has_through` association introspection to derive
  `owner_key`/`related_key` from through-path metadata instead of `:id`
  fallbacks.
- Added PostgreSQL stream support for pooled connection references when a
  streamable pool connection handle is available.
- Bumped package version to `0.3.6`.

## V 0.3.5 - Query Tooling, Diagnostics, and Livebook Ergonomics
---------------------------------------------------------

#### Added
- Added explicit pre/post retarget filter APIs:
  - `Selecto.pre_retarget_filter/2`
  - `Selecto.post_retarget_filter/2`
- Added query filter introspection helpers:
  - `Selecto.pre_retarget_filters/1`
  - `Selecto.post_retarget_filters/1`
  - `Selecto.query_filters/2`
- Added SQL output utilities:
  - `Selecto.SQL.Formatter`
  - `Selecto.format_sql/2`
  - `Selecto.highlight_sql/2`
- Added SQL generation options to `Selecto.to_sql/2`:
  - `pretty: true`
  - `highlight: :ansi | :markdown`
- Added query diagnostics helpers via `Selecto.Diagnostics`:
  - `Selecto.explain/2`
  - `Selecto.explain_analyze/2`
- Added notebook execution helper module `Selecto.Livebook` with shared
  explain/run helpers for demos and livebooks.
- Added tests for query enhancement APIs and diagnostics SQL generation.

#### Changed
- Improved selection-shape handling so known JSON computed aliases can be used
  in `select_shape/2` and resolved into explicit field selectors.
- Improved missing-field errors to provide better guidance when a selection
  references a computed alias.
- Updated livebook examples to use shared filter extraction through
  `Selecto.query_filters/1` where read-query filters are reused in write flows.
- Bumped package version to `0.3.5`.

## V 0.3.4 - Structured Selection Shapes
---------------------------------------------------------

#### Added
- Added `Selecto.select_shape/2` to compile nested list/tuple selection shapes
  into regular selectors plus correlated subselects.
- Added `Selecto.execute_shape/2` to execute shaped queries and materialize each
  row back into the original nested list/tuple structure.
- Added `Selecto.SelectionShape` with shape parsing, subselect inference for
  single-join nested containers, and row materialization helpers.
- Added focused coverage for shape compilation, SQL generation, and nested
  materialization behavior.

#### Changed
- Bumped package version to `0.3.4`.

## V 0.3.3 - Extension Framework & PostGIS Package Extraction
---------------------------------------------------------

#### Added
- Added a first-class extension contract via `Selecto.Extension` and shared
  extension dispatch/normalization helpers via `Selecto.Extensions`.
- Added extension loading from domain definitions (`:extensions`) during
  `Selecto.configure/3`, with normalized extension specs persisted on
  `Selecto` and processed configuration state.
- Added extension hook support to `Selecto.Config.OverlayDSL`, including
  extension DSL imports, compile-time setup callbacks, and overlay fragment
  merging.
- Added extension callback surfaces for companion packages
  (`components_views/2`, `updato_domain/2`, `ecto_type_to_selecto_type/2`) to
  support ecosystem integration.
- Added/expanded tests for extension normalization, callback dispatch, and
  overlay integration behavior.

#### Changed
- Extracted PostGIS extension implementation from `selecto` core into the
  dedicated `selecto_postgis` package while keeping the runtime module contract
  as `Selecto.Extensions.PostGIS`.
- Moved PostGIS-specific Ecto custom type mapping out of `Selecto.EctoAdapter`
  core matching and into extension callback dispatch
  (`ecto_type_to_selecto_type/2`).
- Updated extension-related docs and examples to clarify package boundaries and
  extension loading patterns.

## V 0.3.2 - Path Syntax Consistency & Documentation Expansion
---------------------------------------------------------

#### Fixed
- Standardized nested join field-path handling around dot notation for
  consistency in schema join resolution and tests.

#### Added
- Expanded ecosystem references in the README for Livebooks, tutorials, and
  hosted demo usage.
- Added a cross-database support planning document (MySQL, MSSQL, SQLite).
- Expanded cross-database planning docs with extension architecture guidance
  and PostGIS considerations.
- Added multi-tenant usage pattern documentation.

#### Changed
- Released package version `0.3.2`.
- Updated documentation/repository references to the `selecto-elixir`
  organization for published project docs.

## V 0.3.1 - CTE Module Naming Compatibility
---------------------------------------------------------

#### Fixed
- Resolved case-insensitive filesystem conflicts (notably on macOS) caused by
  having both `Selecto.Builder.Cte` and `Selecto.Builder.CTE`.

#### Changed
- Renamed the advanced CTE SQL builder module from `Selecto.Builder.CTE` to
  `Selecto.Builder.CteSql`.
- Updated internal SQL compilation flow to call `Selecto.Builder.CteSql`.

#### Compatibility
- Kept `Selecto.Builder.Cte` as the compatibility/legacy API surface for
  helper-style CTE functions.

## V 0.3.0 - Security & Validation Overhaul
---------------------------------------------------------

#### Removed (API Surface Cleanup)
- Removed unused modules from the published API surface:
  - `Selecto.Connection`
  - `Selecto.OptionProvider`
  - `Selecto.QueryTimeoutMonitor`
  - `Selecto.PhoenixHelpers`
  - `Selecto.Performance.Optimizer`
- Removed obsolete examples/tests tied to those modules.
- Notes:
  - `Selecto.AutoRetarget`, `Selecto.Config.Overlay`, and `Selecto.Performance.Hooks` remain supported.
  - Workspace runtime and test suites were revalidated after cleanup.

### PHASE 4: Domain Validation Layer Implementation

#### Added
- **`Selecto.DomainValidator` module** - Comprehensive domain configuration validation
  - `validate_domain!/1` - Raising validation function
  - `validate_domain/1` - Non-raising validation function  
  - `Selecto.DomainValidator.ValidationError` exception type
  - Detailed error formatting with clear diagnostic messages

#### Enhanced
- **`Selecto.configure/3`** - Added optional `validate: true` parameter
  - When enabled, validates domain before processing
  - Backwards compatible - validation disabled by default
  - Updated documentation with validation examples and usage

#### Validation Features
- **Domain Structure Validation**
  - Required top-level keys (source, schemas)
  - Schema structural integrity (required keys, column definitions)
  - Association queryable reference validation
  - Join reference validation (associations must exist)

- **Advanced Validation Logic**
  - **Join dependency cycle detection** - Prevents infinite recursion
  - **Advanced join type validation** - Required keys for specialized joins:
    - `:dimension` joins require `dimension` key
    - `:hierarchical` materialized path requires `path_field`
    - `:hierarchical` closure table requires `closure_table`, `ancestor_field`, `descendant_field`
    - `:snowflake_dimension` requires non-empty `normalization_joins`
  - **Field reference validation** - Basic existence checking for filters/selectors

#### Tests Added
- **16 comprehensive validation test cases** covering all error conditions and success paths
- Integration testing with main Selecto API
- Real circular dependency cycle detection
- Advanced join requirement validation

#### Files Added
- `lib/selecto/domain_validator.ex` - Main validation module
- `test/selecto_domain_validator_test.exs` - Comprehensive test suite

### PHASES 1-3: Complete SQL Parameterization Security Refactor

#### Security Enhancement - Complete SQL Injection Prevention

**PHASE 1: WHERE Clause Parameterization**
- Replaced string interpolation with iodata parameterization in WHERE builders
- Eliminated sentinel pattern `^SelectoParam^` usage in WHERE clauses
- Added `Selecto.SQL.Params` module for safe parameter handling

**PHASE 2: GROUP BY & ORDER BY Parameterization** 
- Extended iodata parameterization to GROUP BY and ORDER BY clauses
- Added `Params.finalize/1` for converting `{:param, value}` markers to `$N` placeholders
- Comprehensive test coverage for new parameterization system

**PHASE 3: SELECT & FROM Parameterization**
- Refactored SELECT builder to use iodata parameterization
- Enhanced FROM builder with structured parameter handling  
- All SQL generation clauses now use safe iodata-based approach

**PHASE 4: Legacy Code Elimination**
- Removed all legacy string-based SQL building functions (76+ lines removed)
- Consolidated iodata functions as primary implementations
- Eliminated dual-path logic throughout the system
- Complete removal of sentinel pattern handling

#### Security Benefits Achieved
- ✅ **Zero SQL injection vectors** - No string interpolation paths remain
- ✅ **Complete parameterization** - All user values use structured parameters  
- ✅ **No sentinel artifacts** - `^SelectoParam^` patterns completely eliminated
- ✅ **Type safety** - Values preserve types through parameter pipeline
- ✅ **Production ready** - Robust validation prevents configuration errors

#### Files Modified (Security Refactor)
- `lib/selecto/builder/sql.ex` - Complete refactor with legacy code removal
- `lib/selecto/builder/sql/select.ex` - SELECT builder iodata conversion
- `lib/selecto/builder/sql/where.ex` - WHERE parameterization
- `lib/selecto/builder/sql/group.ex` - GROUP BY parameterization
- `lib/selecto/builder/sql/order.ex` - ORDER BY parameterization
- `lib/selecto/sql/params.ex` - Parameter handling utilities
- `lib/selecto.ex` - Enhanced with validation integration

#### Files Added (Security & Testing)
- `test/selecto_where_iodata_test.exs` - WHERE clause iodata tests
- `test/selecto_sql_params_test.exs` - Parameter handling tests  
- `test/selecto_group_order_test.exs` - GROUP/ORDER BY tests
- `test/selecto_select_from_test.exs` - SELECT/FROM iodata tests
- `test/selecto_integration_test.exs` - End-to-end parameterization tests
- `PHASE2_COMPLETE.md` - GROUP/ORDER BY documentation
- `PHASE3_COMPLETE.md` - SELECT/FROM documentation  
- `PHASE4_COMPLETE.md` - Legacy elimination documentation

#### Test Results
- **39 total tests** - All parameterization and validation tests passing ✅
- **23 parameterization tests** - Complete SQL generation coverage
- **16 validation tests** - Domain configuration validation coverage

---

CHANGES (Legacy)

- refactor configuration system- joins, filters, columns

V 0.2.6
-------

- prep for move to org

V 0.2.4
-------

- support for filter form updates

V 0.2.3 TODO
------------

- bug fixes
- fix for rollup sorts
- date helpers

V 0.2.2 TODO
------------

- bug fixes
- update some where handlers

V 0.2.1
-------

- upd to keep sync with comp
- remove unused ecto query builder

V 0.2.0
-------

- Support custom filters
- switch to build SQL directly

V 0.1.3
-------

- support for subqueries fragments in select

V 0.1.2
-------

- Support for custom cols

V 0.1.0
-------

Initial Release
