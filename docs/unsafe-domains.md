# Domains that no longer load

From 0.6.0 a domain that could show the rows of one tenant to another does not load. The same holds
for a domain that says something unclear about tenants, writes or limits. This page is the same for
Selecto in Go, Elixir, TypeScript and Perl: the same documents are refused, with the same codes.

There is no option that turns this off. It holds for every way to load a domain, for domains nested in
write relationships, and for associations that no `joins` entry uses.

A table is a tenant's table if it declares `tenant_field`. A table without one is shared by all
tenants, or it is a child whose rows belong to a tenant's row. A joined table can say that it is shared:
[`"tenant_field": false`](#a-table-that-does-not-say-whose-rows-it-holds). Joins go from a tenant's table to shared
tables, never from a shared table to a tenant's.

## Find them before you update

Run the domain check of the new version on your domains. It opens no database, names every place in the
document (`path` and `pointer`), and says what to change.

| Language | Check |
| --- | --- |
| Go | `domain.Check(data, nil)`, or `selecto domain check orders.json` |
| Elixir | `Selecto.Domain.check(File.read!("orders.json"))` |
| TypeScript | `checkDomain(document)` |
| Perl | `selecto-domain check --tenant-paths orders.json` |

The check reads the document only. If a table has a tenant column that the domain does not name, the
table counts as shared. The warning `possible_tenant_field` names the likely ones, and
`tenant_undeclared` the other tables that do not say whose rows they hold. In a domain without any
`tenant_field` there is no tenant to protect: the check says in a note that it checked no tenant paths,
so there `valid` says nothing about tenants.

## All codes

The rules marked with * hold in a domain without any tenant too.

| What stops loading | Code | Cure |
| --- | --- | --- |
| A shared table leads to a tenant's table, directly, further along a path or through a join table | `shared_to_tenant` | [Start from the tenant's table](#a-shared-table-leads-to-a-tenants-table), or say that [the rows belong to their parent](#rows-that-belong-to-a-tenants-row) |
| A join table (`through`) between two tenants' tables has no tenant column | `shared_to_tenant` | Declare its `tenant_field` |
| No schema describes a join table | `foreign_key_tenant_scope_undeclared` | [Add a schema for it](#a-join-table-that-nothing-describes) |
| An association leads to a table that does not list its tenant column | `foreign_key_tenant_scope_undeclared` | List the column in `fields` and `columns` of the table |
| Another table does not list its tenant column | `invalid_tenant_field` | The same |
| `tenant_field` names no column: an empty text, a number, a list; or it is `false` where that is not true, or on `source` * | `invalid_tenant_field` | [Write the name, or remove the key](#a-tenant_field-that-names-no-column) |
| Two definitions of one table differ in the tenant column, as in a self join | `invalid_tenant_field` | [Declare the same one in both](#two-definitions-of-one-table) |
| Only a foreign key or the write settings name the tenant column | `invalid_tenant_field` | [Declare it on the table](#a-tenant-column-that-the-table-does-not-declare) |
| `writes.scope` and `writes.scopes` together, or in version 2 `tenant` and a tenant in `writes.scopes` * | `conflicting_write_scope` | Remove `writes.scopes` |
| A write relationship does not say whose rows it writes | `invalid_relationship_ownership` | [Say `ownership`](#a-write-relationship-without-ownership) |
| A word of `ownership` that Selecto does not know * | `invalid_relationship_ownership` | The same |
| Ownership that cannot hold: a shared table owns rows, a table is owned on one path and shared on another, `join_only` on a table that is no join table | `invalid_relationship_ownership` | [Correct the ownership](#ownership-that-cannot-hold) |
| Owned rows without `tenant_field`, joined by a text key, and the association does not say how its two columns compare | `owner_key_compare_undeclared` | [Say `"key_compare": "same"`, or declare `tenant_field`](#owned-rows-joined-by-a-text-key) |
| The same rows, and the two key columns are not of one kind, such as a text and a number | `owner_key_types_differ` | [Give both the same type, or declare `tenant_field`](#owned-rows-joined-by-a-text-key) |
| Another value of `key_compare` than `"same"`, or the key on an association that owns no rows or has a join table * | `invalid_domain` | Write `"same"` on the association that says `owned`, or remove the key |
| A key of the write settings or of a join table that Selecto does not know * | `unknown_domain_key` | [Correct or remove it](#keys-that-nothing-reads) |
| `hidden_fields`, and `where` inside `references` * | `unknown_domain_key` | Write `redact_fields`; remove `where` |
| `expected_cardinality` or `bulk` in an odd form * | `invalid_expected_cardinality` | [Write a clear count](#odd-counts) |
| `min_items`, `max_items`, `max_rows` or `max_mutations` that is no whole number, `null` included * | `invalid_relationship_bounds` | [Write a number, or remove the key](#row-limits-that-cannot-be-read) |

Correct one place and check again: a cured place can show the next one. Often one missing
`tenant_field` is the reason for several errors.

## Examples

Each example changes this domain. It starts on the orders of a tenant. Products are shared.

```json
{
  "schema_version": 1, "name": "Shop", "joins": {},
  "source": {
    "source_table": "orders", "primary_key": "id", "tenant_field": "tenant_id",
    "fields": ["id", "tenant_id", "parent_id", "product_id"],
    "columns": {"id": {"type": "integer"}, "tenant_id": {"type": "integer"}, "parent_id": {"type": "integer"}, "product_id": {"type": "integer"}},
    "associations": {"product": {"queryable": "product", "owner_key": "product_id", "related_key": "id"}}
  },
  "schemas": {
    "product": {
      "source_table": "products", "primary_key": "id", "tenant_field": false,
      "fields": ["id"], "columns": {"id": {"type": "integer"}}
    },
    "line": {
      "source_table": "order_lines", "primary_key": "id", "fields": ["id", "order_id", "item_id"],
      "columns": {"id": {"type": "integer"}, "order_id": {"type": "integer"}, "item_id": {"type": "integer"}},
      "associations": {"item": {"queryable": "item", "owner_key": "item_id", "related_key": "id"}}
    },
    "item": {
      "source_table": "items", "primary_key": "id", "tenant_field": "tenant_id", "fields": ["id", "tenant_id"],
      "columns": {"id": {"type": "integer"}, "tenant_id": {"type": "integer"}}
    }
  }
}
```

### A shared table leads to a tenant's table

This shows the items of every tenant that has the product. Read it the other way round: start the
domain on the tenant's table. A list of all products is a domain of its own, which joins shared tables
only. If the first table has a tenant column that the domain does not name, declare it instead.

```json before shared_to_tenant
{"schemas": {"product": {"associations": {"items": {"queryable": "item", "owner_key": "id", "related_key": "id", "cardinality": "many"}}}}}
```

Remove the association `items` of `product`.

In Elixir, a CTE, lateral or subquery of `query_members` that is a function is judged when it is
read, as the domain cannot tell before what it reads: from a shared first table to a tenant's,
the read is refused with `missing_tenant_scope`.

### Rows that belong to a tenant's row

Order lines without a tenant column look shared, and they lead to the items of a tenant. Say that they
belong to their order:

```json before shared_to_tenant
{"source": {"associations": {"lines": {"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many"}}}}
```

```json after
{"source": {"associations": {"lines": {"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many", "ownership": "owned"}}}}
```

`owned` says that every row has one parent, and that the parent's tenant is its tenant. Say it only
where that is true. A domain cannot start on such lines and go on to a tenant's table: start on the
orders.

### Owned rows joined by a text key

Owned rows without a tenant column have the tenant of the row that their key names. That fails if one
column takes `a` for `A` and the other does not: a line of order `A` is then also a line of order `a`,
which may be another tenant's. Selecto cannot see this in the document, so the domain says it. It asks
only for a key that is a text, or whose type the domain does not declare. Numbers, dates and uuids need
nothing, and neither do rows with a `tenant_field` of their own.

```json before owner_key_compare_undeclared
{"source": {"columns": {"id": {"type": "string"}}, "associations": {"lines": {"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many", "ownership": "owned"}}},
 "schemas": {"line": {"columns": {"order_id": {"type": "string"}}}}}
```

If both columns compare text in the same way in the database, with the same collation, say so:

```json after
{"source": {"columns": {"id": {"type": "string"}}, "associations": {"lines": {"queryable": "line", "owner_key": "id", "related_key": "order_id", "cardinality": "many", "ownership": "owned", "key_compare": "same"}}},
 "schemas": {"line": {"columns": {"order_id": {"type": "string"}}}}}
```

If they do not, or if you are not sure, declare the `tenant_field` of the rows. Where the key is no text,
declare the types of both columns. Every association to owned rows says it for itself. A key of two
columns needs the word once. Selecto believes the word and does not ask the database.

A write relationship with `"ownership": "owned"` and no association names the rows by its `parent_key` and
`child_key` alone, so the same holds there. Declare the `tenant_field` of the rows, or add an association
with the name of the relationship and write `key_compare` on it.

The two columns must be of one kind: two integers of any size, two texts, or the same declared type. Others,
such as a text and a number, a decimal and an integer or a datetime and a date, are refused with
`owner_key_types_differ`, with the word too, since the database can round or convert one of them: correct the type that is wrong, or declare the `tenant_field`.

### A join table that nothing describes

```json before foreign_key_tenant_scope_undeclared
{"source": {"associations": {"products": {"queryable": "product", "owner_key": "id", "related_key": "id", "cardinality": "many",
  "through": {"table": "order_products", "owner_key": "order_id", "related_key": "product_id"}}}}}
```

Keep the association and add a schema for the table, with its `tenant_field` if it has one:

```json after
{"source": {"associations": {"products": {"queryable": "product", "owner_key": "id", "related_key": "id", "cardinality": "many",
  "through": {"table": "order_products", "owner_key": "order_id", "related_key": "product_id"}}}},
 "schemas": {"order_product": {
  "source_table": "order_products", "primary_key": "id", "tenant_field": "tenant_id",
  "fields": ["id", "tenant_id", "order_id", "product_id"],
  "columns": {"id": {"type": "integer"}, "tenant_id": {"type": "integer"}, "order_id": {"type": "integer"}, "product_id": {"type": "integer"}}}}}
```

### Two definitions of one table

All definitions of a table name the same tenant column, those in nested domains too. Names that differ
only by case are one table. A self join is the usual case:

```json before invalid_tenant_field
{"source": {"associations": {"parent": {"queryable": "parent", "owner_key": "parent_id", "related_key": "id"}}},
 "schemas": {"parent": {
  "source_table": "orders", "primary_key": "id",
  "fields": ["id", "tenant_id"], "columns": {"id": {"type": "integer"}, "tenant_id": {"type": "integer"}}}}}
```

```json after
{"source": {"associations": {"parent": {"queryable": "parent", "owner_key": "parent_id", "related_key": "id"}}},
 "schemas": {"parent": {
  "source_table": "orders", "primary_key": "id", "tenant_field": "tenant_id",
  "fields": ["id", "tenant_id"], "columns": {"id": {"type": "integer"}, "tenant_id": {"type": "integer"}}}}}
```

### A tenant column that the table does not declare

A tenant column in the write settings limits writes only: reads would show the rows of every tenant.
The table declares it.

A `source` without a `tenant_field`, and:

```json before invalid_tenant_field
{"writes": {"scope": {"tenant": {"field": "tenant_id"}}}}
```

```json after
{"source": {"tenant_field": "tenant_id"}, "writes": {"scope": {"tenant": {"field": "tenant_id"}}}}
```

The same holds for the `tenant_field` in the
`references` of a foreign key: the referenced table declares it, in a schema of its own if it has none.
`"tenant_field": false` in `references` still says that the referenced table is shared.

### A tenant_field that names no column

```json before invalid_tenant_field
{"schemas": {"product": {"tenant_field": ""}}}
```

```json after
{"schemas": {"product": {"tenant_field": false}}}
```

Write the name of the column, or `false` if all tenants share the table. `false` is refused where another
definition of the table has a tenant column, or where its rows belong to a tenant's row. It is refused on
`source` too: leave the key out there.

### A table that does not say whose rows it holds

This is the warning `tenant_undeclared`. The domain loads, and the table counts as shared by all
tenants, which shows the rows of every tenant if that is wrong. The check lists each table that a
tenant's rows lead to, once. Write one of these:

- `"tenant_field": "tenant_id"` on the table, if it has a tenant column.
- `"tenant_field": false` on the table, if all tenants share it. Queries stay as they are.
  A write that refers to it needs no `"tenant_field": false` in `references` too.
- `"ownership": "owned"` on the association, if each row belongs to its parent.

### A write relationship without ownership

`owned` (or `composition`) is for rows that belong to the parent, `join_only` for the rows of a join
table, and `shared_reference` for rows that others use too, which the relationship does not write. An
association to the same table that says `owned` is enough.

```json before invalid_relationship_ownership
{"writes": {"relationships": {"lines": {"parent_key": "id", "child_key": "order_id"}}}}
```

```json after
{"writes": {"relationships": {"lines": {"parent_key": "id", "child_key": "order_id", "ownership": "owned"}}}}
```

### Ownership that cannot hold

- A shared table owns nothing in a domain with a tenant. Declare its `tenant_field`, or remove `owned`.
- If one path says that a table is owned, every association to it says so, or none does.
- `join_only` inserts and deletes rows of its own table. On a shared table, or by the primary key of the
  child, that would be the shared row itself. Describe the join table as the child.

### Keys that nothing reads

A misspelt limit limits nothing. So a key of `writes` that no Selecto reads is refused, also where the
load is not strict. A key of your own begins with `x-`. A key that only Selecto for another language
reads still loads, and the check warns about it.

```json before unknown_domain_key
{"writes": {"operations": {"update": {"enabled": true, "filter_required": true}}}}
```

```json after
{"writes": {"operations": {"update": {"enabled": true, "require_filter": true}}}}
```

`hidden_fields` hid nothing. Write `redact_fields`, the list of columns that callers may not read.

### Odd counts

`expected_cardinality` is `"many"`, `["exactly", 1]`, `["at_most", 2]`, `["at_least", 1]` or
`["between", 1, 3]`, with whole numbers up to 999999999. `bulk` is `true` or `false`.

```json before invalid_expected_cardinality
{"writes": {"operations": {"delete": {"enabled": true, "expected_cardinality": null}}}}
```

```json after
{"writes": {"operations": {"delete": {"enabled": true, "expected_cardinality": ["exactly", 1]}}}}
```

### Row limits that cannot be read

`min_items` and `max_items` of a relationship, beside its `write` or in it, are whole numbers from 0 to
999999999, and `min_items` is not above `max_items`. `max_rows` beside `write` and `max_mutations` in
it start at 1. Where there is no limit, leave the key out.

```json before invalid_relationship_bounds
{"writes": {"relationships": {"lines": {"ownership": "owned", "max_rows": null}}}}
```

```json after
{"writes": {"relationships": {"lines": {"ownership": "owned", "max_rows": 100}}}}
```

## What still loads

- Joins from a tenant's table to shared tables, and retargeting from the orders to the shared products.
- A domain that starts on a shared table and reaches shared tables only.
- A domain without any tenant, except for the rules marked with *.
- Keys that begin with `x-` in the write settings.
