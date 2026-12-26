# Authored domain check

Selecto is local, undeployed, pre-release library code tested with synthetic fixtures.

`Selecto.Domain.check/2` checks an authored JSON document offline, using the same
collector as `Selecto.Domain.load_json/1`. Pass JSON text or a string-keyed JSON
object. Native Elixir maps continue to use `Selecto.Domain.validate/1` and its
native compatibility diagnostics. The authored boundary collects independent
findings, suppresses checks whose prerequisites are invalid, and never opens a
database, resolves a publication, or loads a module named by the document.

```elixir
result = Selecto.Domain.check(File.read!("orders.domain.json"))
result["valid"]
# Optional static adapter declaration; no connection is made:
Selecto.Domain.check(document, adapter_config: %{
  "adapter" => "postgresql", "allowed_roles" => ["reader"],
  "context" => %{"role" => "reader"}
})
```

`Selecto.Domain.check_adapter_config/1` returns the same wire error findings
for a standalone static adapter configuration; an empty array means admitted.
It has the same input limits and performs no I/O.

Input rule subjects may name any declared root column without write publication.
Evidence and transaction paths remain host-owned JSON. These admissions agree
between `load_json/1` and native `validate/1`. Both validate nested relationship
domains, including tenancy and rules; diagnostics compose the full nested root.
A numeric result name uses decimal string form (`1000.0` becomes `"1000"`).

Results have `valid`, `domain`, numeric `schema_version` (or null), `errors`
and `warnings`. Valid schema 2 results carry the loaded RFC 8785 SHA-256
`fingerprint`; valid schema 1 results carry `fingerprint: null`. Invalid results
omit it. Supplying `adapter_config` adds a separate `adapter_errors` array;
`valid` requires both error arrays to be empty. Findings contain `code`,
`severity`, `path`, RFC 6901 `pointer`, `message`, and `suggestion`. The texts are
fixed, except for the findings about [tenant paths and unknown
keys](#tenant-paths-and-unknown-keys), which name tables, columns, associations and keys.
Findings are unique by path/code and ordered by UTF-16 path tokens, numeric indices,
then code. Messages never contain other submitted values.

A domain in which no table declares a tenant column has one line in `notes`: its tenant paths were not checked. It does not change `valid`.

Limits apply before normalization, migration or fingerprinting: 16,777,216
UTF-8 bytes, depth 64 below the root (including scalar leaves), and 65,536 UTF-8
bytes per string/key. Parsed objects use compact UTF-8 JSON size. Non-JSON terms
are refused. Schema versions are numeric 1/2; omitted/null and legacy string
"1" select version 1. Other versions refuse. Input does not create identifier
atoms; runtime identifier conversion uses `Selecto.Identifier` where required.

Authoring warnings are `missing_field_description`, `unused_schema`,
`unused_join`, and `domain_schema_deprecated`. Warnings accompany errors and do
not alter admission or fingerprints. Field-local rules keep submitted
locations, and related paths use their binding's input/candidate/action-input
scope. Evidence and transaction values remain host-owned JSON.

## Tenant paths and unknown keys

What is unsafe is an error, and such a domain does not load, whether it is JSON or written
in Elixir. `Selecto.configure/3` refuses it also with `validate: false`, and so do
`configure_registered/3`, `Selecto.Domain.load_json/1` and `validate/1`, and a write that
names a domain. No option turns this off. The error has the code below if nothing else is
wrong with the domain.

| Error | What to correct |
| --- | --- |
| `shared_to_tenant` | A table that all tenants share leads to a tenant's table, by an association, its join table (`through.table`), a join with `non_assoc: true`, or a CTE, lateral or subquery of `query_members`. |
| `foreign_key_tenant_scope_undeclared` | No schema describes a join table, or its definitions disagree about the tenant column. Without any tenant in the domain this is a warning. |
| `invalid_tenant_field` | Two definitions of one table disagree about its tenant column, or a JSON table names a tenant column that it does not list in its fields and columns, or its `tenant_field` names no column, or `"tenant_field": false` stands on a table whose rows belong to a tenant or to a tenant's row or on the table that the domain starts on, or a foreign key names the tenant column of a table that the domain describes without one, or not at all. |
| `invalid_relationship_ownership` | A table is called owned where it cannot be, or belongs to its parent on one path and is shared on another; a write relationship does not say whose rows it writes; or the child of a `join_only` relationship is no join table. |
| `owner_key_compare_undeclared` | Owned rows without a tenant column are joined by a text key, or by one without a declared type, and the association does not say `"key_compare": "same"`. |
| `owner_key_types_differ` | The two key columns of such rows are not of one kind: two integers, two texts, or the same type. |
| `conflicting_write_scope` | The domain has both `writes.scope` and `writes.scopes`, or a version 2 document has both `tenant` and `writes.scopes`. |
| `invalid_expected_cardinality` | An operation of the write settings has a count that is not clear, such as `null`, the text `"2"` or a number above 999999999, or `bulk` is neither `true` nor `false`. |
| `invalid_relationship_bounds` | A `min_items`, `max_items`, `max_rows` or `write.max_mutations` of a write relationship is no whole number, such as `null` or the text `"2"`, or `max_items` is less than `min_items`. |
| `unknown_domain_key` | A key of the write settings, or of a join table (`through`), is not known. A misspelt limit would limit nothing. Correct the spelling or remove the key. `hidden_fields` is refused in any table: write `redact_fields`. |

[Domains that no longer load](unsafe-domains.md) shows each of these with its cure.

| Warning | What to check |
| --- | --- |
| `possible_tenant_field` | A column looks like a tenant column. Declare it or mark the table as shared. |
| `tenant_undeclared` | A tenant's rows lead to this table, and it does not say whose rows it holds. It counts as shared. Declare its `tenant_field`, say `"tenant_field": false` if all tenants share it, or `"ownership": "owned"` on the association if its rows belong to the parent. Each table is listed once, and not beside `possible_tenant_field`. |
| `join_table_unfiltered` | A `through` without `where` reads a table on which a relation has `required_filters`. They do not hold for the join table: state the condition in `through.where` if it should. |
| `invalid_tenant_field` | A foreign key names a tenant column that is not the one that the table declares, or calls the table of the tenants itself shared. |
| `unknown_domain_key` | A column has a key that is not known, or a write setting has one that only another runtime reads. |

Keys that begin with `x-` in the write settings and in columns are yours: Selecto never reads
them.

### Correcting a domain that no longer loads

| The error names | Do this |
| --- | --- |
| a shared table that holds a tenant's rows | Declare its tenant column: `tenant.field` for the source of a version 2 document, `tenant_field` elsewhere. |
| a table without a tenant column whose rows belong to their parent | Put `"ownership": "owned"` on the association from the parent. Start from the parent: alone, such a table is refused if it leads to a tenant's table. |
| a table that really is shared | Remove the path. Start from the tenant's table, or retarget from it. |
| a join table | Add a schema for it, with its `tenant_field` if it has one. |
| two definitions of one table | Declare the same `tenant_field` on both. A self join is the usual case. |
| a foreign key | Add a schema for the referenced table, with its `tenant_field`. |
| a write relationship | Say `"ownership": "owned"`, `"join_only"` for a join table, or `"shared_reference"` for rows that it only names. |
| `writes.scopes` | Keep `writes.scope` (`tenant` in version 2). |

On tables without a tenant declaration, the check looks for exact matches
to `tenant_id`, `org_id`, `organization_id`, `account_id`, `company_id` and
`workspace_id`. It also checks names used for tenant columns elsewhere in
the document, including nested writes and join tables. It skips tables
marked with `writes.scope.shared` or `writes.scopes.shared` set to true, and
joined tables with `"tenant_field": false`.
A name alone never sets a tenant or changes how a domain loads, reads or writes.

The check follows the associations from the source, also those without a join. A table
is a tenant's if it declares its tenant column: `tenant.field` for the source of a version 2
document, `tenant_field` elsewhere. Without one it is shared by all tenants, unless an
association calls it owned.

- Orders may lead to shared products, and products to shared categories.
- Products may not lead to orders, nor orders by way of products to a tenant's reviews.
  Declare the reviews on the orders instead.
- Order lines without a tenant column may lead to a tenant's items if they belong to their
  order. Say so on the association from the order, or in the relationship that writes it:

```json
{"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many", "ownership": "owned"}
```

If the key is a text, also say `"key_compare": "same"`, or declare the tenant column of the lines
([why](unsafe-domains.md#owned-rows-joined-by-a-text-key)).

The parent of an owned table is a tenant's table or owned itself, and the association
matches its [whole primary key](domain_schema_v1.md) without a join table. That a
relationship is writable says nothing about ownership. The parent may also use its owned
rows as a join table, by the same columns, and that may lead to a tenant's table. A domain
that names no tenant gets no error about ownership.

Table names are compared without regard to case, and `orders` may be `sales.orders`;
`old.orders` and `sales.orders` are two tables. The check reads the document only. It
cannot tell from a name alone whether a column belongs to a tenant.

## Command line and MCP

With `selecto_mix` in the host project:

```sh
mix selecto.domain.check --format json orders.domain.json
mix selecto.domain.check --strict one.domain.json two.domain.json
mix selecto.domain.check --adapter-config adapter.json orders.domain.json
# Exported normalized envelopes use a separate task:
mix selecto.domain.artifact.check orders.normalized.json
```

`--format text|json` defaults to text. One JSON input produces one result;
multiple inputs produce an array in argument order. Exit 0 means valid, even
with warnings; exit 1 means errors or warnings under `--strict`; exit 2 means
usage, unreadable/invalid UTF-8 files, or refused adapter configuration. Strict
affects status only. Readable malformed JSON is a validation error (1). An
unreadable position is `{"file":"submitted filename","unreadable":true}`.
Status 2 takes precedence. Text prints errors before warnings and escapes
controls and Unicode format characters in filenames and pointers.
The Mix task uses `exit({:shutdown, code})` for nonzero statuses; in-process
callers must catch exits. No host application is started by this task.

The MCP tool `validate_domain` accepts exactly `{"document": OBJECT}` and returns
the result directly as `structuredContent`. Invalid documents are successful
tool invocations with `valid:false`. Authentication, rate limits, and the
existing tool-call telemetry span still apply. It is discoverable without a
published domain in standalone and integrated modes. It accepts no filename,
URL, adapter configuration, stored domain ID, engine or trusted context.
Transport budgets may be smaller than the library limits.

The normative contract is `selecto-protocol/spec/domain-check-v1.md` and the
certification harness `docs/domain_check.md`, profile `domain_check` 1.0.0.
Core's synthetic shared corpus covers load/check verdict and fingerprint
agreement. `MIX_ENV=test mix run scripts/bench_domain_check.exs` measures a
4,000-schema/association input against load time.

Contract diagnostics are exhaustively mapped by a source-inventory test. An unexpected internal code is logged for diagnosis and returns `invalid_domain` at its nearest declaration. Authored mistakes remain successful validation results across the library, CLI and MCP. Lowered field, relationship and action-input rules retain their submitted `rules/i` locations. Non-array semantic paths use the containing declaration; invalid path elements retain their array index (wire specification rows 130 and 137). Only `events` uses `invalid_section_shape`; other refused registry/container shapes use `invalid_domain` (rows 100 and 158).

Normalizer and legacy validator identifiers are checked as scalar tokens before conversion, so malformed container tokens return field-authoring findings instead of raising a string-conversion error.

Each document collector, including nested relationship domains, has a final exception boundary. Unexpected exceptions log only their class and code site and return `invalid_domain` at that document root. `load_json/1` returns an error for the same failure. Core, selecto_mcp and selecto_mix set `SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE=1` in their test helpers, so plain `mix test`, precommit and CI test runs re-raise unexpected exceptions. CLI children inherit the flag from selecto_mix tests, including when the host runs in the dev environment. The mutation script sets the flag itself; set it explicitly for standalone loader comparisons and other verification scripts. The synthetic exception-boundary test temporarily disables it to exercise the production fallback, then restores it.

Run `MIX_ENV=test SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE=1 mix run scripts/fuzz_domain_check.exs 60000` for deterministic scalar-to-container and container-to-scalar mutations, including deeply nested objects, arrays, `[{}]`, and `[[null]]`. Optional second and third arguments supply a fixture-candidates NDJSON file and an output directory for failed documents. It checks text/object equality, check/load verdicts, and accepted schema-2 fingerprints.
