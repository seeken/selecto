# The limits of a format 3 domain in the engine

A format 3 document (`"schema_version": 3`) states limits: which rows, columns and values a caller
may read and write. `Selecto.execute/1` and `SelectoUpdato.execute/3` keep each of them, or refuse
the query or the write. They never go on without one.

A refusal has the code `unsupported_feature`, unless the tables below name another. It comes when a
query or a write meets the limit. The domain loads, and what does not touch that table or association
works.

## Reads

| The domain says | The engine |
| --- | --- |
| `rows` with a `tenant` | Refuses a query with `missing_tenant_scope` until the host names the tenant: with `Selecto.with_tenant/2`, or with a required filter that gives the domain's tenant column a value or a list of values. A condition that names none (`:not_null`, `!=`), a filter of the domain itself, `required: false`, `require_tenant: false` and another `tenant_field` do not count. A write takes `Selecto.with_tenant/2` only |
| `where` of an association | Keeps it for this association only. A comparison with `["this", column]` may stand alone or beside `is_null` in an `or`, with up to eight of them |
| `where` with a computed column, `starts_with`, a value of the host (`["context", …]`), or `this` inside `not` | Refuses the association |
| `where` in `through` | Refuses the association |
| `required_filters` with `starts_with` or a value of the host | Refuses the table |
| `rows` with a scope beside `tenant` | Refuses the table |
| A derived table: `query` or `entries` | Refuses it. `values` works |
| `"hidden": true` of an association | Refuses each field behind it, its rows in `related_exists` and collections, and a retarget to it. What the author wrote may use it |
| `comparators` and `aggregate_functions` of a column | Keeps them |
| `where` of a computed count or sum | Keeps it, with that of the association |
| `capability` of a function | Withholds the function from a caller who lacks it |

## Writes

| The domain says | The engine |
| --- | --- |
| `rules`, `normalize`, `required` | Keeps them. NULL in a required column is `missing_required_write_fields` |
| `default` | A new row stores it in a column that has no value, a hidden one too. An upsert leaves the row that it finds as it is |
| `transitions` | Keeps them in an update. Refuses them in an upsert, and with a computed value |
| `value_from` | Sets the value in the writes that `on` names, and refuses one from the caller |
| An association by the primary key, or `refers_to` | The row that is named has to be there and be the tenant's own, or shared. This holds too where the column is the row's own key or a part of it, as in a table of links |
| An association by several columns beside the tenant's | Refuses a write that sets one of them |
| `through` | The same for the columns that name the row in between, and for those of the join table |
| `refers_to` with a `where` | Refuses a write that sets the column |
| Several associations with `this` on one column, such as a note on a customer or on a vendor | Refuses a write that sets the column, with `foreign_key_relation_ambiguous` |
| Rows below: `min_items`, `max_items`, `unique_by`, `where`, `write` | Keeps them |
| `max_changes` | Keeps it, and takes explicit changes only |
| `left_out` | Takes a full list if it is `keep`, or if it is `delete` and the rows of the list have no rows below themselves. Otherwise explicit changes only, and a list without a `mode` adds its rows |
| A full list with an entry that has a key | Takes it for a change of a stored row. A new row comes without its key, or as an explicit `create` |
| Rows below a table without a column that a caller may set | Refuses to write them, with `write_policy_missing` |
| Any association to rows below | Refuses a delete of the row above |
| An action with `update`, `insert` or `delete` | Carries it out for the one row that the caller names, with its `if`, `capability`, `inputs` and `confirmation`, and within the limits of this page |
| `cases` of an action | Refuses the action, in a preview too |
| `targets` of an action | Refuses the action, in a preview too, and for one row as well |
| `collection_patches` of an action | Refuses the action, in a preview too |
| An action that sets a column without `write` | Refuses it, with `invalid_action_operation_intent` |
| An action with `["now"]` or `["null"]` | Refuses it, with `invalid_value` |
| An input of an action that is not sent and has no `default` | Refuses the action, with `missing_action_input_reference`, if the action sets a column from it |
| `may_leave` of an action | Refuses a change after which the row no longer meets the required filters |
| `host` or `events` of an action | Refuses the action, with `missing_action_execution` |

The `where` of an association limits what is read by it, not which row a reference may name. To
limit that as well, write `refers_to` with a `where`.

`Selecto.Domain.V3.Query` and `Selecto.Domain.V3.Write` take the rest of the format. Use them for a domain
that needs what the engine refuses.

They build no derived tables (`query`, `values` or `entries`), nor does `Selecto.Domain.V3.Lookup`.
Nor do they read a join table (`through`). `Query` builds no groups and no aggregates of a field
that has several values for one row, such as `lines.qty` of an order, and no groups with a
`retarget`. It joins by `right` or `full` only from the table that the query starts at, by `right` once,
and over several rows only if the query shows them. What needs one of these is refused with `unsupported_feature`.
