# Domain Authoring & `Selecto.Domain.DSL` Evaluation (RFC)

A common first reaction to a raw Selecto domain map or JSON document is: *"Why would I hand-write a 60-line nested map just to query two tables?"*

The short answer is **you shouldn't**. Raw Elixir maps and portable Domain JSON (Schema v1 / v2) are the **compiled, portable IR** of a database context — not a hand-authoring syntax.

This document evaluates the current authoring workflow against a proposed concise `Selecto.Domain.DSL` macro (mirroring `Selecto.QueryLibrary.DSL`), weighs the trade-offs, and outlines a concrete prototype sketch.

---

## 1. Current authoring paths (today)

Selecto already separates **derivation** from **governance overlays**:

1. **Derive the base IR from existing schemas or catalogs**
   - `mix selecto.gen.domain MyApp.Sales.Order` (`selecto_mix`) generates the base domain + overlay scaffold from Ecto schemas or a live database catalog.
   - `Selecto.EctoAdapter.schema_to_domain/2` (`lib/selecto/ecto_adapter.ex`) introspects an Ecto schema and associations directly into the base domain map.
2. **Keep human-authored rules in a small overlay**
   - `Selecto.Config.Overlay.merge/2` merges plain overlay maps into a derived base domain.
   - `Selecto.Config.OverlayDSL` (`lib/selecto/config/overlay_dsl.ex`) already provides compile-time macros (`@redactions`, `defcolumn`, `deffilter`, `defjoin`, `defwrite_operation`, `defwrite_field`, `defaction`, `defcapability`, `defcte`, etc.) for customizing generated domains without editing raw nested maps.
3. **Compile and validate portable IR**
   - `Selecto.Domain.validate/1` and `Selecto.Domain.check/2` validate the normalized portable contract offline.
   - `Selecto.Domain.SchemaV2` (`lib/selecto/domain/schema_v2.ex`) removes significant boilerplate from the portable JSON IR itself: declaring tenancy once under top-level `tenant`, deriving `fields` from the keys of `columns`, implying single-action capabilities, and computing canonical RFC 8785 SHA-256 fingerprints.

---

## 2. Where friction still remains

Even with `mix selecto.gen.domain` and `Selecto.Config.OverlayDSL`, three real authoring gaps show up in day-to-day Elixir apps:

1. **Standalone domains without Ecto or `selecto_mix`:** Lightweight services, scripts, Livebooks, and documentation examples often want to define a small 2–3 table domain inline in one Elixir module without generating files or hand-typing duplicated `fields` + `columns` + `associations` + `joins` maps.
2. **Split mental model between base map, `OverlayDSL`, and `QueryLibrary.DSL`:** Today, a team authoring a governed domain with reusable segments has to know three different shapes: raw domain map (or generator output), `Selecto.Config.OverlayDSL` for column/write/action overrides, and `Selecto.QueryLibrary.DSL` (`lib/selecto/query_library/dsl.ex`) for `defsegment` / `defprojection` / `defordering` / `defview`.
3. **Compile-time feedback:** A raw map returned by `def domain, do: %{...}` fails only when `Selecto.Domain.validate/1` or `Selecto.configure/3` runs at runtime/test time. By contrast, `Selecto.QueryLibrary.DSL` validates the compiled map in `@before_compile` (`lib/selecto/query_library/dsl.ex:58-73`), catching typos, duplicate names, and undeclared parameter references during `mix compile`.

---

## 3. Proposed `Selecto.Domain.DSL` prototype sketch

Mirroring `Selecto.QueryLibrary.DSL` (`Module.register_attribute(..., accumulate: true)` + `@before_compile` validation + `Macro.escape/1` emitting a plain data map), a thin `Selecto.Domain.DSL` compiles directly to the exact normalized Domain IR (no runtime DSL interpreter, no hidden callbacks):

```elixir
defmodule MyApp.Domains.Orders do
  use Selecto.Domain.DSL,
    id: "orders",
    name: "Orders",
    from_ecto: MyApp.Sales.Order # optional: derives base source + columns + associations

  tenant field: :tenant_id, required: true
  redact [:internal_cost, :fraud_notes]

  # Optional explicit source declarations when not using `from_ecto:`
  # source "orders", primary_key: :id do
  #   column :id, :integer
  #   column :tenant_id, :integer
  #   column :customer_id, :integer
  #   column :status, :string
  #   column :total, :decimal
  #   column :internal_cost, :decimal
  #   column :created_at, :utc_datetime
  # end

  join :customer,
    table: "customers",
    primary_key: :id,
    tenant_field: :tenant_id,
    on: [customer_id: :id],
    type: :left do
    column :id, :integer
    column :tenant_id, :integer
    column :name, :string
    column :tier, :string
  end

  # Opt-in write & action surface (omitted for read-only domains)
  writes do
    allow :update, require_filter: true
    updatable [:status]
    transition :status, from: "pending", to: ["approved", "cancelled"]
  end

  action :approve,
    scope: :row,
    capability: "orders.approve",
    preconditions: [eq: {:balance_cents, 0}, eq: {:fraud_hold, false}],
    transition: [field: :status, from: "pending", to: "approved"]
end
```

### What `@before_compile` emits

At compile time, `Selecto.Domain.DSL.__before_compile__/1`:

1. Assembles the plain authored map (merging `from_ecto:` base output if given, deriving `source.fields` from declared columns automatically, and populating `schemas`, `source.associations`, `joins`, `writes`, `actions`, and `capabilities`).
2. Runs **both** `Selecto.Domain.validate/1` (portable schema contract) and `Selecto.DomainValidator.validate_domain!/1` (runtime join/cycle/association rules) at compile time — failing `mix compile` on invalid references, unknown join targets, or malformed tenant rules.
3. Escapes the validated map into `domain/0` and optionally wires `use Selecto.Domain.Registry, id: id` and `to_json/0` (exporting canonical Schema v2 JSON for `<selecto-explorer>`, `selecto_mcp`, or cross-language static codegen).

```elixir
# Generated functions on MyApp.Domains.Orders:
MyApp.Domains.Orders.domain()     # => plain normalized Elixir domain map
MyApp.Domains.Orders.domain_id()  # => "orders" (via Selecto.Domain.Registry)
MyApp.Domains.Orders.to_json()    # => canonical portable Domain JSON string
```

---

## 4. Trade-off comparison

| Dimension | Derived base (`gen.domain` / `EctoAdapter`) + Overlays (`OverlayDSL`) | Raw Map / Domain JSON (IR) | Proposed `Selecto.Domain.DSL` |
| --- | --- | --- | --- |
| **Schema duplication** | None (introspected from Ecto or DB) | High if hand-written | None with `from_ecto:`; minimal when standalone |
| **Compile-time checks** | Overlay syntax checked; merged domain validated at runtime/test | Runtime / offline CLI (`Selecto.Domain.check/2`) | Full `Domain.validate/1` + `DomainValidator` at `mix compile` |
| **Zero-redeploy JSON evolution** | Export merged map to JSON | Native (JSON is the wire artifact) | Native (`to_json/0` emits identical portable JSON IR) |
| **Cross-language portability** | Elixir-side authoring → portable JSON | Portable across all runtimes | Elixir-side authoring → identical portable JSON |
| **Learning / maintenance surface** | Already exists and tested | Zero macro magic; pure data | New macro surface to document and keep in sync with Schema v2 |
| **Escape hatch / dynamism** | Dynamic runtime map assembly works cleanly | Arbitrary runtime composition | Compile-time data only (same constraint as `QueryLibrary.DSL`) |

---

## 5. Recommendation

1. **Keep the portable Domain IR (Elixir map / Schema v2 JSON) as the single source of truth.** Never let a macro DSL become the runtime representation or smuggle Elixir closures into portable contracts.
2. **Lead docs with `mix selecto.gen.domain` / `Selecto.EctoAdapter.schema_to_domain/2` + overlays (`Selecto.Config.OverlayDSL`)** for real applications, and explicitly introduce inline maps in Quick Starts as the compiled IR.
3. **Treat `Selecto.Domain.DSL` as a thin, additive Elixir ergonomics layer (post-0.6 / pre-1.0)** built on the exact `Selecto.QueryLibrary.DSL` pattern:
   - Strictly compile-time data (enforced by `Code.eval_quoted` literal evaluation, matching `Selecto.QueryLibrary.DSL.literal!/2`).
   - Compiles down to the exact same normalized Domain IR + Schema v2 JSON.
   - Consolidates `OverlayDSL` and `QueryLibrary.DSL` directives so Elixir teams have one concise module syntax when they want it, while dynamic/generated/JSON-loaded domains keep working unchanged.
