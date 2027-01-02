# Selecto Library Changelog

## Unreleased

- Fixed, security: the `if` of a format 3 action asks for the value of the host in
  `["context", …]` and for the other column in `["field", …]`. Before, it compared with these two
  words, so a condition such as "not by whoever created it" held for everybody. A value that the
  host does not give refuses the action (`missing_action_context_reference`). An `if` may also use
  `and`, `or`, `not`, `not_in`, `between`, `is_null` and `not_null`, and an unknown one is refused.
- Fixed, security: `refers_to` of an input of an action is checked as that of a column. Where it
  cannot be, and for a `lookup_source`, the action is refused.
- Fixed, breaking: `required` of an input of an action refuses null too.
- Changed: an input of an action that is not sent leaves its column alone. Before, the action was
  refused.
- Fixed, breaking: an action refuses inputs, and members of its intent and target, that it does not
  know, and a `retry_key`. It compares a `row_revision` in the target or in the options. Before, all
  of these were passed over.
- Fixed, security, breaking: a row revision over a column that the caller may not read is not given,
  and refused in a write (`operation_forbidden`). Before, trying values against it told the value.
- Fixed, breaking: `Selecto.Domain.V3.Write` refuses a member that it does not know, such as
  `row_revision`, `filters` or `expected_count`, with `invalid_write`.
- Fixed, security: where a column names a row of one of several tables and another column says of
  which, a write that changes only the other one is checked by `Selecto.Domain.V3.Write`, which also
  takes such references now. `SelectoUpdato.execute/3` refuses it.
- Added: `Selecto.Domain.V3.Query` and `Write` take `between` in the filters of the domain, and
  `Write` takes `this` in the `where` of rows below.
- Fixed: `not_in` with an empty list of the host holds only for a row with a value.
- Changed: the token of a confirmation stands for the site too, where a domain has one beside the
  tenant. `docs/confirmation.md` shows how a host takes each yes once.
- Fixed, breaking: `Selecto.Domain.V3.Query` adds what the domain says for every query.
  - `pagination`: a request without `limit` has the `default_limit`, or else the `max_limit`. A
    `limit` above `max_limit` is `invalid_query`. Before, neither had an effect.
  - `required_selected`: these fields stand after those that the query shows by itself, without the
    ones that the caller lacks the `capability` for. Groups and aggregates need a group for each
    (`no_group`). `required_group_by`: these groups stand before those of the query. With a
    `retarget` both count only for fields at its target.
- Fixed, breaking: `Query`, `Lookup` and `Write` of `Selecto.Domain.V3` treat a field along an
  association with `cardinality` `many` as the format says. Before, they looked at one of its rows.
  - A filter asks whether there is such a row, in `required_filters` too. Filters of one list mean
    the same row, and each row of the source counts once. `not` around such a field is refused.
  - A query that shows such a field has a row for each, with the required filters applied to them.
    Groups and aggregates of such a field are refused with `unsupported_feature`.
- Fixed, security: the required filters hold for every row that a format 3 query means.
  - A `retarget` shows no row, and goes by none, that they leave out of an association with several
    rows. An `exists` of the caller finds none either.
  - A `right` or `full` join in `Selecto.Domain.V3.Query` adds no row that they, or the filters of
    the request, leave out. Groups and aggregates count the rows that such a join adds.
- Fixed, security, breaking: an association with `join` `inner` keeps out the rows without one in
  groups, in aggregates, and where only a filter names it, in `Lookup` and `Write` too. Behind a
  `left` association it keeps out the row there, whose fields are empty then.
- Fixed, breaking: `Query` refuses with `unsupported_feature` a second `right` join, a `right` or
  `full` one behind another association, and one over several rows that the query does not show.
- Fixed, security: in a format 3 `Lookup` an `exists` of the caller finds no row that the required
  filters leave out, also in the domain that a `lookup` names.
- Fixed: a computed field is empty where a join has no row, also in a row that another join adds.
- Fixed: a format 3 filter with an empty list on a field of an association, or on a computed field
  with a fixed value, failed on PostgreSQL. So did computed fields made of fixed numbers only.
- Fixed: an aggregate with the name of a group does not take its place in `required_order_by`.
- Fixed, security, breaking: `Selecto.Domain.V3.Query` checks the whole request before any SQL.
  - A caller names the columns that the domain declares and opens. Before, any column of the table
    could be selected, filtered, sorted and grouped by, also one that the domain does not declare.
    `selectable`, `filterable`, `sortable`, `groupable`, `aggregatable`, `comparators` and
    `aggregate_functions` of a column hold too. The answer is `not_read`.
  - A `retarget` goes only to a path in `retarget.targets` (`retarget_not_allowed`), and names the
    fields at its target by their path. Before, a hidden column of the target was shown if it was
    named without the path. It follows the whole path with the limits of every table on it, the
    `where` of each association and the refusal of join tables. Before, a path of two or more
    associations lost its joins, and unrelated rows of the same tenant were shown.
  - A member, filter, direction, limit, view, ordering or projection that it does not know is
    refused with `invalid_query`. Before, `filter` in place of `filters` gave all rows.
  - It refuses what it does not build, in place of an answer without it: the `segments` of a view,
    groups with a `retarget`, `this` in a `where`, and computed columns other than `expression` and
    `predicate`.
  - A retarget without `select` shows the `default_selected` of its target. A table whose key has
    another name than `id` can be read without an order. Subtotals work on MySQL and MariaDB,
    and an aggregate without groups on PostgreSQL. A field beside one is refused (`no_group`).
- Fixed, security: `Selecto.Domain.V3.Query`, `Lookup` and `Write` refuse a statement that reads a
  table with a further scope, such as a site, which the caller does not give or gives as an empty
  text. Before, only the first table was asked, and `not` of an `exists` held for every row. A value
  that a limit of the domain takes from the host is asked for in the same way (`missing_context`),
  and `["in", "site_id", ["context", "sites"]]` takes the list. Before, it meant two texts.
- Fixed, security: `Selecto.Domain.V3.Write` compares a tenant or site in a key, in a reference and
  in rows below by its bytes. Before, a reference could name the tenant `A` for `a` where the column
  ignores case. `Query` does so too where only the first table of a pair has the scope.
- Fixed, security: `Selecto.Domain.V3.Query` binds each value at its own place on a database whose
  placeholders have no number (SQLite, MySQL, MariaDB). Before, a request with filters and a joined
  field, or a retarget with filters, could take the value of a filter for the tenant: a caller
  could read rows of another tenant, or missed its own. Databases with numbered placeholders, such
  as PostgreSQL, were not affected.
- Fixed: `Selecto.Domain.V3.Query` compares a column of `on` that leads to the tenant, or to a further
  scope, of the joined rows by its bytes, for every kind of join, filters, `exists` and retargets.
  Before, a row that names the site `A` was joined to one of the site `a` where the column ignores
  case. The joined rows were still those of the caller's own tenant and site.
- Fixed, security, breaking: `Selecto.Domain.V3.Write` keeps the limits that the domain sets for a
  write, and checks the whole request before any SQL. `SelectoUpdato.execute/3` kept them already.
  - A name that the domain does not declare is refused with `not_writable`. Before, it reached the
    database, which may ignore case, or was passed over.
  - An operation that `writes` does not open is refused, and so is one for which
    `expected_cardinality` wants another number of rows, or whose table requires a row revision.
  - A row is named by its primary key alone, and an upsert needs that key among its
    `conflict_targets`.
  - Rules are asked by the engine that other writes use. Before, this function knew only some of
    them and took the others, such as `length` and `between`, as met.
  - A column with a `capability` is written and returned only for a caller who has it. The new
    option `:capabilities` names what the caller has.
  - Rows below are held to `write` of the association and of their columns, `rules`, `required`,
    `transitions`, `fill`, `value_from`, the `where` of the association, `min_items`, `max_changes`
    and `unique_by`. A new row below is refused if it needs rows below itself.
  - A full list (`all`) is refused unless the association has `left_out`, and `"keep"` keeps the
    other rows. Before, both deleted the rows that the list left out. A delete below takes the rows
    further below with it, or is refused.
  - Rows below that are there can be changed with `update`, beside `insert` and `delete`.
  - An insert may leave its key to the database. Columns without a value are left to their default
    there, and are not written as NULL.
  - A question that the database does not answer stops the write. Before, it counted as "no rows",
    so a row could be deleted without a look at the rows below it.
- Fixed, security: `Selecto.Domain.V3.Query`, `Lookup` and `Write` refuse an association with a join
  table (`through`) with `unsupported_feature`. They do not read the join table. Before, they passed
  over it: a query showed rows of the same tenant that were not linked, and `exists` held for every
  row, in `required_filters` too. A write could then change a row that the domain leaves out. Use
  `Selecto.execute/1` for such queries.
- Changed: `Selecto.Domain.V3.Query`, `Lookup` and `Write` answer `unsupported_feature` for a request
  that reaches a derived table (`query`, `values` or `entries`), before any SQL. They do not build
  such tables. Before, the SQL had no table name, and the database refused it (`query_failed`). A
  filter operator that they do not know gets the same answer now, and raises no longer.
- Added: `Selecto.Domain.V3.Compare.compare/2` says what changes for those who use a domain of format
  3 when one release takes the place of another: what it adds or takes away, a closer or a wider
  limit, and what may mean something else. The rules are those of `selecto-protocol`.
- Fixed, security: `Selecto.Domain.V3.Query` in a domain over all tenants (`"tenants": "all"`).
  - A joined row is of the same tenant as the row that it belongs to, also where `on` does not name
    the tenant. Before, an `inner`, `right` or `full` join by an id alone paired the rows of
    different tenants.
  - The fields of a `left` join have their values, and filters on joined fields, `exists` and
    retargets find their rows. Before, all of these were empty.
  - A caller with a tenant is refused with `operation_forbidden`. Before, it was shown the rows of
    every tenant. `Lookup` refuses it too, and `Write` refuses every write of such a domain.
  - A further scope, such as a site, has to be given and limits every table. Before, it was
    passed over.
- Security: `Selecto.Domain.V3.Query`, `Lookup` and `Write` compare the tenant and the further scopes
  by their bytes, as `Selecto.execute/1` does. Before, a column that ignores case, such as `citext`
  on PostgreSQL or `NOCASE` on SQLite and DuckDB, took the tenants `a` and `A` for one: each read and
  changed the rows of the other. In a domain over all tenants a join of the kinds `inner`, `right`
  and `full` paired the rows of both.
- Security: `Selecto.Domain.V3.Write` keeps the tenant and the further scopes in every statement about
  a stored row: update, delete, the rows below, and what it reads again afterwards. Before, only the
  lookup had them. Where ids start again for each tenant and the domain named `id` alone as its
  `primary_key`, a write changed or removed the row of every tenant with that id, and could return
  another tenant's. Such a domain should still name the tenant column in its `primary_key`.
- Security, breaking: an action of a format 3 domain with `cases`, `targets` or
  `collection_patches` is refused with `unsupported_feature`. Before, it was carried out without
  them: the columns of the case were left out, it wrote where no case matches, an action for two
  rows or more ran for one, and the list of rows below was not written.
- Fixed: a table may be named with its schema, as `"source_table": "shop.orders"`, or with its
  database too. Each part is quoted by itself in reads, joins, join tables, lookups and writes, of
  format 3 domains and of others. Before, a query failed with "Invalid Table/Column/Alias Name",
  or `Selecto.Domain.V3.Query`, `Lookup` and `Write` asked for a table called `"shop.orders"`. A
  write refuses such a name beside a `source_schema`, and a tenant prefix still refuses it.
- Fixed: a query that cannot be made into SQL reports why. A domain with more than ten joins said
  "Query too complex" instead.
- Fixed: `Selecto.Domain.V3.Query` works on PostgreSQL. It raised at the first value.
- Security, breaking: `Selecto.execute/1` and `SelectoUpdato.execute/3` keep the limits of a format
  3 domain, or refuse the query or the write with `unsupported_feature`. Before, they passed over
  these: the `where` of an association, a scope beside the tenant, `comparators` and
  `aggregate_functions` of a column, column `rules`, `required` in an update, `transitions`, the `capability` of a
  function, `"hidden": true` of an association, and required filters of a form that the engine
  lacks. See
  [the limits of a format 3 domain](docs/format_3_limits.md).
- Security, breaking: a query of a format 3 domain whose rows are a tenant's is refused with
  `missing_tenant_scope` until the host names the tenant. Before, any required filter on the
  tenant column was enough, also `["not_null", "tenant_id"]` of the domain itself, and so were
  `required: false`, `require_tenant: false` and another `tenant_field`: such a query showed the
  rows of every tenant.
- Security: a write of a format 3 domain checks a reference whose column is the row's own primary
  key, or a part of it. Before, a row of a table of links could name the row of another tenant.
  A write that gives a reference by several columns is refused.
- Security, breaking: a full list with `"left_out": "delete"` is refused where its rows have rows
  below themselves. Before, those were left without the row above, or went with it unseen.
- Fixed: rows below that are shared by all tenants, that have a key of several columns, or that
  lie two levels down can be written in a format 3 domain.
- Security: a write checks the columns that a join table (`through`) makes references. Before, an
  order that leads through its customer to a region could name the customer of another tenant.
- Breaking: the engine refuses to delete a row that may have rows below it in a format 3 domain.
- Fixed: format 3 domains with writable rows below, with `refers_to` or with a `through` can be
  written. Every write was refused.
- Fixed: a computed `count` of a format 3 domain is 0 where there are no rows. It was empty.
- Fixed: `value_from` with `"on": ["update"]` sets the column in updates only.
- Fixed: a new row stores the `default` of each column of a format 3 domain that nobody gave a
  value, a hidden one too, and `required` is met by it. It was not stored, so the column was empty
  or had the default of the database. An upsert does not write it to the row that it finds.
- Fixed: a domain written in Elixir may have `co_domains` again. Each was refused with
  `invalid_schema_version`.
- Fixed: the `unit` of a column of a format 3 domain reaches the packages that show it.
- Security, breaking: a column with a `capability` is withheld from a caller who lacks it, as one
  in `redact_fields` is, in every clause of a query, in joined tables, after a retarget, in named
  projections, orderings and queries, and in what a write through the engine reads or returns.
  Before, only `Selecto.Domain.V3.Query` looked at the capability. Name what the caller has when
  you configure the engine: `Selecto.configure(domain, conn, capabilities: ["orders.status"])`.
  Without the option a caller has none. `default_selected` and `required_selected` leave the
  column out. A published view shows such a column only if the view has that same
  `capability`. See [What the caller may see](docs/engine_configuration.md#what-the-caller-may-see).
- Added: `Selecto.capabilities/1` returns the capabilities that an engine was configured with, for
  a host that configures a second engine for the same caller.
- Security, breaking: `Selecto.Domain.V3.Query.execute/3` refuses a filter, an order or a named
  ordering by a column whose `capability` the caller lacks, with `not_allowed`. Before, it looked
  at selections, projections and groups only, so a caller could find out the value. It also
  refuses a hidden column inside an `exists`, with `not_read`: names there were looked up at the
  source of the query.
- Fixed: a named ordering of a format 3 document, such as `["id", "asc"]`, works in
  `Selecto.QueryLibrary.apply_ordering/2`. It was refused with "Field 'asc' not found".
- [Domains that no longer load](docs/unsafe-domains.md) lists every case with its code and its
  cure.
- Added: `tenant_field: false` on a joined table or a join table says that all tenants share
  it. It changes no query. A write that refers to such a table needs no
  `references.tenant_field: false` any more. It is refused with `:invalid_tenant_field` where the domain says
  otherwise, and on the table that the domain starts on.
- Added: `Selecto.Domain.check/1` warns with `tenant_undeclared` about each table that a
  tenant's rows lead to and that does not say whose rows it holds. The domain loads as
  before. For a domain without any tenant column, `notes` says that its tenant paths were not
  checked.
- Breaking, security: a `min_items`, `max_items`, `max_rows` or `write.max_mutations` of a
  write relationship that is no whole number up to 999999999, `nil` too, is refused with
  `:invalid_relationship_bounds` when the domain loads, and so is a `max_items` below
  `min_items`. Before, `nil` was no limit, and other values were refused at the write.
  `max_rows` in the `write` of a relationship is refused, as nothing read it: write it beside
  `write`. Leave a key out where there is no limit.
- Breaking: `expected_cardinality` and `bulk` of an operation are checked when the domain
  loads. An odd form, such as `nil`, the text `"2"`, a number above 999999999 or `bulk: 1`, is
  refused with `:invalid_expected_cardinality`. Write `:many`, `{:at_most, 2}` (in JSON
  `["at_most", 2]`), or `true` or `false`.
- Breaking: a key of the write settings that is not known is refused with
  `:unknown_domain_key`, also in a domain in Elixir and in one without tenants. Before, a
  misspelt limit limited nothing. Correct or remove the key; a key of your own begins with
  `x-`. A key that only another runtime reads still loads, and `Selecto.Domain.check/1` warns
  about it. `where` belongs beside `references` of a foreign key, not in it. An unknown key of
  a join table (`through`) has this code too, and so has an unknown key of any place in JSON.
- Breaking: `hidden_fields` is refused with `:unknown_domain_key`, in the source and in a
  schema too. Write `redact_fields`. Fields that only the host may read go into a domain of
  their own.
- Breaking: in JSON, a table whose `tenant_field` is not in its fields and columns is refused
  with `:invalid_tenant_field`, also if it is only a join table, and an association to it with
  `:foreign_key_tenant_scope_undeclared`. List the column. A `tenant_field` that names no
  column, such as an empty text, has the first code too: write the name, or `false` if all
  tenants share the table.
- Changed: a foreign key of the write settings that says no `source` loads, as in the other
  runtimes. Its value comes from the input.
- Breaking: a tenant column that only the write settings name gives `:invalid_tenant_field` as
  the code of the error, not `:invalid_domain`.
- Changed: a writable relationship in a domain without tenants loads without `ownership`, and
  without `cardinality`, as in the other runtimes. A nested write still needs both.
- Added: a JSON domain may have `database_schema`, the schema of its publication.
- Breaking, security: A query inside another one (a named query, a CTE, a subquery join, a
  lateral, `IN`, `ANY`, `ALL`, `EXISTS` or a part of a set operation) on a table whose rows
  belong to a tenant's row and that has no tenant column, as the association says with
  `"ownership": "owned"`, must be held to that row. Compare it with its parent by the key of
  the parent, or start it on the parent with its tenant. Else it is refused with
  `:missing_tenant_scope`. Before, it read the rows of every tenant, also where one tenant
  was set: a line of another tenant could stand beside an order, or decide whether the order
  was shown. See [Rows that belong to a
  parent](docs/tenant_scope.md#rows-that-belong-to-a-parent).
- Explorer now offers filters for joined columns by default. Set `filterable` to
  `false` to opt out. Hidden, internal and redacted joined columns have no filters.
- Breaking, security: A query that the host writes inside another one (a CTE, a subquery
  join, a lateral, `IN`, `ANY`, `ALL`, `EXISTS` or a part of a set operation) reads a
  tenant's table only beside rows of the same tenant, also where the host lists several
  tenants or binds none. Bind one tenant to both, or compare the tenant columns. Two
  tenants' tables beside one shared table, a shared table that a tenant's table filters, an
  intersection or a difference, and the step of a recursive query count too. Else it is
  refused with `:missing_tenant_scope`. Before, a row could stand beside a row of another
  tenant that had the same key, or decide whether it was shown. A total without groups, a
  table that all tenants share and one query on a shared table stay free. A set operation
  compares tenants by their bytes, so `a` and `A` stay two. See [The host's own
  queries](docs/tenant_scope.md#the-hosts-own-queries).
- Fixed: a tenant field, a `required_filters` entry or a limit of the host may be on a field
  that `redact_fields` lists, on the root or through a join. Before, each read of such a domain
  failed with "Field ... not found", or the domain was refused.
- Fixed: a filter over several text fields, `{["title", "body"], {:text_search, "x"}}`, and
  `Selecto.text_search_rank/3` refuse a redacted or unknown field with an `ArgumentError` when
  they are called. Before, the filter failed later with an unclear error, and a rank failed when
  the statement was built, or on some adapters reached the database.
- Added: `required_filters` on `source` and on `schemas.<id>`. The relation reads its table
  as if the other rows were deleted, in joins, `related_exists`, collections, counts, computed
  columns, hierarchies, retargets, query members and set operations. Writes follow it: a new
  reference to a hidden row is refused with `:cardinality_mismatch`, and nested rows are held
  to the filter before and after. See "A table with filters of its own" in
  `docs/domain_schema_v1.md`. Before, a JSON domain with the key was refused as unknown.
- Security, breaking: an overlay of `Selecto.Domain.compose/2` adds to the `required_filters`
  of the domain, its `source` and its schemas. Before, another list replaced them and nil
  removed them, so an overlay could show rows that the base hides. Anything but a list is
  refused with `:invalid_domain_overlay`.
- Added: the domain check warns with `join_table_unfiltered` where a `through` without a
  condition reads a table on which a relation has such a filter.
- For adapters: the checks of `metadata.reference_conditions` have a new mode, `:hidden`. An
  adapter that lists its kinds itself needs `{:insert, :hidden}`, `{:update, :hidden}` and
  `{:upsert, :hidden}`; until then such a write is refused.
- Breaking, security: A named query that the domain declares (a CTE or a lateral) is
  joined to a tenant's row only within that tenant where the host limits the query to
  several tenants, or leaves the member without a limit. The member must be limited to
  one tenant, or select its tenant column and compare it with that of the row in its
  join. Else it is refused with `:missing_tenant_scope`; without any tenant it is
  always refused. Before, a row could stand beside a row of another tenant. A second declared tenant column that the host limits
  counts too. Tenants are compared by their bytes, so `a` and `A` are two.
  `Selecto.execute` and the other execute calls return the refusal as an error, and
  `to_sql` raises it.
- Breaking: a read of a tenant's table that the tenant of the query cannot be carried to
  returns its refusal. `Selecto.execute` and the other execute calls answer
  `{:error, %Selecto.Error{code: :missing_tenant_scope}}`, as for a query without its
  tenant, and `to_sql` raises `Selecto.Builder.ScopeRefusal`. Before, all of them raised
  `Selecto.PolicyViolation`: code that rescues it has to match the error instead.
- Breaking, security: in a domain with two tenant columns, such as `tenant_id` and a site in
  `writes.scope.tenant.field`, a host's limit on either one holds for every joined table and
  join table that has the column, whichever of them that table declares. Before, only the
  declared one was paired: a read limited to a tenant and a site showed the joined rows of
  the tenant's other sites. A read that the host limits to the tenant alone shows every site, as before.
  See [host scope](docs/tenant_scope.md#two-tenant-columns-in-a-query-of-its-own).
- Added, for the Explorer of `selecto_api`: a subselect takes fields that its rows lead to
  over left or inner joins of to-one associations. Each joined table keeps its own tenant
  limit. A right or full join is refused.
- Breaking: a filter that compares a date, or a time without a time zone, with a text that
  has an offset is refused with `:invalid_filter_value` in a read and `:invalid_value` in
  a write. A final `Z` is an offset too. Such a column holds no instant, and the databases
  differed in what they made of the offset. This holds for reads, for the filters of
  updates and deletes, and for guarding queries. Values that a write assigns are as
  before. Leave the offset out, or declare a column that holds instants as `utc_datetime`.
- Breaking, security: a bound of a write relationship that is there and cannot be read is
  `:invalid_domain` for every write of the domain, `nil` too: `min_items`, `max_items`,
  `max_rows` and `max_mutations`. Before, `nil` was no limit, and an odd `max_rows` or
  `max_mutations` was refused in a nested write only. `max_rows` in the `write` of a
  relationship is not read: write it beside `write`. Leave a key out where there is no limit.
- Fixed: `max_rows` of a write relationship holds. Before, a nested write with it was refused
  as `:invalid_operation`, whatever the number of rows.
- Security, breaking: a query without a tenant shows the related rows of each root row's own
  tenant only. Before, an order of tenant 1 showed an item of tenant 2 when one of its lines
  pointed to it: in joined fields, filters, `related_exists`, collections, nested collections
  and association aggregates. A table with a tenant that a path reaches through tables without
  one is now compared with the tenant of the root row, as a query with a tenant did already.
  A host that lists all tenants gets fewer related rows where stored rows mix tenants. A join
  or an aggregate over a whole table can take about twice as long; a query with a filter on the
  root is about as fast as before.
- Security, breaking: after `retarget` to a table with a tenant, a row counts only if its tenant
  matches too. Before, where each tenant has its own row 5, a query without a tenant, or with a
  list of tenants in a filter, returned the row 5 of the other tenant as well.
- Breaking: omit `writes.scope.tenant.required` or set it to `true`. Any other value
  is `:invalid_domain`. Every write needs a trusted value for each tenant column.
- Fixed: a custom join (`non_assoc: true`, or `Selecto.join/3` with `:source`) and
  `Selecto.join_subquery/4` take the path of a joined column in `on`, such as
  `%{left: "customer.region.id", right: "id"}`. The join at that path comes first in the SQL.
  Before, nothing joined it, and the database answered with an error unless another field
  of the query used it.
- Breaking: such a path has to name a join that the domain declares under `joins`; an alias or a
  part of a path is refused with `:invalid_domain`. It may not lead from a table that all
  tenants share to a tenant's. A table joined on it has to be described in the domain and shared
  by all tenants. A path in a declared query, CTE or VALUES is checked when the domain loads.
- Breaking: the `on` of an association's join may only repeat the association's key, as in the
  other runtimes. A domain with any other `on`, which was ignored, is refused with
  `:invalid_domain`. So is `Selecto.join/3` with one, which replaced the key and left out the
  association's `conditions`, or was ignored if the association had a `where`.
- Breaking: a query may not join on a column that the domain withholds, with `on`, `owner_key` or
  `related_key`, on either side. The keys that the domain declares for its joins and its named
  queries may still name one, and SQL text in `on` stays as written. Nor may a join that a query
  adds by the name of a table read or use a column that the domain withholds on that table:
  declare a computed column for it, or use a domain that does not withhold it. A table that the
  domain does not describe is read as before.
- Breaking: `hidden: true` and `internal: true` on a column of the source or of a schema withhold
  it from every query, as `redacted: true` does. Before, the interfaces left the field out and a
  host's own query could still read it. Declare a computed column to show or compare its value;
  `internal: true` on a computed column still closes it to the interfaces only. `filterable: true`
  no longer opens an `internal` column to filters, also in `Selecto.Domain.query_contract/1`,
  which now closes a field that the domain withholds in any way to every use.
- Security, breaking: a table function of `Selecto.lateral_join/5` (`:unnest`, `:json_each`,
  `:json_tree`, `:json_table`) checks a column that is named without a path. Before,
  `{:unnest, "secret_tags"}` read a withheld column of the root. A name that the root does
  not have is refused.
- Breaking: a named unnest in `query_members` whose array the domain withholds refuses the
  domain. Before, its use was refused.
- Breaking: a CTE or lateral in `query_members` that is written as data and selects a withheld
  column of its relation, or computes with one, refuses the domain when it loads. A column that
  the domain withholds on one path to the relation (`redact_fields: ["buyer.email"]`, or a mark on
  that name in `columns`) counts too: such a query names no path. Before, only its
  use was refused. `Selecto.Domain.drop_withheld_lookups/1` drops such a query from a narrowed
  domain. Its filters, groups, orders and correlations may use one; before, they could not. The
  key of a CTE's join has to be selected, so it cannot be a withheld column: a domain that has
  one is refused when it loads.
- Breaking, security: `identity_mappings` and `nested_outcomes`, in the metadata of a nested
  write, leave out the identity fields that the domain of the child withholds. Before, they told
  the stored values. The entries stay, with their `client_identity`. Do not withhold a key that
  the client needs to find its new row.
- Fixed: a function that a JSON domain declares works as one declared in Elixir. Before, its
  kind, types and call sites stayed text and its calls were refused. An unknown key, type,
  source or call site, and an unsafe `sql_name`, also in an overload, refuse the domain.
- Breaking: a read through a join table counts its rows as SQL does. A pair that the table
  holds twice gives the target twice, in a join, a list, a count, a group and a computed
  aggregate; before, it gave it once, so a computed sum could be too small. A related filter
  (`:related_exists`) still finds an owner once, and a list over more than one association still
  holds each row that the path reaches once. A unique key on the pair keeps both the same.
- Fixed: a caller's `:timeout` limits the whole call, for reads and for writes. Before, it did
  not hold for the statement that an adapter sends first for the columns of a table. An
- Breaking, security: an association that pairs its own tenant with a column of a table
  (`source_scope_key`, `target_scope_key`) says that this table has tenants, in every domain of
  a write: the row's own, the root's and those of all relationships. A foreign key to the table
  with `references.tenant_field: false`, or with another column, is refused with
  `:invalid_domain` (`:foreign_key_tenant_field_conflict`), also in a single write, a batch, a
  `Multi` and an upsert. Before, only the row's own domain counted, and only for `false`: an
  order could refer to another tenant's vendor. An `eq` condition of an association that
  matches the two, and a `where` on a column with the name of a tenant field, count as well.
  So does the table of the tenants itself: where `orders.org` is the tenant and an association
  takes it to `orgs.id`, a foreign key to `orgs` says `tenant_field: "id"`. The message names
  the right declaration. The domain check warns of a key that calls that table shared, and no
  longer of the right declaration.
- Fixed: `GROUPING`, an ordering and an aliased selection may repeat a grouped expression that
  holds values of the query, such as a computed column over an association. The values were
  bound again at each place, so PostgreSQL and DuckDB took each place for another expression
  and refused the query. Now they are bound once on a database with numbered placeholders.
  A nested statement, or raw SQL of a CTE, that repeats its own `$1` keeps it as one value too.
- Breaking: `to_sql` refuses the options `:pretty_print` and `:include_comments` with
  `:invalid_option`. They never had an effect. `pretty: true` formats the SQL.
- Fixed: the refusal of a named query that is not held to the tenant of its row says the name of
  the query (`member` in the details). It said the schema that the query reads.
- Changed: a collection of rows with a limit or a guard, on a database that cannot limit it, is
  refused as an unsupported feature (`unsupported_feature: :collection_limit`), so that an API
  can answer 501. Before, it raised an `ArgumentError`.
- Fixed: numbers, `true` and `false` can be results of `Selecto.Expr.case_when/2`, and its
  second argument can be left out. Before, a CASE with only such results had no type, and
  PostgreSQL and DuckDB refused the query; without a second argument the query was refused as
  one with an unknown field.
  adapter gives such a statement `Selecto.Executor.call_limit_options/0`; those for PostgreSQL,
  MySQL and MariaDB do.
- Added, for the Explorer of `selecto_api`: an internal selector that names a group of texts
  which the column takes as equal by the least of them, the same in every query over the
  same rows.
- Fixed: `SelectoUpdato.new(engine, timeout: 5_000)` limits the write. Before, the option was
  accepted and did nothing. A `timeout:` of `execute` or `run` counts instead. A batch has the
  shortest `timeout:` of its operations.
- Breaking, security: tenants are compared exactly on PostgreSQL and DuckDB too. In a tenant
  column of type `citext`, or with a nondeterministic collation, on PostgreSQL, and under
  `NOCASE`, `NOACCENT` or such a `default_collation` on DuckDB, tenants `a` and `A` were one:
  each could read, change and delete the rows of the other. Now the bytes are compared, as on
  MySQL, MariaDB and SQLite. Store and bind one spelling of a tenant id. A host's `!=`,
  `:not_in` and `:not` still follow the collation on these two, so no limit admits more rows
  than before. The SQL of a text tenant is longer, and counts and joins over very large tenants
  take about 25 to 65 % longer on PostgreSQL; a tenant declared as an integer or a uuid keeps its SQL. Needs the matching
  adapter. See [host scope](docs/tenant_scope.md#host-scope-is-compared-exactly).
- Breaking, security: a write never moves a row to another tenant. A host without
  an engine tenant could move an order of tenant 7 to tenant 8, and its lines and
  its product stayed with tenant 7. Such an update now finds no row
  (`:cardinality_mismatch`). Sending the unchanged tenant back works. An upsert changes
  only a row that has the tenant already, compared byte by byte: with the tenant in the
  conflict target and a column that ignores case, `ACME` took over the row of `acme`. An
  adapter that does not report `stored_tenants` refuses it with `:write_capability_missing`.
  An expression for the tenant is refused with `:tenant_mismatch`, and a null for a row that
  has one with `:cardinality_mismatch`. The host moves a row with its own SQL, or with a domain
  that does not declare the tenant. See [A row keeps its
  tenant](docs/tenant_scope.md#a-row-keeps-its-tenant).
- Fixed: a write whose filter names an association aggregate is refused with `:unknown_field`
  before it reaches the database, where it failed. So is a write that assigns or returns the
  value of a computed field.
- Fixed: a host for several tenants can insert rows where the tenant column is a `uuid` or
  ignores case, on PostgreSQL and DuckDB. Each insert was refused with
  `:query_rule_not_evaluable`; the tenant is now looked up in the list by its bytes.
- Breaking, security: each row refers only to rows of its own tenant, also where a host
  allows several tenants, such as `tenant_id` in 7 and 8, or sets no limit. Before, such a
  host could store an order of tenant 7 with a product of tenant 8. Such a write is
  refused with `:cardinality_mismatch`. A write for one tenant is as before.
- Breaking, security: a write is refused with `:invalid_domain` if an association joins
  the primary keys of two tables and the domain does not say whose the rows of the other
  one are. Before, a user could get the key of another tenant's `details` row. Write
  `"ownership": "owned"` on the association, `tenant_field` on the other table, or a
  foreign key with `"tenant_field": false`. If the other table declares its tenant, the
  write is held to it, now also where the association says `"cardinality": "many"`, and a
  refusal names the way out for tenants that number their own rows: `source_scope_key` and
  `target_scope_key`.
- Breaking: a relationship with `enabled: false` refuses writes with
  `:write_relation_mismatch`, also if it says `writable: true` or lists write modes. The
  `false` was ignored.
- Breaking, security: a write adapter names the kinds of reference checks that it makes in
  `reference_conditions`, such as `[insert: :stored, update: :stored]`. A write that needs
  another kind is refused with `:write_capability_missing`. Before, an adapter that reported
  `true` could store a row without a check that it did not know. `true` no longer covers the
  checks of a new row.
- Breaking, security: a row without a tenant column, below a row that has one, may refer to
  another table only if its own domain says which tenant column that table has, or that all
  tenants share it (`references.tenant_field: false`). An undeclared reference is refused with
  `:invalid_domain` (`:foreign_key_tenant_scope_undeclared`), and one that contradicts what the
  root's domain or another relationship declares for the table with
  `:foreign_key_tenant_field_conflict`. Before, a tenant's order line could refer to another
  tenant's vendor. A child that refers to a shared table has to say so now.
- Breaking, security: an update of only the field that chooses between two parents, such as
  `parent_type`, is refused with `:invalid_domain` if the domain does not say which tenant one
  of the two tables has, or if one association has no conditions. Before, a note could take
  another tenant's vendor as its parent, or none at all.
- Breaking, security: an undeclared reference of a row that has a tenant column is refused for
  every host: one that limits the tenant with `required_filters`, and one that gives no tenant
  at all. Before, only the tenant of the engine counted, and the row could refer to another
  tenant's.
- Breaking, security: a write that gives a key which `conditions` take to different tables, such
  as `parent_id`, and which is a declared foreign key, has to leave a row that one of the
  associations finds in the tenant. Otherwise it is a `:cardinality_mismatch`. Before, only the
  table of the foreign key was asked, and a note could name another tenant's vendor. An
  association without `conditions` that takes the declared key to another table, also one with
  only a `where`, refuses the write with `:invalid_domain`
  (`:foreign_key_relation_ambiguous`). See
  [constraints](docs/domain_schema_v1.md#constraints).
- Breaking, security: a write has to say to which of several tables such a key leads. A new
  row that gives the key without the field that chooses, such as `parent_type`, and a write
  that gives that field as an expression, are refused with `:invalid_domain`
  (`:foreign_key_condition_unknown`). Before, the write was not checked: the database's own
  default could make it a reference to another tenant's vendor. A constant
  `writes.fields.<field>.default` in the domain is written into the new row.
- Breaking: an update that only the guard of a reference keeps from its rows is a
  `:cardinality_mismatch`, also with `expected_cardinality: :many`. Before, it was a success
  with no rows. Needs the matching adapter.
- Breaking, security: the nested rows of a stored row have its tenant. Where both tables have a
  tenant column, a changed, deleted or saved child, a full set with `delete_missing` and the
  stored rows that a rule reads are compared with the value in the parent's row. Before, only
  the host's limit held them. A host that writes without an engine tenant, or for a list of
  tenants, could delete or change another tenant's rows that hold the same key. A child that
  names another tenant is refused with `:tenant_mismatch`, and one of another tenant that is
  stored is not found (`:cardinality_mismatch`). A parent whose row has no tenant is refused
  with `:missing_tenant_scope`, and so is a new child that names none where the engine has no
  tenant: before, the column took null or its default. Such a host names the tenant in each new
  child. Where both tables declare tenants and no column of the two pairs, the write is refused
  with `:invalid_domain`. See [the children of a stored row](docs/nested_composition_contract.md#the-children-of-a-stored-row).
- Added `possible_tenant_field` to the domain check for columns that may need a tenant declaration.
- Fixed: a required data rule on an update was refused with `:record_state_unavailable` or
  `:candidate_state_load_failed` if the table has a computed column, such as a count of its
  lines. The adapter was asked for that column as if it were stored. This held for nested
  updates and, on SQLite, for upserts too. A rule that reads a computed column is refused with
  `:required_data_rule_pending`.
- Breaking: MySQL and MariaDB refuse `hours_between` and `fractional_days_between` from or to a
  time without a zone (`naive_datetime`), if the query has a timezone other than UTC. They
  ignored that timezone: a day with a clock change had 24 hours, and a local time beside an
  instant was read as UTC. Dates were refused already. Leave out the timezone, or compare
  instants.
- Fixed: `docs/schemas/domain.v1.schema.json` now matches what the runtimes read, including
  `writes.operations.<op>.expected_cardinality`, `source.fts5_index`, `through` bridge objects,
  join `conditions`, `computed` value/aggregate forms, and missing top-level and write keys.
- Fixed: a JSON domain can declare `expected_cardinality` as `["exactly", 2]`, `["at_most", 5]`,
  `["at_least", 1]` or `["between", 1, 5]`. Before, only `"many"` was accepted and the others
  refused the domain with `:invalid_write_cardinality`.
- Breaking: a write that sets a required reference to NULL is refused with
  `:missing_foreign_key`, an update too. Before, the database decided.
- Breaking: a write that gives a value to a reference that the host fills
  (`source: {:context, key}`) is refused with `:foreign_key_source_mismatch`, also if it is
  the host's own value. Before, an equal value was taken.
- Breaking: a write is refused with `:invalid_domain` when a foreign key says with
  `references.tenant_field: false` that all tenants share a table, and an association pairs
  the tenant column of the source with a column of that table.
- Breaking: `required: true` in the `write` map of a relationship counts as it does beside
  it: an insert or upsert of the parent without a row of the relationship is refused with
  `:invalid_graph`. Two values that differ refuse the write with `:invalid_domain`.
- Fixed: an action on a table with two tenant columns takes the value of the second one from a
  limit of the host, as other writes do. It was refused with `:missing_tenant_scope`.
- Fixed: on MySQL, a CTE that no part of the statement reads is left out. Before, a value in it,
  such as the tenant, closed the connection with "Adapter execution failed".
- Fixed: on MariaDB, a set operation takes an operand that has a CTE. Before, it was a syntax
  error.
- Changed: on MySQL and MariaDB, a subquery with a limit or an offset in `IN`, `ANY` or `ALL` is
  refused with the reason `:unsupported_feature`. Before, the server refused it with error 1235.
- Fixed: the category `:fulltext_index_missing` of an adapter reaches the caller. Before, it
  became `:database_error`.
- Security, breaking: on a table with two tenant columns (`source.tenant_field` and another
  one in `writes.scope.tenant.field`, such as a tenant and a site), a reference was checked
  on one of them only. With `tenant_field: :site_id` and a scope on `tenant_id`, an order of
  tenant 7 could name a customer of tenant 8 at the same site. This held for single writes,
  batches, nested rows, actions and published writes, and where the foreign key named either
  column. Now a referenced table that lists both columns is held to both, each with its own
  value; one that lists a single one is held to that one. Where one of the values is missing,
  the write is `:missing_tenant_scope`. Newly refused with `:invalid_domain`
  (`foreign_key_tenant_scope_undeclared`): a reference by another key than the primary key of
  such a table, and one whose tenant column is neither of the two. A right reference that
  names the second column is accepted; it was refused. See
  [constraints](docs/domain_schema_v1.md#constraints).
- Breaking: a write is refused with `:foreign_key_tenant_field_conflict` where
  `references.tenant_field` names another column than the tenant column that the domain
  declares for the referenced table.
- Breaking: `require_filter` asks for a filter from the caller. The tenant, the domain's
  required filters and the host's own conditions limit an update or delete, but do not count:
  without another filter it is refused with `:missing_predicate`, an action with
  `:missing_required_filter`. Before, the tenant alone was enough, so one call could change
  every row of a tenant.
- Changed: a tenant is taken by a domain that reaches only tables shared by all tenants. It
  changes no row there, and still limits a nested query of a tenant's table. Before,
  `with_tenant(engine, 7)` raised, and a tenant given as a map was refused with
  `:missing_tenant_scope`. It is refused as before unless the domain describes every table
  that it names, join tables too, and nothing in it declares a tenant or a scope key or is
  called like the tenant's column. The same holds for what the host adds to such a query.
  Writes are refused as before without `writes.scope.shared`. See
  [tenant scope](docs/tenant_scope.md#a-domain-of-shared-tables-only).
- Security, breaking: a related filter on a shared root, with a tenant, is refused with
  `:missing_tenant_scope` where it goes through a table that the domain does not describe, or
  that has a field called like the tenant's and declares no `tenant_field`. Before, it matched
  the rows of every tenant in such a join table. Add a schema for the table, with its
  `tenant_field` if it has one.
- Security, breaking: a query with a tenant, and a public read, are refused with
  `:missing_tenant_scope` where they reach a join table that the domain does not describe, such
  as from an order to its tags, or over its product to those of the product. Before, they read
  the rows of every tenant in that join table: two tenants may have the same id, and one may
  link to the id of another. Add a schema for it, with its `tenant_field` if it has one, or
  scope keys that pair the tenant of the table before it with a column of the join table. Host
  code without a tenant reads as before.
- Fixed: a public read that is retargeted keeps the time limit of public reads.
- Fixed: a date that is compared with an instant starts at the first of two midnights, where
  a clock change repeats that. In Havana, `{"ended", {:gte, "2025-11-02"}}` left out the first
  hour of the day. A value with a time of day is the later one, as before.
- Added: `public_read_timeout`, an option of `Selecto.configure!/3` in milliseconds, limits a
  query that passed `Selecto.Tenant.require_read_boundary/2`. MySQL and MariaDB have 5000 by
  default; `0` is no limit. Such a query that runs out of time fails with `:query_timeout`,
  before `:query_error` or no code of its own.
- Breaking: a lookup with `rank: true` in a domain with a tenant is refused on SQLite with
  `:unsupported_feature`. Needs the matching `selecto_db_sqlite`.
- Added, breaking: an action with `confirmation: %{required: true}` is refused with
  `:action_needs_confirmation` until the host passes `confirmed: %{by: name, token: token}`
  with the token of a preview, and carried out only if its rows are still what the preview
  showed. Before, the declaration was a text for a dialog, and nothing checked it.
  `confirmation.show` lists the fields to show and compare. Needs PostgreSQL or SQLite. See
  [confirmation by a person](docs/confirmation.md).
- Fixed: a write with a row revision reads its row in the schema that the domain names. Before,
  it read the bare table name, so another schema on the connection's path could answer.
- Fixed: a strict query can rank a text search on PostgreSQL. Before, a lookup with
  `search: %{rank: true}` was refused with `:function_forbidden` for `to_tsvector`.
- Security, breaking: five more declarations that a write read wrongly. Loading is as before.

  | declared | before | now |
  | --- | --- | --- |
  | a relationship whose `parent_key` is not the parent's primary key, such as an order number | its rows were bound by the primary key, so a full set or a delta changed and deleted the rows of another order, also another tenant's | a nested write of it is `:invalid_domain` |
  | `references: %{tenant_field: nil}` on a foreign key | the table counted as shared, also where the domain declares its tenant column, and the id of another tenant's row was stored | `nil` declares nothing: the declared column holds, and without one the write is `:invalid_domain` (`foreign_key_tenant_scope_undeclared`) |
  | `references: %{tenant_field: false}` for a table whose `tenant_field` the domain declares | the same | a value for that key is `:invalid_domain` (`foreign_key_tenant_field_conflict`) |
  | a full set with `delete_missing`, where the child's own `operations.delete` is off or missing | the missing rows were deleted | `:write_operation_not_enabled` |
  | `writes.scope: false` or `writes.scopes: false` | no limit | every write is `:invalid_domain` |

  `writes.scopes: nil` beside `writes.scope` no longer hides the tenant of `scope`. For a table
  that all tenants share, say `tenant_field: false`; for a sync that deletes, enable `delete`
  in the child's domain. See [relationships](docs/domain_schema_v1.md#relationships) and
  [constraints](docs/domain_schema_v1.md#constraints).
- The JSON Schema of a published domain knows `through` and `conditions` of an association.
- Security, breaking: a domain in which one tenant's rows may reach another tenant is
  refused when it loads, in JSON and in Elixir, with `validate: false` too. Before,
  `Selecto.Domain.check/2` warned and the domain loaded. The error names the place and the
  way out; [the domain check](docs/domain_check.md#correcting-a-domain-that-no-longer-loads)
  says how to correct each. A domain without any tenant loads as before, unless it has both
  write scopes.

  | declared | code | to migrate |
  | --- | --- | --- |
  | a shared table leads to a tenant's table, by an association that a join uses or not, a join table, a `non_assoc` join or a query member | `:shared_to_tenant` | start from the tenant's table, declare the `tenant_field` of the first table, or put `ownership: :owned` on the association from its parent |
  | a join table that no schema describes, or whose definitions disagree | `:foreign_key_tenant_scope_undeclared` | add a schema for it, with its `tenant_field` if it has one |
  | definitions of one table with different tenant columns, or of which only one names it | `:invalid_tenant_field` | declare the same `tenant_field` on all; a self join is the usual case |
  | a tenant column that only `references.tenant_field` of a foreign key names | `:invalid_tenant_field` | add a schema for that table with its `tenant_field` |
  | a shared table that owns rows, or a table owned on one path and shared on another | `:invalid_relationship_ownership` | declare the tenant of the parent, or the same ownership on every association to the child |
  | owned rows without a tenant column, joined by a text key or by one without a declared type | `:owner_key_compare_undeclared` | put `key_compare: :same` on the association if both columns have the same collation, or declare the `tenant_field` of the rows; declare the types of both columns |
  | the same rows, if the two key columns are not of one kind: two integers, two texts, or the same type | `:owner_key_types_differ` | give both the same type, or declare the `tenant_field` of the rows |
  | a write relationship without `ownership`, or with an unknown word | `:invalid_relationship_ownership` | say `:owned`, `:join_only` or `:shared_reference` |
  | a `:join_only` relationship whose child is no join table | `:invalid_relationship_ownership` | describe the join table as the child |
  | both `writes.scope` and `writes.scopes`, or `tenant` of version 2 and `writes.scopes` | `:conflicting_write_scope` | keep `writes.scope`, or `tenant` |
- Security, breaking: a CTE, lateral or subquery of `query_members` that is written as a function
  is refused with `:missing_tenant_scope` when it is read, if the domain starts on a table that
  all tenants share and the function reads a tenant's table, with a tenant or without.
  As data it is refused when the domain loads. Start the domain on the tenant's table. A query
  that the host gives in place, such as `with_cte(query, "name", fun)`, is as before.
- Rows that a tenant's row owns may be the join table to another tenant's table: order
  lines, declared `ownership: :owned`, lead to items when `through` uses the same columns.
  The check no longer warns about it.
- Security, breaking: limits that a domain declares and that a write did not read now hold,
  or the write is refused. Reads and loading are as before.

  | declared | before | now |
  | --- | --- | --- |
  | `writes.operations.<op>.fields` | any field with a grant in `writes.fields` was stored | a field that the list leaves out is `:write_field_not_writable`; an upsert needs it in its own list and in that of `insert`, and what it updates in that of `update` |
  | `writes.scope` and `writes.scopes` with different contents | `scope` was ignored | every write is `:conflicting_write_scope` |
  | a second tenant column, such as a site, in `writes.scope.tenant.field` | an update or delete without a site changed the rows of every site of the tenant | `:missing_tenant_scope`, unless a condition of the host names the site |
  | a foreign key whose `source` is a key of the context | a value of the caller was stored when the host gave none, and the text keys of a JSON domain never matched the context | `:foreign_key_source_mismatch`; the value of the host is filled in |
  | `where` on a foreign key | not checked | a value for that key is `:invalid_domain` (`foreign_key_condition_unsupported`) |
  | `create`, `update` or `delete` in the `write` map of a relationship, beside `allowed_ops` | either one granted the operation | both must |
  | `write.max_mutations` | counted for `delta` only | counted for every nested write |
  | `max_rows` of a relationship | not read | a new parent, or a full set that deletes missing rows, may have that many rows; a write that adds rows to a stored parent is refused, as the others are not counted |
  | `cardinality` of an operation | not read | `:invalid_domain`: the key is `expected_cardinality` |

  A new row of a relationship no longer needs a value for a `required` foreign key that its
  parent fills. See [operations](docs/domain_schema_v1.md#operations) and
  [scope](docs/domain_schema_v1.md#scope).
- Fixed, breaking: `hours_between` and `fractional_days_between` count from and to a date
  in the effective zone: that of the query, else the host's, else the session's. The day
  of a clock change has 23 or 25 hours in America/Denver; before, it had 24. SQLite, MySQL
  and MariaDB cannot convert between zones and refuse such a date in a zone other than
  UTC with `:unsupported_feature`. Whole `days_between` and durations between two instants
  or two local times are as before.
- Security, breaking: a write is refused with `:required_data_rule_pending` when a required
  data rule or its condition reads a field that the write does not give and that the adapter
  cannot read. Before, the rule was left out, or judged without the value, and the write
  could be stored: with a rule `quantity > 0` that holds while `note` is `"open"`, an update
  of the quantity alone stored -1 in an open row.

  | write | where | before | now |
  | --- | --- | --- | --- |
  | an insert, also nested, that leaves out a field that a rule reads | DuckDB, MySQL, MariaDB, and compiling without a database | judged without the value | refused, as on PostgreSQL and SQLite if the field has a default |
  | a nested update that leaves out such a field | DuckDB | judged without the stored value | refused |
  | a sync that deletes missing children (`delete_missing`) under a rule for deletes | all databases | the rule was left out | refused |
  | a write under a rule about a collection with a condition on the parent | DuckDB; all databases when no children remain | the rule was left out | refused |
  | a single update under a rule for updates | DuckDB, MySQL, MariaDB | refused with `:upsert_rule_strategy_unsupported` | refused with `:required_data_rule_pending` |

  To migrate, give each field that the rules read, also as `nil`. For such a sync, take
  `delete` out of the operations of the rule. Advisory rules and rules for other operations
  hold up none of these writes. See
  [the domain schema](docs/domain_schema_v1.md#rules-that-read-other-fields).
- Security, breaking: a `:shared_association` (`:shared_reference`) permits no write. Before,
  `link_delta` accepted it, and `unlink` deleted the shared row itself: with tags shared by
  all tenants, one tenant could delete a tag that another one uses, and `link` inserted one.
  A nested write is now refused with `:write_operation_not_enabled` before any statement,
  and an action's collection patch with `:collection_patch_target_not_writable`, which also
  goes for `:derived` and `:deferred`. A collection patch adds and removes the rows of a
  `:join_association`, and no longer updates them
  (`:collection_operation_not_allowed_for_target`). To link and unlink, declare the link
  table: `ownership: :join_association` with the domain of its rows. See
  [relationships](docs/domain_schema_v1.md#relationships).
- Added: `Selecto.Domain.check/2` warns about a domain that may show the rows of one tenant to
  another: a path from a table that all tenants share to a tenant's table
  (`shared_to_tenant`), a join table that nothing describes, definitions that disagree about a
  tenant column, a tenant column that only a foreign key names, and unclear ownership. It
  also warns about keys on columns and in `writes` that Selecto does not know. The domains
  load as before, with the same SQL and fingerprints, but the warnings count for
  `mix selecto.domain.check --strict`. See
  [tenant paths](docs/domain_check.md#tenant-paths-and-unknown-keys).
- Fixed: `Selecto.Error.known_codes/0` lists all runtime error codes, so
  `Selecto.Error.normalize/1` keeps them as atoms instead of turning them into strings.
- Fixed: equal queries with a related-row filter (`Selecto.Expr.related_exists/2`) have
  equal SQL, so a cache of prepared statements finds them again. Before, every build had
  new names for the related relations.
- Fixed: a join whose `owner_key` is a field of another join, such as `"customer.id"` for a
  CTE, is refused as unsupported (`unsupported_feature: :joined_owner_key`). Before, it
  raised a `RuntimeError` about an invalid name, also from `Selecto.execute/2`.
- Fixed: a single upsert that meets its candidate and transaction rules is stored on SQLite.
  Every such upsert was refused with `:required_data_rule_pending`, because the adapter
  had approved the command before the last parts were added to it.
- Fixed: a new parent whose key the database gives can have children under a `unique_by`
  that names the parent key. The write was refused with `:required_data_rule_pending`.
- Fixed: a `temporal_delta` with `otherwise: "now"`, or between a stored time and the
  current one, works on SQLite, MySQL and MariaDB. It was refused with
  `:unsupported_feature`, because those databases have no time zones to convert to.
- Security, breaking: an upsert follows the data rules that name `insert`, `update` or
  `upsert`, and those that name no operation, whether or not the row exists. That goes for
  input, candidate, transaction and evidence rules, for their conditions and normalizers,
  for the `on` list of field rules, and for a parent's rules about a collection. Before, a
  rule for `insert` or `update` was skipped, so an upsert could store a row that both
  refuse. A nested upsert also skipped collection rules that name only `upsert`. An upsert
  is refused before anything is written where the stored row that a candidate, transaction
  or evidence rule needs cannot be proved, as it was for a rule that names `upsert`: with
  `:upsert_rule_strategy_unsupported` where the adapter has no strategy for it
  (PostgreSQL, MySQL, MariaDB, DuckDB), and with `:required_data_rule_pending` on SQLite
  where the row cannot be read. Use an insert or an update there.
  `Selecto.Rule.Evaluator` answers by the same rule for `operation: :upsert`. See
  [the domain schema](docs/domain_schema_v1.md#rules-for-an-upsert).
- Security, breaking: a nested upsert is refused with `:required_data_rule_pending` if an
  input normalizer changes the key by which its stored child was found. Before, the rules
  could check the row of the normalized key while the write changed the row of the
  submitted one.
- Breaking: a write or `Selecto.transaction/3` whose `COMMIT` got no answer fails with the
  code and type `:transaction_outcome_unknown` and the details
  `%{transaction_state: :unknown}`: the connection was lost, a time limit passed, or the
  server's error does not say what it did. The write may have been saved, so do not repeat
  it blindly. Before, `Selecto.transaction/3` gave the code `:commit_outcome_unknown`
  with the type `:connection_error` or `:timeout_error` and the details of that error, and
  a write gave what its adapter made of it. `:commit_outcome_unknown` is gone. A `COMMIT`
  that the database refuses has the error of that refusal, as before, and a lost
  transaction of a read is a `:connection_error`. Adapters build the error with
  `Selecto.Write.Error.transaction_outcome_unknown/0`. See
  [the write adapter protocol](docs/write_adapter_protocol.md).
- Security, breaking: a public read of a root that all tenants share is refused with
  `:missing_tenant_scope` when the host's query nests queries that are filtered to
  different tenants. Before, each of them was accepted for its own filter. The two
  queries of a recursive source, one on tenant 7 and the other on tenant 8, then gave
  rows of both; so did a union and two CTEs. Give every nested query the same tenant.
- Breaking: a join called `selecto_root`, at any depth, is refused on load with
  `:invalid_join_alias` unless it has an `alias`. That is the name of the root in SQL, so
  the database refused every query through the join.
- Fixed: a nested write may use a relationship called `root`. Before, it was refused
  with `invalid_graph`.
- Added: an association at any depth may say `ownership: :owned` (or `:composition`):
  each row of the child belongs to the row above it. A domain is refused when it loads,
  with `:invalid_domain` and the path, for any other value, an association that does not
  match the whole primary key of the parent, a join table (`through`), or a relationship
  of the same name that is a shared or join association. The word changes no query and grants no write. Before,
  `Selecto.configure/3` ignored the key, whatever its value, and
  `Selecto.Domain.validate_json/1` refused it as unknown. See
  [the domain schema](docs/domain_schema_v1.md).
- Security, breaking: a domain that names a tenant column in its write settings, but not as
  the `tenant_field` of the table itself, is refused on load with `invalid_tenant_field`.
  That goes for `writes.scope.tenant`, for `tenant_field` of a relationship and for the
  child's own domain there, at any depth, and for every definition of the table. Before,
  a read of such a related table also gave the rows of other tenants. A root read by the
  column of `writes.scope.tenant`; now it has to declare `source.tenant_field`. The
  message says which line to add. A relationship that names a tenant column for a table
  that nothing in the domain describes is refused as well.
- Security: a table counts as one whether its name has its database schema or not
  (`orders`, `public.orders`), wherever a domain or a write looks up its tenant column or
  the mark that all tenants share it. Before, such a domain could load with the tenant
  column on one of the two names only. See [tenant scope](docs/tenant_scope.md).
- Security: host code that reads without a tenant gets, through a join table, the related
  rows of each row's own tenant, as it does through a direct association. Before, a row
  of the join table that belongs to another tenant than the row it links was followed.
  Reads with a tenant are as before.
- Fixed: `between` on a column computed from an association, such as a count, compares
  the count. Before, the database refused the query.
- Fixed: the first engines of a VM can be configured at the same time. Before, two
  processes could each make the secret that marks Selecto's own selectors, and an engine
  with the lost one refused every query that reads a computed association column, with
  "invalid internal selector provenance", until it was configured again.
- Security, breaking: a public read on a root that all tenants share needs a tenant when
  it reaches a relation with a `tenant_field`. `Selecto.Tenant.require_read_boundary/2`
  still accepts such a root without one, and the query is then refused with
  `:missing_tenant_scope` where it reads a tenant's relation: in a selection, a filter,
  an order, a group, `related_exists`, a collection, a computed column, a nested query,
  a set operand, a bridge table or a retarget. Before, `products` joined to `orders`
  gave the orders of all tenants. Reads of shared relations only, reads with a tenant,
  and engines that did not pass `require_read_boundary/2` are as before. Co-domain
  lookups and canned pages follow it. See [public reads](docs/tenant_scope.md#public-reads-of-a-shared-table).
- Security: the join table of a `through` association is limited to the tenant also where
  its schema names the table with a database schema (`source_table: "public.orders"`, and
  `through: %{table: "orders"}`). Before, such a read gave related rows of all tenants.
- Added: `Selecto.Tenant.rehearse_read/3` runs such a read without a database, so that a
  route can refuse it before its first statement.
- Fixed: subqueries joined with `join_subquery` are checked for their tenants in the
  order they were added, so a refused query gives the same code in every run. Before,
  the order was that of the join names' atoms, and one query could be refused with
  `:missing_tenant_scope` in one run and `:tenant_scope_mismatch` in another.
- Security: on MySQL, a left join keeps all its conditions. MySQL can drop the
  conditions of a subquery in the `ON` of a left join (MySQL bug 113718, open in 8.0,
  8.4 and 9). A query limited to a list of tenants and then retargeted could so read
  joined rows of other tenants, and a join through a bridge table could ignore the
  bridge's `where` or, after a retarget, its tenant, also with one tenant. The list of
  tenants now has the hint `NO_SEMIJOIN`, and a left join through a bridge table is a
  `LEFT JOIN LATERAL`, which needs MySQL 8.0.14. The SQL for other databases is
  unchanged.
- Security, breaking: a child written through its parent belongs to the association.
  With `orders.open_lines` limited by `where: %{status: "open"}`, a nested write, write
  graph or owned sync through `open_lines` refuses to insert a closed line, to close
  one, and to update or delete a closed one, with `:cardinality_mismatch`. The same
  goes for `conditions`, which are compared with the parent's row. Before, all of these
  were done, and a full set with `delete_missing` deleted the closed lines that it did
  not list; now it leaves them alone and its rules do not count them. Write such a line
  through an association that takes it, or alone. Associations without `where` or
  `conditions` are as before. An adapter without `reference_conditions: true` in its
  write capabilities refuses these writes with `:write_capability_missing`. See
  [foreign keys](docs/domain_schema_v1.md#constraints).
- Added for `selecto_repo`: an adapter may get the predicate `{:member, {:field, field},
  members}` in an update or delete of a graph, which limits its rows to those that a
  query returns. The PostgreSQL and SQLite adapters write it. Another one refuses it.
- Fixed: an update that changes what the conditions of a note's parent read, where that
  parent is a row of the same table, is checked against the rows as the update leaves
  them. Before, PostgreSQL compared the old rows, and SQLite rows of which some were
  changed already, so the answer could depend on their order.
- Fixed: `mixed_tenant_scopes` is a known error code, so a `Selecto.Error` made with it
  has the atom. Before, `error.code` was the text `"mixed_tenant_scopes"`.
- Fixed: the JSON Schema of a published domain
  (`docs/schemas/published-domain-json.v1.schema.json`) has the root keys
  `database_schema` and `path_aliases` and the column key `aggregatable`, which the
  loader takes. Before, a valid domain with one of them failed the schema.
- Fixed: that JSON Schema takes a computed field of the kind `expression`, and a `where`
  of an association with `["ne", ["field", other]]`, as the loader does. Before, a valid
  domain with one of them failed the schema.
- Security, breaking: `hidden`, `internal` or `redacted: true` on a name in the domain's
  own `columns` withholds that field, as the same name in the domain's `redact_fields`
  does. With `columns: %{"buyer.email" => %{hidden: true}}`, `buyer.email` is an unknown
  field in every query and in `Selecto.available_fields/1`; `seller.email` stays. Before,
  the mark did nothing in a query. A computed column over the field stays allowed.
- Breaking refusal: a marked name in `columns` that is no root field and no full
  association path, such as `"customers.email"` with a schema id, fails the
  configuration with the message for a wrong name in `redact_fields`. So does a mark on
  a field that a lookup names. Before, the domain loaded and the field stayed readable.
- Fixed: `Selecto.Config.Overlay.merge/2` puts the path of a joined field in an overlay's
  `columns` into the domain's own `columns`. Before, it became a column of the source
  that no field has.
- Security, breaking: where `conditions` of associations take one key to different
  tables, as `parent_type` does for a note on a customer or on a vendor, a write may no
  longer leave a row that contradicts them. Below customer 5, a note of type `"vendor"`
  is refused, and so is an update of the type alone when the tenant has no vendor 5.
  Before, both were stored, though vendor 5 could be another tenant's or missing. The
  refusal is `:cardinality_mismatch`. A single association with conditions is as before.
  An adapter that does not report `reference_conditions: true` in its write
  capabilities, such as an older one, cannot make this check: such a write is refused
  with `:write_capability_missing`. See
  [foreign keys](docs/domain_schema_v1.md#constraints).
- Fixed: a nested upsert finds the stored row when its entry leaves out the tenant field
  of the conflict target, which the bound tenant gives. Before, it was an insert and
  failed with `:native_constraint_violation`.
- Fixed: `:lag` and `:lead` with a default run on MariaDB, as
  `CASE WHEN LAG(1, n) OVER w IS NULL THEN default ELSE LAG(field, n) OVER w END`. Before,
  the server refused the statement. A stored `NULL` stays `NULL`, as on the others.
- Security, breaking: a domain that marks a table with `writes.scope.shared` and declares
  a tenant column for the same table in another part, such as a schema or a nested
  domain, is refused with `:invalid_domain`. `Selecto.configure!/3` refuses it too, also
  under `validate: false`, as it now does a mark beside the source's own tenant. Before,
  the domain loaded, and an engine of tenant 7 could change the rows of tenant 8. Remove
  the mark or the tenant column; the message names both. See
  [a table that all tenants share](docs/tenant_scope.md#a-table-that-all-tenants-share).
- Fixed: a relationship of `writes.relationships` may state `unique_by` beside its other
  keys, as `unique_by: [[:sku]]`, and no longer only inside `write`. Before, the domain
  was refused with "relationship unique_by is not enforced", which it is: after a nested
  write no two rows of the parent may agree in a group, stored rows that the write does
  not name included. Groups that are empty or name no field of the child are refused.
- Fixed: `unique_by` finds a stored value again that a write gives in another form: a
  timestamp, date, time, integer, float or UUID given or stored as text. Before, SQLite
  accepted a second row with the same timestamp. Text that is no value of such a column
  is refused with `:required_data_rule_pending`. In a full set with `delete_missing`, a
  new row may take the values of the row that it replaces.
- Fixed: `Selecto.array_select/3` works when nothing else is selected, and adds the join of
  the column that it names. Before, the statement had an empty `FROM`. Several operations of
  `json_select` or `array_select`, and a window function, work alone too.
- Results change: a path into a JSON column has the type that the `schema:` of the
  column declares for it. `{"metadata.n", {:gt, 5}}` compares numbers, and `sum` and
  `order_by` take them as numbers; booleans, dates and times likewise. Before, the
  declaration was dropped: 10 was less than 5, and the value was selected as text. A
  filter value that is not of the type is refused. On PostgreSQL a read fails when a
  row holds something else there, such as `"n/a"` for an integer.
- Fixed: `nil`, `:not_null`, `{:not_in, list}` and the text operators take a path into a
  JSON column. Before, they raised `BadMapError`.
- Results change on PostgreSQL: a related list with one decimal field and no other
  (`format: :json_agg, fields: [:price]`) holds strings, as in a list with more fields.
  Before, it held JSON numbers, which decoders read as floats and so lost digits.
- Security, breaking: a nested write checks the references of the field that a child
  takes from its parent. Before, a line that took its `order_id` from its order was not
  held to another table which that number also refers to. A row that is missing there or
  belongs to another tenant is now refused with `:cardinality_mismatch`, and a reference
  whose tenant is not declared with `:invalid_domain`, as when the field is assigned.
- Security, breaking: a primary key that the database makes is checked against the
  tables that share it. Before, a new profile could get the `id` of another tenant's
  user. It is refused with `:cardinality_mismatch`. Such a command has a guard with
  `generated: true` in `metadata.foreign_key_guards`; an adapter that does not know it
  refuses the write. Needs the matching database adapters.
- Fixed: a nested upsert that updates a stored row no longer fails with
  `:invalid_foreign_key_guard` when a reference is assigned that the update leaves alone.
- Breaking: an array column refuses, with `:invalid_value` and before anything is sent,
  an element that is none of its type, such as `"x"` for an integer array, and a value
  that is no array. Before, PostgreSQL failed with `:execution_failed`, and SQLite
  stored them.
- Results change on SQLite: `UNION`, `INTERSECT` and `EXCEPT`, their `order_by`,
  `nullif`, a simple `case_select` and `DISTINCT` inside an aggregate compare
  timestamps as times, as filters, sorting and grouping do. Before, they compared the
  stored text, so `2026-01-12 00:00:00` and `2026-01-12T00:00:00Z` were two values. A
  row of a set result shows the text of the left operand; a distinct aggregate shows
  ISO text. `nullif` and `case_select` refuse a value that is no time beside a
  timestamp.
- Fixed: `{:json_agg, field}` in `select` uses the JSON function of the database, and
  `{:json_object_agg, key, value}` is accepted there. Before, only `json_select` did so:
  on SQLite and MySQL the first failed in the database, and the second was read as an
  aggregate with a filter everywhere.
- Fixed: `json_object_agg` in `json_select` names its columns with their table and adds
  the join of the value.
- Fixed: on PostgreSQL a decimal in a related list is a string also when `fields:` names
  it by text and the domain keys its columns by atoms, or the reverse. Before, it was a
  JSON number, which decoders read as a float.
- Fixed: a path into a `:jsonb` column (`"metadata.warehouse.zone"`) is a field, as into a `:json` one, in `select`, filters, `order_by` and `group_by`. Before, it failed with `Join 'metadata' not found`.
- Results change: where a join and a `:json` column have the same name, a path in front of which the name stands is the join's field. Before, `metadata.zone` read the JSON column and hid the field of the join.
- Fixed: the `order_by` of a window takes `:asc_nulls_first`, `:asc_nulls_last`, `:desc_nulls_first` and `:desc_nulls_last`, and so `Selecto.Expr.desc_nulls_first/1` and its siblings. Before, it was refused with `Invalid order_by specification`.
- Security: the stored row that a data rule or a row revision reads before an update is read under the conditions of the write exactly, also on a column whose collation takes different tenants as equal. `Selecto.Write.RecordRequest` has a new field `metadata`, that of the command, by which an adapter compares. Before, on SQLite, a rule's outcome could tell what a row of the tenant `"ACME"` held to one of `"acme"`. Needs the matching `selecto_db_sqlite`.
- Fixed, security: in `Selecto.Domain.compose/2`, `redact_fields` and `hidden_fields` of an overlay's schema, and `hidden_fields` of its source, add to those of the base. Before, they took their place: with `ssn` listed for `people`, an overlay that listed `name` made `owner.ssn` readable. The lists in the `overlay_fragment/2` of an extension add to the overlay's `@redactions` and to those of other extensions too, and so do those given to `Selecto.Extensions.deep_merge/2`.
- Changed: `Selecto.Domain.validate/1` reports a lookup over a withheld field (`:choice_source_redacted_field`, `:co_domain_redacted_field`), as `Selecto.configure/3` does. Before, it answered `:ok`, so a domain could be published that no query could then use.
- Fixed, security: a column that a query defines in the `:fields` option of `Selecto.join/3` or `Selecto.join_parameterize/4` cannot read a column the domain withholds. Before, `fields: %{"leak" => %{select: {:field, "ssn"}, ...}}` returned a redacted `ssn`, and so did a field of a declared join with `field: "ssn"`. The first now fails as `ssn` itself does (`Field 'ssn' not found`), the second raises `ArgumentError`. To show such a value, declare the column in the domain, as a computed or custom column. Computed and custom columns of the domain are unchanged.
- Breaking refusal, security: `Selecto.Config.Overlay.merge/2` raises `ArgumentError` for a key of an overlay's `source` other than `associations`, for a section that is not a map, and for an overlay that is not a map. Before, they were dropped without an error, so `source: %{redact_fields: [:ssn]}` left `ssn` readable. Write `redact_fields` and `columns` as sections of the overlay itself.
- Fixed, security: `redact_fields` and `hidden_fields` of an overlay's schema add to the base schema's list. Before, they took its place, so an overlay that withheld one more field showed those the base withheld.
- Breaking refusal, security: a domain with a choice source, a column `reference` or a co-domain that names a field it withholds (redacted, hidden or `internal`) fails the configuration, also under `validate: false`, with the code `:choice_source_redacted_field` or `:co_domain_redacted_field`. Before, it was configured, and a host that answered the lookup handed out the field's values. Name a field that readers may see, or remove the lookup. A host that withholds more fields for one role or request calls the new `Selecto.Domain.drop_withheld_lookups/1` first; without it such a role now loses the whole domain. See [Withheld fields](docs/domain_schema_v1.md#withheld-fields).
- Fixed, wrong order: a query with `ROLLUP` is ordered by the outputs that its `order_by` names. Before, unless the first ordering was a position, the first ordering sorted by the first column, the second by the second, and so on, whatever they named. It affected PostgreSQL before 18, where the rollup is ordered outside the query that computes it. When an ordering names no selected output (`region`, with only the total selected), the rollup is ordered by the expression itself.
- Breaking refusal: a field of a nested join is named by its full association path only. Before, `last_order.title` also worked for `buyer.last_order.title` where no other join had the id `last_order`, so a new join in a domain could change what a stored query meant. The short name is an unknown field now, in queries and in the domain's own lists, and `Selecto.available_fields/1`, the contract and `Selecto.Domain.Choices` no longer have it. `Selecto.retarget/3` takes a nested join by its path as well: `"buyer.last_order"`, before also `"last_order"`, which is refused with `:unknown_association` and a message that gives the path. The SQL `alias` of an authored join is no name of its fields either. Write the full path, or declare the short name: `path_aliases: %{"last_order" => "buyer.last_order"}`. A name of one join (`buyer.name`) stays as it is.
- Added: `path_aliases`, short names that a domain declares for association paths. With `path_aliases: %{"manager" => "assignee.manager"}` a query may name `manager.name` for `assignee.manager.name`. A name becomes the full path before any rule of the domain applies, and results carry the full path. `Selecto.full_path/2` and `Selecto.path_aliases/1` give them, and `defpath_alias` declares one in an overlay. An alias that could mean anything else, or that the domain uses in its own lists, refuses the domain. See `Selecto.PathAliases`.
- Fixed: `{:ref, path}` and the row sets of `json_rowset/3` and `json_table/3` take a field of a nested join by its full path. Before, `{:ref, "assignee.manager.id"}` was written into the SQL as it stands, which the database refused.
- Fixed, security: a custom column of a join is no field under the join's name, also where it has a `select`. Before, `joins.owner.custom_columns."ssn"` with a masking `select` made a withheld `owner.ssn` readable without the mask, and `owner.low` of a custom column `low` failed in the database. Name the custom column by its own name, which `Selecto.available_fields/1` now lists: `maker_display`, before `maker.maker_display`.
- Fixed: `<id>_list` of a tagging join can be selected, and so can `{:string_agg, field, delimiter}` in a query. Before, the delimiter was read as a filter and the query raised `Unrecognized filter structure (type: binary)`.
- Breaking refusal, security: `Selecto.Config.Overlay.merge/2` raises `ArgumentError` for an overlay key whose spelling would be ignored: a merged section written as a string (`"redact_fields"`, `"columns"`, `"schemas"`), and any key, at any depth, that is a string where the base domain has the atom or the other way round (`"required_filters"` beside `:required_filters`, `schemas.people."redact_fields"`). Before, the entry was dropped without an error, so a field stayed readable and a required filter did not apply.
- Changed: a computed column (`kind: :expression`, `:predicate` or `:association_aggregate`) or a custom column that reads a withheld column of its own or a joined relation works, in every place a query takes a field. The domain's author decides what it shows, such as a masked number. The withheld column stays unknown under its own name. Before, a query that named such a column failed with `Field 'ssn' not found`, except where `field` or `select` was a plain name or SQL text. A measure in `ratio_measures` that sums a hidden, internal or withheld column works too; before, it refused the domain. The `display_fallback: :dimension_key` of a star dimension over a withheld owner key works in the same way. An aggregate that a query writes over a withheld column is still refused.
- Fixed, security: a custom column of a join with a `field`, such as `joins.owner.custom_columns.tax_no` with `field: "ssn"`, is known by its own name alone. Before, it was also registered as `owner.ssn`, so a withheld `ssn` was readable under its own name.
- Fixed: a runtime overlay's `redact_fields` (and `@redactions` of the overlay DSL) accept the path of a joined field, which withholds that path only, as in a domain. Before, `"buyer.email"` was read as a source field and the domain was refused.
- Fixed, wrong values: a computed column of a joined relation and `<id>_display` of a star dimension read the join they belong to, whatever the `field` of its association says. Before, they read the join named by `field`: `buyer.loud` of an association `buyer` with `field: :seller` returned the seller's value, and with a `field` that is no join, or on a `through` list, the query failed in the database. This is the same in every adapter.
- Breaking, shows more fields: a joined field in the domain's own `redact_fields` withholds the path it names and no other. With `redact_fields: ["buyer.email"]`, `seller.email` and `buyer.partner.email` are fields although all three read `customers`. Before, the entry withheld the column on every path to that relation, while the published lists still showed the others. To withhold it everywhere, list it in the relation: `schemas.customers.redact_fields: ["email"]`, or `redacted: true` on the column. The rule is the same in filters, order, groups, aggregates, functions, related-row filters, collections, retargeted queries, join conditions, ratio measures and co-domains.
- Breaking refusal: an entry of the domain's own `redact_fields` that names a relation by its schema id (`"customers.email"` where the association is `buyer`) fails the configuration, also under `validate: false`; the message names the relation's own `redact_fields`. Before, it withheld the column on every path. Where an association has the id of its relation, the entry is that association's path.
- Breaking refusal, security: the names that a join adds for a withheld column are unknown fields, as the column itself is, in every query and in `Selecto.available_fields/1`: `<id>_display` and `<id>_facet` of a star or snowflake dimension, `<id>_list` and `<id>_filter` of a tagging join, and `<id>_path` and `<id>_path_array` of a hierarchy whose `id_field` or `parent_field` is withheld. Before, under `redact_fields: ["customer.name"]` a star dimension `customer` still returned the names as `customer_display`. A column that the domain's author declares under such a name stays.
- Changed refusal: a co-domain lookup whose definition returns or searches a field that the target withholds, or does not have, is refused with a `Selecto.Error` of the code `:invalid_co_domain`: `Selecto.CoDomain.lookup/5` returns it and `plan/5` raises it. Before, both raised an `ArgumentError`, which said that the field is not in the projection. No value was returned.
- Breaking refusal: a domain with `hidden_fields` beside its `source` fails the configuration, also under `validate: false`, as a domain loaded from JSON did before. Before, a domain map with it was accepted and every interface returned the fields. Put the list in the `source`, or in the schema that has the field, or use `redact_fields`, which withholds a field from every query.
- Fixed: `Selecto.retarget/3` to a nested join whose name another join has too reaches that join. Before, beside a root join `manager`, retargeting to `"assignee.manager"` returned the rows of the root's manager, and with two nested joins `manager` it failed with an unknown field.
- Breaking refusal: a joined field's path reads only the joins it names. Before, a nested join also answered to a path that named it twice: where `assignee` has the nested join `manager` and no further one, `assignee.manager.manager.name` and `manager.manager.name` read the assignee's manager. They are refused as unknown fields now, and so are the SQL aliases that Selecto generates for nested joins of one name (`_selecto_join_0.manager.name`) and an authored join `alias` in front of a nested join's name. Declare the third join to read the manager's manager. The full path of a join that shares its name with another is now an available field, and the suggestions of an error name it.
- Added: a domain can say that all tenants share its table, with `writes: %{scope: %{shared: true}}`. An engine with a tenant may then write it, without a tenant condition. Before, every such write was refused with `:missing_tenant_scope`, also where the database context has to name the engine's tenant; without the mark it still is, and the message names both ways out. Below a shared root, a nested child without a `tenant_field` needs the mark in its own domain. The mark must be `true`, and beside a tenant field or `tenant_required` it is `:invalid_domain`. `Selecto.with_tenant(engine, 8)` takes such a domain. Reads do not change. See [a table that all tenants share](docs/tenant_scope.md#a-table-that-all-tenants-share).
- Added: `defwrite_shared` and `defwrite_may_leave` in `Selecto.Config.OverlayDSL`, for `writes.scope.shared` and `writes.scope.may_leave`.
- Security: a condition of a query given to `SelectoUpdato.enforce_query/3` with `host_scope: true` compares text exactly, also when another query that guards the same write has an equal filter of its caller's. Before, on SQLite, MySQL and MariaDB, the host's condition was compared under the column's collation then, and an update or delete reached rows of `"OPEN"` under a limit to `"open"`.
- Breaking refusal: a query on another connection than the one it is combined with or nested in is refused with `:connection_mismatch` before any SQL, in set operations, CTEs, joined, lateral, `IN` and `EXISTS` queries. Before, the whole statement ran on the outer query's connection, so `Selecto.union/3` of a PostgreSQL and a SQLite query read PostgreSQL's table for both. The same connection, repo, pool or name given twice is one connection, and a query moved to another one with `Selecto.with_runtime_connection/2` takes its nested queries along. Two sets of options for a database in memory are two databases.
- Results change on SQLite: columns declared as a date-time compare by time in every form that SQLite holds as text, with a `T` or a space, with or without seconds, fractions or an offset, in filters, joins, `order_by`, `group_by`, `count_distinct`, `min`, `max`, `greatest`, `least` and windows. Before, the text was compared, so `{"at", ~U[2024-01-01 00:00:00.000000Z]}` missed a stored `2024-01-01T00:00:00`. An offset counts for `utc_datetime` and is ignored for `naive_datetime`, as on PostgreSQL. Text that is no time matches no comparison and no negation of one. Needs the matching `selecto_db_sqlite`.
- Fixed: a computed column of a joined query keeps its name, whichever way it is given: `{:as, {:sum, "total"}, "spent"}`, `Selecto.Expr.as/2`, or the `as:` of a window function. Before, `Selecto.join_subquery/4` accepted the query, and `s.spent` was not found or failed on every database.
- Fixed: `Selecto.Expr.window/3` and `{:window, call, options}` select what `Selecto.window_function/4` does, alone and as an operand of another expression, with the window's options given directly or in `over:`. Before, the options were taken for a filter and the query was refused or failed on every database. Its fields, filter and frame are checked as those of `window_function/4` are.
- Fixed on SQLite: JSON inside a JSON document is a value of it. Before, a field declared `:json`, `:jsonb` or an array was a string that held more JSON (`"tags":"[1]"`, now `"tags":[1]`) in the collections of `Selecto.subselect/2` and in `{:json_agg, field}`. Stored text that is not JSON stays a string. Needs the matching `selecto_db_sqlite`.
- Breaking refusal, security: an updated row has to stay within the required conditions of the host, in single, batch, nested, direct and action writes. Before, under `required_filters: [{"status", "open"}]` an update could set `status` to `"closed"` or NULL, and so move a row out of what the host allows. Now it is rolled back with `:query_rule_violation`. A domain that means it lists the field: `writes: %{scope: %{may_leave: [:status]}}`. That also frees such an update under a `host_filter/2` or the `required_filters` of `with_tenant/2`, which were binding before. An update that assigns the primary key, or of a relation without one, is refused under any required condition, as under a tenant before. See [how to find the updates affected](docs/tenant_scope.md#an-update-that-would-leave-a-condition).
- Fixed: `required_filters` in the domain of a nested relationship work in a domain loaded from JSON. Before, `Selecto.Domain.load_json/1` and `SchemaV2.to_runtime/1` converted the root's alone, so every nested write under `[["region", "eu"]]` was refused with `:query_rule_unsupported_predicate`.
- Security: a filter on a joined relation's tenant column in the `required_filters` of a domain whose own table has no tenant, such as `{"items.tenant_id", 10}` on labels, holds for every relation with a tenant that the query reaches. Before, it held in that join alone, and `related_rows`, `related_exists`, an association aggregate or a join of another relation read every tenant's rows. Breaking refusal: under such a filter that names no ids, as `{"items.tenant_id", {:!=, 20}}`, these reads are refused with `:missing_tenant_scope`.
- Security: a write keeps the `required_filters` of its engine's domain when it was built from another domain of the same table, in `SelectoUpdato.execute/3`, `Multi`, direct and nested writes. Before, an engine whose domain requires `{"tenant_id", 10}` updated and deleted rows of tenant 20 for an operation built from a domain without that filter. Such a write now ends with `:cardinality_mismatch`, as for a missing row, an insert outside with `:query_rule_violation`, an upsert with `:query_enforcement_unsupported_operation`, and any write whose domain has no column for the filter is refused.
- Breaking refusal, security: a row that has the primary key of a tenant's row, such as a profile with the `id` of its user, cannot take the key of another tenant's row (`:cardinality_mismatch`). Before, tenant 7 could insert the profile of tenant 8's user. A key that no row has is accepted. Where each tenant has its own rows of the key, pair the tenant columns in the association with `source_scope_key` and `target_scope_key`. Needs the adapter release that knows such a guard. See [domain schema](docs/domain_schema_v1.md).
- Security: a nested child without a tenant column of its own is looked up under its parent, at every depth, before a data rule or a row revision reads it. Before, a rule could judge the stored child of another tenant's order, on PostgreSQL directly below the root and on every database further down, so the error told what it stored. Now it is that of a missing child, `:cardinality_mismatch`.
- Breaking refusal, security: a query given to `SelectoUpdato.enforce_query/3` that nests a query of a tenant beside one without is refused with `:missing_tenant_scope`, as the same read is. Before, it guarded the write.
- Breaking refusal, security: once the host limits one nested query of a statement to a tenant, every other nested query that reads a tenant's relation must be limited to it too, beside it, around it and in every operand of a set operation, and so must the tenant relations that an outer query without a tenant joins. Otherwise the statement is refused with `:missing_tenant_scope`, or `:tenant_scope_mismatch` for another tenant, before any SQL. Before, only the queries inside a limited one were checked, so a CTE, subquery join, `IN`, `EXISTS` or LATERAL query beside a limited one, and a plain operand beside one that nests it, read every tenant's rows. The table of an outer query without a tenant is read as before. A filter on a joined relation's tenant column in the `required_filters` of a domain counts as such a limit. Bind each query with `Selecto.with_tenant/2`. See [the whole statement](docs/tenant_scope.md#the-whole-statement).
- Fixed: a set operation takes a column of a joined CTE whose fields are inferred. Before, its unknown type `any` was refused with a `SchemaError` beside every declared type.
- Changed refusal: a map, list or tuple assigned to a scalar column, or a map as an element of an array of scalars, is refused with `:invalid_value` before any statement is sent, in inserts, updates, upserts and nested writes. Before, only the driver refused it, with `:execution_failed` or `:transaction_failed`, and SQLite stored the list `["x"]` in any column as the text `x`. JSON columns take maps and lists as before. Declare a `jsonb` or array column with its own type to keep writing such values.
- Security: a write under a host's limit that groups conditions, such as `{:or, [{"site", "acme"}, {"site", "beta"}]}`, compares each of them exactly, also when the caller filters by one of the same conditions. Before, on SQLite, MySQL and MariaDB, that caller's condition loosened the host's to the column's collation, and an update or delete reached rows of `"ACME"` that a read did not show. Needs the adapter release that tells them apart.
- Security: a data rule on a nested collection (`rules:` with `count` or `unique_by`) sees only the children inside the tenant and the host's limits. Before, on PostgreSQL, it also counted another tenant's children of the same parent, so it refused allowed writes and showed that they exist.
- Results change: an insert that a query limits compares text in the query's ordinary filters under the column's collation, as reads, updates and deletes do. Before, on SQLite, MySQL and MariaDB, inserting `"ACTIVE"` under the filter `{"subject", "active"}` on a case-insensitive column was refused with `:query_rule_violation`. The tenant and the host's limits stay exact.
- Fixed: a child collection with `min_items`, `max_items` or `unique_by` in a tenant's write can be checked on an adapter that limits the loaded children itself, as SQLite does. Before, every update was refused with `:required_data_rule_pending`.
- Security: the name in a `{:ref, name}` that a filter compares with is validated as a selected field is, at any depth, and written quoted. Before, it went into the SQL as given, so `{"name", {:ref, "name) or 1=1) --"}}` changed the query and `{"name", {:<=, {:ref, "secret"}}}` read a redacted field, also in strict mode. Breaking: SQL text in a `{:ref, ...}`, such as `"lower(selecto_root.org)"`, raises `ArgumentError`; use a selector on the filter's left side. A strict query refuses a reference to a relation that it does not have, except `selecto_root.field` in a LATERAL query, which is checked against the outer query's fields.
- Security: strict mode refuses SQL text as the body of `{:exists, ...}` and of `{:subquery, :in | :any | :all, ...}`, with or without parameters. Give a `%Selecto{}`.
- Breaking refusal, security: strict mode calls only a built-in list of value functions and those that the domain registers in `functions`. Any other name in `{:func, name, args}` raises `Selecto.PolicyViolation` with `:function_forbidden`. Before, a strict query could call `query_to_xml` or `pg_read_file`. Selectors that the domain itself declares are not limited.
- Security: on MySQL and MariaDB, text with a backslash is bound as a parameter in literal selectors and VALUES rows, and escaped in JSON_TABLE paths. Before, a backslash before a quote ended the literal early.
- Security: `redact_fields` withholds a field however its name is spelled, as an atom or a string, and the domain's own top-level `redact_fields` is applied by `Selecto.configure/3`; it takes `"association.field"` for a joined schema. Before, `["secret"]` beside the field `:secret` withheld nothing. Breaking: a name that no field declares fails the configuration, also under `validate: false`.
- Breaking, security: a result is cached only for a query with a tenant or with the `:cache_namespace` option, and the key names the adapter, the connection or repo, and the tenant. Before, equal SQL on two databases, or for two tenants kept apart by their connection, shared one entry. Without either, `cache: true` runs the query and caches nothing.
- Breaking, security: a map such as `%{"$mutation" => "field", "name" => "cost"}` in a write is data and no longer an expression, since request parameters can hold one: a scalar column refuses it and a JSON column stores it. Build expressions with `SelectoUpdato.Mutation`, or convert a trusted map with `Mutation.from_map/1`.
- Security: a write's expression cannot read a withheld field, a caller's filter or a guarding query cannot name one, and `returning` cannot return one (`:redacted_write_field`). `returning: :all` leaves withheld fields out. Required filters of the domain and the host may still name them.
- Breaking refusal, security: an association that declares no `cardinality` is to-one for the check of its owner key against the trusted tenant, with or without conditions, also when its related key and the target's tenant field make up the primary key (`[:tenant_id, :id]`), or the key is a list of one. Before, it counted as to-many, and another tenant's id was stored. Declare `cardinality: :many` for one that is not a reference. Reads are not changed.
- Breaking refusal, security: the owner key of a to-one association with `where` or `conditions` is checked against the trusted tenant when its related key is the target's primary key, alone or beside the target's tenant field (`[:tenant_id, :id]`), as without them. Before, any such association was taken for a lookup, so with `where: %{active: true}` on `customer` an insert or update could store another tenant's customer id. Such a write is now refused with `:cardinality_mismatch`, and with `foreign_key_tenant_scope_undeclared` when the target declares no `tenant_field`. The conditions themselves are not checked. A field whose associations lead to several relations, at least one under conditions (a subject that is a customer or a vendor), is refused with `:invalid_domain` (`foreign_key_relation_ambiguous`), as no one row can be checked; before, it was stored unchecked. Declare the field in `writes.constraints.foreign_keys`, and only that declaration applies. An association by another key (the price in effect on a date) stays unchecked; declare it in `writes.constraints.foreign_keys` to have it checked.
- Security: a guarded foreign key, declared or taken from a to-one association, takes a literal value only (`:foreign_key_value_not_literal`). Before, `coalesce(null, 99)` passed the guard and could name another tenant's row.
- Fixed: a condition that `iif` cannot compile raises `ArgumentError`. Before, it was written as `true`.
- Fixed: a nested collection is a JSON array on SQLite 3.54 and later, which `exqlite` bundles from 0.43. SQLite no longer keeps the JSON type of a subquery's value there, so `%{"id" => 1, "notes" => ["two"]}` came back as `%{"id" => 1, "notes" => "[\"two\"]"}`. Older releases were right.
- Fixed: the refusal of an unknown sampling method given as text names it, as in `got: "hash"`. Before, it said `got: :invalid`. Its code is unchanged.
- Fixed: only a `{:rollup, ...}` in `group_by` makes a rollup query. Before, a column with `rollup` in its name was wrapped and sorted as one.
- Fixed: `use Selecto.DomainValidator` fails the compilation for an invalid domain, as documented. Before, the error was swallowed and left for runtime.
- Security: long hostile text in a subselect or field name is refused in linear time.
- Breaking: a time with a part of the unit that an epoch column holds, such as `2026-01-12T03:00:00.250Z` for a column of seconds, is refused in writes and filters with an error that names the unit. Before, a write dropped the part and a filter with the same value then found nothing, so an update or delete keyed on it missed the row.
- Fixed: on SQLite, a literal in `nullif/2` or `coalesce/1` beside a naive datetime, and a value of a simple `case_select/4` on such a column, is compared and given in the ISO 8601 form that SQLite stores, as a filter takes it. Before, `nullif(at, "2026-01-12 00:00:00")` never matched the stored `2026-01-12T00:00:00`.
- Breaking: a date or time that a write assigns is stored as the instant that a filter with the same value names, in inserts, updates, upserts and nested writes. A value with an offset keeps its instant. One without is a reading in the host's `default_timezone:`, else in the session's zone, and stored UTC on a column declared `storage: :naive_utc`. Before, DuckDB stored the session's local time in such a column, and PostgreSQL the digits of a `DateTime` that was not in UTC. SQLite stored text as given, so `2026-01-12T12:00:00+09:00` or a value with `Z` or a space was not found again by its own filter. PostgreSQL refused text without an offset. Epoch columns take dates and times too; before, SQLite stored the text and MySQL and MariaDB the digits `20260112030000`. Text that is no date or time is refused with `:invalid_value` everywhere. Rows written before are not changed. `docs/read_clocks.md` says how to find and repair them.
- Breaking: host-bound `created_at` and `modified_at` columns declared `storage: :naive_utc` are stored in UTC. Before, a PostgreSQL session outside UTC wrote its local time.
- Text names a date in a filter on a PostgreSQL `date` column, as in `{"day", "2026-01-12"}`; before, the read failed with a database error, although the same filter worked in a write. Text with a time is refused there, as in writes.
- Results change on SQLite: a computed field that a filter names is compared with a `Decimal`, or with numeric text, as a number. Before, the value was text, which is greater than every number, so `{"total", {:>, Decimal.new("3")}}` found nothing and `:<` every row. Integers and floats were right.
- `between` works on a computed field. Before, it named a column that does not exist, and the query failed on every database.
- `lsn`, `repack` and `wait`, keywords since PostgreSQL 19, are quoted in generated SQL.
- Fixed: on SQLite, `Selecto.Expr.greatest/2` and `least/2` are written as the scalar `max` and `min`, which SQLite has, and one argument as itself. Before, SQLite refused them, as it has no `GREATEST` or `LEAST`. A literal beside a naive datetime operand, a column or an expression of one, is written in the ISO 8601 form that SQLite stores, as a filter takes it: text with an offset by its UTC time, and text that names no time refused. Where no operand has a known type, text that names a time is refused with a message naming a typed literal (`~N`, `~U`, `~D` in `Selecto.Expr.lit/1`). As in MySQL, a NULL argument makes the result NULL.
- `Selecto.configure/3` refuses `default_timezone:` with `:configuration_error` (`:invalid_option`), naming `Selecto.execute/2`. Before, configure ignored it without a word and reads kept the session zone.
- Security: an update, delete or upsert with a tenant that its root cannot take, as the root declares no `tenant_field`, is refused with `:missing_tenant_scope`, as a read is, whether the engine, `SelectoUpdato.with_tenant/2`, the write's context or its options bring the tenant, unless the host limits the root by that column with `Selecto.Tenant.host_filter/2`. A host limit whose values leave out the tenant, and an insert that gives that column another tenant's value, are refused with `:tenant_mismatch`; a host limit with more values than the tenant holds the write to the tenant's rows; a tenant on a column the root has not got is refused for every write, and for an insert unless the tenant's required filters govern it. `DirectWrite.execute_batch/4` takes the `tenant_id:` and `tenant_field:` options as `execute/3` does, instead of dropping them. Before, the tenant was dropped and the write changed every tenant's root rows.
- Security: `Selecto.with_tenant/2`, and the tenant in the context of a write, limit to a tenant id that is a `Decimal` or, within a map, an atom: a whole `Decimal` as an integer, another one and an atom as text. Before, such a tenant was dropped without an error, also under `tenant_required: true`, and reads and writes reached every tenant's rows. The bare integers that `SelectoUpdato.with_tenant/2` dropped limit the write too. Any other value, such as a boolean, a date or a list, raises `Selecto.Error` with `:invalid_tenant_scope`.
- Security: an empty list or map given as the tenant, to `Selecto.with_tenant/2`, `SelectoUpdato.with_tenant/2` or a write's context, raises `Selecto.Error` with `:invalid_tenant_scope`; before, it counted as no tenant and a write through it reached every tenant's rows. `nil` still means no tenant. A float and blank text, also as an atom such as `:""`, are refused the same way everywhere; before, a float was refused by some routes and taken by others.
- Security: a domain with `tenant_required: true` takes a write only where a tenant is bound as a read takes it: the id or prefix of the engine's, the operation's or the write's context's tenant, or a trusted required filter on its tenant field. This holds for the root and for each child that a nested write changes; before, a write without a tenant reached every tenant's rows.
- Security: `SelectoUpdato.DirectWrite.execute/4` and `execute_batch/4` apply the tenant of their `context:` option as `SelectoUpdato.execute/3` does; before, they dropped it and wrote every tenant's rows.
- Security: the `tenant:` and `tenant_id:` options of `SelectoUpdato.execute/3` are refused with `:missing_tenant_scope` on a domain without `writes.scope.tenant`, where they bound nothing; bind the tenant with `Selecto.with_tenant/2` or `SelectoUpdato.with_tenant/2`.
- A nested write with a child below a child is no longer refused with `:conflicting_trusted_tenant_context` when the tenant's column isn't called `tenant_id`. A context such as `%{tenant: "acme", tenant_field: "site_id"}` reads the id as that column's.
- Security: the limits of a host on an engine, from `Selecto.Tenant.host_filter/2` or `require_tenant_filter/2,3`, also hold for the children of a nested write when a query given to `SelectoUpdato.enforce_query/2` has an equal ordinary filter. Before, that filter counted as the host's and the limit was dropped: an empty list of lines deleted those of every tenant.
- Breaking refusal, security: a query limited to a tenant no longer accepts a nested query that is not bound to one. Such a nested query read every tenant's rows, so results could include, or with `NOT IN` and `> ALL` be decided by, another tenant's data. Now a nested query whose domain declares a `tenant_field` must be bound with `Selecto.with_tenant/2`; otherwise it is refused with `:missing_tenant_scope`, and with `:tenant_scope_mismatch` when it is bound to another tenant. This covers `IN`, `NOT IN`, `ANY`, `ALL` and `EXISTS` filters, `with_cte`, `with_ctes`, both halves of `with_recursive_cte`, `join_subquery`, `lateral_join` and set operands, at every depth. It is checked when the nested query is added and again when the SQL is built, so a tenant attached to the outer query last is covered. A nested query that reads only relations without a `tenant_field` is accepted as shared. One whose root is shared but which reaches a tenant relation, through a join, `related_exists`, a related collection, an association aggregate, a bridge table or a retarget, must be bound to that tenant or is refused; the message says how. The outer query counts as limited also when its own root declares no `tenant_field` and it has an attached tenant or a `require_tenant_filter`, and when a host filter limits the tenant column of a joined relation. Each tenant column that the outer query limits counts: a nested query whose table has two, its `tenant_field` and a different `writes.scope.tenant.field`, must be limited on both. A relation reached through a declared association is limited by its own `tenant_field` only. Columns are matched by their declared role; one name with two roles is refused, also where two domains declare the same two columns the other way around. A column that a domain declares for writes only counts in a nested query and a set operand too. Where the ids on a column come down to one, that is its limit, whatever other conditions name the column. Otherwise a limit that is not a list of ids, such as `{"tenant_id", {:gt, 0}}`, cannot be compared and is refused on either side. Ids are compared as the column's type, so `1` and `"1"` are one tenant for an integer column. A query limited by an `IN` subquery on its tenant column is refused with a message that says how to write it instead. A query that a CTE or lateral builder runs for itself is not held to the rule. Queries without a tenant on the outside are unchanged. Named query members written as functions must bind their tenant too. See [tenant scope](docs/tenant_scope.md#nested-queries-and-tenant-scope).
- Breaking refusal, security: a query nested in one that is limited to a tenant no longer reads a table that declares no tenant but has a field called like the outer query's tenant column, unless that is its primary key. Such a table was read as shared, with every tenant's rows. It can be the nested query's own table, also in a domain that declares no tenant anywhere, or a relation it joins, counts, sums, tests with `related_exists` or retargets to. Selecto never limits a table on a column because of its name: declare the table's `tenant_field`. A table that declares its tenant is limited on that alone, and other columns may have any name. Relations and query members of the outer query's own domain are read as before.
- Breaking refusal, security: a query limited with `Selecto.Tenant.require_tenant_filter/2,3`, or with the `required_filters` of `with_tenant/2`, whose root declares no `tenant_field` no longer reads or nests a tenant relation, nor combines with a tenant query in a set operation. Selecto cannot tell which column of such a root is the tenant, so a declared join, `related_exists`, a related collection, an association aggregate, a bridge table or a retarget returned every tenant's rows. It is refused with `:missing_tenant_scope` and the advice to declare `source.tenant_field`, with which the query binds its relations by itself. Shared relations stay readable.
- Breaking refusal, security: the same holds for a host that limits such a root with a plain filter before `Selecto.Tenant.require_read_boundary/2`, `mark_host_scope/1` or `host_filter/2`. What hosts will notice: an API, Explorer or MCP source built as `Selecto.filter(query, {"tenant_id", id})` on a domain without `source.tenant_field` answers as before for its own columns and shared relations, but a request that selects, filters or counts through a relation with a `tenant_field` is refused, over HTTP with `403 missing_tenant_scope`; before, it returned every tenant's rows of that relation. Such a query no longer combines in a set operation with a query under other filters. Declare `source.tenant_field` and the same source binds those relations to its tenant.
- Security: `related_exists` across a bridge table that declares a `tenant_field` is bound too when the tenant is attached to a shared root together with its field.
- Security: a bridge table that the domain declares with a `tenant_field` is bound to the query's tenant, also when the association declares no scope keys for it. A query whose tenant filter names no tenant, such as `{"tenant_id", {:gt, 0}}`, can no longer read through such a bridge and is refused, as it already was for other tenant relations across a shared hop.
- Security: Where several relations of a domain have the same table, each join now goes by the one it reads.
- Security: a write can refer only to rows of the tenants that its limits allow. The tenant of the row that an association's key or a declared foreign key names has to be among the ids of every filter of the host and of the domain on that tenant column, and on the root's own `tenant_field`, and it has to be the bound tenant's. Before, without a bound tenant, an order limited to `{"tenant_id", 2}` accepted every tenant's contact through an association; and an order bound to site 1 beside `{"tenant_id", 2}` took the contact of tenant 1. The limits of an order hold for what its lines refer to as well, also where the lines declare no tenant; before, such a line took every tenant's contact. An association with `source_scope_key` and `target_scope_key` pairs the contact's column with that column of the order, also where a declared foreign key without a `tenant_field` names the same key; before, that foreign key hid the pair. A tenant id in text, such as `"2"`, is compared as the integer that the contact's column holds; one that the column cannot hold is refused. A list of ids needs the adapters' releases of this version. Rows at risk: `SELECT o.* FROM orders o JOIN contacts c ON c.id = o.contact_id WHERE c.tenant_id <> o.tenant_id`; where the orders have no tenant column, compare `c.tenant_id` with the tenant that owns the order's site.
- Breaking refusal, security: such a reference is refused with `:missing_tenant_scope`, code `unbound_reference_tenant`, when those limits name no ids, such as `{"tenant_id", {:!=, 3}}`, or no id in common, such as site 1 beside tenant 2 where the orders declare `site_id` as their `tenant_field` and the contacts `tenant_id`. Such writes ran before. Declare `tenant_id` as the root's `tenant_field` too, and limit it by a value or an `:in` list, or bind it.
- Security: writes honour a `Selecto.Tenant.host_filter/2` like a required filter. Before, an insert outside it succeeded, and an update could move a row out of it. An upsert under one is refused, as under a required filter.
- Security: the limits of a nested write's root on its tenant columns hold for its children. Before, a child row of an excluded tenant could be inserted under a permitted parent. A limit that reads other columns too cannot be carried, and the write is refused unless one id settles the tenant.
- Security: the `required_filters` of a child's own domain hold for the children below it too, as the root's do. Before, when nothing above named a tenant, `"lines" => []` below a memo limited to `{"tenant_id", 8}` deleted the lines of every tenant, and a line of another tenant could be changed by its key. Where the memo's domain does not declare that column as its `tenant_field` but the lines' domain does, the write is refused with `:missing_tenant_scope`, which names the memo's domain: declare it there too, or bind the tenant. Beside a bound tenant, conditions of the memo's domain that name no ids, such as `{"tenant_id", :not_null}`, refuse nothing.
- Security: a domain's required filter on its write scope column bounds the updated row also when a trusted tenant is attached to a different `tenant_field`. Before, an update could move a row out of it.
- Security: on SQLite, a nested `sync` no longer deletes children of a tenant whose name the column's collation takes as equal, such as `"ACME"` for `"acme"` under `COLLATE NOCASE`, or `"acme "` under `RTRIM`. The delete of the rows that the list leaves out compared the tenant, site and required-filter columns by collation; other writes compare them as stored. Nested updates and deletes now also compare the parent's tenant and site columns as stored where the child declares another tenant column of its own.
- Security: a nested `sync` deletes only children that a single delete would reach. Where a child has both the tenant column and the parent's write scope column, such as `tenant_id` and `site_id`, the delete of the rows that the list leaves out was limited to the site alone, and removed children of other tenants at that site.
- Security: the trusted `required_filters` of a write limit its children on every adapter that supports nested writes, whether they come from the context, from the `:required_filters` option or from `Selecto.with_tenant/2`; those of `with_tenant/2` in every form that a query takes, such as `{"site_id", {:in, sites}}`. Before, a `sync` checked only the rows in the list, and the delete of the others also removed children outside the filters; filters of `with_tenant/2` limited the parent alone. The filters of a context were lost for all children, also for single updates and deletes, when the tenant was named beside them or came from `with_tenant("acme")`, the usual setup.
- Breaking refusal, security: under such filters a nested write is refused when a child has no column for them (`:trusted_scope_unbound_child`), also a `sync` with an empty list; when a new child names another value or none (`:query_rule_violation`, on SQLite `:query_rule_not_evaluable` for none, and on PostgreSQL also for a range on a text column); when an updated or deleted child is outside them (`:cardinality_mismatch`); and when a child is upserted under filters of `with_tenant/2` (`:query_enforcement_unsupported_operation`, on PostgreSQL). Name the column in the child's domain and in each new child, and create or update children instead of upserting them.
- Security: the `required_filters` of `Selecto.with_tenant/2` also limit the writes of a `SelectoUpdato.multi/0` batch, of `SelectoUpdato.DirectWrite`, and of an operation built with `SelectoUpdato.new(domain)` and run on the engine, as the record editor of `selecto_api` does, in every form that an ordinary write takes. Before, only the tenant's id did: a batch at `S1` could change, delete or insert the tenant's rows at `S2`. A write to a table whose domain does not have the filters' column is refused (`:query_rule_unsupported_field`), and so is an upsert (`:query_enforcement_unsupported_operation`), as from `Selecto.write/1`.
- A named action of an engine whose `with_tenant/2` has `required_filters` runs under them. Before, it was always refused with `:action_authorization_mismatch`.
- A filter that the host adds to the parent with `Selecto.Tenant.host_filter/2` on another column than its tenant's, such as `{"site_id", "S1"}`, does not limit the children: a `sync` with an empty list still deletes the tenant's lines at `S2`. Put it into `with_tenant/2` or add it with `require_tenant_filter/2` to limit them too.
- Finding rows hit by these faults: only children under a parent of another tenant or site could be deleted or changed. Deleted ones can be found only in a backup or an audit table. Those still at risk are the rows of `SELECT c.* FROM lines c JOIN orders p ON p.id = c.parent_id WHERE c.tenant_id <> p.tenant_id OR c.site_id <> p.site_id OR (c.tenant_id IS NULL) <> (p.tenant_id IS NULL) OR (c.site_id IS NULL) <> (p.site_id IS NULL)`; the last two conditions find the rows with a `NULL` on one side, which `<>` skips. On SQLite write `c.tenant_id <> p.tenant_id COLLATE BINARY`, and the same for the site, to also find spellings that the column's collation takes as equal.
- Security: the other limits of a host on an engine, from `Selecto.Tenant.host_filter/2`, `require_tenant_filter/2,3` and `mark_host_scope/1`, also hold for writes that were not built from the engine's query: an operation from `SelectoUpdato.new(domain)`, a `SelectoUpdato.multi/0` batch, `SelectoUpdato.DirectWrite` and the record editor of `selecto_api`. Before, only `Selecto.write/1` obeyed them, and the others changed and inserted rows outside. As there, a write to a table without the limit's column is refused (`:query_rule_unsupported_field`): run it on an engine without that limit, such as one limited only with `Selecto.with_tenant/2`. So is an upsert (`:query_enforcement_unsupported_operation`): insert or update instead, or bind the tenant rather than filtering by it.
- Security: the checks of a collection that a nested write leaves out (`min_items`, `max_items`, `unique_by` and data rules) read only the children within the host's limits, as those of a written collection do. Before, they counted the tenant's children outside its `required_filters`, such as those of another site: valid writes were refused and invalid ones accepted.
- Security: `required_filters` within the context's tenant, as in `context: %{tenant: %{tenant_id: "acme", required_filters: filters}}`, limit every write and named action. Before, only nested children obeyed them.
- Security: on SQLite, MySQL and MariaDB, the filters of a query given to `SelectoUpdato.enforce_query/2` limit a write to the rows that they match in a read, also where they compare a text column under a collation. Before, every filter of such a write compared text as it is stored: `{"site", {:!=, "acme"}}`, `{:not_in, ...}` and `{:not, ...}` also changed or deleted the rows of `"ACME"`, which the query does not show. Only the host's limits and the tenant compare text as it is stored now.
- Behaviour change: so an ordinary `{"site", "acme"}` or `{:in, ...}` of a write now reaches the rows of `"ACME"` too, as its query shows them; before, it missed them. This goes for `SelectoUpdato.filter/2` as well. A host that passes its tenant as such an ordinary filter, on a column that no domain declares, was protected by the exact comparison and no longer is: declare the `tenant_field` and bind the tenant. To match the exact text only, make it a limit of the host with `Selecto.Tenant.host_filter/2`, or give the column a binary collation. Needs `selecto_db_sqlite`, `selecto_db_mysql` and `selecto_db_mariadb` of the same release; older ones compare as before.
- Security: a query that `Selecto.with_tenant/2` bound, on a domain that declares no tenant, is refused with `:missing_tenant_scope` as a CTE too, when the query around it has no tenant. It was refused alone and in every other nested place, but in a CTE its tenant was dropped without an error, and every tenant's rows of that table were read. Declare the table's `tenant_field`, or leave the query of a shared table unbound.
- Security: a domain's `tenant_required` holds for every nested query, also where the query around it has no tenant. Before, a CTE, either half of a recursive one and the second operand of a set operation were not checked, and read every tenant's rows.
- Breaking refusal, security: the step of a recursive CTE must be limited to the tenant that its anchor is limited to, by the rules for set operands. Before, a step without the limit returned every tenant's rows when the query around it had none.
- Security: a host's limit that contains a nested query compares text as it is stored on SQLite, MySQL and MariaDB, inside the nested query and where its result is compared with a column of the outer one. Before, such a limit followed the collation: on SQLite, `{"id", {:subquery, :in, query}}` and `{:exists, query}` with a query filtered by `{"site", "main"}` also admitted the rows of `"MAIN"` under `COLLATE NOCASE`. On all three, `{"site", {:subquery, :in, query}}` did, and on MySQL and MariaDB `Selecto.Expr.compare_any/3` and `compare_all/3` on such a column. `related_exists` was exact, and writes refuse all these limits. Nested queries in ordinary filters keep the collation.
- Breaking refusal, security: a nested write is also refused with `:unbound_child_tenant` when the `required_filters` of the root's own domain limit the root on a column that a child declares as its `tenant_field`, while the root declares none or another one. Before, the filter never reached the children, and a `sync` with an empty list deleted every tenant's. Declare the child's tenant column as the root's too. Required filters that only describe the root refuse nothing.
- Breaking refusal, security: where the root and a child declare different tenant fields, and the host limits the root on the child's too, the ids that the child takes from the bound tenant or from the root's own field have to lie within that limit, both named by a value or an `:in` list. Otherwise the write is refused with `:unbound_child_tenant`. Before, `{"site_id", 7}` beside `{"tenant_id", 8}` wrote and deleted tenant 7's children. Declare the child's tenant column as the root's too, and filter by it.
- Security: the tenant of the engine that runs a nested write limits the children when the root declares no `tenant_field`, as a tenant of the `context` does: on the column that the tenant names, if the child has one, and on the tenant column that the child declares. The root itself is not limited. Before, a write that wasn't built from that engine, such as `SelectoUpdato.new/1` with the domain, dropped the tenant and reached every tenant's children, and a child that declares another tenant column than the one named was limited on its own alone. Rows at risk, where the parents have no tenant column: `SELECT order_id FROM lines GROUP BY order_id HAVING COUNT(DISTINCT tenant_id) > 1`, the parents whose children belong to several tenants.
- Security: beside a narrow limit of the host, such as `host_filter(engine, {"tenant_id", "acme"})`, a wider trusted filter on the same column no longer opens the children to its own range. `{"tenant_id", {:in, ["acme", "beta"]}}` from `with_tenant/2` now limits them together with the host's; one that names no ids, such as `{:!=, "zz"}` or a condition on other columns too, is refused with `:unbound_child_tenant`. Before, the children followed the wider filter alone.
- Breaking refusal, security: a guarding query whose connection requires a `db_context`, with `db_context: :required` or a `tenant_binding`, is refused with `:query_source_mismatch` when the write's connection doesn't have the same declarations. Row-level security limited the rows of the query, but not those of the write. Run the write on a connection with the same declarations, under the context that the query was read with.
- Breaking refusal, security: a query that guards a write with `SelectoUpdato.enforce_query/2`, or with the `query:` of `SelectoUpdato.DirectWrite`, is refused with `:query_rule_unsupported_source` when its rows depend on more than its filters: an inner, right, full or cross join (to a table, subquery, CTE or values, also one that a left join hangs on or that only a column of the selection or order needs, the domain's `required_selected` and `required_order_by` included), a set operation, grouping by anything but the whole primary key, an aggregate, a function that is not known to return one value for each row (such as `unnest` or `generate_series`), `QUALIFY`, a JSON or array filter, `UNNEST`, a retarget or a sample. Before, those parts were dropped without a word, and the write changed or deleted rows that the query does not show. Read the primary keys of the query's rows first, and guard the write with a query that filters by them; skip the write when there are none, and split a list longer than the database's limit of parameters. Raw SQL in a selection is not read, so an aggregate in it is not refused. Left joins that no filter uses, the projection, order, `limit` and `offset` are accepted as before; a write never applies the last two.
- Breaking refusal, security: `Selecto.write/1` raises `Selecto.Error` with the same code for an engine that carries such a part or an ordinary `Selecto.filter/2`. Before, it ignored them and wrote to every row that the write's own filter matched. Start the write from the engine without them, and put the condition into `SelectoUpdato.filter/2` or guard the write with `SelectoUpdato.enforce_query/2`. An inner join that only the engine's columns or order need does not limit the write, as before. A named action still ignores the ordinary filters of its engine, but refuses the other parts.
- Security: a second `SelectoUpdato.enforce_query/2,3` adds to the first, and both hold. Before, it replaced the first: that query's filters, the limits of its engine and its refusal were dropped, also those that `Selecto.write/1` took from its engine.
- Breaking refusal, security: a guarding query, or the host's limits of the engine that runs a write, may come from another domain of the same table. They are refused with `:query_source_mismatch` when that domain declares a field that they filter by with another type or time storage than the write's domain. So is a filter on a field that the query computes or maps to another column, also where the query is of the write's own domain. A field that the query's or the engine's domain doesn't declare means what the write's own domain makes of it. Before, the write read the filter with its own domain and could change other rows than the query shows. Filter by a column that both declare alike.
- Breaking refusal, security: a write is refused with `:query_source_mismatch` when its domain's `required_filters` name a field that the domain computes or maps to another column. Before, `SelectoUpdato.new/1` read the filter by the stored column of that name and could change other rows than a read shows. Filter by a stored column.
- A filter `{field, {:neq, value}}` reads as `{field, {:!=, value}}`. Before, the read failed in the database, while a write accepted it.
- Security: a guarding query of another engine brings the limits of that engine's host to the write: its bound tenant, the `required_filters` of `with_tenant/2`, `require_tenant_filter/2,3`, `host_filter/2` and `mark_host_scope/1`. They hold for the nested children and the new values too. Before, they limited only which rows of the root were written: a nested `sync` on an engine without the tenant deleted other tenants' children.
- Breaking refusal, security: when the host limits the root of a nested write with `Selecto.Tenant.require_tenant_filter/2,3`, `host_filter/2` or `mark_host_scope/1` on a column that a child declares as its `tenant_field`, but the root's domain declares none or another one and no tenant is bound, the write is refused with `:unbound_child_tenant`. The limit never reached such children: a `sync`, update, delete or insert could change another tenant's rows. Bind the tenant with `Selecto.with_tenant/2` or the write's `context`, or declare the root's `tenant_field` and filter by it. Where the root declares another one, `require_tenant_filter/2,3` limits such a child instead. A limit that only describes the root, such as `{"status", "open"}`, refuses nothing; without a bound tenant the children of every tenant can be written.
- Security: a limit on the root's `tenant_field` reaches the columns of a child that a bound tenant reaches: the `tenant_field` that the child declares and, where it has one, the column with the root's name. Before, a child with both was limited on the second alone, and its own tenant was not. A new child has to name both columns unless the tenant is bound, and a child whose own tenant column holds another kind of id is no longer reached.
- Security: a filter of `Selecto.Tenant.require_tenant_filter/2,3` on a column that the root does not declare as its tenant's, such as `{"site_id", "S1"}`, limits each child of a nested write that has the column too. Before, a `sync`, update or delete reached that child's rows of other sites. A new child has to name the limited column (`"site_id" => "S1"`); without it the write is refused with `:query_rule_not_evaluable`.
- Set operations compare operands' tenants by value through each domain's own `tenant_field`. Operands that name the column differently now combine when the tenant is the same, and so does an operand on a shared table, whose domain declares neither a `tenant_field` nor a filter; both were refused with `:mixed_tenant_scopes`. Different tenants, and one bound operand beside an unbound one, are refused as before. Operands must agree on every tenant column both tables have, not only on the `tenant_field`. Only a tenant the host bound constrains the other operands; ordinary filters may differ, in either order.
- Behaviour change: set operations pair columns by position, and operands that select the same names in a different order, such as `["id", "total"]` and `["total", "id"]`, are now refused with `:column_order_mismatch`; before, the columns were combined under the wrong names. Select them in the same order, or state the positional pairs in `column_mapping`. Types are compared by position too. A mapping that does not match the selected columns and an operand that is not a query raise proper errors instead of `MatchError` and `FunctionClauseError`.
- MySQL and MariaDB: a table, join or column whose name the database reserves, such as `lines`, `groups` or `rank`, is quoted in every query, also as the related table of a subselect or `related_rows`. Before, only a short list of common words was, and `left join lines lines` failed with a syntax error.
- The data rule `collection.unique_by` compares every digit of a `Decimal`. Before, two numbers that differ only after the 34th digit counted as duplicates, and the write was refused.
- Nested writes compare the decimals of a `unique_by` as numbers also when the domain names its columns with atoms: `1.0` and `"1.00"` are duplicates. Before, only string column names did so. Numbers of more than 34 digits, also in text, are compared in full, up to 8,192 digits and an exponent of 8,192; a larger one is refused. Before, two that differ only after the 34th were refused as duplicates.
- Security: text that a caller sends for a decimal, in a filter or a parameter, or for a float in a filter, is refused as an invalid value when it is longer than 8,192 bytes, before it is read as a number. `decimal` 3.2.0 could spend seconds on one of a megabyte ([EEF-CVE-2026-137152](https://osv.dev/vulnerability/EEF-CVE-2026-137152)); Selecto's own lock file now has 3.2.1. Exponents such as `1e1000000000` are refused as before.
- Results change on MySQL and MariaDB: `stddev` and `variance` are the sample estimators there too, as on PostgreSQL and DuckDB, also in windows and in `{:func, "STDDEV", [...]}`. They are written `STDDEV_SAMP` and `VAR_SAMP`; before, those databases' own `STDDEV` and `VARIANCE` returned the population form. Use `stddev_pop` and `var_pop` for the old values. SQLite refuses all of them before any SQL runs. New helpers: `Selecto.Expr.stddev_samp/1`, `stddev_pop/1`, `var_samp/1` and `var_pop/1`.
- Upgrade the adapters with this release: selecto_db_postgresql after 0.6.0, and selecto_db_mysql, selecto_db_mariadb, selecto_db_sqlite and selecto_db_duckdb after 0.5.0. Their version requirements accept older ones, with which the changes to dates and times below give wrong times or errors. Outside UTC, `coalesce` of a `storage: :naive_utc` column and a text without a zone is hours off on an older DuckDB adapter.
- Results change: in filters on a `utc_datetime` column, text without a zone, a `NaiveDateTime` and a `Date` are readings in the query's zone, else the host's default, else the session's. Before, they were UTC in every session. Reads whose effective zone is UTC give the same rows. A plain filter on a column with `storage: :naive_utc` still compares with the stored UTC value.
- Results change on PostgreSQL and DuckDB in sessions or queries outside UTC: a column with `storage: :naive_utc` is read as an instant in `coalesce`, `nullif`, `greatest`, `least`, `case`, computed values, comparisons of columns, subqueries and set operations. Before, the database converted it with the session's zone wherever it met a column with a zone, hours off.
- Results change on PostgreSQL and DuckDB: a `lag` or `lead` default and a `qualify` value without a zone are readings in the query's zone, else the host's default, else the session's. The default takes the form of the column it stands in for. Before, they were read as UTC or in the session's zone, or PostgreSQL refused them.
- Results change on PostgreSQL and DuckDB in sessions outside UTC: joins (association keys and `conditions`, `on`, CTEs and subqueries) and recursive CTEs that pair a `utc_datetime` column with one of `storage: :naive_utc` compare instants. The step of a recursive CTE reads its previous value as the first query exports it, whatever its join declares. Before, the database converted one side with the session's zone, hours off, and PostgreSQL refused such a recursive CTE.
- Breaking, changes which rows updates and deletes touch: a write now chooses the rows that a read of the same filter shows, in its own filters, in `required_filters` and through `SelectoUpdato.enforce_query/2`. Review deletes first. Text without a zone, a `NaiveDateTime` and a `Date` on a `utc_datetime` column are readings in the zone of the enforced query, else the host's `default_timezone:`, else the session's; on a column with `storage: :naive_utc` they are the stored UTC. Before, MySQL, MariaDB, SQLite and DuckDB compared them as UTC or as text, so in or for another zone an update or delete took other rows than the read, and PostgreSQL refused them. A `DateTime` outside UTC keeps its instant: before, its offset was dropped beside a `:naive_utc` column, so a delete of rows before 09:00+09:00 on PostgreSQL also deleted later ones, and MySQL and MariaDB refused it. A column that holds an epoch takes dates and times in write filters as it does in reads, with fractions of a second: before, PostgreSQL and DuckDB refused them and SQLite and MariaDB could match every row or none. A value must be a date or time that Elixir reads. DuckDB and SQLite took more in write filters and now refuse it, as reads do: "2026-01-12T00:00" without seconds, "2026-01-12 00:00:00 UTC" and "2026-01-12T24:00:00", and on SQLite also "2026-01", "now", "" and "0044-03-15 BC".
- `SelectoUpdato.execute` takes `timezones: "utc"` as a read does: a filter value without an offset is then UTC.
- Breaking, security: the zone that a caller names with `Selecto.timezone/2` no longer moves the host's own filters (`required_filters`, `Selecto.Tenant.host_filter/2`, `require_tenant_filter/2,3` and `with_tenant/2`). Their values without an offset, date shortcuts and `on` periods are read in the host's `default_timezone:`, else the session's zone. Before, a caller in another zone could see rows outside them.
- Results change: a filter on a column that holds an epoch reads a date or time without an offset in the query's zone, else the host's default, else the session's, as on a `utc_datetime` column, and compares fractions of a second exactly. Before, it was UTC, and the fraction was cut off. The host's own filters take a date or time there on every database; MySQL and MariaDB could refuse one as not representable in the column. There a filter of the host with a fraction of a second on a column of whole seconds is refused.
- A date or time without an offset that is compared with a `:naive_datetime` column is compared as it is written, in every zone. A `DateTime`, or text with an offset, is compared there by its UTC reading, as before.
- On PostgreSQL, a `TIMESTAMP` column declared `utc_datetime` without `storage: :naive_utc` is compared with a column that declares it in the session's zone. Both were compared as stored before. Declare the storage on both. Filters, updates, deletes and literals in `coalesce`, `nullif` and `case` take such a column as UTC, as before.
- On MySQL, MariaDB and SQLite, "9999-12-31 23:59:59", a common value for no end date, keeps its digits in a zone west of UTC, where its instant would be in the year 10000.
- A date or time in `coalesce`, `nullif` or `case` beside an instant is written into the SQL as that instant, so the expression can be a group key and be used again in `select`, `order_by`, a cast or a `case`. On SQLite it is bound, which serves there too. A cast of such an expression reads the value as the expression alone does.
- Results change: typed `utc_datetime` literals and casts to `utc_datetime` without a zone, and casts of an instant to a date or text, go by the query's zone when it has one, not the session's. MySQL, MariaDB and SQLite, which cannot convert zones, now refuse such casts in a query with a zone other than UTC. Before, they gave UTC.
- Results change: a `DateTime` outside UTC keeps its instant in filters, `case`, `coalesce` and `nullif`. Before, its offset was dropped beside a column without a zone, and other queries failed.
- Results change on SQLite: a typed `utc_datetime` literal is bound as a filter binds it, so it equals the same stored instant, and a cast of an instant to a date leaves the time out.
- `{:date_trunc, unit, field}` and `Selecto.Expr.date_trunc/2,3` truncate a date or timestamp in `select`, `group_by`, `order_by` and `filter`. Units are checked (`second` to `year`), the result keeps the field's timestamp type, and an instant can be truncated in a named zone on PostgreSQL. Needs the matching adapter release; SQLite refuses it.
- Filters accept an expression on the left: `date_trunc`, computed values, `coalesce`, `nullif` and other functions, with every comparison, `between`, `ANY` and `ALL`.
- `Selecto.Expr.compare_any/3` and `compare_all/3`. An `ANY` or `ALL` query of other than one column is refused, and SQLite refuses both before any SQL runs.
- `Selecto.Expr.json_path_exists/2` works in `Selecto.filter/2` as well as `json_filter/2`. `json_filter` qualifies its columns, so it no longer fails as ambiguous beside a join.
- Computed values take `nullif`, and `Selecto.Expr` builds them with `cast/2`, `add/2`, `subtract/2`, `multiply/2` and `divide/2`. An invalid computed value raises an `ArgumentError` that says what is wrong, not a `MatchError`. A literal in these helpers, in `coalesce/1` and in `nullif` keeps the type of its Elixir value, so `lit("00701")` stays that text. A `Decimal` can be selected, and is a literal of type decimal everywhere. An untyped `["literal", value]` in a hand-written computed value is read as before.
- An `array_agg` subselect honours `order_by`, which it ignored, and accepts `limit` together with it. More than one field is refused with a clear message.
- Subselects honour `:asc_nulls_first`, `:asc_nulls_last`, `:desc_nulls_first` and `:desc_nulls_last` in `order_by`, also with an `after` cursor. Before, each of them sorted ascending, without an error. An unknown direction raises an `ArgumentError`.
- `Selecto.lateral_join/5` answers an unknown join type with an `ArgumentError`, and documents `:cross`.
- `IN` with a set operation that has no parameters compiles to valid SQL. The parentheses around the whole were missing.
- Building, compiling and running a chain of set operations no longer doubles in time with each operand: 20 operands took over a tenth of a second to compile and 50 never finished; 50 now take some milliseconds.
- Declarative schemas, in `Selecto.PhysicalSchema`. `Manifest` compiles a `selecto-schema/v1` or `selecto-domain-store/v1` manifest with its domains to portable tables; `Introspection` reads a PostgreSQL or SQLite database into the same form. `Verify` reports drift for tables of every ownership. `Diff` and `Plan` turn the differences of managed tables into classified operations with a deterministic, hashed JSON form, rendered as PostgreSQL, Ecto migration or compatible-only SQLite source. `Apply` refuses a stale plan and unaccepted breaking operations, records each apply in `_selecto_schema`, and `Apply.verify_on_boot/4` fails closed on drift. A `selecto-schema/v1` manifest binds joined schemas as well as roots (`"orders.item.name"`), so one table read by several domains is one entity and a table that is only joined to needs no domain of its own. `Selecto.PhysicalSchema.synthesize/2` writes such a manifest from the domains.
- `Selecto.stream_batches/2` (SEL-224) streams a query as `{rows, columns, aliases}` batches of at most `:max_rows` rows (default 500), with the options, admission, tenant scope, read clock, transaction scope and error contract of `execute_stream/2`. An adapter declaring `supports?(:stream_batches)` hands its driver's batches over whole (one hand-off per batch, not per row); any other stream-capable adapter or provider is batched from its rows. Concatenated, the batches' rows are exactly `execute/2`'s. Stream telemetry counts the rows of each batch.
- Statistical selectors (SEL-112), compiled by `Selecto.Builder.Statistics` with governed operands and validated numeric literals:
  - Ordered-set aggregates: `{:percentile_cont, p, field}`, `{:percentile_disc, p, field}` (`p` a fraction in `0..1` or a list of fractions; `field` may be `{field, :asc | :desc}`), `{:median, field}` (written as `PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY ...)`) and `{:mode, field}` (`MODE() WITHIN GROUP (ORDER BY ...)`).
  - Explicit estimators `{:stddev_samp | :stddev_pop | :var_samp | :var_pop, field}`.
  - Bivariate `{:corr | :covar_samp | :covar_pop | :regr_slope | :regr_intercept | :regr_r2 | :regr_count | :regr_avgx | :regr_avgy | :regr_sxx | :regr_syy | :regr_sxy, y, x}`. Before, `{:corr, y, x}` read `x` as a filter.
  - `{:width_bucket, field, low, high, count}` and `{:width_bucket, field, thresholds}`.
  - `{:skewness, field}` and `{:kurtosis, field}` (sample G1 / excess G2). PostgreSQL has no built-in; they compile to one expression over exact `NUMERIC` power sums, `NULL` for too few or constant values. DuckDB uses `SKEWNESS`/`KURTOSIS`.
  - Every aggregate takes `filter:` (`FILTER (WHERE ...)`). SQLite refuses all of them; MySQL and MariaDB accept only the explicit estimators.
- Window functions (SEL-112): `GROUPS` frames; frame `EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS` (`{mode, start, end, exclude: x}` or `over: [exclude: x]`); `nulls: :ignore | :respect` on `lag`/`lead`/`first_value`/`last_value`/`nth_value`; governed expression arguments such as `{:computed_value, ["multiply", ["field", "x"], ["field", "y"]]}` (SQL text refused at any depth); `filter:` on window aggregates (MySQL/MariaDB move it into `CASE` arguments); explicit estimators and bivariate statistics as window aggregates; named windows with `Selecto.window/3` (`WINDOW w AS (...)`, `over: :w`, `over: [window: :w, ...]`); and `Selecto.qualify/2`, native on DuckDB and a filtered derived table elsewhere. A frame starting at `UNBOUNDED FOLLOWING`, ending at `UNBOUNDED PRECEDING`, or with interval offsets outside `RANGE` is refused; an unknown window function is refused when added.
- `Selecto.TypeSystem` (SEL-111): float8-only math (`sin`, `cos`, `tan`, `atan2`, `degrees`, `cbrt`, `pi`, `random`, ...), `corr`, `covar_*`, `regr_*`, `percentile_cont`, `median`, `skewness` and `kurtosis` infer `:float`. `sqrt`, `exp`, `ln`, `log`, `log10` and `power` infer `:decimal` for an exact numeric argument and `:float` otherwise, as PostgreSQL resolves them. `stddev`/`variance` estimators, `sum` and `avg` infer `:float` for float input and keep `:decimal` for exact input. `regr_count` is `:bigint`; `percentile_disc` and `mode` keep their ordered value's type.
- `Selecto.Output.TypeCoercion` (SEL-111): `"NaN"`, `"Infinity"`, `"-Infinity"` (any case, `inf` forms, Postgrex `:NaN`/`:inf`/`:"-inf"`, Decimal NaN/infinity) never crash coercion. Opt in with `numeric_profile: :scientific` (also a structs transformer option) to get `:NaN`/`:inf`/`:"-inf"` for float columns and Decimal NaN/infinities for numeric ones. Behaviour change: by default a non-finite value is a coercion error (`:safe` keeps the raw value, `:strict` raises) instead of becoming a NaN `Decimal`. The structs transformer's `:lenient` and `:preserve` strategies no longer raise `FunctionClauseError` on a value they cannot coerce.
- Reproducible statistics (SEL-107), in `Selecto.Reproducibility`:
  - `Selecto.tablesample/2` samples the root relation: `method: :bernoulli | :system` (PostgreSQL, DuckDB) or `:reservoir` (DuckDB only; refused on PostgreSQL), `percent:` in `(0, 100]` with at most 6 decimals or `rows:` for reservoir, and an optional `seed:` in `[0, 2147483647]` that makes it `REPEATABLE`. PostgreSQL writes `FROM readings selecto_root TABLESAMPLE BERNOULLI (25) REPEATABLE (42)` from the validated numbers (`bind: :param` binds them instead); DuckDB writes `TABLESAMPLE bernoulli(25 PERCENT) REPEATABLE (42)` and `TABLESAMPLE reservoir(100 ROWS) REPEATABLE (42)`. SQLite, MySQL and MariaDB refuse typed (`:sampling_dialect_unsupported`). Strings, NaN/infinity, out-of-range and non-integer seeds, and unknown options raise `Selecto.Reproducibility.Error` with a `statistical_provenance.v1` refusal code.
  - `Selecto.reproducibility/2` opts float `SUM`/`AVG`/`STDDEV`/`VARIANCE` (and the explicit estimators) into `parallel_float: :ordered` (`SUM(x ORDER BY x)`, or `order_key:` fields; PostgreSQL and DuckDB), `:numeric` (`CAST(SUM(CAST(x AS NUMERIC)) AS DOUBLE PRECISION)`; PostgreSQL) or `:single_worker` (SQL unchanged; `run/3` issues `SET LOCAL max_parallel_workers_per_gather = 0` and `SET LOCAL synchronize_seqscans = off`). Exact operands are never rewritten.
  - `Selecto.Reproducibility.with_seed/4` and `run/3` open a transaction, issue the parallel guard and `SELECT setseed(CAST(seed AS DOUBLE PRECISION) / 2147483647)` (a float seed in `[-1.0, 1.0]` is bound as given), then run the callback. `setseed_statement/2`, `parallel_guard_statements/2` and `statements/2` return the SQL.
  - `Selecto.Reproducibility.Provenance` builds and validates `statistical_provenance.v1` envelopes (`to_map/1` is the closed protocol object; `from_values/2` counts NULL and non-finite inputs); `Selecto.Reproducibility.provenance/2` fills `dialect`, `sampling` and `parallel_determinism` from the query.
- `mise run pg:ram:start | pg:ram:status | pg:ram:stop | pg:ram:cleanup` manage an ephemeral RAM-disk PostgreSQL; `mise run test:db [files]` runs the `:requires_db` suites against it.
- Fixed: a CSV export without headers keeps a row whose only cell is empty, as an empty line. It
  was left out where it was the only row.

## V 0.6.0 - 2026-12-14

- Behaviour change: a domain whose root `source.readonly` is `true` now takes no write. Inserts, updates, deletes and upserts, batches and `SelectoUpdato.Multi`, `SelectoUpdato.DirectWrite` (`execute`, `execute_batch` and `execute_graph`), portable commands, query-enforced writes, previews, dry runs and write plans are refused before any SQL or transaction with `:write_operation_not_enabled`, message "the <relation> source is read-only" and details `relation`, `operation` and `readonly: true`. That includes a creation graph whose relationships the adapter would infer from the catalog: its read-only root is refused before the catalog is read. A nested write or creation graph that reaches a read-only child domain is refused the same way, with `relationship` and `path` in the details, whether the payload keys are atoms or strings and whether the relationship is declared under `writes.relationships` or beside its association; the early `path` names relationships only, while the same refusal from the graph compiler also carries row positions. A read-only child is found up to the graph's nesting limit (32 levels). A read-only child that the graph compiler answers otherwise keeps that answer and is not refused early: a child domain with no write contract (`:write_policy_missing`), a relationship that declares no writes or is not writable, or a relationship value that is not a list or map. Where the graph compiler would first refuse the relationship value or edge for another reason (its cardinality, representation, ownership or `allowed_ops`), the early check answers read-only instead; nothing is written either way. A source that carries the flag under both `readonly` and `"readonly"` is read-only when either is `true`. An insert, update, delete or upsert the write contract does not enable, or a domain with no write policy, keeps its earlier answer on the root; a read-only child whose own operation is not enabled is answered read-only. The read-only refusal comes before field checks and the tenant boundary, with one exception: `Multi`, `DirectWrite.execute`, `execute_batch` and `execute_graph` check a `prefix:` option first and answer `:invalid_tenant_context` for one they refuse; neither check runs SQL. Every named action of a read-only source is refused when it is planned, `event_stream` actions included (details `operation: :action`), and a host action adapter is never called; an `updato` action whose operation the contract disables keeps `:disabled_operation`. `SelectoUpdato.plan_domain_action/2` returns the refusal as a map with `code: :write_operation_not_enabled` and the read-only message. The native route (`SelectoUpdato.NativeAction.execute/2`, `preview/2` and `SelectoUpdato.execute/1` on an action) returns it as every planner refusal: `%Selecto.Error{type: :query_error, code: :write_operation_not_enabled, message: "Adapter refused the operation"}` with the same details; `Selecto.Error.to_map/1` drops `code`, so there `details.readonly` identifies it. Before, the flag was descriptive and an enabled `writes` contract wrote into the source. Domains without the flag, or with `readonly: false`, and all reads are unchanged; a read-only related schema under a writable root changes nothing.

- Generated SQL for PostgreSQL writes a name bare when it is lower-case letters, digits and underscores, does not start with a digit, and is not a keyword of PostgreSQL, DuckDB or SQLite; every other name is quoted. Before, some names were always quoted and some keywords were not, so a table named `desc`, `window`, `analyse` or `current_user` failed on PostgreSQL. Rows, columns and refusals are unchanged. SQLite, MySQL, MariaDB, SQL Server and DuckDB write names as before, and `quote_identifier/1` still always quotes. An adapter opts in with `bare_sql_names/0` (see `Selecto.DB.Adapter`).

- `Selecto.case_select/4` now treats its column as a field of the query, as `Selecto.select/2` does. A column whose name is an SQL keyword, such as `user`, is read correctly; it could return the wrong label without an error. Joined and computed fields work, and tenant scope and association policy apply to a joined one. `Selecto.case_when_select/3` now adds the joins that its conditions need. Breaking refusal: a column that the domain does not declare, or withholds, raises `ArgumentError`. So does anything that is not a declared field name: SQL text (`upper(name)`, `name OR 1=1`), a quoted or differently cased name, and `selecto_root.name`; these used to be written into the SQL as given.

- Breaking refusal: `Selecto.window_function/4`, `Selecto.array_select/3` and `Selecto.subselect/3` now accept only fields of the query, as `Selecto.select/2` does. These calls ran before and could read columns the domain withholds. Each refusal below raises `ArgumentError` when the call is made, before any SQL is built. Now refused, with what to write instead:
  - SQL text as the field a window function reads, such as `"amount + 1"` or `"upper(name)"`. Declare the expression as a computed field of the domain and name that field. A field name, a number, or `"*"` or `:*` for a count still work. `:*` now writes `COUNT(*)`, as `"*"` does.
  - A name written in quotes as a window function's field, such as `~s|"amount"|`. Write the declared name, `"amount"`.
  - The `as:` alias of another window, `array_select` or `json_select`, as a window function's field or in its `partition_by` or `order_by`. Name the field itself; SQL does not allow a select's alias inside a window.
  - Anything other than a field name or a number as a window function's field or in its `partition_by` or `order_by`, such as `{:raw_sql, "..."}`. These failed before too, with other errors.
  - A column the domain withholds or does not declare in `array_select`, as the column or in its `order_by`, and a column qualified as `selecto_root.name`. Write the declared name, `"name"`. `array_select` adds no join and does not expand a computed field. Two cases are not refused at the call and fail in the database instead: a joined field, `"join.field"`, when no other clause of the query joins its table (it works when one does), and a computed field.
  - The `array_select` option `value_expression:`, and any `array_select` option whose name ends in `_sql`. The database adapters wrote these into the SQL as given. There is no replacement.
  - A field or filter that a subselect's target withholds, and a subselect `order_by` on a field the subselect could not select. A subselect orders by a field it could select, or by the target's primary key.
  - A window function writes its field, `partition_by` and `order_by` fields as `select/2` does, so a mixed-case field, a field with a space and other names that need quotes now work in a window without writing quotes: give the declared name, such as `"Mixed Case"`. Writing the quoted form yourself is refused. Computed fields now work in a window too.

- Previewing or executing one governed write is faster: the domain's write contract is looked up once and passed along, instead of at every step. It is reused only for the exact domain it was compiled from. The checks, refusals and SQL are unchanged.

- Compiling many governed writes is faster, one by one or in a `SelectoUpdato` batch. Work whose result could not affect a command is no longer repeated. Each command still has its own tenant scope, policy checks, typed values, refusal and position.

- Loading a domain that declares no field or association synonyms is faster. The synonym checks and their messages are unchanged.

- PostgreSQL reads that set no time zone no longer ask the session for its zone and date when nothing in the read uses them. Such a read is one statement again, with no transaction of its own. Reads that use a zone or today, contain host SQL or a CTE or LATERAL builder function, or report `timezone` in their response still ask once. The time a read may take is the same either way: 30 seconds or its `timeout:`. DuckDB reads still always ask. An adapter that wraps the PostgreSQL adapter keeps asking too, unless it declares `read_clock_independence/0` itself (see `Selecto.DB.Adapter`).

- A PostgreSQL read with a date filter inside a CTE no longer asks another pool connection for its time zone. With every connection in use, such reads could wait on their own pool.

- Two CTEs with one name are the same CTE if their bodies compile to the same SQL under the read's own time zone and `as_of`. Bodies that differed only in a zone or `as_of` of their own, which the read overrides, were refused as a name collision.

- Reads inside a host's own database transaction bypass the shared result cache, so rows that are later rolled back are never cached and the host sees its own writes.

- Keep omitted-zone reads in host transactions without nesting or ending them; scope read-only ownership to clock-owned query runtimes.

- Breaking refusal: a parameter declared only by an including segment and used only by its included segment is refused, matching Perl.

- Preserve published domain-check corpus identifiers, retiring document-044 and allocating additions after document-109.

- A segment parameter in place of a whole portable `in` list, `["in", field, ["param", id]]`, now supplies the list. It was read as the two literal members `param` and the parameter name, which silently returned the wrong rows. A value that is not a list, or a field reference in that position, is refused, matching Perl.

- Resolve portable parameters in both `between` bounds and every `in` list member through the same typed segment parameter contract as `eq`, including nested boolean and related filters.

- Default omitted authored `schemas` to an empty registry on the returned runtime domain, through configure and query execution. Query-library dotted projection fields require a declared join; unsupported portable `starts_with` and `csv_in` segment arrays refuse at load with `invalid_query_library`. Native tuple text predicates retain their existing behavior.

- Resolve parameters transitively through segment includes and groups, accept native atom parameter keys with portable string operands, and suppress redundant field findings under unknown `exists` associations.

- Refuse undeclared portable `field` and segment-local `param` operands through shared load validation, including boolean and related filters.

- Refuse undeclared comparison subjects in portable query-library filters, including boolean groups, through shared load validation.

- Reuse the collected JSON key findings when suppressing constructor-only diagnostics.

- Restore both relationship and child-root findings for scalar child domains, matching Perl.

- Expand shared authored load/check admission for null rules at root and nested domains, and invalid `schemas`, `joins`, `actions` and `writes` registries at every domain root; locate malformed child domains at their domain root and suppress constructor-only primary-key findings for relations already refused for unknown options. Add 67 review-corpus regression probes.

- Refuse object segment filters only for authored JSON, report malformed ordering entries as invalid query libraries, and retain distinct native diagnostic details when merging collectors.

- Refuse object-valued query-library fields and portable segment literals, report
  projection field errors at their portable declaration paths, and deduplicate
  native action-operation diagnostics.

- Preserve action-operation refusal through normalization and JSON checks after
  replacing container stringification crashes with diagnostics.

- Refuse malformed container-valued authored declarations without raising, isolate unexpected validator failures per document, and add container-swap fuzzing with a fail-fast rescue flag.

- Keep authored-domain diagnostics total: map all contract codes to admission rows, retain submitted lowered-rule locations, and report non-array semantic paths at their declarations. Cache repeated diagnostic path tokens and compose nested prefixes once for deep trees.

- Domain-check fixes: collect rule failures without repeated list copying,
  retain nested domain paths, and project canonical rule shape diagnostics to
  the portable admission catalog. JSON and native validation now both admit
  input subjects on declared columns without requiring write publication;
  evidence/transaction subjects remain host-owned JSON in both. Nested
  relationship domains are validated on both paths, including tenancy and
  rule contracts; these are intentional new refusals of invalid nested input.
  `Selecto.Domain.check_adapter_config/1` exposes static adapter findings.
  Numeric check-result names use portable decimal rendering.


- Eager stream preparation watches its waiting caller and cancels on caller death;
  the watch detaches before handoff so prepared streams can outlive their opener.

- Stream producers start only during reduction. Returned streams survive their
  opener, reopen with a fresh clock/cursor on each reduction, and abandoned
  streams acquire no resources. One-shot demand aliases prevent late replies,
  including abandoned suspended reductions, from leaving mailbox messages. Connection-free
  validation still runs when the stream is requested.
- Ordinary PostgreSQL streams keep the database-clock sample and cursor in one
  producer-owned transaction; caller-owned checked-out streams stay in their caller.

- Database clock sampling and materialized reads retain one transaction checkout,
  including database-context role/settings and auxiliary queries. Context streams
  sample and consume their cursor inside a live producer-owned transaction.
- Midnight DST gaps and folds use the read clock's valid day-boundary policy.
  Calendar ages/buckets and legacy formatted instant groups use the effective zone.
- Omitted timezones use the host `default_timezone:` option, then the read
  connection's session zone (UTC on SQLite/UTC-only hosts and non-IANA sessions).
  Zone and `CURRENT_DATE` are sampled once after database-context setup; trusted
  clocks still pin today. Sampling failures surface as read errors.

- Symbolic `as_of` dates: `yesterday`, `end_of_last_week`, `end_of_last_month`,
  `end_of_last_quarter` and `end_of_last_year`, resolved once against the trusted
  clock in the effective timezone.
- Core execution retains one resolved date across preparation and execution,
  including counts, sums and streams; trusted hosts can inject `clock:`.
- `Selecto.ReadClock.resolve/2` lets library hosts pin token resolution before
  compiling or branching a read without changing write clocks.

The 0.6.0 beta is the first Hex release since 0.4.8. The unpublished 0.4.9 through 0.5.0 work is included here; 0.5.0 never reached Hex.
See the [error and configuration migration](docs/error_configuration_migration.md)
and [native builder migration](docs/native_builder_migration.md) guides.

#### Breaking changes — upgrading from 0.4.x

- Replace `Selecto.Jsonb` and `:jsonb` declarations with `Selecto.Json` and
  portable `:json`, or an adapter-scoped native type. Core query analysis and
  `mix selecto.bench` moved to the PostgreSQL adapter.
- Add `selecto_db_postgresql` and pass `adapter: SelectoDBPostgreSQL.Adapter`
  explicitly. The implicit PostgreSQL adapter, `postgrex_opts` field and
  `Selecto.DB.PostgreSQL` are removed; pass connection input to `configure/3`.
  See [adapter migration](docs/adapter_migration.md).
- Replace `json_extract_path` / `json_extract_path_text` with `json_extract` /
  `json_extract_text`, and `json_insert` with `json_set`. Replace `:ilike` with
  `:case_insensitive_like` and `:to_char` with
  `:datetime_format`. Native database types require `{:native, adapter, type}`
  scoping; use portable types where possible.
- `Selecto.AutoRetarget` and `Selecto.Builder.Retarget` are removed. Call
  `Selecto.retarget/3` with an explicit join path. Retarget rebuilds the target
  query and retains the original scope as context; only `strategy: :in` or
  `:exists` is supported. Remove `:preserve_filters`, `:join` and `:cte`
  strategies, and handle `Selecto.Retarget.Error` for invalid targets/options.
- An operation built from an untenanted engine and executed or previewed against
  a row-tenant target refuses with `tenant_context_mismatch`; bind the tenant
  before `Selecto.write/1`, or use `SelectoUpdato.new(domain)` with a trusted target.
- `Selecto.Subfilter` and its Parser, Registry, JoinPathResolver and SQL modules
  are removed. Use `Selecto.Expr.related_exists` and related-row filters.
- `Selecto.configure/3` and `configure_registered/3` return `{:ok, engine}` or
  `{:error, %Selecto.Error{}}`; use `configure!/3` / `configure_registered!/3`
  where construction should raise.
- Reads, streams, writes, actions, configuration and transactions share one
  public error, `%Selecto.Error{code, type, details}`. Bang construction and lazy
  stream failures raise it. Unknown external codes stay strings, and canonical wire
  codes and HTTP mappings are unchanged.
- Native builder composition is ordered: `select/2` appends and keeps duplicate
  selectors and aliases, and `filter/2` ANDs filters in call order. Use the new
  `replace_select/2`, `clear_select/1`, `replace_filter/2` and `clear_filter/1`
  for explicit resets. Required, host and tenant predicates survive every reset.
- Transaction engines are confined to their callback process and lifetime;
  lazy streams and cached results inside a transaction are bound to it.
- Removed join families: `cross_join`, raw-SQL `lateral_join`,
  `conditional_join` with `custom_sql`, snowflake `normalization_joins`, and the
  `materialized_path` and `closure_table` hierarchies, along with
  `Selecto.EnhancedJoins` and the OLAP/tagging SQL builders. They refuse with
  `:unsupported_join_type`; unknown join types now refuse instead of rendering a
  LEFT JOIN. The adjacency-list hierarchy remains, PostgreSQL only.
- `join_through` / tagging associations require explicit `join_keys`; table-name
  inference is gone.
- An association declared `type: :inner` now renders an INNER JOIN (it rendered
  LEFT JOIN).
- Write-field `validations`, list-form `constraints` and other unsupported
  validator forms refuse at domain load; supported validators are deprecated
  aliases lowered into Data Rules. Decimal rule operands refuse floats.
- Integer primary-key action targets are checked during planning. Booleans,
  fractions, non-canonical strings and out-of-range values refuse with
  `invalid_action_target`; a missing or `nil` wrapped key refuses with
  `action_scope_mismatch`. Both happen before any SQL.
- Domain flags (`hidden`, `internal`, `redacted`, `filterable`, `nullable`,
  `readonly`, ...) follow the portable truth test, so `1`/`0` count as
  true/false. Before, non-boolean values were ignored.
- SQL Server support was removed from this package.

#### Added

- Offline authored-domain `Selecto.Domain.check/2`, shared with the bounded JSON loader: all independent findings, authoring warnings, static adapter diagnostics and stable wire results. The JSON loader now enforces the domain_check 1.0.0 admission rules and input limits.


- Data Rules: field, relationship and action-input rules plus normalizers lower
  at domain load into one `selecto.data_rules.v1` artifact. Direct writes,
  actions and nested child domains evaluate them, and results carry
  outcomes, message keys, obligations and explain rows. See
  `docs/field-rules-authoring.md`.
- Declared write flags on nested collections (`required`, `min_items`,
  `max_items`, `unique_by`) are enforced on complete final collections.
- Database context: a declared database role and settings for PostgreSQL
  row-level security, applied transaction-locally to reads, streams, previews
  and governed writes, with tenant binding and refusal on unsupported backends.
  See `docs/db_context.md`.
- Optional telemetry.v1 binding: observer, metric and read-audit hooks, W3C
  trace context for tasks and streams, explicit write phases and typed privacy
  boundaries. Query text stays off unless the compiler proves it safe. Native
  `:telemetry` event names and units are unchanged. See `docs/telemetry.md`.
- Domain synonyms: a declared vocabulary of 1-20 one-line terms, with
  `Selecto.Domain.Synonyms.synonyms/1` and `resolve_term/2`. Hidden columns are
  never resolved.
- `Selecto.rollback/2` for explicit rollback from a transaction callback.
- `Selecto.Domain.load_json/1`, the closed canonical JSON parser
  `validate_json/1`, `contract_json/1` and `contract_keys/0`.
- RIGHT and FULL joins, a join `alias` key, and association `conditions` (up to
  eight owner/target field comparisons ANDed into every join's ON).
- CUBE and GROUPING SETS: `Selecto.Expr.cube/1`, `Selecto.Expr.grouping_sets/1`
  and `Selecto.grouping_set_positions/1`, gated by adapter capabilities.
- Computed-column shorthand (`temporal_delta`, `bucket`, `month_ranges`) and
  the `days_between` value expression.
- Bound read clocks (`as_of`), durations and calendar periods for relative reads.
- Segment picker defaults and governed ratios of sums.
- Computed owner keys, correlated association aggregates and rerooted query
  intent.
- Shared governed row revisions and trusted write bindings: owner/audit fields,
  database clocks and named uniqueness conflicts.
- Column-level `redacted` flag and `Selecto.Domain.redacted_fields/1`; new
  recognised domain keys `associations`, `jsonb_schemas`, `tenant_required`
  and `require_tenant`.
- Segments may filter on withheld fields when their own definition fixes the
  compared values; `Selecto.QueryLibrary.parameterized_fields/2` lists the
  fields compared with parameters.
- Case-sensitive (`*_exact`) and case-insensitive (`*_ci`) literal text
  predicates.
- Opt-in PostgreSQL/SQLite subselect guard that bounds child count, scalar bytes
  and projected JSON before child JSON is built.
- Public typed query-dialect extension points for external adapters, typed
  lateral columns, and stable names for anonymous lateral projections.
- Tenant-prefix routing physically qualifies reads, function sources and writes. Hidden or inconsistent tenant prefixes refuse before execution, including nested writes.
- Parameterized query-library text helpers and PostgreSQL text-search ranking bind search text as parameters. Ordering can refer to selected output aliases.
- Related-row filters retain tenant scope, required predicates and read-audit visibility without multiplying root rows.
- Core now owns governed writes and actions formerly provided by SelectoUpdato, including nested graphs, owned collection synchronization, write grants, row revisions and portable adapter contracts. Remove the separate SelectoUpdato dependency and use the core write/action APIs.
- Native query support includes CTEs, set operations, window expressions, declared VALUES and function sources, lateral reads, structured JSON/array predicates, exact typed parameters and safe nested placeholder composition.
- Domain overlays, canonical domain exports and bounded verification support governed host integrations. Invalid numeric, temporal, UUID and text operands refuse with typed errors before driver execution.

#### Changed

- A read compiles once instead of three times, and `configure/3` indexes the
  domain's relations so reads no longer walk the domain.
- Adapters that enforce read deadlines are told when the timeout is Selecto's
  default (`selecto_default_timeout: true`).
- Star-dimension, tagging and hierarchy joins render the association's full ON
  clause (`where`, conditions and tenant pairing), which they used to drop.
- JSON write cardinality policies and upsert target declarations are honoured
  during compilation.
- The README quick start runs as written with an explicit adapter.

#### Fixed

- Compilation on Elixir 1.18 with OTP 28.
- Writes no longer report a false `tenant_mismatch` when the execution context
  nests the same tenant under a non-default tenant field.
- `configure/3` no longer raises `KeyError` when a source omits `redact_fields`.
- Subselect targets resolve against string-keyed (JSON-loaded) schemas.
- Rollup NULL ties, overlay deletion validation, and calendar bounds against
  storage and query time zones.
- Several Data Rules fixes: delete relationship rules, action input aliases,
  numeric rules in action planning, and colocated child catalogs.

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
