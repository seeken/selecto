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
| `where` of an association | Keeps it for this association only. A comparison with `["this", column]` may stand alone or beside `is_null` in an `or`, with up to eight of them |
| `where` with `starts_with`, a value of the host (`["context", …]`), or `this` inside `not` | Refuses the association |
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
| An association by the primary key, or `refers_to` | The row that is named has to be there and be the tenant's own, or shared |
| `through` | The same for the columns that name the row in between, and for those of the join table |
| `refers_to` with a `where` | Refuses a write that sets the column |
| Several associations with `this` on one column, such as a note on a customer or on a vendor | Refuses a write that sets the column, with `foreign_key_relation_ambiguous` |
| Rows below: `min_items`, `max_items`, `unique_by`, `where`, `write` | Keeps them |
| `max_changes` | Keeps it, and takes explicit changes only |
| `left_out` | Takes a full list if it is `keep` or `delete`. Otherwise explicit changes only |
| Any association to rows below | Refuses a delete of the row above |
| `actions` | Refuses them, with `missing_action_execution` |

The `where` of an association limits what is read by it, not which row a reference may name. To
limit that as well, write `refers_to` with a `where`.

`Selecto.Domain.V3.Query` and `Selecto.Domain.V3.Write` take the whole format. Use them for a domain
that needs what the engine refuses.
