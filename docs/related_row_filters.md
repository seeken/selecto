# Related-row filters

Use a correlated predicate to ask for roots with reachable related rows:

```elixir
query
|> Selecto.filter(Selecto.Expr.related_exists("orders", {"total", {:gt, 500}}))

# The same portable/canonical filter AST:
query |> Selecto.filter(["exists", "orders", ["gt", "total", 500]])
query |> Selecto.filter(["not", ["exists", "orders"]])
```

The native forms are `{:related_exists, path}` and
`{:related_exists, path, native_filter}`. The existing `{:exists, %Selecto{}}`
and raw-subquery forms keep their meaning. An explicit null condition is invalid.

Paths contain declared associations, to-one or to-many, with any number of hops.
Conditions resolve at the final target; nested EXISTS starts there too. All path
hops require actual matches, regardless of the association's join type. Dotted
condition fields use LEFT joins even when their declared type is inner, right,
or full. Missing targets retain ordinary SQL NULL comparison semantics. EXISTS
itself is two-valued. Negation uses the ordinary `not` node.

Association keys, computed owner keys, conditions, tenant pairs, scope keys,
through-bridge scope and policy, and fixed `where` policies use the ordinary
association compiler. A bound engine tenant also bounds every tenant-scoped
reached target, including when the outer root is shared. Shared-root reads with
ordinary joins or opaque expressions retain their existing tenant refusal.
The root's required filters stay on the root. Each hop correlates directly to
its current owner; no root rescan or unique-root-key assumption is needed.

EXISTS adds no joins to the outer query, so matching children neither repeat
roots nor inflate root aggregates. Explicit outer joins still have their usual
multiplicity. Computed predicates, CASE conditions, association aggregate WHERE,
query-library segments, and retarget context/target filters use the same node.
A joined computed column correlates its EXISTS to its own owner. CASE value
branches may still request their own ordinary joins.

`Selecto.RelatedRowFilter.field_references/1` returns fully prefixed inner
fields, including both sides of comparisons. `association_references/1` also
reports conditionless probes. The public engine checks every association hop
and all field roles; unavailable paths, fields, and malformed portable trees
refuse with `invalid_query`. Explorer and SPA filter-builder grammars do not
accept this feature. Fixed segment policies retain trusted field access; caller
parameters must pass public checks at their full prefixed paths. Public input
budgets count inner filters and object filters together.

A required related-row predicate cannot govern a portable write: all operations
refuse with `query_rule_unsupported_field` before changing data. Native inline
value expressions inside an EXISTS condition are refused; declare a computed
target column and reference its field instead.

The former `Selecto.Subfilter` parser/registry and IN/ANY/ALL builders had no
runtime callers and were removed. Count thresholds and IN/ANY/ALL related-row
strategies remain outside this feature. SQL is compiled for each query; there
is no compiled-shape cache shared across different EXISTS trees. Parameters
remain compiler markers until final statement numbering.
