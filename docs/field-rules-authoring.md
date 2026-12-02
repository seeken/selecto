# Field rules in Elixir

Declare value checks beside a writable field, relationship, or action input.
Maps and keyword lists are accepted. Domain loading lowers them into the single
`selecto.data_rules.v1` artifact before validation; direct writes, actions, and
nested child Domains use that same pass. Rules do not grant write access.

```elixir
alias Selecto.Rule.FieldRules, as: Rules

domain = %{source: source, schemas: %{}, writes: %{
  operations: %{insert: %{enabled: true}, update: %{enabled: true}},
  fields: %{quantity: %{insertable: true, updatable: true,
    rules: [[gt: 0, message: "Use a positive quantity."]]}}
}}

# Ordinary immutable function builders append without dropping grants or steps.
domain = domain
  |> Rules.field_rule(:quantity, [lt: 100], enforcement: :advisory)
  |> Rules.normalize_field(:reference, [:trim, :uppercase])
  |> Rules.field_rule(:reference, [pattern: "[A-Z0-9]{4,12}"])
```

`Selecto.Config.OverlayDSL` exposes the same plain functions. Its existing
`defwrite_field` and `defwrite_relationship` macros accept maps containing
`rules` and `normalize`; `defaction` accepts inputs containing them.

Each short rule has one check, plus optional `id`, `message`, `when`, `on`,
`stage`, `enforcement`, and `version`. `match: :search` is specific to pattern.
Use integers or exact decimal strings for numeric operands; floats refuse.
The checks are `gt/gte/lt/lte`, `between`, `integer`, `multiple_of`, `length`,
`pattern`, `prefix/suffix/contains`, `nonblank`, `present/not_null/absent`,
`type`, `one_of/not_one_of`, `eq/neq`, `count/sum/unique_by`,
`equals_field/compare_field`, `all/any/not`. `type: :string` canonicalizes to
`:text`. A field reference is one literal field name, including dots; use a
list of names to traverse nested object members.

Write rules default to candidate stage, required enforcement, version 1, and
insert/update/upsert. Action inputs default to the action's execution operation,
including delete; actions with short input rules must declare execution.operation. Explicit masks that can never apply refuse with
`rule_never_applies`. No field rule can be made meaningful merely by selecting
delete. Stable IDs are `quantity.gt` or `change_email.confirmation.equals_field`;
collisions require explicit IDs. Top-level named rules remain available for
shared policies and multi-field conditions.

Normalization has its own `.normalize` binding at the default stage and runs
on every operation that writes that location, independently of sibling rules.
Rules themselves have no generated normalizer reference. Every applicable
location pipeline completes once before any condition or test. Missing/null
skip pipelines; empty_to_null ends a pipeline. Nontext/profile failures return
failed/normalization_error and preserve that location's original value.
Unavailable evidence/transaction stages return pending obligations without
normalizing. Resource admission still covers all branches and unavailable stages.

Supported steps, in order: `:trim`, `:uppercase`, `:lowercase`, `:nfc`,
`:line_endings`, `:empty_to_null`. ASCII case conversion refuses non-ASCII;
trim is ASCII whitespace. Conflicting pipelines at one location refuse even
when their operation masks do not overlap. A host doing a physical storage
recheck must evaluate predicates without replaying normalization.

## The fifteen authoring scenarios

These fragments fit inside the corresponding declared write or action surface.
Their host responsibilities are part of the examples.

| # | Requirement | Elixir declaration and boundary |
|---|---|---|
| 1 | Positive quantity | `quantity: %{rules: [[gt: 0, message: "Use a positive quantity."]]}` under writes.fields. Replaces a named definition plus binding. |
| 2 | Trim, uppercase, format | `reference: %{normalize: [:trim, :uppercase], rules: [[pattern: "[A-Z0-9]{4,12}"]]}`. Pipeline is independent of the pattern rule. |
| 3 | Optional email-like text | `email: %{normalize: [:trim, :lowercase], rules: [[when: [not_null: true], all: [[length: [max: 254]], [pattern: "[a-z0-9._%+-]+@[a-z0-9.-]+[.][a-z]{2,}"]]] ]}`. Missing/null skip; basic ASCII syntax does not establish delivery. |
| 4 | End after start | `end_date: %{rules: [[compare_field: [field: :start_date, op: :gt], message: "End must follow start."]]}`. Validated fixed-width ISO strings order as text; this does not validate a calendar date. |
| 5 | Tracking when shipped | `tracking: %{rules: [[nonblank: true, when: [field: :status, eq: "shipped"], message: "Enter tracking before shipping."]]}`. Condition sees the fully normalized root. |
| 6 | Dynamic category list | Keep `choice_sources` and trusted membership resolution. `one_of: ["A", "B"]` is only a literal frozen list. |
| 7 | 1–50 lines, unique products | `items: %{rules: [[count: [min: 1, max: 50]], [unique_by: [:product_id]]]}` under writes.relationships. A partial delta needs complete protected host state. |
| 8 | Sum equals sibling order total | Dynamic sum-to-sibling remains unavailable. `items: %{rules: [[sum: [field: :line_total, is: "100.00"]]]}` compares a fixed exact sum. A trusted host check must handle a dynamic total. |
| 9 | At most three open items | `open_items: %{rules: [[count: [max: 3], stage: :transaction, on: [:insert, :update]]]}` on a host-materialized relationship. Select, overlay and protect the complete scoped collection through commit. Pure evaluation returns pending without authority. |
| 10 | Cancel with reason | Keep `writes.transitions` and the action transition. `cancel: %{execution: %{kind: :updato, operation: :update}, inputs: %{reason: %{rules: [[nonblank: true, message: "Give a cancellation reason."]]}}}` under actions. Candidate reasons on every path need a separate stored invariant. |
| 11 | Date not in past | A trusted host supplies and validates the current date. `date: %{rules: [[compare_field: [field: :today, op: :gte], stage: :transaction]]}` compares validated text; submitted data cannot establish today. Temporal operators remain outside portable v1. |
| 12 | Discount restricted to role | Keep capability/action authorization from trusted context. `discount: %{rules: [[between: [min: "0", max: "100"]]]}` bounds the value and grants no role. |
| 13 | Confirmation equals email | `change_email: %{execution: %{kind: :updato, operation: :update}, inputs: %{email: %{normalize: [:trim, :lowercase]}, confirmation: %{normalize: [:trim, :lowercase], rules: [[equals_field: :email, message: "Confirmation must match email."]]}}}`. Both pipelines finish before comparison. |
| 14 | Photo evidence | `photo_verdict: %{rules: [[eq: "accepted", stage: :evidence, message: "The photo needs approval."]]}`. Host authority must bind immutable evidence to the exact proposed change; this does not implement photo review or authenticity. |
| 15 | Existing row reference | Keep `writes.constraints.foreign_keys`, governed adapter support, and the actual database constraint. Rules neither query existence nor install DDL. |

## Refusals and migration

`writes.validations`, list constraints, unknown constraint keys, field
`validations`/`constraints`, and relationship `unique_by` refuse with
`invalid_field_rules` and replacement guidance. Use field `rules`, relationship
`rules: [[unique_by: ...]]`, and separately governed `foreign_keys` or required
`row_revision`. An optimistic_lock declaration requires a matching required
row revision; it cannot stand alone as ignored metadata. Simple `source.table`
write declarations refuse; use canonical `source.source_table`.

Write-field `validators` is deprecated. Number bound tuples, length tuples,
portable format Regex/source objects, inclusion and exclusion lower to the
same IDs and fingerprints as short rules. Confirmation uses `equals_field`,
acceptance uses `eq: true`, conditional validators use `when`, comparison uses
`compare_field`, and module callbacks need supported checks or authoritative
evidence. Unsupported aliases refuse at load, even on unassigned fields.
Aliases now express complete candidate invariants: an unchanged invalid field
can block an update. Explicit `stage: :input` expresses submitted-only policy.

Portable domains refuse temporal operators and object.shape with
`unsupported_rule_operator`; native `Contract.compile_test/1` remains available
for existing native extensions. No portable schema extension is implied.

## Results, explain and proof boundary

```elixir
{:ok, contract} = Selecto.Rule.Contract.compile(domain)
result = Selecto.Rule.Evaluator.evaluate(contract, :candidate,
  %{quantity: 0}, operation: :insert)
rows = Selecto.Rule.Contract.explain(contract)
export = Selecto.Rule.Contract.project(contract)
bytes = Selecto.Rule.Contract.canonical_json(export)
```

The result struct has schema `selecto.rule_evaluation_result.v1`, disposition,
normalized values, every outcome, and obligations. Outcomes include binding ID,
rule ID/version, path, enforcement, nullable code/message/message_key, and
an object of details. Required failures block; advisory ordinary failures and
obligations remain visible without blocking. Resource errors always block.
The precedence is error, failed, pending, not_applicable, passed. All-skipped
conditions return not_applicable; no applicable bindings return passed.

Explain rows contain ID, path, stage, operations, enforcement, canonical test,
message metadata, nonsemantic origin, and pending host requirements. Canonical
JSON and fingerprints exclude origins. Pattern/range/length defaults are
materialized; exact decimal operand identity is retained. Small version strings
become interoperable integers; wider versions remain bounded exact strings.

Native planning, write compilation, child graphs and execution share a scoped
finite work budget in the calling process; nested entrypoints cannot reset it.
The scope is cleaned up on success and exceptions and is never a request option.

The fixtures establish finite cross-runtime codec and behavior agreement.
They do not prove arbitrary Unicode, regular expressions, adapters, callbacks,
SQL, concurrent writers, external providers, or applications. PostgreSQL
protected membership relies on every governed writer taking the same scoped
parent lock. Direct SQL and writers outside that boundary remain separate.

### Protected batches and child revisions

`SelectoUpdato.run/3` gives a batch one rule budget. It refuses a batch with
multiple members when any member needs protected candidate state, and refuses
nested graphs in a batch, with `batch_rule_strategy_unsupported`. The adapter's
batch API compiles every member before writing; that cannot validate later
members against earlier writes. Execute individual governed operations in a
`Selecto.transaction/3` callback when those dependencies are required.

A nested delta entry may carry `"$row_revision"` with the child's opaque revision
token. This is entry metadata, removed before candidate evaluation and assignment.
The child Domain must declare `writes.row_revision`; its normal governed check
runs inside the parent graph's protected preparation. A stale token refuses the
entire graph. The token does not grant permission or update the revision column.

## Inherited shared-case execution boundaries

Declared collection bounds describe a retained parent. Deleting that parent does
not validate its omitted descendant collections as empty candidates; explicit rule
operation masks still apply. Prepared catalog discovery follows source-colocated
association write declarations and normalized Domain inputs as well as
`writes.relationships`, so protected scope checks use verified child column types.

Omitted relationships still evaluate their applicable collection rules. An update
loads the protected stored collection; an insert evaluates the empty collection.
A preview that needs protected stored collection state refuses with
`required_data_rule_pending` before adapter preview work or row locking.

Ordinary field rules at the transaction stage can run during adapter-owned
prepared execution against the protected prospective row. Public compiler options
cannot supply that transaction authority. Evidence-stage obligations still require
their external authority, and transaction normalization must preserve the approved
candidate values.

An upsert must supply values required on either insert or update, and fields
required on update must appear in the conflict-update mask. Domains declaring row
revisions refuse upserts with `row_revision_upsert_unsupported`. A literal filter
on an assigned conflict key is enforceable when its value exactly matches that
assignment; other unsupported upsert filters retain their refusal.

A PostgreSQL deadlock (`40P01`) or serialization abort (`40001`) reported while
loading protected candidate state preserves `deadlock_detected` or
`serialization_failure` at the public error boundary, with `retryable: true`.
The caller retries the whole aborted transaction, including its reads and writes.
