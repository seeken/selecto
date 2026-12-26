# Tenant scope

Tenant identity comes from trusted host context. This guide covers binding it
on the engine and the cases where the scope needs the host's attention.

## Binding the tenant on the engine

For governed writes, use the bundled `SelectoUpdato` modules (see the
[SelectoUpdato overview](updato/overview.md)) and bind the authenticated tenant
once on the configured engine. The domain declares `source.tenant_field` and
the write/action grants. The example assumes such a domain with a writable
`name` field, an open `connection` and the host's `adapter` module:

```elixir
engine = Selecto.configure!(domain, connection, adapter: adapter) |> Selecto.with_tenant(8)
engine |> Selecto.write() |> SelectoUpdato.insert(%{name: "Test"}) |> SelectoUpdato.execute()
```

Reads, writes, `Selecto.action/2` drafts and `Selecto.transaction/3` callback
engines inherit that binding. No matching tenant assignment or repeated field
name is needed. A different typed identity or contradictory required predicate
refuses. Structured tenant contexts remain available for prefix and advanced
scope configuration; their obligations are retained on later calls.

Shared tables, schemas per tenant and dedicated databases are covered in
[multi-tenant usage patterns](updato/multi_tenant_usage_patterns.md).

## Host scope is compared exactly

A database compares text under the column's collation. Under the default collations of
MySQL and MariaDB `'t1'` also matches `'T1'` and `'t1 '`. So it does in a `citext` column or
under a nondeterministic collation of PostgreSQL, under `NOCASE`, `NOACCENT` or such a
`default_collation` in DuckDB, and under `NOCASE` or `RTRIM` in SQLite. Tenants `t1` and `T1`
are two tenants, so Selecto also compares the bytes of host-scope text, on every one of these
databases, in reads and in writes. Integer, decimal, binary, boolean and temporal columns
already compare exactly.

A tenant id that is written in several ways counts as several tenants: store and bind one
spelling. A `uuid` column of PostgreSQL or DuckDB compares the value, whichever way it is
written, if the domain declares it as `uuid`; declared as another type it is compared as the
text that the database writes. A `char(n)` column of PostgreSQL stores no trailing blanks, so
`t1` and `t1 ` are one tenant there.

On PostgreSQL, counts and joins over very large tenants take about 25 to 65 % longer with a
text tenant. A column declared as an integer or a uuid keeps its SQL and costs nothing more,
so declare the type.

On PostgreSQL and DuckDB a host's filter takes the stricter side. With `status = 'open'` a row `Open` is
left out, whatever the collation. With `!=`, `:not_in` or `:not` around the filter the
collation decides, as before: a row that it finds equal is left out. So name the tenants that a
host may see, not the ones that it may not.

Host scope is the declared tenant columns plus
filters installed through one of:

- domain or query `required_filters`, or `Selecto.Tenant.require_tenant_filter/2,3`
  (compared exactly, but a tenant limit only on a root that declares its
  `tenant_field`; see [below](#a-root-without-a-tenant-field));
- `Selecto.with_tenant/2` (the tenant and a context's `required_filters`);
- `Selecto.Tenant.require_read_boundary/2`, which records every filter the
  query already holds when it accepts the boundary (the API engine handler,
  generated APIs, co-domain lookups and canned pages call it before applying
  request input);
- `Selecto.Tenant.mark_host_scope/1`.

A bare `Selecto.filter/2` on direct engine use still counts as host scope for
permission decisions (a tenant boundary,
retarget scope), but on a column that is not a declared tenant column it
compiles with the server's collated comparison. A host that pins a site or
scopes a tenantless domain with `Selecto.filter/2` and needs exact matching
must use one of the mechanisms above.

A write compares the same way: the ordinary filters of `SelectoUpdato.filter/2`
and of the query given to `SelectoUpdato.enforce_query/2` use the column's
collation, and only host scope is exact. This also decides whether an insert is
inside its query. Where the caller and the host name the same condition, the
host's stays exact.

## Tables without a tenant on the way

A table with a tenant that a path reaches through tables without one is compared with the
tenant of the root row, whether or not the query has a tenant. An order whose line points to
an item of another tenant shows no item, also to host code that lists the orders of all
tenants. This holds for joined fields, filters, `related_exists`, collections, association
aggregates and `retarget`. A root that declares no `tenant_field` has nothing to compare with.

A right or full join also returns the joined rows that no root row leads to. Without a tenant
these are the rows of all tenants, each as a row of its own and never beside the order of
another tenant.

## Ad-hoc joins and tenant scope

An ad-hoc join, `Selecto.join(selecto, id, source: "table", ...)`, carries no
domain metadata, so Selecto applies no tenant scope to its table: under
`Selecto.with_tenant/2` the root is filtered and the joined table is not. The
host must filter the joined table itself, or use a join declared on the domain,
whose tables the tenant scope covers. A `join_subquery` is a nested query, and
keeps its domain's required filters.

## Nested queries and tenant scope

A query built with Selecto and placed inside another is bound to its tenant
separately. When the outer query is limited to a tenant and the nested query's
domain declares a `tenant_field`, the nested query must carry a limit of its own:
on each tenant column that the outer query limits and the nested table also has,
with the same or fewer values. Otherwise it is refused:

```elixir
billed =
  Selecto.configure!(invoices_domain, connection)
  |> Selecto.with_tenant(tenant_id)
  |> Selecto.select(["account_id"])

Selecto.configure!(accounts_domain, connection)
|> Selecto.with_tenant(tenant_id)
|> Selecto.filter(Expr.subquery_in("id", billed))
```

The rule covers `IN`, `NOT IN`, `ANY`, `ALL` and `EXISTS` filters,
`Selecto.with_cte/4`, `with_ctes/3`, both halves of `with_recursive_cte/5`,
`join_subquery/4` and `lateral_join/5`, at every depth.

| Nested query | Answer |
| --- | --- |
| bound to the same tenant, under any column name | accepted |
| not bound to a tenant | refused, `:missing_tenant_scope` |
| bound to another tenant, or to more tenants | refused, `:tenant_scope_mismatch` |
| limited on one tenant column, where the outer query limits two that its table has | refused, `:missing_tenant_scope` |
| limited on a tenant column by conditions that leave neither one id nor plain lists of ids, or under an outer limit like that | refused, `:missing_tenant_scope` |
| reaching a relation with a `tenant_field`, from a source limited on it | accepted; the relation is limited on its `tenant_field` only, also where the outer query limits a second column |
| reading only relations without a `tenant_field` | accepted as shared tables, except for the next row |
| on a table, or reaching a relation, that declares no tenant but has a field called like a tenant column of the outer query | refused, `:missing_tenant_scope`, unless the field is its primary key |
| on a table that its domain declares with a `tenant_field` under `schemas` only | refused, `:missing_tenant_scope` |
| unbounded public read that reaches a declared tenant relation | refused, `:missing_tenant_scope` |

It is checked when the nested query is added and again when the SQL is built, so
the order of `with_tenant/2` and the nesting does not matter. The refusal raises
`Selecto.Builder.ScopeRefusal`; `Selecto.execute/2` answers it as a
`%Selecto.Error{type: :validation_error}`. A query is limited to a tenant by
`with_tenant/2`, or by any filter on its tenant column: required, recorded as host
scope, or ordinary. Declare `tenant_field` on the root and every joined tenant table.

### The whole statement

A limit also reaches the other queries of a statement, not only what is nested in
the limited one. Once the host has limited any nested query to a tenant, every
other query that is nested in the statement is held to the table above: beside it,
around it or inside another one, at every depth and in every operand of a set
operation.

```elixir
one = Selecto.with_tenant(invoices, 1) |> Selecto.select(["account_id"])
all = Selecto.select(invoices, ["account_id"])

# Refused, `:missing_tenant_scope`: `all` reads the invoices of every tenant.
accounts
|> Selecto.with_tenant(1)
|> Selecto.filter(Expr.subquery_in("id", one))
|> Selecto.filter(Expr.subquery_in("id", all))
```

| Beside a nested query that the host limited | Answer |
| --- | --- |
| the table of the outer query, without a tenant | read as it is: a query without a tenant may nest a limited one |
| a tenant relation that this outer query joins or reads through an association | refused, `:missing_tenant_scope`, unless the query is limited itself |
| the table of a set operand, where another operand nests the limited query | refused, `:missing_tenant_scope` |
| a query member that the domain declares, under an outer query without a tenant | refused, `:missing_tenant_scope` |

Here only the host's limits count, those of `with_tenant/2`, a required filter, that
of a domain too, and a host scope. An ordinary filter of one query says nothing about
the others beside it. This is checked when the SQL is built. Selecto never gives one
query the tenant of another: bind each, or bind the outer query and each of them.

With a schema prefix the whole statement reads that schema, so a nested query
needs no binding of its own.
Tenant ids are compared as values of the nested query's tenant column: `1` and
`"1"` are one tenant for an integer column, `1` and `"1.0"` for a decimal one.

All conditions on one tenant column are read together. The limit is the ids that
each id and each `{:in, ids}` admits, also inside `:and`. If that is a single id, it
is the limit whatever other conditions name the column, for those can only remove
rows of that tenant. Otherwise another condition, such as `{"tenant_id", {:gt, 0}}`,
`{:not, {"tenant_id", 2}}`, an `:or` or a `nil` among the ids, makes the limit one
that cannot be compared, and nesting or combining the query is refused, even with a
query under the very same condition. So it is when no id is left. Each of two tenant
columns is judged on its own. Name the tenants with `{:in, ids}`. Text in a
`raw_sql_filter` is not read for tenant columns.

A table may have two tenant columns, its `tenant_field` and a different
`writes.scope.tenant.field`. Columns of two domains are matched by that role, not
by name or value: the `tenant_field` of one with the `tenant_field` of the other.
On the same table a column is matched with itself. Where one name is the
`tenant_field` of one domain and the write scope of another, the query is
refused; declare the column alike in both. That goes for two domains that declare
the same two columns the other way around as well. Limit the second column of the
nested query with `Selecto.Tenant.require_tenant_filter(query, "parent_id", value)`. If the nested
table declares none of the columns the outer query limits, it is refused.

### A column with the same name

Selecto never limits a table on a column because of its name. Shipments with
`tenant_field: :owner_id` may have a `company_id` too, that of the carrier. Nested
in a query on customers limited on their `company_id`, they are limited on
`owner_id` alone, and the customers' tenant is compared with that.

A table that declares no tenant, but has a field called like the tenant column of
the outer query, may hold tenants or anything else. Selecto cannot tell, so it does
not limit it, nor read it without a limit: the query is refused. That goes for the
nested query's own table, also when its domain declares no tenant anywhere, and for
every relation it reaches, by a join, `related_exists`, a related collection, an
association aggregate, a retarget or a query member. Declare the `tenant_field` of
the table. If the field means something else, declare the column that is the tenant.
For a shared table that has no tenant at all, use a domain that does not list the
field.

This is not asked of

- a field that is the whole primary key of its table, as long as the outer query
  reads another table. Organisations with `tenant_field: :id` can hold a query on
  countries, or on orders, that have an `id` of their own. So declare the tenant of
  a table whose primary key is a tenant's id; Selecto does not ask for it;
- a name that the outer query is limited on but its domain does not declare;
- the relations and query members that the outer query's own domain declares. They
  are read as they are without a nested query, and so are the relations of a set
  operand that has a tenant.

### Relations and the second column

**A relation is limited by its `tenant_field` only**, as in a plain join. That holds
for every relation a query reaches through an association its domain declares: by a
join, `related_exists`, a related collection, an association aggregate or a
retarget. Selecto does not look at the relation's other columns, whatever their
names. Where the outer query is limited on `tenant_id` and `parent_id`, a nested
query that joins a relation with both reads the tenant's rows of every parent in it.
Filter the relation yourself where that matters, or nest a query on the relation
whose domain declares both, which is held to both. A relation whose `tenant_field`
is the write scope column of the nested query's domain is refused.

Reads go by `tenant_field` alone. A write setting that names a tenant column therefore
has to agree with the definition of the table: `source.tenant_field` for the root, and
the `tenant_field` of its schema for a related table. These name one, at any depth and
also in `write` on an association:

- `writes.scope.tenant`;
- `tenant_field` of a relationship in `writes.relationships`;
- `source.tenant_field` and `writes.scope.tenant` of the child's own `domain` there.

Every definition of that table, in the domain and in those nested in it, has to
declare the same column and list it. A table counts as one whether its name has the
database schema or not. A source, of the root or of a child's own `domain`, may name a
second column in its own `writes.scope.tenant` beside its `tenant_field`, if it lists that
column; the other definitions of the table declare the `tenant_field`. Otherwise the domain is refused when it is loaded, also under `validate: false`, with
`invalid_tenant_field` and a message that says what to add, such as `add
"tenant_field": "tenant_id" to schema "line"`. So is a relationship that names a tenant
column for a table that nothing describes: no association of its name, and no `domain`.

Host code without a tenant is not refused, and its rows are those of all tenants. Each row has
the related rows of its own tenant: a declared tenant column of a relation or of a join table is
compared with that of the row that leads to it. Bind the tenant on every engine of a tenant's
domain, or declare `tenant_required: true`.

A retargeted query keeps the limit on its original root. Start on a tenant
table and bind the tenant before retargeting. For example, read invoices
and join shared regions through `region_id`. Never start at regions and
join invoices, even in a nested query or through a join table.

### Join tables

Two tenants may both have an order 1. An order ID alone cannot tell you
which tenant owns a row in a join table (`through` or `join_through`).

Declare the join table in `schemas`. Set `tenant_field` if its rows belong to
tenants. Omit it only if all tenants share the rows. In your domain,
keep every path from a shared table on shared tables.

To omit the schema, set all three scope keys on the association.
Use the starting table's `tenant_field` for `source_scope_key`, the join
table's tenant column for `through_scope_key` and the target's for
`target_scope_key`. Both columns must match the starting row's tenant.

Without either declaration, a tenant query, a query nested in it and a
public read (`require_read_boundary/2`) fail with `:missing_tenant_scope`.
This applies to joins, related filters, collections, aggregates and
retargets at any depth.

### A domain of shared tables only

`with_tenant/2` takes a tenant there too, so a host can treat every engine alike. A read gets
no condition, since there is nothing to limit, and every tenant sees the same rows. The domain
has to show that its tables are shared. The tenant is refused with `:missing_tenant_scope`
(`with_tenant(engine, id)` raises an `ArgumentError`) where the domain, one nested in its
writes, or the one that the query was retargeted from

- names a table that it does not describe: a join table, the table of a join with
  `non_assoc: true`, or the schema of an association. Add a schema for each of them, with
  its `tenant_field` if it belongs to a tenant;
- declares a `tenant_field`, a tenant for its writes, a scope key on an association, or
  `tenant_required`;
- has a table with a field called `tenant_id` or like the tenant field of the context, in
  small or capital letters.

What the host adds to such a query is held to the same. It may join a table by name only if the
domain describes it, and may not add a CTE written as SQL or a lateral join on a function. A
nested query needs its tenant for a tenant's table, and its domain must describe every
table that it names. A `raw_sql_filter`, a computed column or a function in an expression is
the host's or the domain's own SQL, and is not looked into.

A write with a tenant still needs `writes.scope.shared` on the domain.

### A root without a tenant field

Declare `source.tenant_field` on every domain whose root holds a tenant column.
The query then binds each tenant relation it reaches by itself.

Without it, Selecto cannot tell which column is the tenant. A query on such a root that
the host limits therefore reads shared relations only. The host limits it with `Selecto.Tenant.require_tenant_filter/2,3`,
with the `required_filters` of `with_tenant/2`, with `host_filter/2`, or with any
filter the query holds when `require_read_boundary/2` or `mark_host_scope/1`
accepts it, as an API engine does before it applies a request. The query is refused with `:missing_tenant_scope` when it

- reaches a relation that declares a `tenant_field`, by a join,
  `related_exists`, a related collection, an association aggregate, a bridge
  table or a retarget;
- holds a nested query on a tenant relation, even when both name the same id;
- is nested in a query limited to a tenant, unless its own filter limits the field
  of that column's name to the same ids;
- is combined in a set operation with anything but a query under the same
  filters (`Selecto.PolicyViolation`, `:mixed_tenant_scopes`).

The same holds after a retarget to a relation without a `tenant_field`, whether
the filter was added before or after it.

An ordinary filter on a shared root's own columns supplies no tenant limit. To read tenant rows, start
on their table and bind the tenant. Refuse the request if a tenant limit
cannot be determined.

A bridge table that the domain declares with a `tenant_field` is bound like any
other tenant relation. A `through` names the table without a database schema, and the
relation may name one. Use a schema or [all three scope keys](#join-tables) to identify the tenant.

### Public reads of a shared table

A shared products domain can read shared rows without a tenant.
For a tenant's orders and their product names, start at orders.
Declare `source.tenant_field` on orders and join shared products by
`product_id`. Bind the authenticated tenant before taking the public query.

```elixir
engine = Selecto.with_tenant(orders, 7)
{:ok, query} = Selecto.Tenant.require_read_boundary(engine)
{:ok, result} = query |> Selecto.select(["id", "product.name"]) |> Selecto.execute()
```

### Two tenant columns in a query of its own

A join or `related_exists` from a domain with two tenant columns pairs the one
that the relation declares as its `tenant_field`. Where the relation has the other
column too, and the host limits the query on it, that is paired as well: a query
limited to a tenant and a site shows joined rows of that site only. This holds for
a join table too, and for a relation that declares the second column and has the
first. A column that the host does not limit stays free: limited to the tenant
alone, the query reads the tenant's rows of every site. A relation without the
other column is held to the one that it declares, and one without a `tenant_field` is
shared by all tenants. The host's limits are the
engine's tenant and required filters; a filter added with `Selecto.filter/2` on the
second column limits the query's own rows only.

### The tenants a user may see

A filter such as `tenant_id IN (subquery)` does not say which tenants it admits.
A nested query on a tenant relation, that subquery included, is therefore
refused. Use a list of authorized tenant ids. Refuse the request if the
host cannot establish the list.

```elixir
Selecto.filter(accounts, {"tenant_id", {:in, tenant_ids}})
```

### A named query beside a tenant's row

A named query that the domain declares as data under `query_members` (a CTE or a lateral) can read a
tenant's table. Its rows are then shown only beside rows of the same tenant. Where the host limits
the query to one tenant, both are limited to it, and the declaration needs nothing more. Where the
host lists several tenants, the join of the named query has to compare the tenants. Otherwise the query
is refused with `:missing_tenant_scope` before any SQL is sent: `Selecto.execute/2` returns the
refusal, and `Selecto.to_sql/2` raises it.

Here `orders` and `payments` both declare `tenant_field`, and two tenants can use the same order
number. This named query compares only the number:

```elixir
query_members: %{
  ctes: %{
    paid: %{
      source: :payments,
      query: %{select: ["order_id", "amount"]},
      join: %{owner_key: :id, related_key: :order_id, type: :left}
    }
  }
}
```

```elixir
Selecto.configure!(orders_domain, connection, adapter: adapter)
|> Selecto.with_tenant(%{required_filters: [{"tenant_id", {:in, [7, 8]}}]})
|> Selecto.with_cte("paid")
|> Selecto.select(["id", "paid.amount"])
|> Selecto.execute()
# {:error, %Selecto.Error{code: :missing_tenant_scope}}
```

The right form selects the tenant column and compares it in `on`, beside the order number:

```elixir
query_members: %{
  ctes: %{
    paid: %{
      source: :payments,
      query: %{select: ["order_id", "tenant_id", "amount"]},
      join: %{
        owner_key: :id,
        related_key: :order_id,
        on: [
          %{left: "id", right: "order_id"},
          %{left: "tenant_id", right: "tenant_id"}
        ],
        type: :left
      }
    }
  }
}
```

- A lateral compares the tenants with an entry in `correlations`, such as
  `tenant_id: :tenant_id`.
- Without any tenant, a named query on a tenant's table is refused in both forms. Bind the tenant,
  or the list of tenants.
- A recursive CTE, and a named query that computes its tenant column, compare nothing. They need
  one tenant.
- Where the domain declares a second tenant column, the host limits it, and the table of the named
  query has it, the rule holds for that column too.
- A named query on a table that all tenants share needs no comparison. Tenants are compared by
  their bytes: `a` and `A` are two tenants, whatever the collation of the column.

### The host's own queries

The host can write a query inside another one itself: a CTE, a subquery join, a lateral,
`IN`, `ANY`, `ALL`, `EXISTS` or a part of a set operation. It keeps to the same rule. Rows of two
tenants never stand beside each other or decide about each other, and no setting of a domain
permits it. A query over a tenant's table inside a query over a tenant's table needs one of these:

- One tenant, the same, bound to both.
- A comparison of the tenant columns, in the join, in the correlation or as the compared value.

```elixir
# Refused: a maker of another tenant could have the same id.
Selecto.join_subquery(orders, :maker, makers, on: [%{left: "maker_id", right: "id"}])

# Right for every tenant of the list. `makers` selects `tenant_id` too.
Selecto.join_subquery(orders, :maker, makers,
  on: [
    %{left: "maker_id", right: "id"},
    %{left: "tenant_id", right: "tenant_id"}
  ]
)
```

Anything else is refused with `:missing_tenant_scope`: by a key only, where the host lists several
tenants or binds none. Also:

- A table that all tenants share is no way around it. A query over products that a tenant's
  makers decide counts as a query over makers. Two tenants' tables beside one shared table are
  compared with each other through it, so they need one tenant.
- Intersections and differences compare the rows of all operands. Select the tenant column at the same place in
  each. A union compares nothing.
- The step of a recursive query joins the rows found before it. Its join must compare the
  tenants too, or it needs one tenant.
- A total over the whole inner query, without groups and without a field of the outer query,
  is free, and so is a query over a table that all tenants share.
- Tenants are compared by their bytes, also in a set operation: `a` and `A` are two tenants.

### Rows that belong to a parent

A table without a tenant column can still hold a tenant's rows: the lines of an order. The
domain says so on the association, with `"ownership": "owned"`. A query inside another one on
such a table is held to the tenant by its parent only. This holds for a named query, a CTE, a subquery join, a
lateral, `IN`, `ANY`, `ALL`, `EXISTS` and the parts of a set operation. Two forms do it.

- Start the inner query on the parent, bind its tenant there, and reach the rows through the
  association.
- Compare the rows with the key of the parent's row beside them, as in
  `{"id", {:subquery, :in, Selecto.select(lines, ["order_id"])}}`. That also holds for a chain: an order, its lines, and the notes of a line. Where the
  association has scope keys, compare those too.

Any other comparison is refused with `:missing_tenant_scope`, also where the host limits the query to one
tenant. `item_id` of an order and of a line may be equal in two tenants, and the line could be the
other tenant's. A part of a union stands beside nothing, so there only the first form works.

A table without a tenant column that no association declares as owned counts as shared by all
tenants. The domains that count are those of the inner query and of the queries around it.

### What Selecto cannot check

These carry no domain, so Selecto does not know that they read a tenant's rows.
Filter them yourself:

- tables joined by name, with `Selecto.join(query, id, source: "table")`
- joins a domain declares with `non_assoc: true`
- `unnest`
- `VALUES` lists
- table functions
- raw SQL

A join by name on the path of another join, such as
`on: [%{left: "customer.region.id", right: "id"}]`, is held to more: its table has to be one that
the domain describes and that all tenants share, and the path may not lead from a shared table to
a tenant's.

### Builders and set operations

The rule holds for the SQL being nested. A query that a CTE or lateral builder
runs for itself, to look something up, is a statement of its own.

When the host binds one operand of a union, intersection or difference, the
others must be bound to the same tenants too, on every tenant column both tables
have, or read only shared tables; a mix raises `Selecto.PolicyViolation` with
`:mixed_tenant_scopes`, and the message names the column or condition that
differs. An ordinary filter on one operand says nothing about the others, in
either order.

An outer query on a table that all tenants share, without a tenant, places no demand on one
query inside it. Several set limits [for each other](#the-whole-statement), and an outer query
on a tenant's table [keeps to one tenant](#the-hosts-own-queries). One whose domain has `tenant_required: true`, and no tenant, is
refused at every depth as it is alone, and the two halves of a recursive CTE must
be bound to the same tenants, as the operands of a union must
(`:tenant_scope_mismatch`). Query members that a domain declares as data, and its associations, take the root's
tenant on their own; a query member written as a function must bind it, with
`with_tenant/2`, like any nested query.

## Writes under a host's limit

What limits an engine on its tenant columns limits what `Selecto.write/1` starts
from it: the domain's and the query's required filters and, like them, a
`Selecto.Tenant.host_filter/2`. Any condition counts, also
`{:not, {"tenant_id", 7}}` or a range. A row outside is not changed, and an insert
or update that would leave one is refused and rolled back. An upsert under such a
filter is refused.

The `required_filters` of the engine's domain also limit a write that was built from
another domain of the same table, as a step of `Multi`, a direct write or a nested
row. A table named without its schema counts as the same one. If the write's domain
does not have a column of such a filter, the write is refused.

### An update that would leave a condition

A row that an update changes has to meet every required condition of the host
afterwards as well: the `required_filters` of the domain, of `with_tenant/2` and of a
write's options, `require_tenant_filter/2` and `host_filter/2`, also those of the
engine of a guarding query. NULL does not meet a condition. Otherwise the write is
rolled back with `:query_rule_violation`. What a caller filters by, in the operation or
in the guarding query, chooses rows only.

A domain names the fields that an update may take out of a condition:

```elixir
required_filters: [{"tenant_id", 7}, {"status", "open"}],
writes: %{scope: %{may_leave: [:status]}}
```

An open ticket can now be closed, and is then out of reach for the next write. Each
condition of an `:and` counts alone. One that reads any other field too, such as
`{:or, [{"status", "open"}, {"owner_id", 5}]}`, still binds. The list has no effect on
inserts, and none on a query given with `host_scope: true`, whose own filters are the
scope of that one write.

Only fields of the source can be listed, and no tenant field (`:invalid_domain`).
Declare the tenant's column as `tenant_field`: the library cannot tell that an
undeclared one is a tenant's. The list that counts is that of the domain that is
written. Where the engine has another domain of the same table, a field that its
conditions read has to be in its list too.

MySQL and MariaDB return no rows from an update, so the check locks the rows and reads
them again. They check a condition that a domain requires on another column than the
tenant's only when the update assigns a field that it reads, or the domain binds one in
`host_bound_fields`. A trigger or a generated column that changes such a field is not
noticed there.

The check needs the primary key of the relation, and an update under a condition
cannot assign it. DuckDB also needs the key declared on the table, as `PRIMARY KEY` or
as `UNIQUE` over `NOT NULL` columns. Otherwise the update is refused with
`:query_rule_not_evaluable`.

**Migration.** An update could leave a condition of the domain's `required_filters`
before, so a domain for open tickets could close one:

```elixir
domain # required_filters: [{"status", "open"}]
|> SelectoUpdato.new()
|> SelectoUpdato.filter({"id", 1})
|> SelectoUpdato.update(%{"status" => "closed"})
|> SelectoUpdato.execute(engine)
# Before: {:ok, _}. Now: {:error, %{details: %{code: :query_rule_violation}}}
```

If that is meant, add `may_leave: [:status]`. To find the places, take the fields that
`required_filters` and the host's filters read, and look for updates, actions and
nested writes that assign one of them: a status, an owner, a `deleted_at` of a soft
delete.

### Guarding queries and children

A query that guards a write with `enforce_query/3` is held to
[the rule for the whole statement](#the-whole-statement), as a read is.

In a nested write the same limits hold for each child relation that has the
column: on the `tenant_field` that the child declares and on the column with the
root's name, where it has both. A condition that reads other columns as well cannot
be carried to a child, and the write is refused, unless one id, also that of the
trusted tenant, settles the tenant column.

The trusted `required_filters` of a write limit every child too, on any column.
They come from `Selecto.with_tenant/2`, from the write's `context` or from the
`:required_filters` option:

```elixir
engine = Selecto.with_tenant(engine, %{tenant_id: "acme", required_filters: [{"site_id", "S1"}]})
```

A nested write then reads, changes and deletes only children of that tenant at
that site, also when a `sync` removes the rows that its list leaves out. A child
whose domain has no `site_id` is refused with `:trusted_scope_unbound_child`, even
for an empty list, and each new child must name the site.

The filters of `with_tenant/2` take every form that a query does, such as
`{"site_id", {:in, sites}}` or `{"tenant_id", {:!=, 7}}`; those of the `context` and of the option compare with
one value. They also limit every write of a batch and each direct write.

A filter of `Selecto.Tenant.require_tenant_filter/2,3` limits each child that has
its column; a child without it belongs to its parent. A new child has to name the
column, or the write is refused with `:query_rule_not_evaluable`. Such a child is
looked up together with its parent, at any depth: one of a parent that the write may
not reach answers as a missing one does, and no data rule judges what it stores.

A `host_filter/2` and the `required_filters` of a domain reach children only on the
root's tenant columns, and there the same columns of a child as a bound tenant: the
`tenant_field` that the child declares and the column with the root's name. On
another column, such as an order's `status`, they say nothing about its lines. To
limit children by such a column as well, put the filter into `with_tenant/2`.

Leave out `writes.scope.tenant.required` or set it to `true`. When the scope
names a second column, every write needs both values. A filter from the caller
cannot supply the second value.

A domain with `tenant_required: true` takes a write as it takes a read: beside a
bound tenant, or a trusted required filter on its tenant field. A `host_filter/2`
alone does not bind it, but a child with `tenant_required` below a root limited by
`host_filter/2` on the child's tenant column is written, within that limit.

A host that binds no tenant and filters the root only by such columns is trusted
with the children of every tenant. Bind the tenant to limit them. When the host or
the root's domain filters the root by a column that a child declares as its
`tenant_field`, but the root's domain declares none or another one, the nested write
is refused with `:unbound_child_tenant` before any SQL, unless the child can only be
written within that filter:

- The child takes the bound tenant, and from a root with another `tenant_field` the
  ids that the host allows there. Each of them has to be among the ids of the
  filter. Under `{"tenant_id", 8}` a child bound to 8 is written, and one bound to 7
  is refused. Both sides have to name their ids, with a value or an `:in` list: no
  child lies within `{"tenant_id", {:>, 7}}`.
- Where the child takes none, a trusted filter may name them: one of `with_tenant/2`
  with a value or an `:in` list, or one of the `context` or the option with a value.
  The child is then limited by that filter and by the root's, together.

To limit the children without that, declare the child's tenant column as the
root's `tenant_field` too, and filter by it.

The `required_filters` of a child's own domain limit the children below it in the same
way: the child is their root.

A root that declares no tenant takes a bound one for its children alone. Name the
column, as in `Selecto.with_tenant(engine, %{tenant_id: 8, tenant_field: "tenant_id"})`;
without a name it is `tenant_id`, and `with_tenant(engine, 8)` raises, except on a
[shared table](#a-table-that-all-tenants-share). Each child is
limited on the column of that name, if it has one, and on the tenant column that it
declares itself. The root must be limited too, as for a read: unless the host
filters the orders as well, such as with `host_filter/2` on their column, an update,
delete or upsert is refused with `:missing_tenant_scope`, wherever the tenant comes
from (the engine, the operation, the context or the options). A host limit whose
values leave out the tenant is refused with `:tenant_mismatch`, and one with more
values than the tenant holds the write to the tenant's rows. An insert that gives the
tenant's column another tenant's value is refused with `:tenant_mismatch`; one that
gives the tenant, or no value for that column, is written. A tenant on a column that
the root has not got binds no write, nor an insert unless the tenant's required
filters govern it. The next section has the exception.

### A table that all tenants share

A table without a tenant column, such as a price list or a set of units, has nothing
that could limit a write to the engine's tenant, so the write is refused with
`:missing_tenant_scope`. If every tenant may change the table, its domain says so:

```elixir
writes: %{scope: %{shared: true}}
```

**Any tenant's engine can then change every row of the table that the other
conditions allow.** Use it only where the table has no tenant column. The domain's
and the host's required conditions, rules, capabilities, expected counts and the
tenant of referenced rows hold as before, and the tenant of a
[database context](db_context.md) is still compared with the engine's.

The value is `true` and nothing else. Beside `source.tenant_field`,
`writes.scope.tenant` or `tenant_required` it is refused with `:invalid_domain`;
`may_leave` may stand beside it. Only the domain can say it, not an operation, a
context, an option or a request. It changes no read: a read under a tenant's engine
is accepted when the domain has [shared tables only](#a-domain-of-shared-tables-only),
and refused with `:missing_tenant_scope` otherwise.

No other part of the domain may declare a tenant column for the same table. Such a
domain is refused with `:invalid_domain` when it is configured, also under
`validate: false`, and when it is validated; the message names the table and both
places, and one of them has to go. These declare one, in the domain and in each domain
nested in `writes.relationships`:

- the `tenant_field` of the source or of a schema;
- `writes.scope.tenant`;
- `references.tenant_field` of a declared foreign key;
- the scope keys of an association, where the relation on one side declares its key as
  its tenant.

Two schemas over one table are one table. A table is known by its name and its
`source_schema`; a schema without one has that of the source, as in a query. Which
schema the connection gives to a name without any isn't known here, so `rates` and
`rates` with `source_schema: "app"` count as two tables.

In a nested write each child follows its own domain. For a shared root,
design the graph with shared children only. When writing a child without a
tenant field under a shared parent, set `writes.scope.shared` in the child
domain or the write fails with `:missing_tenant_scope`. Below a parent that is limited
to the tenant, its key holds the children, marked or not.

**A table that has a tenant column declares it as `tenant_field`**, also when only a
row-level policy of the database reads that column. Without the declaration the
tenant's engine cannot write it:

```elixir
# create policy own on items
#   using (tenant_id = current_setting('app.tenant_id', true))
runtime =
  Selecto.DBContext.configure!(SelectoDBPostgreSQL.Adapter, pool,
    allowed_roles: ["app_user"],
    allowed_settings: ["app."],
    tenant_binding: %{setting: "app.tenant_id"}
  )

engine =
  domain
  |> Selecto.configure!(runtime)
  |> Selecto.with_tenant(%{tenant_id: "customer-a"})

engine
|> Selecto.write()
|> SelectoUpdato.filter({"id", 42})
|> SelectoUpdato.update(%{name: "New"})
|> SelectoUpdato.execute(
  db_context: [role: "app_user", settings: %{"app.tenant_id" => "customer-a"}]
)
# With source.tenant_field set to :tenant_id, the write is scoped to customer-a.
```

Add `:tenant_id` to the source's `fields` and `columns` and name it as its
`tenant_field`. Never mark a table with a tenant column as shared.

### A row refers to its own tenant

Each row refers only to rows of its own tenant: a row of tenant 7 never to one of tenant
8. With one tenant for the write, that follows from the limit. A host may also limit a
write to several tenants, such as `tenant_id` in 7 and 8, or set no limit. Then the row
itself says its tenant:

- A new row has the tenant that the write gives it.
- An update compares the tenant column of the stored row in the statement. One update
  may change rows of both tenants, each with a reference of its own.
- A child without a tenant column has the tenant of the nearest row above it that has
  one. A child with a tenant column must have the tenant of its parent.

A reference to a row of another tenant is refused with `:cardinality_mismatch`, like one to a
row that does not exist. If nothing says which tenant a row has, the write is refused with
`:missing_tenant_scope`. A null is no tenant: a new row without one refers to no row of a
tenant.

A new row may refer to itself, such as an employee who is their own manager: the write gives
the same key twice, and the row has its own tenant.

A table that all tenants share has no tenant column, so a reference to it is not checked
for one. Rows of such a table have no tenant either: without a limit of the host, their
references are not checked.

The rows that a write refers to have to stay as they were until its commit:

- On MySQL and MariaDB the write locks them until then (`FOR SHARE`, on MariaDB `LOCK IN
  SHARE MODE`). Another transaction that would move or delete such a row waits. The
  database user needs only the `SELECT` privilege on the other table. Two transactions
  that wait for each other end with an error of the category `:deadlock_detected` for one of
  them (`database_deadlock_detected` in the API): repeat that write.
- SQLite lets one transaction write at a time.
- On PostgreSQL Selecto takes no lock, as that needs the `UPDATE` privilege on the other
  table. So another transaction can move or delete the row after the check. The host's own
  transaction in `REPEATABLE READ` also reads old rows: if plain SQL moved the row after
  that transaction began, the write is stored although the two never overlapped. A foreign
  key over tenant and id in the database closes both, also for transactions outside
  Selecto. A foreign key on the id alone does not:

  ```sql
  ALTER TABLE items ADD UNIQUE (tenant_id, id);
  ALTER TABLE orders ADD FOREIGN KEY (tenant_id, item_id) REFERENCES items (tenant_id, id);
  ```

  The two tenant columns have to compare letter case: to a foreign key on `citext`, or on a
  collation that ignores case, `acme` and `ACME` are one tenant, so it lets plain SQL move the
  row from one to the other.
- DuckDB does not notice that two transactions at once write rows that depend on each
  other, even with a foreign key. Write from one connection at a time.

### Two tables with one primary key

A user and its profile may have the same primary key, joined by an association between the
two. A user may be missing, but the key is never that of another tenant's row: such a write
is refused with `:cardinality_mismatch`. If each tenant numbers its own rows, so that both
tables are keyed by tenant and id, name the two tenant columns on the association as
`source_scope_key` and `target_scope_key`, and the check does not apply.

The `cardinality` of the association makes no difference: two primary keys pair single rows,
also where it says `many`.

If the domain declares no tenant for the other table, its row of that key may be another
tenant's. A new row, or another key for a stored one, is then refused with
`:invalid_domain`, unless the domain says whose the rows are:

- `"ownership": "owned"` on the association, or on the write relationship of that name: each
  row of the other table belongs to the written row. This is for a table without a tenant
  column. If the table declares its tenant, its rows say whose they are: `owned` changes
  nothing then, and the key of another tenant's row is refused.
- `tenant_field` on the schema of the other table: it has a tenant column.
- `"tenant_field": false` on the schema of the other table: all tenants share it.
- A foreign key on the primary key with `"tenant_field": false`: all tenants share the
  other table, and the row that it names must exist before this one.

These writes need no such statement:

- An update that sends the id of its row back, where the filter names that id and the id is a
  number or a uuid.
- A child whose key the graph takes from its parent.

An upsert is a new row for this rule, also if it finds a stored one and updates other fields:
that is known only when it runs.

An association that joins the primary key to another column of the other table, such as a badge
to its `user_id`, requires no row there unless a foreign key says so. A row with that key must be
of the same tenant.

### A row keeps its tenant

A write never moves a row to another tenant. The rows that belong to it would stay behind with
the old tenant. This holds for every host, also for one that gives no tenant or allows several,
and also if nothing belongs to the row.

- An update that sets the tenant column gets one more condition: `tenant_id = 7` if it writes
  7. A filter of the caller on the tenant does not replace it. A form may send the tenant back
  unchanged. A write that names another tenant finds no row and fails with
  `:cardinality_mismatch`, or skips the row if it may change any number of them.
- The tenant is compared byte by byte, whatever the collation of the column: `ACME` is not
  `acme`. In a column of type `uuid`, capitals make no other tenant. In a text column, such as
  `CHAR(36)` on MySQL, they do.
- The value has to be a plain one. An expression is refused with `:tenant_mismatch` before
  anything is written. A null is the same value again for a row whose tenant is null; for any
  other row it is refused, and so is a tenant for a row without one.
- An upsert changes the row that it finds only if that has the tenant of the write already.
  This holds if the upsert updates the tenant column, and if the column is in the conflict
  target, where a collation may find the row of another tenant. A host with a limit still puts
  the tenant column into the conflict target, as for every upsert under a limit. An adapter
  that does not report `stored_tenants` refuses it with `:write_capability_missing`.
- Only the declared `tenant_field` counts. A second column, such as a site, may change.

There are two ways to move a row on purpose, both for the host's own maintenance only:

- Your own SQL, together with every row that belongs to the row.
- A domain of its own that does not declare the tenant. There the column is a field like any
  other. Such a domain has no tenant limit at all, so never use it for a public route.

### References to other relations

A row that is written may refer to a row of a relation with a `tenant_field`, such as
an order to its contact, through an association's key or a declared foreign key. That
row has to be of the bound tenant, and its tenant has to be among the ids of every
filter of the host and of the domain on that column and on the root's `tenant_field`.
Under `{"tenant_id", {:in, [1, 2]}}` an order can take the contacts of both. The
limits of an order hold for what its lines refer to as well. Where
such a filter names no ids, as `{"tenant_id", {:!=, 3}}`, or no id is in all of them,
the write is refused with `unbound_reference_tenant`. Where the bound tenant is the
root's own, the filters on that column hold already. A relation that declares no
`tenant_field` is not limited, and without any limit neither is an association; a
declared foreign key to a tenant's relation always needs a bound tenant.

### Codes of the tenant checks

| Code | Meaning |
| --- | --- |
| `:missing_tenant_scope` | there is no tenant, or a part of the query or write has no tenant limit. For a read of a `tenant_required` domain, `details.code` is `:tenant_scope_missing` |
| `:tenant_scope_mismatch` | a query or its filters name another tenant than the engine |
| `:tenant_scope_ambiguous` | the filters name more than one tenant |
| `:mixed_tenant_scopes` | the operands of a set operation have different limits |
| `:invalid_tenant_context` | the tenant or prefix given is not valid, or a prefix is given without a tenant context |
| `:conflicting_trusted_tenant_context` | a write gets different tenants from the engine, the operation and the context |
| `:tenant_conflict_target_missing` | the conflict target of an upsert does not include the tenant field |
| `:unbound_tenant_option` | `tenant:` or `tenant_id:` of a write on a domain without `writes.scope.tenant` |
| `:ambiguous_foreign_key_tenant_field` | the domain names more than one tenant column for the table of a reference |

## Raw fragments

Tenant scope depends on a `raw_sql_filter` being well-formed: text that closes
its own parenthesis escapes the scope. See
[hand-built SQL and raw fragments](strict_mode.md#hand-built-sql-and-raw-fragments).
