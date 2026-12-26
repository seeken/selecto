# Selecto Domain Specification — Schema Version 1

This document is the normative specification for Selecto domain maps and the
normalized domain contract in Selecto 0.5. Normative words such as **MUST**,
**MUST NOT**, **SHOULD**, and **MAY** have their usual requirements-language
meaning.

A Selecto domain is a declarative, versioned description of the data,
relationships, query surfaces, write permissions, actions, governed imports, choices, capability
names, and event contracts that an application elects to expose. It is a governance
contract for operational applications; it is not a database schema dump, an
authorization decision engine, or a substitute for database roles, constraints,
transactions, and row-level security.

## Scope And Representations

The domain contract has three deliberately distinct representations:

1. **Authored domain** — the Elixir map supplied by an application, generator,
   or overlay. This is the representation consumed by `Selecto.configure/3`.
2. **Normalized domain** — the deterministic envelope returned by
   `Selecto.Domain.normalize/1` or `Selecto.Domain.validate/1`. It classifies
   sections, expands supported shorthand, and exposes stable consumer
   projections without mutating the authored input.
3. **Runtime configuration** — the adapter-aware query configuration compiled
   by `Selecto.configure/3`. It is an internal runtime structure, not a portable
   serialization format.

These representations are related but not interchangeable. In particular,
`Selecto.configure/3` validates and compiles the authored map; it does not replace
that map with the normalized envelope. Consumers that need a stable portable
contract MUST call `Selecto.Domain.validate/1` and use one of the documented
projections rather than depending on runtime configuration internals.

## Conformance

An authored domain conforms to schema version 1 when all of the following hold:

- it is a map containing valid `source` and `schemas` sections;
- `Selecto.Domain.validate/1` returns
  `{:ok, normalized, diagnostics}`;
- every warning relevant to the producer's deployment policy has been reviewed;
- if the domain will be passed to `Selecto.configure/3`,
  `Selecto.DomainValidator.validate_domain/1` also returns `:ok`.

The two validators have different jobs. `Selecto.Domain.validate/1` validates
the normalized schema-v1 contract, including writes, actions, capabilities,
choice sources, and field bindings. `Selecto.DomainValidator.validate_domain/1`
validates the authored shape used by the current query runtime, including join
cycles and runtime-oriented association requirements. A producer MUST NOT treat
one as proof that the other representation is valid.

`Selecto.configure/3` runs authored-domain validation by default after applying
declared extension callbacks. Passing `validate: false` disables that check in
permissive mode and is therefore outside the recommended conformance path.
Strict mode rejects `validate: false`.

Normalization and validation do not connect to a database, execute queries or
writes, invoke query-builder functions, resolve authorization, or prove behavior
for arbitrary adapters and database states. Database-backed verification remains
a separate evidence layer.

## Version And Identity

Generated domains should declare the current schema version:

```elixir
%{
  schema_version: 1,
  domain_version: "0.1.0",
  domain_fingerprint: "sha256:9f5d...",
  name: "Orders",
  source: %{
    source_table: "orders",
    primary_key: :id,
    fields: [:id],
    columns: %{id: %{type: :integer}}
  },
  schemas: %{},
  joins: %{}
}
```

When `schema_version` is missing, `Selecto.Domain.normalize/1` infers version
`1` and returns a `:schema_version_inferred` warning. Invalid versions fall back
to the current version with an `:invalid_schema_version` warning. Newer positive
integer versions are preserved and receive an `:unsupported_schema_version`
warning.

`schema_version` is the machine compatibility version for the canonical Selecto
domain schema, and should remain a positive integer.

`domain_version` is optional authored-domain metadata. It is an opaque
non-empty atom, string, or integer that a host can use for semantic versions,
date-based releases, or generated build ids:

```elixir
domain_version: "0.5.0"
domain_version: "2026-05-12"
```

`domain_fingerprint` is optional authored-domain identity metadata. It is an
opaque non-empty string, usually a content hash or stable generated-artifact
fingerprint:

```elixir
domain_fingerprint: "sha256:9f5d..."
```

Selecto core preserves a supplied fingerprint but does not compute one during
normalization.

The root `source` relation may declare `source.fts5_index: %{table: "people_fts", key: :id}` for a
host-maintained SQLite external-content FTS5 index. It is a `source` key, not a
top-level domain key, and is refused on `schemas` entries. This closed map accepts only
`table` and `key` identifiers; `key` must be the root's single public stored
integer primary key. It carries configuration and does not create an index or
authorize a lookup. The SQLite adapter verifies the physical index and content
table against the connected main catalog before compiling a search.

## Key And Identifier Rules

The normalized schema accepts known structural keys in atom or string form.
Field, registry, relation, action, and capability identifiers are normally
non-empty atoms or strings. For comparison, most identifiers normalize to their
string representation, so producers MUST NOT declare both `:status` and
`"status"` in the same logical registry. Contracts that detect such collisions
fail closed instead of selecting a winner.

Dotted strings such as `"customer.name"` identify a field through a declared
schema or relationship path. They MUST be non-empty and MUST NOT start or end
with `.`, or contain `..`, where a static source path is required.

JSON with string keys is a portable interchange representation for
normalization, validation, and projection. The current query runtime expects an
Elixir-authored domain with the atom keys used by its public API. A host loading
JSON for runtime use MUST translate only the documented finite key and enum set;
it MUST NOT create atoms from arbitrary untrusted strings.

## Top-Level Sections

The normalizer classifies authored top-level keys into four categories.

### Canonical

Canonical sections are part of the current domain contract:

- `schema_version`
- `domain_version`
- `domain_fingerprint`
- `name`
- `synonyms`
- `source`
- `schemas`
- `joins`
- `default_selected`
- `required_selected`
- `required_filters`
- `required_order_by`
- `required_group_by`
- `filters`
- `functions`
- `query_members`
- `query_library`
- `ratio_measures`
- `path_aliases`
- `rules`
- `domain_dependencies`
- `operations`
- `experiences`
- `published_views`
- `detail_actions`
- `editors`
- `components`
- `imports`
- `domain_data`
- `extensions`
- `co_domains`
- `associations`
- `tenant_required`
- `require_tenant`

`tenant_required` and `require_tenant` are aliases for the domain's tenant
requirement (see `Selecto.Tenant.tenant_required?/2`). A top-level
`associations` map is the parser vocabulary of other runtimes' simple domain
form; this runtime recognizes the key (it is in `Selecto.Domain.contract_keys/0`)
but reads root associations from `source.associations`.

### Projection

Projection sections are recognized implementation or consumer-facing sections.
They are part of the schema-v1 input vocabulary, but diagnostics call them out
because portable consumers SHOULD obtain them from a named projection:

- `columns`
- `custom_columns`
- `json_schemas`
- `jsonb_schemas`
- `subfilters`
- `window_functions`
- `pagination`
- `retarget`
- `redact_fields`

### Proposed (Diagnostic Category Name)

The `:proposed` name is retained by the section-classification diagnostics for
compatibility. In Selecto 0.5 these are implemented, normalized, validated
schema-v1 contracts; the label does **not** mean that they are ignored or merely
planned:

- `writes`
- `actions`
- `events`
- `capabilities`
- `source_relationships`
- `choice_sources`

### Unknown

Any other top-level key is unknown and appears in diagnostics. The authored map
is retained for inspection, so an unknown value may still be visible under
`authored_domain` or `domain`; it is not assigned portable semantics and named
projections are not required to expose it. Producers MUST migrate or remove old
experimental keys rather than interpreting their preservation as compatibility
support.

## Normalized Envelope

Successful normalization returns `{:ok, normalized, diagnostics}`. The envelope
has this stable schema-v1 organization:

| Key | Meaning |
| --- | --- |
| `schema_version` | Parsed or inferred schema compatibility version. |
| `domain_version` | Optional authored release label. |
| `domain_fingerprint` | Optional authored identity value; never computed by core. |
| `authored_domain` | Original input map, unchanged. |
| `domain` | Canonical authored map after version insertion and shorthand expansion. |
| `sections` | Keys grouped as `canonical`, `projection`, `proposed`, and `unknown`. |
| `source`, `schemas`, `joins` | Core relation and join sections. |
| `query` | Query defaults, filters, functions, members, portable query-library definitions, and published views. |
| `projection` | Display and implementation-facing projection metadata. |
| `rules` | Versioned portable data-rule definitions, normalizers, and scoped bindings. |
| `writes`, `actions`, `events`, `capabilities` | Mutation, immutable-fact, and governance registries. |
| `source_relationships`, `choice_sources`, `co_domains` | Cross-domain reference and governed lookup registries. |
| `domain_dependencies` | Consumer requirements against named provider contracts. |
| `operations`, `experiences` | Application-operation and consumer-experience registries carried by dedicated consumer releases. |
| `detail_actions`, `components` | Detail-row actions and canonical component-facing UI policy. |
| `imports` | Versioned governed-import policy and its write/action cross-references. |
| `domain_data`, `extensions` | Host data and declared extension specifications. |

Missing map registries normalize to `%{}` and missing list-style sections to
their projection-specific defaults. A normalized envelope is identified by its
`schema_version`, `domain`, `query`, `projection`, and `sections` structure; an
arbitrary authored map MUST NOT be passed directly to `Selecto.Domain.project/2`.

Diagnostics are data, not log messages. Errors make `Selecto.Domain.validate/1`
return `{:error, diagnostics}`. Warnings do not, but producers SHOULD review
invalid shapes, inferred or unsupported versions, classified projection or
proposed sections, composition collisions, and unknown keys according to their
deployment policy.

## Core Relation Shape

The schema-v1 contract validates `source` and every entry in `schemas` as
relation maps. A relation map uses this shape:

```elixir
%{
  source_table: "orders",
  primary_key: :id,
  fields: [:id, :status, :total, :customer_id],
  columns: %{
    customer_id: %{type: :integer},
    id: %{type: :integer},
    status: %{type: :string},
    total: %{type: :decimal}
  },
  associations: %{
    customer: %{
      queryable: :customers,
      owner_key: :customer_id,
      related_key: :id
    }
  }
}
```

Validation checks:

- `source` and `schemas` must be present in the authored domain.
- `source_table` must be an atom or string.
- `primary_key` is an atom/string field reference or a non-empty list of distinct
  field references for a composite identity. Every member must appear in `fields`.
  This preserves composite relation metadata; features requiring a scalar root
  identity (such as canned pages) retain their own scalar-key restrictions.
- `fields` must be a list.
- `columns` must be a map.
- Every listed field must have a matching column definition.

Optional `source_kind` is `:table`, `:view`, or `:materialized_view`; optional
`readonly` is boolean. These properties describe the relation source and do not
grant write authority: only the explicit `writes` contract does that. A root
`source.readonly: true` does revoke it. Every write, preview, dry run, write plan,
batch and `DirectWrite` call against the domain, creation graphs included, is
refused before any SQL or transaction with `:write_operation_not_enabled`
(message `the <relation> source is read-only`, details `relation`, `operation`,
`readonly: true`). A domain with no write policy, or an operation the contract
does not enable, keeps that answer instead. `Multi` and `DirectWrite` check a
`prefix:` option before the flag; neither check runs SQL.

A nested write or creation graph that reaches a child domain whose root source is
read-only is refused the same way, with `relationship` and `path` in the details,
before any SQL, up to the graph's nesting limit of 32 levels. A read-only child
with no write contract, behind a relationship that declares no writes or is not
writable, or given a value that is not a list or map, keeps the graph compiler's
answer for that case. Where the compiler would first refuse the value or edge for
another reason (cardinality, representation, ownership or `allowed_ops`), the
early check answers read-only instead.

Every named action of a read-only source is refused when it is planned,
`event_stream` actions included (details `operation: :action`); an `updato`
action whose operation is disabled keeps `:disabled_operation`.
`SelectoUpdato.plan_domain_action/2` returns the refusal as a map with
`code: :write_operation_not_enabled` and the message above. The native action
route returns it as it returns every planner refusal: a `Selecto.Error` of type
`:query_error`, message "Adapter refused the operation", with
`code: :write_operation_not_enabled` and the same details; `Selecto.Error.to_map/1`
omits the code. `readonly` on a related schema is descriptive only.

Column definitions are open metadata maps. Query consumers commonly use
`type`, labels, formatting, aggregate, filter, sort, capability, choice,
reference, and colocated write metadata. Schema-v1 validators enforce the
properties described in this document except where a runtime-specific
validation boundary is explicitly noted; consumers MUST ignore unknown display
metadata unless they explicitly define it and MUST NOT derive SQL identifiers
or write permission from arbitrary values.

### Quantitative Column Semantics

A numeric source or schema column MAY declare a semantic `unit` and `behavior`
for aggregate and graph consumers:

```elixir
amount: %{
  type: :decimal,
  unit: %{kind: :currency, code: "USD"},
  behavior: :flow
}
```

The unit describes the stored value, not a chart's formatting or axis. The
portable unit kinds introduced by the Perl analytics consumer are `count`,
`currency`, `distance`, `duration`, `mass`, `percentage`, `ratio`, and `scalar`.
`currency` requires a three-letter code; `distance`, `duration`, and `mass`
require an identifier code. `percentage` MAY declare `scale: :fraction | :whole`
and defaults to `:fraction`. The analytical behaviors are `:flow`, `:stock`,
`:ratio`, and `:rate`. A consumer that interprets these annotations MUST reject
them on non-numeric columns and MUST validate the kind-specific properties.

Perl and Elixir now validate and normalize these annotations in their canonical
domain contracts. Elixir's `Selecto.Domain.validate/1` rejects malformed unit or
behavior annotations; `Selecto.configure/3` still uses its separate authored-map
runtime validation and is not a substitute for this portable-contract check.
Consumers MUST NOT treat a missing annotation as
permission to combine unlike quantities: a quantitative consumer may infer
`scalar` for an unannotated numeric column, while count aggregates produce
`count` and `sum`/`avg`/`min`/`max` preserve an annotated source unit.

Analytical transformations are query or graph-series intent, not column
metadata. Perl and Elixir expose bounded, ordered post-aggregate transform
pipelines that derive each output unit. Elixir's `Selecto.Analytics.Pipeline`
is opt-in rather than an implicit SQL query-builder step; `selecto_views` applies
it to governed graph series after aggregate execution. Browser state, chart
type, axis placement, color, transform parameters, and transformed values MUST
NOT be authored as column `unit` or `behavior` declarations.

### JSON Column Schema

A `json` or `jsonb` column MAY declare what it holds in `schema`: a map from key to
`%{type: type}`, with `%{type: :object, schema: %{...}}` for a nested object and
`%{type: :array, items: ...}` for a list. The overlay's `json_schemas` set the same key.

```elixir
metadata: %{type: :jsonb, schema: %{n: %{type: :integer}, note: %{type: :string}}}
```

In Elixir a path such as `"metadata.n"` is then selected, filtered, sorted and
aggregated as an `integer`, `decimal`, `float`, `boolean`, `date`, `naive_datetime`,
`utc_datetime` or `datetime`, which is a `utc_datetime`. A path with another type or
none is text. The declaration is trusted: PostgreSQL fails a read where a row holds a
value that is not of the type.

### Instant Storage

A `utc_datetime` source or schema column MAY declare `storage: :naive_utc`
(`"storage": "naive_utc"` in JSON) when the database column is a
time-zone-less timestamp that holds UTC wall time, such as a PostgreSQL
`timestamp without time zone`, a DuckDB `TIMESTAMP`, an Ecto
`:utc_datetime` field in a default migration, or a Rails `datetime` column:

```elixir
created_at: %{type: :utc_datetime, storage: :naive_utc}
```

Without `storage`, a `utc_datetime` column is zone-aware (PostgreSQL
`timestamptz`, DuckDB `TIMESTAMPTZ`). `naive_utc` is the only value.
Validators MUST reject, as an invalid domain, `storage` on a column whose type
is not `utc_datetime`, `storage` on a computed column, and any other `storage`
value. Elixir also accepts `:utc_datetime_usec`, which its type system treats
as `utc_datetime`. Validation covers `source` and every `schemas` entry.

The hint changes SQL only where a value is used as an instant. On PostgreSQL
and DuckDB, a consumer that applies a query time zone compiles the field as
`((column AT TIME ZONE 'UTC') AT TIME ZONE zone)` instead of
`(column AT TIME ZONE zone)`, and instant output formats (ISO 8601, RFC 3339,
epoch seconds or milliseconds, time-zone offset) read
`(column AT TIME ZONE 'UTC')` with or without a query time zone. Calendar
formats, buckets, date shortcuts and filters follow the localized field. A
plain read without a query time zone returns the stored value unchanged.
Other dialects accept the hint and compile as before.

In Elixir, `Selecto.Domain.validate/1` and `Selecto.DomainValidator` validate
the key (diagnostic code `:invalid_column_storage`), and the compiler reads such
a column as an instant wherever it meets one: in computed values, `coalesce`,
`nullif`, `greatest`, `least`, `case`, comparisons of two columns, subqueries
and set operations. A filter or an order on the column alone keeps the bare
column, so that its index is used. See [Read clocks](read_clocks.md#instants)
for the zone of values without one.

`joins` must be a map when present. Each join key must be declared as a
queryable association on its parent relation, and each queryable association
must point at a schema available in `schemas` unless it explicitly targets
`:source`.

An association MUST be a map. A queryable association declares `queryable`
naming its target schema and normally also declares `field`, `owner_key`, and
`related_key` so the join compiler can bind the relationship. A join entry is a
map keyed by the association id and MAY contain nested `joins`; nested joins are
resolved against the target relation.

Complete join paths own their field namespace. A child that reuses a root
lookup name has a distinct execution alias and cannot replace the root's
lookup. The id of a nested join names no field without its path, unless the
domain declares it as a [path alias](#path-aliases). Bounded self-joins do not create dependency cycles merely by revisiting
a schema. Generated aliases for repeated names are short and avoid declared
join IDs, independently of public path lengths.

An association may say `ownership: :owned`, or `:composition`, which means the same:
each row of the child belongs to the row above it, as an order's lines do.

```elixir
lines: %{
  queryable: :lines,
  owner_key: :id,
  related_key: :order_id,
  cardinality: :many,
  ownership: :owned
}
```

The association has to match the whole primary key of the relation that declares it. The
`owner_key` is a column of that key, and any other column of it is matched by
`source_scope_key` and `target_scope_key`, or by the tenant pair that Selecto adds where
both relations declare a `tenant_field`. Orders with the key `[:tenant_id, :id]` so own
lines with `tenant_id` and `order_id`, but not lines without a tenant column, whose
`order_id` does not name one order. An association with a join table (`through`) cannot
be owned. Any other value, also `nil`, is refused. The word grants no write:
`writes.relationships` alone does that. If the relationship of the same name says that
the rows are shared (`:shared_association` or `:join_association`), the domain
contradicts itself. Each of these is `:invalid_domain`, with the path, when the domain
loads.

`key_compare: :same` beside it says that the two columns of the key compare text in the same
way in the database. An owned child without `tenant_field` needs it if the key is a text
([Owned rows joined by a text key](unsafe-domains.md#owned-rows-joined-by-a-text-key)). It
changes no query.

A path may lead from a tenant's table to a table that all tenants share, never back. A
domain with an unsafe path, also one that no join uses, is refused when it loads. The
codes, and how to correct such a domain, are in [the domain
check](domain_check.md#tenant-paths-and-unknown-keys).

An association's `where` map applies to both flat joins and correlated
collections. Values normally declare bound scalar equality. A value
`{:ne, {:field, :parent_id}}` compares the map key's target-local column with
another declared physical column on that same target, using SQL inequality
semantics (null operands do not qualify). This finite form can exclude a
self-referencing parent row without caller SQL. Paths, undeclared columns,
computed operands, and arbitrary predicate tuples are refused. Existing tenant
pairing, authored scope keys, and other policies still apply conjunctively.

An association MAY omit `queryable` when it is explicitly write-only. A
write-only association MUST declare `write.domain` as a complete child Selecto
domain and MUST NOT set `write.writable` to `false`. It participates in domain
validation and portable owned-graph write construction, but it is not a query
or join edge and confers no read, SQL, write, or authorization permission by
itself. The child domain and the effective `writes.relationships` policy remain
the authority for allowed operations and fields. An association that declares
neither a valid `queryable` nor a complete enabled `write.domain` is invalid.
A read/write association MAY declare both forms.

Authored runtime validation rejects missing associations, missing target
schemas, dependency cycles, and incomplete metadata required by advanced join
types. Join `type`, display fields, cardinality, and advanced dimension or
hierarchy options are runtime query configuration; they do not confer write or
authorization rights.

### Conditions of a join

The entry under `joins` for an association may repeat the association's key as
`on: [%{left: owner_key, right: related_key}]`. Any other `on` refuses the domain:
further conditions belong in the association's `where` or `conditions`. A custom join
(`non_assoc: true`) has no association and takes its conditions from `on`.

## Projection And Host Metadata

The projection-category sections separate consumer presentation and advanced
query metadata from the structural relation contract:

| Key | Shape | Meaning |
| --- | --- | --- |
| `columns` | map | Overlay-style column customizations, by root field or by the full path of a joined field. A `hidden`, `internal` or `redacted` mark [withholds the field](#withheld-fields). `Selecto.Config.Overlay.merge/2` deep-merges root columns into `source.columns` and paths into the domain's own `columns`. |
| `custom_columns` | map | Domain-declared computed or expression-backed query fields. Their ids join the known-field index. |
| `json_schemas` | map | Typed schemas for structured JSON columns; the overlay DSL can attach each entry to its source column. |
| `subfilters` | map | Reserved metadata; the former orphaned subfilter compiler was removed. Use correlated `related_exists` filters. |
| `window_functions` | map | Named window-function metadata for supporting consumers. |
| `pagination` | map | Domain pagination metadata. |
| `retarget` | map | Retarget governance: `targets` (join path → `label`, `default_selected`) is an allow-list for `Selecto.retarget/3`, and `default_target` must be one of them. |
| `redact_fields` | list | Fields withheld from every query: a root field, or a joined field by its full association path, which withholds that path only. See [Withheld fields](#withheld-fields). Composition unions the lists. Runtime overlay merging unions source fields into `source.redact_fields` and paths of joined fields into this list. |

Except for the references and shapes explicitly validated elsewhere in this
specification, these are open consumer contracts. Core normalization checks the
map/list category and preserves the values; it does not claim that every
adapter or companion package implements every option. A consumer MUST document
and validate any narrower subschema it relies on.

`domain_data` is opaque host metadata preserved in the normalized envelope and
runtime configuration. Portable consumers MUST NOT infer query, write, or
authorization rights from it. `extensions` is an ordered list of extension
specifications resolved through `Selecto.Extensions`; extension callbacks are
trusted host code and MAY contribute domain metadata, overlay DSL modules,
adapter type mapping, and companion-package integrations.

### Withheld fields

A field is withheld from every query in one of two places:

- In its relation: `redact_fields` of the `source` or of a schema, or
  `hidden`, `internal` or `redacted: true` on the column. The field is withheld on
  every path that reaches the relation, from the host's own queries too. Only
  `internal` on a [computed column](#predicate-computed-boolean-fields) leaves it to them.
- By path: the domain's own `redact_fields`, with a root field or a joined field
  as its full association path. `hidden`, `internal` or `redacted: true` on that name
  in the domain's own `columns` says the same:
  `columns: %{"buyer.email" => %{hidden: true}}`. Only that path is withheld. With
  `redact_fields: ["buyer.email"]`, `seller.email` is still a field although both
  associations reach `customers`, and so is `buyer.partner.email`.

A path also withholds the same join where a `through` list is written out
(`lines.item.label` for `items.label`). A retargeted query, a
related-row filter and a collection read a field on the path that leads to it. A
query member reads a schema by its id, on no path, so a field that is withheld on any
path to that schema is withheld from it.

A lookup must not name a withheld field, since it hands back the field's values or
tells which row has them. `Selecto.configure/3` refuses a domain, also under
`validate: false`, whose choice source (`value_source`, `caption_source`,
`description_source`, `value_field`, `label_field`, `description_field`), column
`reference` (`value_source`, `caption_source`, `caption_field`) or co-domain (its
`result` and `search` fields) names a field that is redacted, hidden or `internal`.
Fields of another domain are checked where this one describes it: by its own name,
or as a schema with that key or table. A host that withholds more fields for one
role or request calls `Selecto.Domain.drop_withheld_lookups/1` on the narrowed
domain, and the reader loses those lookups instead of the domain.

A named CTE or lateral that is written as data may not select a field that its relation
withholds, or that the domain withholds on a path to it, nor compute with one. A named
unnest may not take such an array apart. `Selecto.configure/3` refuses the domain, also
under `validate: false`, and `drop_withheld_lookups/1` drops such a query. Its filters,
groups, orders and correlations are the domain's own and may use one. The key of a CTE's
join has to be selected, and a query that uses the CTE can read all that it selects, so
the key cannot be a withheld field.
A CTE or lateral that a function builds is refused when a query uses it.

A computed or custom column that reads a withheld column stays a field, which is
how a masked value is published, and so does an `association_aggregate` over one
or a measure in `ratio_measures`: the author of the domain decides what they show.
An aggregate that a query writes over a withheld column is refused.

The joins that a domain declares may use a withheld column as a key, and so may its
query members. A join that a query adds or changes may not: with `on`, `owner_key` or
`related_key`, on either side, it is refused with `:invalid_domain`.

An entry, or a marked name in `columns`, that names no field refuses the
domain, whatever `validate:` says. Without a mark such a name in `columns` is ignored. A schema id is no path: `customers.email` is
refused, unless `customers` is an association of the source and so a path of its
own.

### Path aliases

A joined field is named by the full path of associations that leads to it. A
domain MAY declare a short name for a path of two or more steps:

```elixir
path_aliases: %{"manager" => "assignee.manager"}
```

A query may then name `manager.name` for `assignee.manager.name`, and
`manager.department.name` for a path that goes on from there. The alias is
replaced by the path before redaction, tenant scope, required filters and
capabilities are applied, so it has the limits of the path, and results carry the
full path. `Selecto.path_aliases/1` returns the aliases of a query's domain and
`Selecto.full_path/2` the full path of a name. The rules are the same in every
Selecto runtime:

- An alias is one name without a dot, and aliases are case-sensitive. An alias
  alone names an association, in `related_exists` and as a retarget target; it is
  no field.
- An alias has one meaning. A domain is refused if an alias is also a field, a
  root association or join, a query member, a synonym, the end of another
  association path, or the id of a schema that its path does not read.
- The domain's own lists, filters, expressions and policies name fields by the
  full path. An alias in one of them refuses the domain.
- A source that a query adds (a CTE, a `VALUES` list, a lateral or subquery join,
  an unnest) cannot take the name of an alias, in any case of its letters.
- The names of a retargeted query are those of its target, so it takes no alias of
  the root. The condition of `related_exists` names fields of the association. A
  nested query takes the aliases of its own domain.
- Writes take no aliases.

The errors have the code `:invalid_domain` and the reason `:invalid_path_alias`,
`:path_alias_not_found`, `:path_alias_ambiguous` or `:path_alias_in_declaration`.
They are raised whatever `validate:` says. An overlay may add an alias
(`defpath_alias` in the overlay DSL); the check covers the merged domain.

### A table with filters of its own

A relation may leave rows of its table out, wherever the domain reads or writes it:

```elixir
schemas: %{
  customers: %{
    source_table: "customers",
    primary_key: :id,
    tenant_field: :tenant_id,
    required_filters: [{"state", "active"}]
    # fields, columns and associations as usual
  }
}
```

The relation then reads its own copy of the table, from which the rows outside the filter
were deleted. A request answers the same as it would on such a copy, whatever the join. No
caller can lift the filter.

| Where the table is read | What happens |
| --- | --- |
| LEFT join | An order with a hidden customer stays, and its customer is empty. `{"customer.id", nil}` is true for it. |
| INNER join | The order goes too. |
| RIGHT and FULL join | The table is limited before the join, the root's too. The domain's own `required_filters` choose among the joined rows instead. |
| `related_exists`, collections, counts, sums, computed columns | Hidden rows do not count, so a negated `related_exists` is true if all of them are hidden. |
| Hierarchy | The walk ends at a hidden row. |
| Retarget, query member, set operation | The filter holds for the new root. |

- The filter belongs to the place that states it. On `source` it holds for the root. Another
  schema on the same table keeps its own, so `customers` and `all_customers` can stand side
  by side.
- A join table (`through`) takes the filter of no relation. State a condition in its `where`.
  [The domain check](domain_check.md#tenant-paths-and-unknown-keys) names the join tables
  where that may be missing.
- `Selecto.join/3` with `:source` only names a table. If a relation of the domain states
  filters for it, the query is refused with `:unsupported_feature`. Use an association.
- It has the form of the domain's own `required_filters`, but names only columns of its own
  table, or columns computed from them, and compares them with fixed values. A hidden column
  is allowed. A joined field, `related_exists`, a context value, an unknown column or an
  unknown operator refuses the domain with `:invalid_required_filter`.
- NULL meets no comparison. An empty list limits nothing.
- An overlay can add filters to a relation, not take one away.
- It is not for the tenant. Declare that with `tenant_field`.
- The order's own `customer_id` still shows the number of a hidden customer.
- The SQLite adapter refuses `text_search_rank/3` where the `source` or the domain has
  `required_filters`, or `require_tenant_filter/2,3` was called before, since BM25 counts the
  rows of the whole table. It does not look at `host_filter/2` or the scope of a lookup. A query on such a table cannot name SQLite's
  `rowid`, unless a column has that name.

A write treats the hidden rows as rows that do not exist:

- On `source` the filters are required conditions of the root: they choose the rows of an
  update or delete, an insert and an updated row must meet them, `may_leave` can let an
  updated row go, and an upsert is refused.
- A new reference to a hidden row is refused with `:cardinality_mismatch`. This holds for
  every to-one association on the assigned key, also beside a declared foreign key. A
  reference that the row already stores does not hinder a write that leaves it alone. A
  nested domain checks only the references that its own associations declare.
  An association's `where` says which rows a read shows. It does not keep a write from
  referring to another row of its own tenant. Where conditions choose between tables by a
  type, the row has to be in the table of its type.
- Nested rows are held to the filter of the relation that the association names, before the
  write and after it. A sync leaves hidden rows alone. A nested upsert inserts a row that
  the filter shows or updates one that it shows, and is refused otherwise.
- If a row is deleted, the foreign keys of the database decide what becomes of hidden rows
  below it.

### Self-joins

A domain may join its own table again through an association, such as an
employee's manager. The joined schema is a separate definition with its own
rules. The `required_filters` of the domain, or of its `source`, limit the root table
only; they are not carried over to the second visit. The tenant limit always holds on both visits,
and both `source` and the joined schema must declare the same `tenant_field`.

If the second visit needs the same condition as a root required filter, repeat
it on the joined schema, as [its own `required_filters`](#a-table-with-filters-of-its-own),
or on the association with `where`. That condition stands in the join's `ON`
clause alongside the key and tenant checks.

```elixir
%{
  schema_version: 1,
  name: "Employees",
  source: %{
    source_table: "employees",
    primary_key: :id,
    tenant_field: :tenant_id,
    fields: [:id, :tenant_id, :name, :active, :manager_id],
    columns: %{
      id: %{type: :integer},
      tenant_id: %{type: :integer},
      name: %{type: :string},
      active: %{type: :boolean},
      manager_id: %{type: :integer}
    },
    associations: %{
      manager: %{
        queryable: :manager,
        owner_key: :manager_id,
        related_key: :id,
        cardinality: :one,
        where: %{active: true}
      }
    }
  },
  schemas: %{
    manager: %{
      source_table: "employees",
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: [:id, :tenant_id, :name, :active],
      columns: %{
        id: %{type: :integer},
        tenant_id: %{type: :integer},
        name: %{type: :string},
        active: %{type: :boolean}
      }
    }
  },
  joins: %{
    manager: %{type: :left}
  },
  required_filters: [{"active", true}]
}
```

Here `required_filters` limits the root `employees` rows to active employees,
`where` limits the joined `manager` rows to active managers in the `ON` clause,
and `tenant_field` keeps both within the same tenant.

## Query Field Lists

The normalized contract validates query field-list metadata before runtime query
execution:

- `default_selected`
- `required_selected`
- `required_order_by`
- `required_group_by`

Each section must be a list when present. Direct atom/string field references
must refer to known fields from the root `source`, joined `schemas` using
`"schema.field"` paths, or `custom_columns`.

Explicit UDF references using `{:udf, function_id, args}` are checked against
the function registry when they appear in selected, ordered, or grouped query
field lists. Aliased selectors such as `{:field, {:udf, function_id, args},
alias}` are checked the same way. The validator checks that the function id is
a non-empty atom or string, exists in `functions`, and is allowed for the query
call site when `allowed_in` is declared. It does not inspect UDF argument
values or compile SQL.

For registered UDFs with `args` metadata, query-list validation also checks
argument count. Arguments declared with `source: :selector` get static field
reference validation for direct atom/string selectors and nested UDF references.
Arguments declared as `:value` or `:literal` are left to runtime execution
validation.

Order entries may use a direct field, `{field, direction}`, or
`{direction, field}`. Supported directions are `:asc`, `:desc`,
`:asc_nulls_first`, `:asc_nulls_last`, `:desc_nulls_first`, and
`:desc_nulls_last`.

Group entries may use direct fields or wrapper tuples such as
`{:rollup, fields}` and `{:grouping_set, fields}`. Tuple/map expressions that
are not direct field references are left permissive in this slice.

Invalid query list metadata produces `:invalid_section_shape`,
`:invalid_query_field_reference`, `:query_field_not_found`,
`:invalid_query_order_direction`, `:invalid_query_group_wrapper`,
`:invalid_query_function_id`, `:query_function_not_found`, or
`:query_function_call_site_not_allowed`, or
`:query_function_arg_count_mismatch` diagnostics.

## Filter References

The schema-v1 contract also validates filter registry metadata and filter
references. `filters` must be a map. Each filter id must be a non-empty atom or
string, and each filter config must be a map. Virtual filters may omit `field`.
When present, `field` must be a non-empty atom or dotted string path and `type`
must be a non-empty atom or string.

Registered filters with a `field` and expressions in `required_filters` must
refer to known fields from:

- the root `source`
- entries in `schemas`, addressed as `"schema.field"`
- `custom_columns`

Unknown filter fields produce `:filter_field_not_found` diagnostics.
Invalid filter registry metadata produces `:invalid_filter_id`,
`:invalid_filter_config`, `:invalid_filter_field`, or `:invalid_filter_type`
diagnostics.

## Function Registry

`functions` must be a map when present. Each function id must be a non-empty
atom or string, and each function spec must be a map. Function specs validate
the current UDF metadata contract:

- `kind` must be `:scalar`, `:predicate`, or `:table`.
- `sql_name` must be a safe SQL function identifier such as `"lower"` or
  `"public.similarity"`.
- optional `allowed_in` must be a list of supported call sites.
- optional `args` must be a list of arg maps with non-empty `name`, declared
  `type`, and `source` set to `:selector`, `:value`, or `:literal`.
- optional `overloads` must be a non-empty list of signature maps. Each
  signature declares its own `args` and `returns` and inherits common metadata
  such as `kind`, `sql_name`, and `allowed_in`. An overload may override
  `sql_name` when the database uses distinct implementation names. Duplicate
  argument signatures are rejected.
- predicate functions must return `:boolean`.
- table functions must return `%{columns: %{...}}`.
- scalar function returns may be omitted or declared as an atom or
  `{:array, type}` tuple.

Invalid function metadata produces diagnostics such as `:invalid_function_id`,
`:invalid_function_spec`, `:invalid_function_kind`,
`:invalid_function_sql_name`, `:invalid_function_call_site`,
`:invalid_function_arg_source`, or `:invalid_function_returns`.

At query construction time, registered calls resolve exactly one signature.
Selecto infers selector and literal/value types, accepts compatible types within
the existing type categories, and rejects known mismatches, non-null violations,
and ambiguous overloads before SQL generation. An unknown inferred type remains
permissive because database-connected signature resolution is a separate
verification layer; it must not be reported as proof that the database accepts
the call.

Function specs may include optional `database` verification metadata. The
adapter-neutral request currently forwards only `adapters`, `requires`,
`volatility`, and `minimum_version`; other domain metadata is not exposed to
verification callbacks. The request contains no runtime argument values.

`Selecto.verify_function/4` recognizes three explicit modes:

- `:off` produces `:unverified` evidence and does not call the adapter.
- `:warn` returns normalized unsupported, failure, or resolution evidence.
- `:strict` succeeds only for `:database_resolved` and otherwise returns a
  structured validation error.

An adapter must advertise `:function_verification` and implement the optional
`verify_function/3` callback. Callback exceptions and invalid reports are
sanitized and cannot be promoted to connected-resolution evidence. This layer
proves only current connected signature resolution when an adapter implements
it; it does not prove function semantics or execute the function.

### Registry verification artifact

`mix selecto.functions.verify --domain MODULE` verifies every normalized
signature in deterministic function-ID and overload order. The provider module
must return a configured `%Selecto{}` from `selecto/0` (an `{:ok, selecto}`
tuple is also accepted). As an alternative, it may expose `domain/0` and
`connection/0`, plus optional `configure_options/0` keyword options.

Use `--output path.json` to write a timestamp-free deterministic artifact and
`--strict` to fail after writing unless every signature has
`:database_resolved` status. Without `--strict`, missing, mismatched,
unsupported, or indeterminate results remain visible evidence but do not change
the task exit status. The artifact includes a proof boundary: current connected
resolution and adapter-reported requirements do not prove function semantics,
arbitrary inputs, performance, determinism, concurrency, callbacks, external
effects, or future database state.

## Query Members

`query_members` must be a map when present. The normalized contract recognizes
the current named member groups:

- `ctes`
- `values`
- `subqueries`
- `laterals`
- `unnests`

Each group must be a map of non-empty atom or string ids to member specs. Specs
must be maps. The schema-v1 query-member contract validates metadata shape only; it
does not execute member functions or compile SQL.

Current member checks:

- CTE members require `query` or `query_builder` as a function with arity `0` or
  `1`; recursive CTE members require `base_query` arity `0` or `1` and
  `recursive_query` arity `1` or `2`.
- VALUES members require `rows` or `data` as a list; optional `columns` must be
  a list.
- Subquery members require `query` or `query_builder` as a function with arity
  `0` or `1`; optional `kind` must be `:join`, optional `on` must be a list,
  optional `type` must be `:left`, `:inner`, `:right`, or `:full`, and optional
  `join_id` must be a non-empty atom or string. `Selecto.configure/3` refuses a
  path in `on`, such as `customer.region.id`, that names no declared join or no
  column of its table, or leads from a shared table to a tenant's.
- LATERAL members require `query`, `source`, or `lateral_source` as a tuple or
  function with arity `0`, `1`, or `2`; optional `join_type` or `type` must be
  `:left`, `:inner`, `:right`, or `:full`.
- UNNEST members require `array_field` or `field` as a non-empty atom, string,
  or tuple expression; optional `ordinality` must be a non-empty atom or string.
- CTE and VALUES optional `join` metadata must be `true`, `false`, `nil`, a
  list, or a map.
- VALUES, LATERAL, and UNNEST aliases via `as`, `alias`, or `alias_name` must be
  non-empty atoms or strings when provided.
- LATERAL and UNNEST optional `options` must be a list or map.

Invalid query-member metadata produces diagnostics such as
`:invalid_query_member_group`, `:invalid_query_member_id`,
`:invalid_query_member_spec`, `:invalid_query_member_query`,
`:invalid_query_member_rows`, `:invalid_query_member_join_type`,
`:invalid_query_member_source`, or `:invalid_query_member_field`.

## Query Library

`query_library` is the portable registry of reusable application-query intent.
It is a canonical schema-v1 section and MUST be a map when present. Its four
registries are:

| Registry | Purpose | Canonical entry fields |
| --- | --- | --- |
| `segments` | Named row-membership predicates | `filters`, `parameters`, `segments`, `segment_groups` |
| `projections` | Named result shapes | `fields`, `associations`, `projections` |
| `orderings` | Named deterministic ordering | `order_by` |
| `views` | Composed query entrypoints | `segments`, `projection`, `ordering` |

Registry identifiers MAY be atoms or strings. Every referenced field and
association path MUST resolve through the domain, and every referenced segment,
projection, or ordering MUST exist. Segment and projection reference graphs
MUST be acyclic.

Segment `parameters` are maps keyed by parameter identifier. Each parameter
specification MUST declare a `type`; it MAY declare a `default`, and
`required: false` makes a missing value resolve to `nil`. Without either a
default or `required: false`, the parameter is required. Segment filters MAY
refer to a declared parameter as `{:param, parameter_id}`. `segment_groups`
declare composition using `and`, `or`, `not`, `nor`, or binary `xor`; `not`
MUST reference exactly one segment and `xor` MUST reference exactly two
distinct segments. Other groups MUST contain a non-empty segment list.
Required domain filters remain outside these optional boolean groups and cannot
be weakened by them.

Projection `projections` recursively include other named projections. Fields
are merged in stable order and duplicate fields are removed. Association
branches with the same path merge recursively, allowing multiple projections
to contribute fields and nested associations to one result shape.

The normalizer MUST preserve `query_library` in the normalized query envelope
and query-contract projection. Validation MUST reject malformed registries,
missing definitions, invalid fields or paths, cycles, and invalid boolean-group
arities before SQL generation. Runtime application, parameter casting, and the
Elixir authoring DSL are documented in [Portable Query Libraries](query_library.md).

## Co-Domain Lookups

`co_domains` is a canonical, implemented schema-v1 section. See
[Governed lookups](governed-lookups.md) for the host API, adapter boundary, and
executable fixture.

`co_domains` declares bounded lookups owned by another domain. The host resolves
the named target domain and supplies its tenant/authorization scope; the
portable declaration never contains a connection or caller-selected engine.

```elixir
co_domains: %{
  carriers: %{
    domain: :client,
    view: :carrier_lookup,
    search: %{fields: [:id, :party_name, :city], mode: :prefix, rank: true},
    result: %{
      value_field: :id,
      label_field: :party_name,
      description_fields: [:city, :state]
    }
  }
}
```

Each entry requires exactly one of `view` or `projection`. A view cannot be
combined with `segments` or `ordering`; projection form may declare both.
The `search` and `result` maps are required. Search fields are non-empty governed
field paths. Modes are `plain`, `phrase`, `websearch`, or `prefix`; `rank` is
boolean. `configuration` is an optional non-empty text-search configuration
name and defaults to `"simple"`. SQLite refuses `rank: true` in a domain with a tenant,
since its ranks depend on the rows of all tenants. Result mappings require value and label fields
and may declare description fields. Parameters are data. Unknown keys, raw SQL,
invalid identifiers, and ambiguous shapes fail closed.

`Selecto.CoDomain.definition/2` returns a validated declaration without
resolving the target. `plan/5` accepts non-empty lookup text of at most 200
characters and a limit from 1 through 100, conjoins host scope, checks the target
adapter's governed text-search capability, and returns a bounded query.
`lookup/5` executes that query and returns only scalar value, label, and optional
description data.

## Predicate-Computed Boolean Fields

A source column may expose a query-computed boolean using the portable filter
AST. This provides SQL-backed row eligibility without per-row host calls:

```elixir
ready_for_dispatch: %{
  type: :boolean,
  internal: true,
  computed: %{
    kind: :predicate,
    expression: [:and, [
      [:in, :status, ["A", "O"]],
      [:eq, :has_payload, true]
    ]]
  }
}
```

Predicate expressions support `and`, `or`, `not`, `eq`, `ne`, `gt`, `gte`,
`lt`, `lte`, `in`, `between`, `is_null`, and `not_null`. Values are bound
literals; `["field", field_id]` is the explicit field-reference form. Fields
must be governed root columns, the declared column type must be boolean, and
dependencies between computed predicates must be acyclic. `internal: true` on the
column closes it to callers of the API, Explorer and MCP: they cannot list, select,
filter, sort or group by it. The domain's own filters and computed columns may use it,
and so may a query that the host builds, such as a detail table that selects it to
show which rows are eligible. `redact_fields` withholds a field from those too.

## Published Views

`published_views` must be a map when present. The normalized contract validates
published-view metadata shape only; it does not compile the query or generate
DDL.

Each published view id must be a non-empty atom or string, and each spec must be
a map with:

- `database_name` as a non-empty string
- `kind` as `:view` or `:materialized_view`
- `query` as a function with arity `1`
- `columns` as a non-empty map of non-empty atom/string ids to column spec maps

Optional metadata:

- `indexes` must be a list when present. Each index spec must be a map with
  `columns` as a non-empty list of atom/string names. Optional `unique` and
  `concurrently` flags must be booleans.
- `refresh` must be a map when present.

Invalid published-view metadata produces diagnostics such as
`:invalid_published_view_id`, `:invalid_published_view_spec`,
`:invalid_published_view_database_name`, `:invalid_published_view_kind`,
`:invalid_published_view_query`, `:invalid_published_view_columns`,
`:invalid_published_view_index_columns`, or `:invalid_published_view_refresh`.

## Domain Dependencies

`domain_dependencies` is the canonical consumer-side registry for requirements
against named provider contracts. It MUST be a list of maps. Every dependency
requires non-empty `provider` and `contract` identifiers and may declare:

- `accepts`, a non-empty version requirement string;
- `expected_fingerprint`, a non-empty provider or surface fingerprint;
- `uses`, a map containing lists of `fields`, `filters`, and `query_members`;
- `satisfies`, a list of provider-required filters supplied by trusted consumer
  context.

All referenced ids MUST be non-empty atoms or strings. Unknown dependency or
`uses` keys fail validation. Alternate spellings for `contract` and top-level
shortcuts for `uses` are not part of schema v1.

`Selecto.Domain.ContractVerification.verify/3` checks these dependencies against
the provider's `published_views`. `published_surfaces/2` builds the provider
projection, `snapshot/2` emits its deterministic snapshot, and
`diff_snapshots/2` classifies additive and breaking changes. These functions do
not fetch domains, publish artifacts, or replace host-controlled rollout policy.

## Detail Actions

`detail_actions` must be a map when present. The normalized contract validates
detail-row action metadata only; it does not render modals, resolve LiveView
components, or execute links.

Each detail action id must be a non-empty atom or string, and each action spec
must be a map with:

- `name` as a non-empty string
- `type` as `:modal`, `:iframe_modal`, `:external_link`, `:live_component`,
  or `:record_editor`

Optional metadata:

- `payload` must be a map when provided.
- `required_fields` must be a list when provided. Each entry must be a
  non-empty atom or string and must refer to a known source, schema, or custom
  column field.

Type-specific payload checks:

- `:external_link` and `:iframe_modal` require `payload.url_template` as a
  non-empty string.
- `:live_component` requires `payload.module` as an atom.
- `:record_editor` requires `payload.editor` to reference an entry in
  `editors`. Its `payload.target_field` defaults to the source primary key and
  must appear in `required_fields`. It rejects link/embed-only payload keys and
  accepts an optional presentation `size` and boolean `navigation_enabled`.
  Normalization supplies the source primary key as `target_field`, the action
  name as `title`, `"lg"` as `size`, and `true` as `navigation_enabled` when it
  is omitted. An explicit `false` remains false; an explicit null navigation
  flag is invalid. Title placeholders such as `{{id}}` must refer to a required
  field and use balanced double braces.

Invalid detail-action metadata produces diagnostics such as
`:invalid_detail_action_id`, `:invalid_detail_action_spec`,
`:invalid_detail_action_name`, `:invalid_detail_action_type`,
`:invalid_detail_action_payload`, `:missing_detail_action_url_template`,
`:missing_detail_action_module`, or `:detail_action_field_not_found`.

## Governed Record Editors

The optional canonical `editors` map publishes declarative row-editing
surfaces. It does not execute updates, infer write authority, or name runtime
callbacks. Every editor requires an enabled `writes.operations.update` policy,
and every listed field must be both a public root source field and explicitly
`updatable: true` in `writes.fields`.

An editor id is a non-empty atom or string. Its specification supports:

- `fields` as a non-empty ordered list of field identifiers or field maps
- optional non-empty `label`, `description`, and `submit_label` strings
- `actions` as a list of published action ids that accept row targets

A field map requires `field` and may declare `label`, `placeholder`,
`required`, `nullable`, `rows`, `options`, and `control`. Portable controls are
`text`, `textarea`, `number`, `date`, `datetime-local`, `checkbox`, and
`select`. Textarea rows must be from 2 through 20. Select options are maps with
a scalar `value` and non-empty `label`. Hosts MAY infer a control from source
metadata when `control` is absent, but MUST retain the field's exact submitted
value until the governed update pipeline validates and coerces it.

Malformed editors fail domain validation. A renderer may hide or disable an
editor after a host authorization decision, but `editors` itself grants no
authorization and does not replace the write contract.
An ordered field-policy profile and its per-request view/edit decisions are
consumer runtime inputs, not additional authored `editors` or `writes` grants.

## Component Metadata

`components` is canonical component-facing UI metadata. Core preserves it in
the normalized envelope and includes it in the `:ui` projection. It is omitted
from the `:query`, `:write`, `:api`, and `:query_contract` projections because
it does not grant query, write, API, or authorization semantics.

The current portable entry is `query_params`. Producers SHOULD author
`components` as a map and `query_params` as a boolean:

```elixir
components: %{
  query_params: false
}
```

An absent value or `true` permits compatible UI consumers to expose editable
explorer state in browser query parameters. `false` tells those consumers to
keep that state out of generated URLs and ignore inbound URL state. A consumer
handling sensitive state MUST fail closed for an authored but malformed
`components` or `query_params` value; current core normalization preserves this
metadata but does not validate a narrower component-package subschema.

This policy reduces URL exposure. It is not an authorization decision,
encryption mechanism, or guarantee that state will be absent from application
logs, telemetry, browser memory, or other host-owned surfaces.

## Application Operations And Experiences

`operations` and `experiences` are canonical top-level registries for named
application operations and consumer experiences. They are distinct from the
database mutation policies in `writes.operations` and from the executable
action registry in `actions`.

Each registry MUST be a map. Registry ids MUST be non-empty atoms or strings,
and every registry entry MUST be a map. Core validates this portable envelope
and preserves the entry data. The consumer that defines an Operation or
Experience vocabulary owns its deeper schema and execution rules; core does not
infer authority or execute either registry.

`Selecto.Domain.consumer_projection_release/2` includes the exact normalized
registries in its immutable release and fingerprints them with the nested
composition contract. Generic `:query`, `:write`, `:ui`, `:api`, and
`:query_contract` projections do not expose these registries. Consumers that
need them MUST use a projection-specific consumer release.

## Canned Search Pages (Implemented Consumer Contract)

Canned pages were implemented first in `selecto-perl` and adapted to Elixir
`selecto` with a `selecto_views` UI. They use an existing domain without adding
a domain top-level section or changing `schema_version`. The current native
entry points are Perl `Selecto::CannedPage->new(...)` and Elixir
`Selecto.CannedPage.new!(authorized_base, opts)`. Definitions are authored in
application code using native Selecto query objects; they are not loaded from
`experiences`, `published_views`, or `query_library` automatically.

`experiences` remains a possible discovery envelope for a future versioned
canned-page vocabulary, not an implemented page registration mechanism.
`published_views` continues to describe database views and materialized views.
The canonical `components` metadata name is unchanged by using the
`selecto_views` package.

### Ownership And Native Definitions

The domain supplies the root relation, primary key, field types, relationships,
query capabilities, and required restrictions. A page supplies an immutable
dataset query, authored detail/aggregate views, promoted controls, and initial
state. The host supplies the connection/adapter, current authorization and
request scope, routes, and presentation configuration. A page definition does
not grant access to fields or records.

The native authoring surfaces differ:

| Concern | Perl | Elixir |
| --- | --- | --- |
| Domain and fixed dataset | `domain` plus `dataset.query` | Base `%Selecto{}` passed to `new!/2` |
| Entity identity | `dataset.entity_key`, one root primary key | Root primary key, optionally asserted with `entity_key` |
| Views | `views` containing native query objects | `views` containing native query objects |
| Controls and defaults | `controls`, `initial_state` | `controls`, `initial_state` |
| Fresh execution scope | Authorized engine and optional request predicate passed to `run` | Freshly authorized, unprojected `%Selecto{}` passed to `run/3` |

View queries provide selections and grouping; their predicates are rejected.
Fixed predicates belong to the dataset, and request restrictions belong to the
host's execution scope. Both profiles support entity-grain detail fields,
direct related collections, and aggregate group fields with distinct-root
counts. Selecting a scalar from a many-valued relationship must not multiply
detail records; supported related collections carry child rows separately.
Authorization of related data remains a host/domain responsibility.

Controls expose only authored facet, numeric-range, and text fields. Browser
state cannot introduce fields, query expressions, grouping, ordering, SQL, or
connections. Users can also choose an authored view, paginate, and drill into
an authored aggregate group. This is a restricted search surface over native
queries, not a second general-purpose query builder.

### State And Facet Semantics

The canonical state keys are `version`, `view`, `filters`, `facet_search`,
`drilldown`, `page`, and `limit`; HTTP encoding belongs to the UI consumer.
An absent `filters` object uses authored defaults, while an explicit empty
object clears them. Unknown state keys, views, and control ids are rejected.

Facet selections combine with OR within a control and AND across controls.
Each facet's count query excludes only that control's selected-value predicate.
Dataset restrictions, required domain restrictions, request authorization,
other controls, and drilldown remain in effect. Counts use distinct root
entities, so duplicate relationship membership does not inflate totals.
Selected values outside a bounded or searched option window remain available
with their exact counts, including zero. Fixed options retain authored order
and zero-count entries. Option search narrows options without changing result
membership. `choice_sources` is not automatically used as a facet-count source.

Text controls match literal prefixes, including literal `%` and `_` characters.
Perl additionally supports `ignore_case => 1`; the current Elixir profile
supports case-sensitive prefixes and rejects that extension. Composite entity
identities, null facet buckets, and ordinary sums across many-valued joins are
outside the implemented common profile. Separate result/count/facet statements
do not provide a snapshot guarantee unless the host supplies an appropriate
transaction.

### UI Policy And Portability Status

Perl's `Selecto::Components::CannedPage` reuses Explorer rendering and observes
the domain's `components.query_params` policy for public/private URL state.
Elixir's `SelectoViews.CannedPage` reuses Explorer results and styles and defaults
to private state through its `private` assign. At present, the Elixir canned
component does not derive that assign from `components.query_params`; hosts
must enforce the domain policy, including ignoring inbound URL state. Automatic
domain-policy enforcement is an outstanding adaptation gap, not a different
domain contract. Private URL state is not record authorization.

The sibling the shared specification repository contains versioned canned-page
definition, state, and result schemas plus ten shared relational fixture cases
observed independently through Perl/SQLite and Elixir/PostgreSQL. These schemas
describe the bounded fixture interchange profile, not a complete serializer
for native query objects, links, or layouts. Domain-version/fingerprint binding
for published pages, discovery through `experiences`, and full portable
link/error contracts remain future work. No new domain registry or portable
page-publication support is implied by the native implementation.

See [the Elixir core authoring guide](../guides/canned_pages.md), the sibling
`selecto_views/docs/canned-pages.md` integration guide, and the
`Selecto::CannedPage` documentation in `selecto-perl`
(`lib/Selecto/CannedPage.pm`) for executable native authoring examples.

## Portable Data Rules

The optional `rules` map declares portable validation and normalization under
the independently versioned `selecto.data_rules.v1` schema. It contains three
registries: versioned `definitions`, versioned `normalizers`, and `bindings`
that attach both to a semantic subject.

```elixir
rules: %{
  schema: "selecto.data_rules.v1",
  definitions: %{
    positive_quantity: %{
      version: 1,
      test: %{op: "number.gt", bound: "0"}
    },
    exactly_three: %{
      version: 1,
      test: %{op: "collection.count", exact: 3}
    }
  },
  normalizers: %{
    reference: %{
      version: 1,
      steps: [
        %{op: "text.trim", profile: "ascii_whitespace_v1"},
        %{op: "text.uppercase", profile: "ascii_v1"}
      ]
    }
  },
  bindings: %{
    quantity_on_write: %{
      subject: %{scope: :candidate, path: [:quantity]},
      operations: [:insert, :update],
      rule: %{id: :positive_quantity, version: 1}
    },
    products_on_action: %{
      subject: %{
        scope: :action_input,
        action: :choose_products,
        path: [:selected_products]
      },
      rule: %{id: :exactly_three, version: 1}
    }
  }
}
```

The first pure profile includes presence and explicit non-null checks, portable
types, text length/content and bounded ASCII patterns, exact numeric bounds and
multiples, membership, collection count and uniqueness, literal equality,
numeric `value.compare_path`, and `all`/`any`/`not`. `value.compare_path`
compares its subject with an authored semantic path using `gt`, `gte`, `lt`,
`lte`, `eq`, or `neq`; missing related values fail closed. Numeric floats are
not exact literals. Use integers, decimal strings, or `Decimal` values at the
Elixir evaluator boundary.

`Selecto.Rule.Contract.compile_rules/1,2` and the matching `Compiler` functions
compile a standalone authored rules artifact. They resolve registry references
without assuming a Domain field or action namespace. `Contract.compile/1`
additionally resolves subjects and their types against the Domain for governed
execution. Both APIs preserve nonempty string IDs and supported rule-AST
conditions. The standalone API accepts `diagnostics: :portable` for stable
contract error classes and retains changed detailed codes as `legacy_code`.
Binding normalizers run before the condition and rule test. Portable conditions
evaluate the normalized binding subject; `value.compare_path` can inspect the
complete normalized values. The `path.test` extension in a condition retains
its complete-value path lookup, including when nested in a logical condition.
Skipped conditions retain successful normalization, while normalization or
condition errors produce a non-passing outcome.

Positive version digit strings are parsed exactly into integers, including
versions beyond binary floating-point precision; strings are limited to 4096
bytes and cannot contain signs, whitespace or redundant leading zeroes. Exact
numeric declaration strings use plain decimal syntax and a 4096-byte bound.
Finite native `Decimal` operands also retain exact values, with their formatted
expansion bounded before fingerprinting. Scientific strings and nonfinite
values reject compilation. Operations and semantic uniqueness paths must be
unique after atom/string normalization.

The Elixir profile also validates strict ISO-8601 `temporal.date`,
`temporal.time`, and offset-bearing `temporal.instant` values. A
`temporal.compare_path` declaration names one temporal kind plus a related
path and comparison; both values must parse as that same kind. Relative-time,
duration, zone-policy, and stored-state update semantics remain later-stage
obligations.

`object.shape` validates a bounded structured object without executing host
code. It declares non-empty `properties` whose values are ordinary rule tests,
lists any `required` property names, and declares `additional: true` or
`false`. When additional keys are forbidden, keys outside `properties` fail.
Declared optional properties are evaluated only when present. The profile caps
one object shape at 64 properties and reuses the ordinary bounded rule nesting
limit; cross-field object logic and database JSON-schema enforcement remain
separate adapter obligations.

Bindings may use `condition: %{op: "path.test", path: [...], test: ...}` to
evaluate a nested rule against a related candidate value before applying the
binding. A failed condition makes the binding inapplicable; an invalid condition
is an evaluation error. This expresses rules such as “discount code is required
when kind is coupon.” It still requires a complete candidate value for partial
updates, which the prepared writer boundary must supply.

`presence.required` means the path must exist; explicit null remains distinct.
Use `presence.non_null` when null is forbidden and `text.nonblank` when empty or
whitespace-only text is forbidden. Unknown operators, options, subject paths,
versions, normalizer profiles, and references reject the Domain.

`Selecto.Rule.Compiler.compile/1` produces the immutable contract and semantic
fingerprint using the language-neutral `selecto.canonical-json.v1` byte format
and SHA-256. `Selecto.Rule.Contract.project/2` emits a deterministic subset for
consumer releases, including exact operator, normalizer, and stage features.
Its evaluation markers distinguish locally eligible input checks from required
server revalidation and external evidence. Client results are never marked
authoritative. `Selecto.Rule.Evaluator.evaluate/4` is pure and returns
structured outcomes. Required transaction and evidence bindings remain pending
unless the caller explicitly supplies that authoritative stage. A pending
result is not permission to execute a write.

### Rules for an upsert

A binding applies to the operations that it names, and to every operation when it
names none. An upsert can insert or update, so it follows the bindings that name
`insert`, `update` or `upsert`, whether or not the row exists. A binding that
names only `delete` does not apply. Each binding runs once, with its condition
and its normalizer, also when it names several operations. An `action_input`
binding applies only to the operation that it names.

An upsert is refused before anything is written where such a binding cannot be
checked; it is never left out. This includes, with `required_data_rule_pending`:

- a `candidate` normalizer that changes the conflict target or another field that
  the upsert does not update, when the row exists;
- an `input` normalizer that changes the conflict target of a nested upsert, when a
  stored child has the submitted key. Submit such a key in its normalized form.

### Rules that read other fields

A `candidate` rule applies to the row as it is stored, so it and its condition may read a
field that the write does not name. A write is refused with `required_data_rule_pending`
when a required rule reads a field whose value is not known. PostgreSQL and SQLite read
the stored row of an update in the transaction of the write. DuckDB, MySQL and MariaDB do
not:

| write | PostgreSQL, SQLite | DuckDB, MySQL, MariaDB |
| --- | --- | --- |
| insert | give each field that the rules read, unless it has no default: then it is null | give each field that the rules read, also as null |
| single update | checked | refused when a rule for updates applies |
| nested update | checked | give each field that the rules read, as a value (DuckDB; the others have no nested writes) |
| delete | refused with `delete_rule_strategy_unsupported` when a rule for deletes applies | the same |
| sync that deletes missing children | refused when a required rule for deletes applies to them | the same |

A rule about a collection reads the children only. With a condition on a field of the
parent it is refused in the same way. Rules of the `input` stage read the submitted
values only.

### Candidate rules for nested writes

A `candidate` binding whose subject begins with a writable relationship path
applies to the complete resulting relationship value, not merely the submitted
mutation entries. For example, a `collection.count` rule on `[:items]` means
the stored items after the requested create, update, and delete operations must
satisfy the rule.

An insert, `full_set`, or `replace_one` representation supplies a complete
candidate directly. A partial `delta` cannot be treated as the collection. If
an applicable candidate binding exists, the write consumer MUST obtain the
complete prior child state, apply the submitted delta itself, and evaluate the
result. Missing or incomplete state, loader failure, duplicate or missing
identities, and an exceeded bound are non-pass outcomes and MUST prevent write
dispatch.

The portable `selecto.candidate_state_request` version 1 is derived from the
Domain rather than authored as another Domain section:

| Request member | Canonical Domain source |
| --- | --- |
| parent relation and key | parent `source.source_table` and `source.primary_key`, represented by the scoped parent write command |
| child relation | relationship `domain.source.source_table` |
| relationship key | relationship `child_key` or `foreign_key` |
| identity fields | relationship `identity_fields` after canonical normalization |
| projected fields | the child write contract's known fields needed to materialize and evaluate the candidate |
| operation and representation | the governed nested write operation and declared relationship write mode |
| context | trusted execution context after scope resolution |
| row bound | the consumer's published finite candidate-state limit; the current Updato profile uses 1,000 rows |

Derivation fails closed unless the parent command has an authoritative scoped
predicate, the child relation and relationship key are known, identity fields
are non-empty, and the collection fits the finite bound. Caller input cannot
replace these values or claim that a partial collection is complete.

A host may provide a typed `%Selecto.Write.CandidateState{}` from a trusted
loader. Its protection is one of `snapshot`, `locked`, `serializable`, or
`native_constraint`. A snapshot proves only candidate construction. For an
atomic database write, the adapter must advertise `prepared_candidate_state`
and load, evaluate, execute, install committed effects, and commit or roll back
inside one adapter-owned transaction.

For a partial root update with candidate, transaction, or evidence rules,
Updato derives a `selecto.record_state_request` from the scoped update predicate
and the write contract's fields. PostgreSQL locks exactly one selected root row
with `FOR UPDATE`; Updato merges those stored values with normalized submitted
assignments before evaluating the final candidate. A missing, ambiguous,
incomplete, or unprotected record state rejects the write.

An upsert with an applicable binding on candidate, transaction, or evidence
state rejects with `upsert_rule_strategy_unsupported` until its adapter exposes
a branch-aware protected-state strategy. Treating every upsert as an insert
would allow the conflict-update branch to bypass final-state rules.

The PostgreSQL strategy locks exactly one parent selected by the complete
governed predicate before loading children by the authored relationship key.
Candidate writers using this strategy serialize on that parent lock. A prepared
governed nested update or delete also carries a `membership_parent_lock`
obligation, so PostgreSQL locks the same parent even when no candidate rule
loads children. This covers the graph-backed full-set, replacement, append,
delete, link, and unlink forms that Updato compiles through that boundary.
Direct SQL and other bypassing writers remain outside the governed guarantee.

Nested stale-write protection is part of relationship policy. A relationship
`conflict` map may identify `child_field` or `child_fields`; submitted update
and delete entries must carry those values, and the generated child predicate
includes them with the stable identity fields. A mismatch produces the
operation's exact-cardinality failure and rolls back the entire graph. A root
write uses `writes.constraints.optimistic_lock` for its own known version
field. These declarations do not replace database constraints.

## Write Contract

The optional `writes` map declares the only portable write authority granted by
a domain. Read fields, associations, database introspection, and queryability
MUST NOT imply write permission. An executable contract requires a non-empty
`writes.operations` registry; otherwise `Selecto.Domain.WriteContract.compile/1`
returns `:write_policy_missing`. Only operations declared with `enabled: true`
execute. Every operation except a delete also requires a non-empty
`writes.fields` registry, and fails with `:write_policy_missing` without one
(`Selecto.Domain.WriteContract.require_write_policy/2`). There is no permissive
mode.

Governance is enforced at execution, not only at authoring time. The governed
entry point (`SelectoUpdato`) validates each command, batch, or graph against
this contract every time it executes and issues a single-use
`Selecto.Write.Authorization` for exactly that payload. Write adapters refuse
a write without one with `:ungoverned_write`; see `Selecto.DB.WriteAdapter`.

The canonical sections are:

| Key | Shape | Contract |
| --- | --- | --- |
| `operations` | map | Named `insert`, `update`, `delete`, or `upsert` operation policies. |
| `fields` | map | Explicit field-level insert/update grants and restrictions. |
| `scope` | map | Server-owned scope requirements: `tenant`, `may_leave` and `shared`. |
| `relationships` | map | Nested-write relationship ownership and mutation policy. |
| `validations` | list | Portable or host-interpreted validation rules. |
| `constraints` | list or map | Write constraints, including optimistic locking and foreign keys. |
| `transitions` | map | Allowed state-transition graphs keyed by a known field. |
| `hooks` | map | Declared references to host-owned hook code. |

### Operations

Operation ids MUST be `insert`, `update`, `delete`, or `upsert`, in atom or
string form. Each specification MUST be a map. The schema validator recognizes
boolean `enabled`, `bulk`, and `require_filter` flags, an optional list of known
`fields`, and these cardinality forms:

- `:many`
- `{:exactly, positive_integer}`
- `{:at_most, non_negative_integer}`
- `{:at_least, non_negative_integer}`
- `{:between, minimum, maximum}` where `0 <= minimum <= maximum`

In JSON these are `"many"`, `["exactly", 2]`, `["at_most", 5]`, `["at_least", 1]` and
`["between", 1, 5]`. Without one an update or delete changes one row, unless the
operation has `bulk` and the caller states another number.

With `require_filter: true` an update or delete needs a filter from the caller, in the
command or in the query that guards it. The tenant, the domain's required filters and the
host's conditions do not count. Without one it is `:missing_predicate`.

Where an operation lists `fields`, a write may give a value only to those, beside the
grant in `writes.fields`; another one is `:write_field_not_writable`. An empty list names
none. An upsert needs a field in its own list and in that of `insert`, and what it updates
in that of `update`. Fields that the host or the tenant fills need no place in the list.
The key for the cardinality is `expected_cardinality`: an operation with `cardinality` takes
no write (`:invalid_domain`).

Additional operation metadata such as `returning` and `conflict_targets` is
preserved for write consumers. A consumer MUST reject an unsupported option or
adapter requirement rather than silently weakening it.

### Fields

Every key in `writes.fields` MUST resolve to a known source, schema, or custom
field. A field spec MAY contain boolean `insertable`, `updatable`, `immutable`,
`write_once`, and `server_managed` flags. `insertable: true` grants the field to
insert/upsert; `updatable: true` grants it to update. Missing or false flags do
not grant permission. Portable write metadata MUST NOT contain
`{:unsafe_sql, ...}` or `{:unsafe_fragment, ...}` terms.

The other three flags only ever narrow those grants. A write consumer (Selecto
Updato enforces all three) MUST treat them as follows, even when the field is
also marked `insertable` or `updatable`:

- `immutable: true` — the field is set at insert and never changes: an update
  that assigns it is rejected (`forbidden_field`, reason `immutable`).
- `write_once: true` — an update may set the field only while it is still
  `NULL`. The guard is an `is_null` condition in the update's own predicate,
  not a prior read, so an update of a row whose value is already set matches no
  row and fails as `cardinality_mismatch` instead of overwriting it.
- `server_managed: true` — the value is supplied by the database or the server
  (identity, timestamps, versions) and is never written by a caller. Such a
  field MUST NOT also be `insertable` or `updatable`; a consumer rejects that
  combination as an invalid domain or refuses every caller write to it
  (`forbidden_field`, reason `server_managed`).

An upsert's conflict update (`DO UPDATE` / `ON DUPLICATE KEY UPDATE` / `MERGE`)
rewrites only fields that are `updatable` and none of `immutable`,
`write_once`, or `server_managed`. `Selecto.Domain.WriteContract.writable?/3`
reports the insertable/updatable grant only; the three narrowing flags are
read from `WriteContract.field_spec/2`.

Authoring and downstream write consumers also use metadata such as
`required_on`, `forbidden_on`, validators, and default providers. These values
are preserved in the field spec, but their execution belongs to the write
consumer; core schema validation is not proof that a particular adapter or host
implements them.

The compatibility validator `{:format, %Regex{}}` is portable only when the
regex has no options. Core accepts the regex struct as declarative metadata and
translates a supported option-free pattern to a bounded canonical
`text.pattern` rule using the `ascii_v1` profile, full-match mode, and no flags.
Patterns with regex options or syntax outside that canonical profile are
unsupported and MUST be rejected by compilation rather than executed with
runtime-specific semantics. Accepting `%Regex{}` here does not make arbitrary
structs or executable terms safe write metadata.

### Scope

The canonical tenant policy is `writes.scope.tenant`. `writes.scopes` is a
compatibility spelling of `writes.scope`; where a domain has both and they differ, every
write is refused with `:conflicting_write_scope`; where one of them is no map, with
`:invalid_domain`. The policy names a `field` that MUST resolve to a known domain field.
Omit `writes.scope.tenant.required` or set it to `true`. Any other value is `:invalid_domain`.
A declared scope needs a trusted tenant even when the flag is omitted (`:missing_tenant_scope`).
Consumer-facing metadata may declare `satisfied_by` sources such as trusted
context or a database prefix. A required tenant scope is server-owned policy:
clients MUST NOT be permitted to replace the trusted tenant value. The source MUST declare
its `tenant_field`; otherwise the domain is `invalid_tenant_field`. Reads go by
`tenant_field` alone. It is the same column as `field`, except in a source with a second one,
such as a site: there `field` names the second, which the source MUST list, and it limits
writes further: every write needs both the tenant and the site. The site
comes from a condition of the host with `=` or `in`; without one every write is refused with
`:missing_tenant_scope`.

`writes.scope.may_leave` is a non-empty list of distinct fields of the source. An
updated row MUST still meet every required condition, except a conjunct that reads
only listed fields. The list MUST NOT name `source.tenant_field` or
`writes.scope.tenant.field`, and any other value is `invalid_domain`. It does not need
`tenant` beside it, has no effect on inserts, and only the domain can set it. See
[an update that would leave a condition](tenant_scope.md#an-update-that-would-leave-a-condition).

`writes.scope.shared` says that all tenants share the table, so a write that a tenant is
bound to needs no tenant condition. It MUST be `true`, and MUST NOT stand beside
`source.tenant_field`, `writes.scope.tenant` or `tenant_required`; otherwise the domain
is `invalid_domain`. Only the domain can set it, and it says nothing about reads. See
[a table that all tenants share](tenant_scope.md#a-table-that-all-tenants-share).

### Relationships

Each `writes.relationships` entry MUST be a map. A writable/enabled relationship
MUST explicitly declare:

- `cardinality`: `:one` or `:many`;
- `ownership`: `:composition`, `:shared_association`, `:join_association`,
  `:derived`, or `:deferred`.

The input aliases `:owned`, `:shared_reference`, and `:join_only` normalize to
`:composition`, `:shared_association`, and `:join_association`. Consumer release
artifacts always use the canonical names.

With `enabled: false` a relationship permits no write, also with `writable: true` or
declared write modes (`:write_relation_mismatch`).

A write changes the rows of the domain's root and of the tables that the root owns
(`:composition`). A `:join_association` leads to a link table: its rows may be linked
(inserted) and unlinked (deleted), and the two rows that a link joins never change. A
`:shared_association` permits no write, link and unlink included; one is refused with
`:write_operation_not_enabled` before any statement.

In a domain with a tenant, a relationship without `ownership` or with another word is
refused with `:invalid_relationship_ownership` when the domain loads, unless its association
says `:owned`. So is a `:join_association` whose child is no join table: one marked as shared
by all tenants below a tenant's table, or whose `child_key` is its own primary key.

A relationship may declare a stable non-empty `path_id`, `target`,
`parent_key`, `child_key`, `foreign_key`, `physical_provenance`, non-empty
`identity_fields`, `child_identity`, `client_identity`, a nested `domain`, and
child `relationships`. A nested `domain` MUST itself be a map. Physical keys and
database foreign keys provide provenance only; they never grant ownership,
write authority, tenant inheritance, or delete authority.

`required: true` says that a row has at least one row of the relationship: an insert or
upsert that gives none is refused with `:invalid_graph`. State it beside `cardinality`. In
the `write` map it counts too; where both are there and differ, an insert, an upsert and a
nested write of the relationship are refused with `:invalid_domain`
(`relationship_required_conflict`).

A nested write binds the rows of a relationship to the primary key of their parent. It is
refused with `:invalid_domain` when the relationship names another `parent_key`. A full set
that deletes missing rows needs `delete` in the relationship and in `writes.operations` of
the nested `domain`.

A relationship's `tenant_field`, and the `source.tenant_field` and `writes.scope.tenant` of
its nested `domain`, name the tenant column of the child. Every `source` and schema over
that table MUST declare the same column as its `tenant_field`; otherwise the domain is
`invalid_tenant_field`. See [tenant scope](tenant_scope.md).

The optional `read` map accepts:

- boolean `allowed`;
- non-negative `default_depth`;
- positive `max_depth`, `max_rows`, `max_bytes`, and `max_complexity`.

A relationship with `read.allowed: true` MUST declare both `max_depth` and
`max_rows`.

The optional `write` map accepts a non-empty `modes` list containing
`append_only`, `delta`, `full_set`, `replace_one`, or `link_delta`; boolean
`create`, `update`, `delete`, `reorder`, `link`, and `unlink` operation flags;
an `omission` policy of `unchanged`, `delete_missing`, `reject_missing`, or
`retain_missing`; non-negative `min_items`; and positive `max_items` and
`max_mutations`. When both item bounds are present, `max_items` MUST be greater
than or equal to `min_items`. A domain with a bound that is there and is not such a
number, `nil` included, does not load. `max_mutations` counts the rows that one write names for the
relationship; the rows that a full set removes by leaving them out are not counted.
`max_rows` of the relationship counts all rows of a parent. It holds for a new parent and
for a full set that deletes missing rows. Any other write that adds rows is refused, as the
stored rows are not counted.

`unique_by`, in the relationship or in its `write` map, is a list of groups of
child fields, such as `[[:sku], [:kind, :position]]`. After a write of the parent
no two of its rows may agree in a group; two empty values agree. Stored rows that
the write does not name count too, so a write that cannot read them is refused.
Only writes through the parent are checked: a table that is also written by its
own domain needs a unique index.

The mutation representations have distinct meanings:

- `append_only` adds children and never updates or removes existing children;
- `delta` carries explicit create, update, and delete groups while omission is
  unchanged;
- `full_set` carries the complete desired collection and MUST declare its
  omission policy;
- `replace_one` carries one explicit create, update, or delete intent for a
  to-one relationship;
- `link_delta` adds and removes the rows of a join association's link table.

`append_only` and `full_set` are invalid for `cardinality: :one`;
`replace_one` is invalid for `cardinality: :many`. Join associations may use only
`link_delta`, and shared associations permit no write. Derived relationships are read-only unless a separate named
Operation supplies write meaning. Delta, full-set, replacement, update, delete,
link, and unlink semantics require stable `identity_fields`.

`tenant_scope` is either `recursive`, `membership`, `explicit`, or `none`, or a
map whose `mode` uses one of those values. `capabilities` maps operation ids to
non-empty capability ids. `ordering`, `conflict`, `idempotency`, `offline`,
`validation`, `assurance`, and `output` MUST be maps when present. An offline
writable relationship MUST declare both conflict and idempotency policy.

The earlier flat fields `allowed_ops`, `strategy: :sync`, `delete_missing`,
`min_items`, and `max_items` remain valid input shorthand and compile into the
same canonical composition contract. `allowed_ops` uses the four
`writes.operations` ids. Beside a `write` map both must allow an operation: neither a
flag that is false nor a list that leaves it out is overruled by the other. New contracts SHOULD author the explicit `read` and
`write` maps because their omission and bounds are unambiguous.

`Selecto.Domain.composition_contract/1` compiles these declarations into the
deterministic `selecto.composition_contract.v1` shape. Unknown relationship
concepts are retained under its `extensions` map. Executable consumer releases
fail closed unless their target explicitly advertises every required feature;
`preserve_only: true` is limited to non-executable archival projections. See
[Nested Composition Contract](nested_composition_contract.md) for the complete
release and certification workflow.

### Constraints

`constraints.optimistic_lock` identifies a known `field`. Each entry in
`constraints.foreign_keys` is keyed by a known local field and MUST declare:

- `source: :input` or `source: {:context, key}` (the equivalent map form is
  accepted);
- `references: %{relation: relation_id, field: field_id}`, where `relation` is
  the referenced physical table;
- optional boolean `required`: an insert or upsert that leaves the field out is
  `:missing_foreign_key`, unless a parent in the same write fills it. So is any write
  that sets it to NULL.

With `source: {:context, key}` the value is the host's. A value of the caller is refused with
`:foreign_key_source_mismatch`, also if it equals the host's. `where`, on the foreign key or in
`references`, is not supported: a write that gives such a field a value is `:invalid_domain`.

`references` MAY also declare `tenant_field`, the tenant field of the
referenced relation:

- a field name (atom or non-empty string): the referenced relation is
  tenant-scoped, and the consumer's existence guard for the referenced row
  also requires that field to equal the trusted tenant, so a caller can neither
  attach a row to another tenant's parent nor probe whether it exists. Without
  a trusted tenant the write fails with `missing_tenant_scope`;
- `false`: the referenced relation is shared by every tenant (for example a
  country list), and the guard is not tenant-scoped. If the domain declares a
  tenant field for that relation, or an association pairs the source's tenant column
  with a column of it (`source_scope_key`, `target_scope_key`), a write that gives the
  key a value is `:invalid_domain` (`foreign_key_tenant_field_conflict`);
- `nil`: the same as leaving it out.

A field name that is not the tenant field that the domain declares for that relation, or
pairs with its own, contradicts it: a write that gives the key a value is `:invalid_domain`
(`foreign_key_tenant_field_conflict`). Where the domain itself says nothing of the relation,
what the domains of its relationships declare or pair counts too. An association pairs the
two by its scope keys or by an `eq` condition. Its own keys do so too, if the other
relation declares no tenant: where `orders.org` is the tenant and refers to `orgs.id`,
declare `tenant_field: "id"` for `orgs`. A `where` on a column that has the name of a
tenant field of one of these domains, such as `where: %{tenant_id: 10}`, says the same. A
constant in a column with any other name is not taken for a tenant.

Core validation rejects any other value (`invalid_foreign_key_tenant_field`)
and a field name missing from a domain relation backed by the referenced table
(the source or a schema whose `source_table` matches;
`unknown_foreign_key_tenant_field`). A table outside the domain is checked by
the consumer. When `tenant_field` is omitted, Selecto Updato derives it from
the domain relations backed by the referenced table that declare
`tenant_field`, and requires it to be declared for an input foreign key that it
cannot resolve, where the source has a tenant column. This holds for every host,
also one that gives no tenant.

A row below a parent may have no tenant column of its own: it belongs to the tenant of
the rows above it, and so do the rows that it refers to. Its own domain says for each
table that it refers to which tenant field that has, or `false` for a shared one. If it
does not, a write of the reference is `:invalid_domain`
(`foreign_key_tenant_scope_undeclared`). `false` or another name is refused too
(`foreign_key_tenant_field_conflict`) if the root's domain or another relationship below
it declares a tenant field for the table, or pairs its own tenant with a column of it.

Where the source has two tenant columns, its `tenant_field` and another
`writes.scope.tenant.field`, a referenced relation that lists both in its `fields`
is held to both, whichever of them `tenant_field` names: each column to the value
of the column with the same name. A relation that lists one of them is held to that
one. If one of the values is missing, the write is `:missing_tenant_scope`. The
reference must name the primary key alone, and a relation whose tenant column has
another name needs an association that pairs it, with `source_scope_key` and
`target_scope_key`; otherwise the write is `:invalid_domain`
(`foreign_key_tenant_scope_undeclared`).

Selecto Updato guards the owner key of a direct to-one association in the same
way, unless `constraints.foreign_keys` declares that field. The association's
`where` and `conditions` do not change this when its related key is the target's
primary key, or makes up that key together with the target's tenant field, as
`id` does in `[:tenant_id, :id]`. The guard does not check the conditions: a
customer of the same tenant that is not active is accepted. An association with
conditions by any other key, such as the price in effect on a date, is a lookup
and is not guarded. For the guard, an association that declares no `cardinality`
is to-one when its related key is the primary key in either of these senses.

An owner key that is the row's own primary key, as where a profile has the `id` of
its user, is guarded too when the related key alone is the primary key of a target
with a `tenant_field`. Either row can come first, so the target may be missing, but
one of another tenant refuses the write with `cardinality_mismatch`. Where tenants
have their own rows of one key, as in tables keyed by `[:tenant_id, :id]`, say so
with a pair of the two tenant columns, and the key is not guarded:

```elixir
user: %{
  queryable: :users,
  owner_key: :id,
  related_key: :id,
  source_scope_key: :tenant_id,
  target_scope_key: :tenant_id
}
```

A key that the database makes is checked after the insert, in the same transaction,
which is undone if the key is another tenant's. On PostgreSQL a write of such a shared
key also takes an advisory lock on it until its transaction ends, so that two writes of
one key in the two tables see each other. Both have to go through Selecto, the domain of
each has to declare its association, and a transaction that the host opened has to be
`READ COMMITTED`: a stricter one still reads its first snapshot. DuckDB, MySQL and
MariaDB take no such lock. On MySQL and MariaDB only an `AUTO_INCREMENT` key can be
checked; an insert that leaves the key to another default is refused
(`query_rule_not_evaluable`).

In a nested write, the field that a child takes from the row above is not checked
against that row, which the same write has just written, but its references to other
tables are. Where conditions make it a reference to that row or to another one, as for a
note on an order or on a customer, it is that row's, and the row has to meet them.

`conditions` are checked where they decide which row a key names: where direct to-one
associations by the primary key of their targets take one owner key to different tables.

```elixir
customer: %{queryable: :customers, owner_key: :parent_id, related_key: :id,
            conditions: [%{left: :parent_type, op: :eq, right: :kind}]},
vendor: %{queryable: :vendors, owner_key: :parent_id, related_key: :id,
          conditions: [%{left: :parent_type, op: :eq, right: :kind}]}
```

- Below a parent, its row must meet the conditions of an association that names its
  table. A note with `parent_type: "vendor"` below a customer is refused, unless that is
  the `kind` of this customer.
- A write of a condition field alone, such as an update of `parent_type`, must leave a
  row that one of these associations finds in the tenant with the stored key. A row
  whose key is `NULL` is not checked, nor is one that shares its own primary key with
  the targets while none of them has a row of it.
- A write that gives the key, where `constraints.foreign_keys` declares it, must leave such
  a row too, with the new key. The guard of the foreign key asks for a row of its own table
  besides, so a note moves to a vendor only if a customer has the number too. The table of
  the foreign key counts as one that the key names: beside an association to the vendors
  alone, a note of a customer is refused.

In both cases the write of a row with a tenant column is `:invalid_domain` if one of the
tables has no declared tenant field, or if one of the associations has no conditions. An
association with only a `where` has none. For a declared foreign key this holds for a single
association too: where `user_id` is a foreign key to the users, an association that takes it
to the profiles without conditions is refused when `user_id` is written, for the profile may
be another tenant's. Reach the profile through the user. The foreign key's `tenant_field`
counts for the association to its own table, if the schema of that names none.

The database compares the row that it has written, as a read does, and a refusal is a
`cardinality_mismatch` that undoes the whole write, also one of many rows. A write that
touches neither such a key nor a condition field is not checked.

A write of a row with a tenant column has to say which table the key names. Each field that
the conditions compare is given as a value, or an update leaves it as it is stored:

- A new row that gives the key, or takes it from its parent, needs a value for each of them.
  A constant in `writes.fields.<field>.default` counts, and is written into the new row. An
  upsert does not write it to a row that exists. A default of the database does not count.
- An expression is never such a value, in an update of a condition field alone too.

Otherwise the write is `:invalid_domain` with the code `:foreign_key_condition_unknown`, the
key in `field` and the field without a value in `missing`. A key set to `NULL` needs none, nor
does a key whose associations all lead to one table. In a domain without a tenant column such
a field is not compared.

A guard of a reference that keeps an update from every row that its filter finds is a
`cardinality_mismatch`, whatever count was expected. An update whose filter finds no row
changes none, as before. DuckDB and SQL Server still answer success with no rows.

A `where` is not
checked, nor are the conditions of a single association: an order may still name a
customer that is not active. A write that needs this check is refused with
`write_capability_missing` by an adapter that does not report this kind of check in its
`reference_conditions`.

A write through a parent is held to its association in the other direction. With

```elixir
open_lines: %{queryable: :lines, owner_key: :id, related_key: :order_id,
              where: %{status: "open"}}
```

and a relationship `open_lines` in the order's `writes.relationships`, a nested write,
a write graph or an owned sync takes only the lines that a read of `open_lines` finds:

- A line that it inserts, and one as it leaves it, has to meet the `where` and the
  `conditions`. The database compares the row that it has stored, so a field that the
  write leaves out counts with its default. Nothing is filled in from the `where`.
  `status: "closed"` below `open_lines` is refused; an association without the `where`
  takes it, and so does a write of the line alone.
- A line that it updates or deletes has to meet them as it is stored. One that does not
  is refused with the answer for a line of another order.
- A full set with `delete_missing` leaves the other lines alone, and neither
  `min_items`, `max_items`, `unique_by` nor any other rule of the collection counts them.
- `conditions` are compared with the parent as the write leaves it. A change of the
  parent does not look at the children that the write does not name.

The refusal is a `cardinality_mismatch` that undoes the whole write. A `where` that is
not one value for each field, or `{:ne, {:field, other}}`, refuses the write with
`invalid_association_where`. A collection rule that has to compare a parent's field which
the same write computes is refused with `required_data_rule_pending`. Where an
association goes through a table in between and its relationship writes that table, its
`where` and `conditions` are not checked.

A tenant's write to a field whose associations lead to several relations, at
least one of them under conditions, fails with `foreign_key_relation_ambiguous`
until `constraints.foreign_keys` declares the field. Then the declaration applies, and
`conditions` that choose the row are checked as described above.

These declarations let adapters preflight portable behavior. Database-native
constraints remain authoritative and MUST still be enabled and tested.

### Hooks And Validations

`writes.validations` is an ordered list. `writes.hooks` is a registry of named
hook references such as `{Module, :function}` or `{Module, :function, args}`.
They are host-owned executable code, not portable data-plane behavior. Safe
inspection exposes only sanitized reference metadata and never executes hooks.
Applications MUST treat domains containing functions, callbacks, or modules as
trusted code even when the surrounding map is declarative.

## Write Transitions

`writes.transitions` is a schema-v1 write contract section with strict
validation. It is a direct state graph keyed by a known domain field:

```elixir
%{
  writes: %{
    transitions: %{
      status: %{
        "pending" => ["ready", "cancelled"],
        "ready" => [:complete, "cancelled"],
        complete: []
      }
    }
  }
}
```

Validation checks:

- `writes` must be a map when present.
- `writes.transitions` must be a map when present.
- each transition field key must be an atom or string
- each transition field must exist in the source, schemas, or custom columns
- each transition graph must be a map
- each source state must be an atom or string
- each target list must be a list of atoms or strings

This validation does not execute writes. Query configuration preserves the
metadata, while execution is owned by the write consumer and configured adapter.

## Colocated Write Authoring

Fields and relationships may colocate write policy with their structural domain
definitions. This is authoring shorthand; normalization still produces the
canonical `writes.fields` and `writes.relationships` registries consumed by
Updato and database adapters.

Here `item_domain` is the child domain. Its source declares `id`, `order_id`
and `tenant_id`, with `tenant_field: :tenant_id`.

```elixir
%{
  name: "Orders",
  schemas: %{items: item_domain.source},
  joins: %{},
  source: %{
    source_table: "orders", primary_key: :id, tenant_field: :tenant_id,
    fields: [:id, :tenant_id, :status],
    columns: %{
      id: %{type: :integer, write: %{server_managed: true}},
      tenant_id: %{
        type: :integer,
        write: %{insertable: true, immutable: true}
      },
      status: %{
        type: :string,
        write: %{insertable: true, updatable: true, required_on: [:insert]}
      }
    },
    associations: %{
      items: %{
        queryable: :items,
        field: :items,
        cardinality: :many,
        owner_key: :id,
        related_key: :order_id,
        write: %{
          enabled: true,
          ownership: :owned,
          allowed_ops: [:insert, :update],
          domain: item_domain,
          identity_fields: [:id],
          strategy: :sync,
          delete_missing: true
        }
      }
    }
  },
  writes: %{
    operations: %{
      insert: %{enabled: true},
      update: %{enabled: true, require_filter: true}
    },
    scope: %{
      tenant: %{required: true, field: :tenant_id}
    }
  }
}
```

For association shorthand, `cardinality`, `owner_key`, and `related_key` become
the canonical relationship `cardinality`, `parent_key`, and `child_key` unless
the `write` map declares them explicitly.

Safety rules:

- missing `write` means read-only; queryability never grants writability;
- only source columns and source associations grant shorthand write policy;
  projection columns do not;
- database introspection may verify structural metadata but cannot add write
  permissions;
- declaring the same field or relationship both beside its definition and in
  `writes.fields` or `writes.relationships` produces
  `:duplicate_write_authoring` and removes that grant from the normalized
  contract;
- operation, tenant scope, transitions, and cross-field constraints remain in
  the top-level `writes` section because they are not properties of one field or
  relationship.

## Capability Catalog

`capabilities` declares the stable capability names a domain can reference. It
does not decide which actors have those capabilities; host applications and
future resolver adapters own that policy decision.

```elixir
%{
  capabilities: %{
    "order.view" => %{
      label: "View orders",
      operations: [:select, :detail],
      target: :order
    },
    "order.approve" => %{
      label: "Approve order",
      operations: [:action],
      action: :approve_order
    },
    "order.export" => %{
      label: "Export orders",
      operations: [:export],
      sensitivity: :high
    }
  }
}
```

Validation checks:

- `capabilities` must be a map when present.
- capability ids must be atoms or strings.
- each capability entry must be a map.
- each capability must declare a non-empty `operations` list.
- each operation must be an atom or string.

The domain contract also validates optional `capability` references on
query-facing metadata:

- filters
- functions
- query members
- published views
- detail actions

When present, the value must be an atom or string and must exist in the domain
capability catalog. These checks only validate metadata references; they do not
perform authorization or alter `Selecto.configure/3` behavior.

Runtime capability checks use a shared request/decision value shape:

```elixir
request =
  Selecto.Capabilities.request(
    actor: current_user,
    tenant: tenant_context,
    domain: :orders,
    capability: "order.approve",
    operation: :execute_action,
    target: %{type: :row, id: order_id},
    context: %{surface: :components}
  )

decision =
  Selecto.Capabilities.allow(:role_allowed,
    effects: [{:required_filter, "tenant_id", {:eq, tenant_id}}],
    obligations: [:audit_action]
  )
```

Decision statuses are `:allow`, `:deny`, `:conditional`, and
`:not_applicable`. Visibility recommendations are `:enabled`, `:disabled`,
`:hidden`, and `:preview_only`.

## Governed Imports

The optional canonical `imports` map declares which parts of the Domain may be
used by a governed bulk-import consumer. It narrows the authority already
published by `writes` and `actions`; it MUST NOT grant write or action authority
on its own. Its independently versioned schema is `selecto.imports.v1`:

```elixir
%{
  imports: %{
    contract_version: 1,
    enabled: true,
    field_policy: :declared_only,
    fields: %{
      id: %{sources: [:column], match_only: true},
      tenant_id: %{
        sources: [:trusted],
        trusted_provider: :current_tenant_id,
        blank_policy: :error
      },
      sku: %{
        sources: [:column],
        header_aliases: ["SKU", "Item number"],
        transforms: [:trim, :uppercase],
        blank_policy: :error
      }
    },
    actions: %{
      record_count: %{
        inputs: %{
          quantity: %{sources: [:column], header_aliases: ["Count"]}
        }
      }
    },
    key_sets: [
      %{
        id: :sku,
        label: "SKU",
        fields: [:sku],
        cardinality: :zero_or_one,
        allowed_on_match: [:update, :skip, :error],
        allowed_on_missing: [:insert, :skip, :error],
        default_on_match: :update,
        default_on_missing: :insert
      }
    ],
    idempotency: %{supported: true}
  }
}
```

The contract rules are:

- `contract_version` MUST be `1`, `enabled` MUST be `true`, and
  `field_policy` MUST be `declared_only`.
- `fields` MUST be a non-empty map keyed by direct root-domain field ids.
  Joined, computed, and undeclared fields are not import targets.
- Each field declares a non-empty unique subset of `column`, `static`,
  `parameter`, and `trusted` in `sources`. A `trusted` source MUST name a stable
  symbolic `trusted_provider`; the Domain never contains the provider's value,
  credentials, or runtime implementation.
- Optional `header_aliases` are non-empty strings. Optional `transforms` are a
  unique subset of `trim`, `uppercase`, `lowercase`, `normalize_whitespace`,
  and `empty_to_null`. Optional `blank_policy` is `omit`, `empty`, `null`, or
  `error`.
- A field with `match_only: true` may identify a target but cannot be assigned.
  Every other import field MUST be `insertable` or `updatable` in
  `writes.fields`. The operations on which it may be written are derived from
  `writes`; they are not authored again under `imports`.
- `actions` is a map keyed by published action id. Each `inputs` value is a map
  keyed by an input declared in the corresponding canonical `actions` entry.
  Every required action input MUST be declared by the import action. Input
  labels, types, and requiredness are derived from `actions` rather than copied
  into `imports`.
- `key_sets` MUST be a non-empty list with unique ids and non-empty field lists.
  Every key field MUST be declared in `imports.fields`. Version 1 supports only
  `zero_or_one` cardinality. Match decisions are limited to `update`, `skip`,
  and `error`; missing decisions are limited to `insert`, `skip`, and `error`.
  Each default MUST occur in its corresponding allowed list. When omitted,
  cardinality and decision lists use those complete sets and each default is
  the first allowed value.
- Optional `idempotency.supported` is boolean. It publishes whether the host can
  provide source-row idempotency; it does not select a run mode or store a key.

Canonical action `inputs` MUST be a map keyed by stable input id. Each input
value MUST be a map; `type`, when present, is a non-empty atom or string, and
`required`, when present, is boolean.

`Selecto.Domain.project(normalized, :import)` returns the portable importer
consumer view. It includes `imports`, source metadata, columns, and capability
metadata. The projection derives field `write_on` operations and action-input
labels, types, and requiredness. It omits `trusted_provider` identifiers because
an untrusted browser only needs to know that `trusted` is an allowed source;
provider resolution remains a trusted host responsibility.

Uploads, bytes, digests, parser limits, row selections, saved profiles,
concrete mappings and values, tenant or actor identity, preview results,
execution state, storage details, HTTP routes, CSRF policy, and audit records
are run- or host-owned state and MUST NOT be authored in the Domain.

`imports` is not an `extensions` entry. `extensions` remains the ordered list of
trusted host-code extension specifications described above, with its existing
composition semantics.

## Events And Event-Stream Actions

`events` declares the immutable business facts that a host aggregate may emit.
Each event has an explicit positive schema version and a payload field contract:

```elixir
%{
  events: %{
    substitution_proposed: %{
      schema_version: 1,
      additional_fields: false,
      data: %{
        unavailable_sku: %{type: :string, required: true},
        substitute_sku: %{type: :string, required: true}
      }
    }
  },
  actions: %{
    propose_substitution: %{
      inputs: %{
        expected_version: %{type: :integer, required: true},
        unavailable_sku: %{type: :string, required: true},
        substitute_sku: %{type: :string, required: true}
      },
      execution: %{
        kind: :event_stream,
        aggregate: :fulfillment_order,
        bounded_context: :fulfillment,
        stream_id: {:target, :id},
        consistency: :expected_version,
        possible_events: [:substitution_proposed]
      }
    }
  }
}
```

Supported event field types are `any`, `boolean`, `enum`, `integer`, `list`,
`map`, `number`, `string`, and `uuid`. Enum fields declare `values`; fields may
declare `required` and `nullable`; `additional_fields` is boolean.

An `event_stream` execution MUST name a non-empty aggregate, a stream id or an
explicit `target`/`input`/`context` field reference, expected-version
consistency, and a non-empty list of events present in the domain event
registry. It MUST NOT also declare direct Updato `operation` or `set` keys.

This metadata distinguishes a command from its possible outcomes. Selecto core
normalizes and validates the contract; it does not decide the command, append
events, or treat an action invocation as an event. Those runtime guarantees
belong to an authorized event-store adapter such as Selecto Ledger.

## Direct Transition Actions

`actions` declares named business commands. The canonical transition action is a
row action that directly references a `writes.transitions` edge:

```elixir
%{
  actions: %{
    complete_order: %{
      target: :order,
      scope: :row,
      capability: "order.complete",
      preconditions: [
        {:eq, :balance_cents, 0},
        %{field: :waiver_received, comparator: :eq, value: true}
      ],
      transition: %{
        field: :status,
        from: "ready",
        to: "complete"
      },
      execution: %{
        kind: :updato,
        operation: :update,
        set: %{status: "complete"}
      }
    }
  }
}
```

Validation checks:

- `actions` must be a map when present.
- action ids must be atoms or strings.
- each action entry must be a map.
- `capability`, when present, must be an atom or string and must exist in the
  domain capability catalog.
- `preconditions`, when present, must be a list of portable filter predicates.
  Supported forms are `{field, value}`, `{comparator, field, value}`, their
  JSON-safe array equivalents, and maps with `field`, `comparator`, and `value`.
  Predicates are combined with `AND`; supported comparators are `eq`, `neq`,
  `gt`, `gte`, `lt`, `lte`, and non-empty `in`.
- Every precondition field must be declared by the domain. Preconditions are
  server-owned constraints: action callers may add target or scope filters but
  cannot remove the declared predicates.
- actions with `type: :transition` must declare a direct transition map.
- `transition` must be a map with `field`, `from`, and `to`.
- the transition field must exist in the source, schemas, or custom columns.
- the transition edge must exist in `writes.transitions`.
- direct transition execution uses `%{kind: :updato, operation: :update}`;
  separately, non-transition actions may use the governed `event_stream`
  execution contract described above.
- optional execution `set` must set the transition field to the target state.
- optional `selection` is a map. `mode` is `:rows` (the default) or `:groups`;
  `min_rows` and `max_rows`, when present, are integers from 1 through 1000,
  and `max_rows` must not be less than `min_rows`.
- `selection.presentation` is `:toolbar` (the default), `:row_dialog`, or
  `:row_inline`. The latter two require row mode and `max_rows: 1`; they are
  presentation choices, not mutation permission.
- `selection.eligibility_field`, when present, must name a direct boolean source
  field. Component hosts select it with the primary result query and omit row
  selection controls when it is false or null.

This validates that preview and execution can ask the same domain question; it
does not execute actions.

Eligibility is presentation metadata, not mutation authorization. Final
execution must independently enforce action preconditions, tenant scope,
capabilities, and cardinality.

Updato enforces filter preconditions on direct update/delete actions using
source-row fields, including read-only source fields. Insert, upsert, and
event-stream action planning rejects relational filter preconditions. Joined
or computed fields and filters outside the portable comparator set are not
supported by the current portable mutation path.

## Source Relationships And Choice Sources

`source_relationships` declares the compact working-domain to source-domain
binding shape. It is used by `choice_sources` to describe context-safe option
providers.

```elixir
%{
  source: %{
    columns: %{
      customer_id: %{
        type: :integer,
        reference: %{
          choice_source: :customer_choices,
          value_source: "customers.id",
          caption_source: "customers.name"
        }
      }
    }
  },
  source_relationships: %{
    customer: %{
      target_domain: :customers,
      source_field: :customer_id,
      target_field: :id,
      source_path: "customers",
      virtual_join: [
        %{working_field: :customer_id, source_field: "customers.id", required: true}
      ],
      filters: [
        {:eq, "customers.active", true}
      ]
    }
  },
  choice_sources: %{
    customer_choices: %{
      domain: :customers,
      value_field: :id,
      label_field: :name,
      source_path: "customers",
      value_source: "customers.id",
      caption_source: "customers.name",
      description_source: "customers.description",
      filters: [{:eq, "customers.active", true}],
      order_by: ["customers.name", {"customers.id", :desc}],
      presentation: %{
        control: :autocomplete,
        mode: :searchable,
        cardinality: :one
      },
      source_relationship: :customer,
      capability: "customer.choose"
    }
  }
}
```

Source relationship validation checks:

Declared association joins expose their complete path (for example,
`customer.region.name`). Choice bindings and query descriptors resolve it to the
actual target column, including its `choice_source` and `reference` metadata.
Explicit root columns take precedence, followed by complete join paths, direct
schema fields, and projection columns. A name that starts with the path of a join
or the id of a nested join does not fall through to a coincident schema or
projection.

- `source_relationships` must be a map when present.
- source relationship ids must be atoms or strings.
- each source relationship entry must be a map.
- each source relationship must declare `target_domain`, `source_field`, and
  `target_field`.
- `target_domain`, `source_field`, and `target_field` must be atoms or strings.
- `source_field` must exist in the working domain source, schemas, or custom
  columns.
- optional `source_path` must be a non-empty atom or dotted string path.
- optional `virtual_join` must be a list of maps with `working_field` and
  `source_field`; `working_field` must exist in the working domain,
  `source_field` must be a non-empty atom or dotted string path, and optional
  `required` must be a boolean.
- optional `filters` must be a list of static filter expressions using the same
  operator and path syntax as choice-source filters.
- optional `capability` must be an atom or string referencing a declared
  capability; validation does not execute a host capability resolver.
- joined working-field aliases retain the complete declared association path,
  such as `customer.region.name`. A schema with the same name as an undeclared
  join does not establish that join's aliases.

Choice source validation checks:

- `choice_sources` must be a map when present.
- choice source ids must be atoms or strings.
- each choice source entry must be a map.
- each choice source must declare `domain`, `value_field`, and `label_field`.
- `domain`, `value_field`, and `label_field` must be atoms or strings.
- optional `source_relationship` must reference a declared source relationship.
- optional `capability` must reference a declared capability.
- optional `source_path`, `value_source`, `caption_source`, and
  `description_source` must be non-empty atom or dotted string paths.
- optional `filters` must be a list of static filter expressions. Field
  operators such as `:eq`, `:gt`, `:between`, and `:in`, plus logical
  `:and`, `:or`, and `:not`, may be atoms or strings.
- choice-source filter field operands must be non-empty atom or dotted string
  paths. Literal, context, and runtime values are preserved without evaluation.
- optional `order_by` must be a list of paths or `{path, direction}` entries;
  direction must be `:asc` or `:desc`.
- optional `presentation` must be a map. Known presentation hints are:
  `control: :select | :autocomplete | :table_picker`,
  `mode: :static | :searchable | :async | :inline`, and
  `cardinality: :one | :many`.

Field binding validation checks:

- source, schema, and projection column metadata may use
  `choice_source: choice_source_id` as compact field binding.
- source, schema, and projection column metadata may use
  `reference: %{choice_source: choice_source_id}` for richer bindings.
- field-level `choice_source` references must be atoms or strings and must
  reference a declared choice source.
- `reference`, when present, must be a map.
- `reference.choice_source`, when present, must be an atom or string and must
  reference a declared choice source.
- optional `reference.value_source` and `reference.caption_source` must be atoms
  or strings.
- optional `reference.caption_field` must be an atom or string and must refer to
  a known working-domain field.

### Authoring Shorthand

For authoring ergonomics, a field may declare `choice_source: %{...}` directly.
`Selecto.Domain.normalize/1` expands that supported shorthand into the canonical
registries without changing `Selecto.configure/3` behavior:

```elixir
customer_id: %{
  type: :integer,
  choice_source: %{
    id: :customer_choices,
    domain: :customers,
    source_relationship: %{
      id: :customer,
      virtual_join: [
        %{working_field: :customer_id, source_field: "customers.id", required: true}
      ]
    },
    value_source: "customers.id",
    caption_source: "customers.name",
    filters: [{:eq, "customers.active", true}],
    presentation: :select
  }
}
```

The normalized form contains:

- `source_relationships.customer`
- `choice_sources.customer_choices`
- `reference: %{choice_source: :customer_choices, ...}` on the field
- compact `choice_source: :customer_choices` on the field

If `id` values are omitted, the normalizer generates deterministic string ids
from the field path. This is canonical shorthand only; undocumented legacy
sections are not expanded or assigned compatibility semantics.

Schema v1 validates static choice-source metadata and filter expression
syntax plus static source-relationship metadata. It does not resolve external
source-domain schemas, apply filters, fetch options, or execute membership
checks.

## Domain Composition

`Selecto.Domain.compose/2` is the explicit boundary for combining an authored
domain with one or more data overlays before projecting or validating it. The
function returns a normalized envelope; it does not mutate the map later passed
to `Selecto.configure/3`.

```elixir
{:ok, normalized, diagnostics} =
  Selecto.Domain.compose(base_domain, [
    %{
      source: %{
        columns: %{total: %{label: "Total", format: :currency}},
        redact_fields: [:tenant_secret]
      },
      filters: %{"status" => %{field: :status}}
    }
  ])
```

Composition semantics are deterministic:

- maps deep-merge by section.
- `redact_fields` of the domain, of its `source` and of each schema are unioned. An overlay can add a name to them and
  not leave one out.
- `required_filters` of the domain, of its `source` and of each schema are unioned too.
  An overlay can add a filter and take none away. Anything but a list is refused.
- `extensions` are appended uniquely.
- other lists and scalar values are replaced by later overlays.
- governance/reference registry collisions, such as `choice_sources` or
  `source_relationships`, produce `:domain_composition_collision` warnings.

After overlays merge, declared extension `merge_domain/2` callbacks run in
declaration order and the result is normalized again.

## Overlay Authoring DSL

`use Selecto.Config.OverlayDSL` defines an `overlay/0` function for compile-time
authoring. The returned value is an ordinary domain overlay and MUST be merged
into a complete base domain before runtime configuration. Declaring a DSL block
does not by itself validate the complete result.

The schema-v1 DSL families are:

- query and UI: `defcolumn`, `deffilter`, `deffunction`, `defdetail_action`,
  `defpopup`, and `defjson_schema`;
- query members: `defcte`, `defvalues`, `defsubquery`, `deflateral`, and
  `defunnest`;
- structure: `defschema`, `defjoin`, `defschema_assoc`, and `defsource_assoc`;
- references: `defsource_relationship` and `defchoice_source`;
- writes: `defwrite_operation`, `defwrite_field`, `defwrite_relationship`,
  `defwrite_transition`, `defwrite_validation`, `defwrite_constraint`,
  `defwrite_tenant_scope`, `defwrite_shared`, `defwrite_may_leave`, and
  `defwrite_hook`;
- governance: `defaction` and `defcapability`.

Block forms use property macros such as `label`, `type`, `capability`,
`enabled`, `insertable`, `updatable`, `required_on`, `operations`, `transition`,
and `execution`. Map forms remain useful when a complete nested shape is clearer.

`Selecto.Config.Overlay.merge/2` implements the runtime-oriented overlay merge:
registries and column metadata deep-merge, redactions union, and overlay values
win where no section-specific rule applies. Its section keys are atoms, and it
refuses a key that the overlay and the base domain spell differently (atom and
string), since one of the two would be ignored. An overlay's `source` takes
`associations` only; another key there is refused. `Selecto.Domain.compose/2` is the
portable normalization/composition API described above. Producers SHOULD choose
one boundary deliberately and validate the fully merged domain, rather than
assuming every overlay mechanism has identical collision semantics.

## Domain Projections

`Selecto.Domain.project/2` turns a normalized domain into read-only consumer
views. These projections do not change `Selecto.configure/3` behavior.

Supported projections are:

- `:query` for query/runtime-facing sections
- `:write` for write/action/reference metadata
- `:ui` for display defaults, choices, actions, and detail actions
- `:api` for combined read/write/action API-style consumers
- `:query_contract` for constrained query metadata used by tools, Components,
  and AI query contracts

The `:query_contract` projection is intentionally summary-only. It exposes:

- source table and primary key
- selectable fields from `source`, `schemas`, and `custom_columns`
- join summaries with target schemas and target field ids
- query defaults and required query lists
- filter, function, query-member, query-library, and published-view summaries
- source relationship and choice-source summaries
- field-to-choice-source bindings
- declared capability ids

Each field entry identifies `id`, `source`, `relation`, `field`, `type`, `label`,
`capability`, `capability_target`, and `choice_source`, together with this stable
query surface:

| Key | Meaning |
| --- | --- |
| `detail_selectable` | Whether detail selection may expose the field. Defaults to `true`. |
| `filterable` | Whether predicates may use the field. Source/schema fields and fields named by a declared filter default to `true`; other computed fields default to `false`. |
| `sortable` | Whether ordering may use the field. Defaults by portable type. |
| `groupable` | Whether grouping may use the field. Defaults by portable type. |
| `aggregatable` | Whether numeric aggregation may use the field. Defaults to `true` for selectable integer, float, and decimal fields. |
| `comparators` | Exact comparator ids permitted for this field. |
| `aggregate_functions` | Exact aggregate ids permitted for this field. |
| `default_grouping` | Optional authored analytic grouping default. |
| `default_aggregate` | Optional authored analytic aggregate default. |

Sortable types are integer, float, decimal, date/time variants, string/text,
boolean, UUID, and enum. Groupable types use the same set except free-form
`text`. Default comparator sets are type-specific: numeric and temporal fields
support equality, ordering, range, membership, and null predicates; string/text
fields support equality, contains, prefix, suffix, membership, and null
predicates; boolean, UUID, and enum fields use equality, membership, and null
predicates. The default aggregate set for an aggregatable field is `count`,
`count_distinct`, `sum`, `avg`, `min`, and `max`.

A field that the domain [withholds](#withheld-fields), or that is marked `internal`, is
closed to every use, whatever its other settings say. Column metadata may override the
values of any other field with canonical boolean keys and exact
lists. `operators` is accepted as an input spelling for `comparators`, and
`aggregates` for `aggregate_functions`; projected output always uses the
canonical names above. Filter summaries likewise include their resolved field,
type, capability, virtual status, and exact comparator list.

The routes of `selecto_api` keep a caller's request to these settings. Host code may use
every field in every way.

It does not include write/action/detail-action/component sections, raw authored
unknown keys, top-level application Operations or Experiences, or function
captures from query members and published views.

For consumers that do not need the lower-level projection API,
`Selecto.Domain.query_contract/1` accepts either an authored domain or an
already-normalized domain and returns `{:ok, query_contract, diagnostics}`.

Consumers SHOULD request the narrowest projection that satisfies their needs:

| Consumer concern | Projection |
| --- | --- |
| Query compilation or query tooling | `:query` |
| Portable mutation/action tooling | `:write` |
| UI labels, choices, and actions | `:ui` |
| Combined API contract | `:api` |
| Constrained discovery for tools or AI | `:query_contract` |

A projection is a read-only metadata boundary, not an authorization decision.
Capability ids in a projection remain names that a host resolver must evaluate.

## Runtime Configuration And Governance

The runtime entry point is:

```elixir
selecto =
  Selecto.configure!(domain, connection_input,
    adapter: MyApp.SelectoAdapter,
    validate: true,
    mode: :strict,
    domain_sql: :declared
  )
```

An adapter MUST be supplied explicitly unless the host application configures a
default. Before compilation, Selecto discovers domain extension specs and calls
their domain-merge callbacks in declaration order. With validation enabled, it
runs `Selecto.DomainValidator.validate_domain!/1`; it then compiles query fields
and joins and records the applicable policy.

The policy modes are:

- `:permissive` — preserves the traditional dynamic query surface;
- `:strict` — rejects
  query-authored raw SQL escape hatches, prohibits ad hoc or structurally
  overridden joins, and requires advanced row sources to originate in declared
  query members.

`domain_sql: :declared` permits trusted SQL already authored inside the domain.
`domain_sql: :forbid` rejects that declared SQL as well when used with strict
mode. Strict mode is a query-construction governance boundary. It MUST be paired
with database privileges, tenant controls, parameterized execution, and any
required row-level security.

### Named Domain Resolution

Systems that select a domain at an HTTP, LiveView, API, job, or tool boundary
SHOULD exchange an opaque atom or string id rather than accept an authored
domain map from that caller. A server-owned registry implements:

```elixir
@behaviour Selecto.Domain.Registry

@impl true
def fetch("orders", %{actor: actor, tenant: tenant}) do
  if authorized?(actor, tenant) do
    {:ok, OrdersDomain.domain(), %{version: "2026-08-14"}}
  else
    {:error, :forbidden}
  end
end

def fetch(_id, _context), do: {:error, :not_found}
```

The only accepted callback forms are `{:ok, domain}`,
`{:ok, domain, metadata}`, and `{:error, reason}`. A bare map is invalid.
Resolution does not convert caller-supplied strings to atoms. The registry
result MUST pass both schema-v1 validation and runtime domain validation before
it can become query authority.

```elixir
selecto =
  Selecto.configure_registered!("orders", connection_input,
    registry: MyApp.SelectoDomains.Registry,
    domain_context: %{actor: current_actor, tenant: current_tenant},
    adapter: MyApp.SelectoAdapter,
    mode: :strict
  )
```

`config :selecto, :domain_registry` may supply the default registry.
`validate: false` is invalid for registered configuration. Extension callbacks
run as usual, and the fully composed domain is validated again afterward.
`Selecto.domain_ref/1` returns a `%Selecto.Domain.Ref{}` containing the id,
registry, version/fingerprint, and registry metadata, but never the authored
domain map. A ref may be passed to another server-owned Selecto consumer and
resolved again.

Generated single-domain modules may use
`use Selecto.Domain.Registry, id: "orders"`. Larger applications can implement
one aggregate registry with route-, actor-, tenant-, or capability-aware
`fetch/2` clauses. The registry and its context MUST be supplied by trusted
server code. A caller being allowed to request `"orders"` does not imply that
the registry should return it, and missing and forbidden ids SHOULD have the
same public response when revealing existence would leak information.

Capabilities follow the same separation of concerns: the domain declares stable
names and where they apply; the host supplies an actor/tenant-aware resolver and
acts on an `allow`, `deny`, `conditional`, or `not_applicable` decision. A
missing capability declaration or unresolved decision MUST NOT be interpreted
as authorization.

## Domain Inspection

`Selecto.Domain.describe/1` returns a compact structured inspection map for an
authored or normalized domain. The output is intended for generators, docs,
Studio, tests, and other tools that need stable metadata without walking the
full normalized domain shape.

```elixir
{:ok, inspection, diagnostics} = Selecto.Domain.describe(domain)

inspection.counts.choice_sources
inspection.registries.source_fields
inspection.source_relationships
inspection.field_choice_bindings
```

The inspection output includes:

- section categories and normalization diagnostics summary
- counts for source fields, registries, writes, actions, capabilities,
  source relationships, choice sources, co-domains, domain dependencies,
  operations, experiences, and field choice bindings
- sorted registry ids for filters, functions, query members, joins, schemas,
  actions, capabilities, source relationships, choice sources, co-domains,
  operations, and experiences
- compact summaries of `writes`, actions, capabilities, source relationships,
  choice sources, and field-to-choice-source bindings

## Choice Membership API

`Selecto.Domain.Choices` is the first shared API for asking whether a submitted
value belongs to a field's declared choice source. In this slice it resolves
domain metadata and builds a membership request, but it does not query source
domains or databases unless a caller supplies an explicit resolver.

```elixir
{:ok, request} =
  Selecto.Domain.Choices.request(domain, :customer_id, 42,
    actor: current_user,
    tenant: tenant_context,
    record: %{customer_id: 42},
    context: %{surface: :components}
  )

request.choice_source
#=> :customer_choices

{:error, result} =
  Selecto.Domain.Choices.validate_choice(domain, :customer_id, 42)

result.status
#=> :unknown

result.reason_code
#=> :resolver_required
```

Callers that have a membership implementation can pass a resolver function:

```elixir
resolver = fn request ->
  if source_member?(request) do
    Selecto.Domain.Choices.valid(:source_member)
  else
    Selecto.Domain.Choices.invalid(:not_in_choice_source)
  end
end

{:ok, result} =
  Selecto.Domain.Choices.validate_choice(domain, :customer_id, 42,
    resolver: resolver
  )
```

The request/result shape lets Components, API, GraphQL, AI, actions, and Updato
share one membership question later. Core Selecto remains conservative: without
a resolver, membership is `:unknown`, not assumed valid.

Choice sources may declare resolver-facing constraint policy metadata:

```elixir
choice_sources: %{
  customer_choices: %{
    domain: :customers,
    value_field: :id,
    label_field: :name,
    constraint_policy: %{
      domain_of_interest: :fail_closed
    }
  }
}
```

The supported constraint keys are `source_relationship`, `choice_source`, and
`domain_of_interest`. Each value MUST be `best_effort` or `fail_closed`. The
policy is carried on membership and option-list requests. A resolver uses
`fail_closed` to reject a request when the corresponding server-owned constraint
cannot be enforced. The default is `best_effort` when no policy is declared.

## Choice Option Lists

`Selecto.Domain.Choices` also exposes the sibling option-list request shape for
surfaces that need to ask "what options should this field show?" The request can
be built from a field binding or directly from a declared choice source.

```elixir
{:ok, request} =
  Selecto.Domain.Choices.options_request(domain, :customer_id,
    search: "acme",
    limit: 20,
    offset: 0,
    actor: current_user,
    tenant: tenant_context,
    record: %{customer_id: 42},
    context: %{surface: :components}
  )

request.choice_source
#=> :customer_choices

{:ok, direct_request} =
  Selecto.Domain.Choices.options_request(domain, :customer_choices,
    by: :choice_source,
    search: "acme"
  )
```

As with membership checks, core Selecto does not fetch option rows without an
explicit resolver:

```elixir
{:error, result} =
  Selecto.Domain.Choices.list_options(domain, :customer_id, search: "acme")

result.status
#=> :unknown

resolver = fn request ->
  options =
    fetch_options(request)
    |> Enum.map(&%{value: &1.id, label: &1.name})

  Selecto.Domain.Choices.options_resolved(options)
end

{:ok, result} =
  Selecto.Domain.Choices.list_options(domain, :customer_id,
    search: "acme",
    resolver: resolver
  )
```

The option-list API is a projection contract for future Components, API,
GraphQL, AI, operations, and Updato integrations. It does not change
`Selecto.configure/3` behavior.

## Validation And Inspection Workflow

Domain tooling SHOULD use the following sequence:

```elixir
with {:ok, normalized, diagnostics} <- Selecto.Domain.validate(domain),
     :ok <- Selecto.DomainValidator.validate_domain(domain) do
  query_contract = Selecto.Domain.project(normalized, :query_contract)
  {:ok, inspection, _diagnostics} = Selecto.Domain.describe(normalized)
  {:ok, normalized, query_contract, inspection, diagnostics}
end
```

The public boundaries are:

| API | Input | Result and purpose |
| --- | --- | --- |
| `Selecto.Domain.normalize/1` | authored map | Envelope plus warnings; expands shorthand but does not run contract errors. |
| `Selecto.Domain.validate/1` | authored map | Normalizes and runs the schema-v1 contract. |
| `Selecto.DomainValidator.validate_domain/1` | authored runtime map | Runtime-oriented structural and join validation. |
| `Selecto.DomainValidator.validate_domain(domain, normalize: true, projection: p)` | authored map | Validates the normalized contract and then the selected `:query`, `:write`, `:ui`, or `:api` projection through the authored validator. |
| `Selecto.Domain.project/2` | normalized envelope | Produces a named read-only consumer view. |
| `Selecto.Domain.query_contract/1` | authored or normalized | Produces the constrained query-discovery projection. |
| `Selecto.Domain.describe/1` | authored or normalized | Produces deterministic counts, registries, security-review entries, and sanitized hook metadata. |
| `Selecto.Domain.Sections.sections/0` | none | Returns the finite recognized top-level vocabulary, grouped by diagnostic category, for documentation and certification coverage checks. |
| `Selecto.Domain.WriteContract.compile/1` | authored, normalized, or configured Selecto | Produces the explicit fail-closed write contract or an error. |
| `Selecto.Domain.composition_contract/1` | authored or normalized | Compiles deterministic `selecto.composition_contract.v1` nested relationship metadata. |
| `Selecto.Domain.consumer_projection_release/2` | authored or normalized plus target options | Produces an immutable, fingerprinted composition and canonical-rule consumer release and rejects unsupported target features. |
| `Selecto.Domain.diff_consumer_projection_releases/2` | two consumer releases | Classifies relationship additions, removals, narrowed bounds, policy changes, and rule-plan changes as compatible or breaking. |
| `Selecto.Domain.nested_capability_matrix/0` | none | Returns current runtime/adapter features and their finite evidence boundaries. |
| `Selecto.Domain.ContractVerification.verify/3` | provider and consumer domains | Verifies canonical `domain_dependencies` against provider published surfaces. |
| `Selecto.Domain.ContractVerification.published_surfaces/2` | provider domain | Projects named published query surfaces and validates their references. |
| `Selecto.Domain.ContractVerification.snapshot/2` | provider domain | Produces a deterministic published-surface snapshot. |
| `Selecto.Domain.ContractVerification.diff_snapshots/2` | two snapshots | Classifies additive, review-required, and breaking published-surface changes. |
| `Selecto.CoDomain.definition/2` | source domain and co-domain id | Returns a validated governed-lookup declaration. |
| `Selecto.CoDomain.plan/5` | source domain, configured target, id, text, options | Builds a bounded, host-scoped governed lookup query. |
| `Selecto.CoDomain.lookup/5` | source domain, configured target, id, text, options | Executes the planned query and returns normalized presentation results. |

Compile-time modules may `use Selecto.DomainValidator, domain: domain` for a
static authored domain. Generated artifacts SHOULD also record `schema_version`,
`domain_version`, and a producer-computed `domain_fingerprint` so deployments
can detect drift. Core preserves but does not calculate the fingerprint.

## Elixir Example

```elixir
domain = %{
  schema_version: 1,
  domain_version: "0.5.0",
  domain_fingerprint: "sha256:9f5d...",
  name: "Orders",
  source: %{
    source_table: "orders",
    primary_key: :id,
    fields: [:id, :status, :customer_id],
    columns: %{
      id: %{type: :integer},
      status: %{type: :string},
      customer_id: %{
        type: :integer,
        reference: %{
          choice_source: :customer_choices,
          value_source: "customers.id",
          caption_source: "customers.name"
        }
      }
    },
    associations: %{
      customer: %{
        queryable: :customers,
        field: :customer,
        owner_key: :customer_id,
        related_key: :id
      }
    }
  },
  schemas: %{
    customers: %{
      source_table: "customers",
      primary_key: :id,
      fields: [:id, :name],
      columns: %{
        id: %{type: :integer},
        name: %{type: :string}
      },
      associations: %{}
    }
  },
  joins: %{
    customer: %{}
  },
  filters: %{
    "customer_name" => %{field: "customer.name"}
  },
  query_library: %{
    segments: %{
      active_orders: %{filters: [{:status, "active"}]}
    },
    projections: %{
      order_summary: %{fields: [:id, :status, :customer_id]}
    },
    orderings: %{
      orders_by_id: %{order_by: [{:id, :asc}]}
    },
    views: %{
      active_order_summaries: %{
        segments: [:active_orders],
        projection: :order_summary,
        ordering: :orders_by_id
      }
    }
  },
  components: %{query_params: false},
  source_relationships: %{
    customer: %{
      target_domain: :customers,
      source_field: :customer_id,
      target_field: :id,
      source_path: "customers",
      virtual_join: [
        %{working_field: :customer_id, source_field: "customers.id", required: true}
      ],
      filters: [{:eq, "customers.active", true}]
    }
  },
  choice_sources: %{
    customer_choices: %{
      domain: :customers,
      value_field: :id,
      label_field: :name,
      source_path: "customers",
      value_source: "customers.id",
      caption_source: "customers.name",
      filters: [{:eq, "customers.active", true}],
      order_by: ["customers.name"],
      presentation: %{
        control: :autocomplete,
        mode: :searchable,
        cardinality: :one
      },
      source_relationship: :customer,
      capability: "customer.choose"
    }
  },
  capabilities: %{
    "order.view" => %{operations: [:select, :detail]},
    "order.approve" => %{operations: [:action], action: :complete_order},
    "customer.choose" => %{operations: [:choice_source]}
  },
  writes: %{
    operations: %{
      update: %{enabled: true, require_filter: true, fields: [:status]}
    },
    fields: %{
      status: %{updatable: true}
    },
    transitions: %{
      status: %{
        "pending" => ["ready", "cancelled"],
        "ready" => ["complete", "cancelled"],
        "complete" => []
      }
    }
  },
  actions: %{
    complete_order: %{
      target: :order,
      scope: :row,
      capability: "order.approve",
      transition: %{field: :status, from: "ready", to: "complete"},
      execution: %{kind: :updato, operation: :update, set: %{status: "complete"}}
    }
  }
}

{:ok, normalized, diagnostics} = Selecto.Domain.validate(domain)
:ok = Selecto.DomainValidator.validate_domain(domain)
{:ok, write_contract} = Selecto.Domain.WriteContract.compile(normalized)
```

## JSON Equivalent

This JSON example is the string-keyed interchange equivalent. As described in
the key rules, hosts MUST translate only the finite documented vocabulary before
passing JSON-derived maps to the current query runtime:

```json
{
  "schema_version": 1,
  "domain_version": "0.5.0",
  "domain_fingerprint": "sha256:9f5d...",
  "name": "Orders",
  "source": {
    "source_table": "orders",
    "primary_key": "id",
    "fields": ["id", "status", "customer_id"],
    "columns": {
      "id": {"type": "integer"},
      "status": {"type": "string"},
      "customer_id": {
        "type": "integer",
        "reference": {
          "choice_source": "customer_choices",
          "value_source": "customers.id",
          "caption_source": "customers.name"
        }
      }
    },
    "associations": {
      "customer": {
        "queryable": "customers",
        "field": "customer",
        "owner_key": "customer_id",
        "related_key": "id"
      }
    }
  },
  "schemas": {
    "customers": {
      "source_table": "customers",
      "primary_key": "id",
      "fields": ["id", "name"],
      "columns": {
        "id": {"type": "integer"},
        "name": {"type": "string"}
      },
      "associations": {}
    }
  },
  "joins": {
    "customer": {}
  },
  "filters": {
    "customer_name": {"field": "customer.name"}
  },
  "query_library": {
    "segments": {
      "active_orders": {"filters": [["eq", "status", "active"]]}
    },
    "projections": {
      "order_summary": {"fields": ["id", "status", "customer_id"]}
    },
    "orderings": {
      "orders_by_id": {"order_by": ["id"]}
    },
    "views": {
      "active_order_summaries": {
        "segments": ["active_orders"],
        "projection": "order_summary",
        "ordering": "orders_by_id"
      }
    }
  },
  "components": {"query_params": false},
  "source_relationships": {
    "customer": {
      "target_domain": "customers",
      "source_field": "customer_id",
      "target_field": "id",
      "source_path": "customers",
      "virtual_join": [
        {"working_field": "customer_id", "source_field": "customers.id", "required": true}
      ],
      "filters": [["eq", "customers.active", true]]
    }
  },
  "choice_sources": {
    "customer_choices": {
      "domain": "customers",
      "value_field": "id",
      "label_field": "name",
      "source_path": "customers",
      "value_source": "customers.id",
      "caption_source": "customers.name",
      "filters": [["eq", "customers.active", true]],
      "order_by": ["customers.name"],
      "presentation": {
        "control": "autocomplete",
        "mode": "searchable",
        "cardinality": "one"
      },
      "source_relationship": "customer",
      "capability": "customer.choose"
    }
  },
  "capabilities": {
    "order.view": {"operations": ["select", "detail"]},
    "order.approve": {"operations": ["action"], "action": "complete_order"},
    "customer.choose": {"operations": ["choice_source"]}
  },
  "writes": {
    "operations": {
      "update": {"enabled": true, "require_filter": true, "fields": ["status"]}
    },
    "fields": {
      "status": {"updatable": true}
    },
    "transitions": {
      "status": {
        "pending": ["ready", "cancelled"],
        "ready": ["complete", "cancelled"],
        "complete": []
      }
    }
  },
  "actions": {
    "complete_order": {
      "target": "order",
      "scope": "row",
      "capability": "order.approve",
      "transition": {"field": "status", "from": "ready", "to": "complete"},
      "execution": {
        "kind": "updato",
        "operation": "update",
        "set": {"status": "complete"}
      }
    }
  }
}
```

## Diagnostics Example

```elixir
{:ok, _normalized, diagnostics} = Selecto.Domain.normalize(%{
  source: %{
    source_table: "orders",
    primary_key: :id,
    fields: [:id],
    columns: %{id: %{type: :integer}}
  },
  schemas: %{},
  joins: %{},
  custom_columns: %{},
  writes: %{},
  old_write_flag: true
})

diagnostics.schema_version_inferred
#=> true

Enum.map(diagnostics.warnings, & &1.code)
#=> [:schema_version_inferred, :projection_sections, :proposed_sections, :unknown_sections]

diagnostics.unknown_sections
#=> [:old_write_flag]
```

Use `Selecto.Domain.validate/1` when callers want contract errors in addition to
normalization diagnostics.

## Domain vocabulary

Optional `synonyms` on the domain, columns (root or related), and root source
associations are lists of 1-20 strings in authored order. Each string contains
1-100 Unicode code points, no U+0000-U+001F or U+007F, no leading/trailing
U+0020 and no repeated U+0020. Matching folds only ASCII A-Z. Other Unicode
characters and spacing are preserved without normalization.

Column and root association synonyms MUST be unique across the whole domain,
including internal, hidden and redacted columns, and MUST NOT collide with root field
names, root association names or one-hop field paths. Domain synonyms use a
separate namespace and MUST NOT collide with the domain name. Associations
inside related relations MUST NOT declare synonyms.

`Selecto.Domain.field_synonyms/2`, `association_synonyms/2`, and `synonyms/1`
read authored vocabulary without redaction. `resolve_term/2` returns all public
field paths and root associations matching a term or synonym, sorted by kind
(association before field), then name/path. A related column synonym may name
multiple one-hop paths. Internal, hidden and redacted fields never resolve by
name or synonym. Hidden flags use `Selecto.Domain.flag?/1`; false, null, zero,
the empty string and `"0"` withhold nothing. Related
bare field names and domain synonyms do not participate. Synonyms are retained
in contract exports and count toward schema 2's computed fingerprint.
