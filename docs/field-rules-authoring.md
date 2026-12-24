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


The protocol authoring guide (shared specification) explains the full vocabulary and fifteen
checked scenarios. All four Lead runtimes load and evaluate those shared synthetic
examples; host-dependent alternatives are identified explicitly.

## Checks and lifecycle

Each rule has one check plus optional id, version, on, stage, enforcement,
when and string message. Use all/any/not to compose checks. Numeric bounds
use integers or exact decimal strings; binary floating operands refuse.
Field references are literal names or path arrays, never dotted traversal.
`equals_field` and `compare_field` read another field at the same stage root.
`when` selects one field; named canonical conditions can combine path.test
checks over several fields. Missing differs from null: present permits null;
not_null rejects both; nonblank requires nonblank text.

Write fields default to candidate stage, insert/update/upsert, required
enforcement and version 1. Action inputs default to action_input and the
action's execution.operation, including delete. A write-field rule with
`on: ["insert"]` or `on: ["update"]` also applies to an upsert, which can do
either. An operation mask that can never apply refuses with
rule_never_applies. Default IDs are field.check or
action.input.check; repeating a check needs an explicit unique string id.

Normalizers are trim, uppercase, lowercase, nfc, line_endings, empty_to_null.
A location's pipeline runs once at its default stage before all conditions and
checks there, independently of sibling rule masks. Missing/null skip it; a
null result ends it. ASCII trim/case conversion uses the declared profiles.
Profile/type failure is failed/normalization_error and preserves the original
location. Conflicting pipelines refuse at load. Unavailable stages do not
normalize or change values.

Put collection count, sum and unique_by checks on relationship rules; put child
field invariants in the child Domain. A partial collection delta needs complete
governed stored state. sum takes literal bounds, not a sibling-field total.
Rules perform no queries, IO, role resolution or clock reads. Calendar validation,
choice membership, authorization, transitions, foreign keys and evidence
providers retain their separate host contracts.

## Results and messages

The portable result is selecto.rule_evaluation_result.v1: disposition, normalized
values, every outcome and pending obligations. Required failures and obligations
block execution; advisory ordinary failures/obligations remain visible without
blocking. Resource errors always block. A missing transaction/evidence authority
produces pending, not permission. A pure evaluation does not establish database
protection; native writes revalidate at their governed boundary.

A short rule's message becomes its definition's default. Authored defaults
apply only to failed outcomes. Evaluation error outcomes use the stable code's
default message, including evaluation_limit. Pass/skip messages are null.
Canonical definitions may also name a nonempty message.key for translation;
an empty default string is allowed, an empty key refuses. Branch on codes,
not message text. explain shows effective tests, stages, paths, operations,
messages, origins and pending host requirements.

## Refused declarations

writes.validations, list-form writes.constraints, field validations/constraints,
unknown checks/options, malformed paths, bad versions, non-string IDs, duplicate
IDs, floating operands and unsupported normalizers refuse at load. Use field
or relationship rules. Constraint maps retain separately enforced foreign_keys
and optimistic_lock; a runtime must refuse a policy it cannot enforce.

Write-field validators is a deprecated alias for supported number/length bounds,
portable format, inclusion and exclusion; an empty list adds no rules. Unsupported
forms refuse with a replacement: eq true for acceptance, equals_field for
confirmation, when for conditions, compare_field for comparisons, and supported
checks or authoritative evidence for callbacks. These aliases now check complete
candidates, so an unchanged invalid field can block an update. Choose input stage
for submitted-only checks. Rule success never grants write access.
