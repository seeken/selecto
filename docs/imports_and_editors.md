# Governed imports and record editors

## Imports

`Selecto.Importer` consumes the canonical `imports` section to inspect bounded
CSV or TSV input, normalize declared mappings, and preview per-row insert,
update, and action intents. Hosts provide request-scoped key resolution and
trusted values. The importer never opens a database connection or executes a
write; every previewed intent still passes through the ordinary governed write
or action layer.

The `imports` section is specified in the
[domain specification](domain_schema_v1.md#governed-imports).

## Record editors

Domains may publish reusable `editors` whose fields must be public root fields
enabled by `writes.fields` for update. A `detail_actions` entry of type
`record_editor` binds an editor to a governed row target. `Selecto.FieldPolicy`
then resolves those profiles into hidden, read-only, editable, or action-backed
states without replacing execution-time authorization.

The `editors` and `detail_actions` sections are specified in the
[domain specification](domain_schema_v1.md#governed-record-editors).
