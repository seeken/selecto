# Typed Field Constants & DTO Generation From Domain JSON

A fair objection from teams accustomed to `sqlc`, `jOOQ`, Prisma, or Drizzle is:

> *"String field paths like `"customer.name"` or `"total_cents"` are great for runtime UIs and AI agents, but in my application backend I want the compiler to catch a renamed column before code ever ships."*

Selecto's answer is **not** to give up runtime query dynamism — it is to treat the portable **Domain JSON** as the single schema artifact that drives **both**:

1. **Runtime surfaces** (`<selecto-explorer>`, `selecto_views`, `/api/selecto/*`, `/mcp`) that inspect the Domain JSON dynamically.
2. **Compile-time typed field constants and row DTOs** generated in CI for static application code in **TypeScript, Go, JVM (Java/Kotlin), and .NET (C#)**.

Because the generator reads the exact same governed Domain JSON (including `redact_fields`), two things happen automatically:

- **No field typos in static callers:** Renaming `total_cents` to `amount_cents` breaks compilation immediately in every static service calling that domain.
- **Redacted columns cannot even be named in generated code:** Columns listed in `source.redact_fields` (or marked `redacted: true` / `hidden: true`) are omitted from the generated public field constants and DTOs.

---

## 1. Input: one portable Domain JSON contract

Keep the domain contract as JSON, for example in `domains/orders.json`. `Selecto.Domain.validate_json/1` checks such a document:

```json
{
  "schema_version": 1,
  "domain_version": "1.2.0",
  "name": "Orders",
  "tenant_required": true,
  "source": {
    "source_table": "orders",
    "primary_key": "id",
    "tenant_field": "tenant_id",
    "redact_fields": ["internal_cost"],
    "fields": ["id", "tenant_id", "customer_id", "status", "total_cents", "internal_cost", "created_at"],
    "columns": {
      "id": { "type": "integer" },
      "tenant_id": { "type": "integer" },
      "customer_id": { "type": "integer" },
      "status": { "type": "string" },
      "total_cents": { "type": "integer" },
      "internal_cost": { "type": "integer" },
      "created_at": { "type": "utc_datetime" }
    },
    "associations": {
      "customer": { "queryable": "customers", "field": "customer", "owner_key": "customer_id", "related_key": "id" }
    }
  },
  "schemas": {
    "customers": {
      "source_table": "customers",
      "primary_key": "id",
      "tenant_field": "tenant_id",
      "redact_fields": ["tax_id"],
      "fields": ["id", "tenant_id", "name", "tier", "tax_id"],
      "columns": {
        "id": { "type": "integer" },
        "tenant_id": { "type": "integer" },
        "name": { "type": "string" },
        "tier": { "type": "string" },
        "tax_id": { "type": "string" }
      }
    }
  },
  "joins": {
    "customer": { "type": "left" }
  }
}
```

### Normalization rules for any code generator

A generator (typically 60–120 lines in your repo's native build tool) follows four deterministic rules:

1. **Validate first** — run `Selecto.Domain.check/2` (or `Domain.parse(doc, true)` in TypeScript) so invalid JSON never generates code.
2. **Walk root + reachable joins** — root columns emit bare paths (`"id"`, `"total_cents"`), joined columns emit dotted paths (`"customer.name"`, `"customer.tier"`), recursively for nested `joins`.
3. **Strip withheld fields** — skip any column present in `redact_fields` (root or joined schema) or carrying `hidden`, `internal` or `redacted: true`. Never emit `internal_cost` or `customer.tax_id`.
4. **Map canonical Selecto types to host types:**

| Selecto type | TypeScript | Go | Java / Kotlin | C# (.NET) |
| --- | --- | --- | --- | --- |
| `integer` | `number` | `int64` | `long` / `Long` | `long` |
| `bigint` | `string \| bigint` | `int64` | `long` / `Long` | `long` |
| `decimal` | `string` (exact) | `string` / `decimal.Decimal` | `BigDecimal` | `decimal` |
| `float` | `number` | `float64` | `double` / `Double` | `double` |
| `string` / `uuid` | `string` | `string` | `String` | `string` |
| `boolean` | `boolean` | `bool` | `boolean` / `Boolean` | `bool` |
| `date` | `string` (ISO-8601) | `time.Time` | `LocalDate` | `DateOnly` |
| `utc_datetime` | `string` (ISO-8601) | `time.Time` | `Instant` | `DateTimeOffset` |
| `json` / `jsonb` | `unknown` | `json.RawMessage` | `JsonNode` | `JsonElement` |

---

## 2. Generated output & caller ergonomics by ecosystem

### TypeScript (`@selecto/typescript` / `@selecto/cloudflare`)

Generated file (`src/generated/orders.fields.ts`):

```ts
// Code generated from domains/orders.json (v1.2.0). DO NOT EDIT.

export const OrdersFields = {
  id: "id",
  tenantId: "tenant_id",
  customerId: "customer_id",
  status: "status",
  totalCents: "total_cents",
  createdAt: "created_at",
  customerIdJoined: "customer.id",
  customerName: "customer.name",
  customerTier: "customer.tier",
} as const;

export type OrdersField = (typeof OrdersFields)[keyof typeof OrdersFields];

export interface OrdersRow {
  readonly id: number;
  readonly tenant_id: number;
  readonly customer_id: number;
  readonly status: string;
  readonly total_cents: number;
  readonly created_at: string;
  readonly "customer.id": number;
  readonly "customer.name": string;
  readonly "customer.tier": string;
}

export type OrdersProjection<K extends OrdersField> = Pick<OrdersRow, K>;
```

Bind the engine to the authenticated tenant. Use the generated projection keys:

```ts
import { Expr } from "@selecto/typescript";
import { OrdersFields as F, type OrdersProjection } from "./generated/orders.fields.js";

const cols = [F.id, F.totalCents, F.customerName] as const;
type SummaryRow = OrdersProjection<(typeof cols)[number]>;

const query = engine.query()
  .select(...cols)
  .where(Expr.eq(F.status, "paid"))
  .where(Expr.gt(F.totalCents, 10_000))
  .orderBy(F.createdAt, "desc");
// OrdersProjection accepts only values from OrdersFields.
```

### Go (`selecto-go`)

Generated file (`internal/domains/orders_fields_gen.go`):

```go
// Code generated from domains/orders.json (v1.2.0). DO NOT EDIT.
package domains

import "time"

type OrdersField string

const (
	OrdersID           OrdersField = "id"
	OrdersTenantID     OrdersField = "tenant_id"
	OrdersCustomerID   OrdersField = "customer_id"
	OrdersStatus       OrdersField = "status"
	OrdersTotalCents   OrdersField = "total_cents"
	OrdersCreatedAt    OrdersField = "created_at"
	OrdersCustomerName OrdersField = "customer.name"
	OrdersCustomerTier OrdersField = "customer.tier"
)

type OrdersSummaryDTO struct {
	ID           int64     `json:"id"`
	TotalCents   int64     `json:"total_cents"`
	CustomerName string    `json:"customer.name"`
	CreatedAt    time.Time `json:"created_at"`
}
```

Use a tenant-bound engine and import `github.com/seeken/selecto-go/expr` and the generated `domains` package.

```go
query := engine.Query().
	Select(string(domains.OrdersID), string(domains.OrdersTotalCents), string(domains.OrdersCustomerName)).
	Where(expr.Eq(string(domains.OrdersStatus), "paid"),
		expr.GT(string(domains.OrdersTotalCents), 10000)).
	OrderBy(string(domains.OrdersCreatedAt), "desc")
```

### JVM — Java / Kotlin (`selecto-jvm`)

Generated file (`OrdersFields.java`):

```java
// Code generated from domains/orders.json (v1.2.0). DO NOT EDIT.
package com.example.domains;

import java.time.Instant;

public final class OrdersFields {
  private OrdersFields() {}

  public record FieldRef<T>(String path, Class<T> valueType) {}

  public static final FieldRef<Long> ID = new FieldRef<>("id", Long.class);
  public static final FieldRef<String> STATUS = new FieldRef<>("status", String.class);
  public static final FieldRef<Long> TOTAL_CENTS = new FieldRef<>("total_cents", Long.class);
  public static final FieldRef<Instant> CREATED_AT = new FieldRef<>("created_at", Instant.class);
  public static final FieldRef<String> CUSTOMER_NAME = new FieldRef<>("customer.name", String.class);
  public static final FieldRef<String> CUSTOMER_TIER = new FieldRef<>("customer.tier", String.class);

  public record OrderSummaryDto(long id, long totalCents, String customerName, Instant createdAt) {}
}
```

Static caller usage (Java or Kotlin) prevents both field-name typos and type mismatches in typed filter helpers (`eq(FieldRef<T>, T value)`):

```java
var query = engine.query()
    .select(OrdersFields.ID.path(), OrdersFields.TOTAL_CENTS.path(), OrdersFields.CUSTOMER_NAME.path())
    .filterEq(OrdersFields.STATUS.path(), "paid")
    .filterGt(OrdersFields.TOTAL_CENTS.path(), 10_000L);
```

### .NET — C# (`selecto-dotnet`)

Generated file (`OrdersFields.g.cs`):

```csharp
// Code generated from domains/orders.json (v1.2.0). DO NOT EDIT.
namespace Example.Domains;

public readonly record struct FieldRef<T>(string Path);

public static class OrdersFields
{
    public static readonly FieldRef<long> Id = new("id");
    public static readonly FieldRef<string> Status = new("status");
    public static readonly FieldRef<long> TotalCents = new("total_cents");
    public static readonly FieldRef<DateTimeOffset> CreatedAt = new("created_at");
    public static readonly FieldRef<string> CustomerName = new("customer.name");
    public static readonly FieldRef<string> CustomerTier = new("customer.tier");
}

public sealed record OrderSummaryDto(
    long Id,
    long TotalCents,
    string CustomerName,
    DateTimeOffset CreatedAt);
```

---

## 3. Wire codegen into migration CI alongside catalog drift

Pair field-constant generation with the catalog-drift check documented in [production guardrails](production_guardrails.md#catalog-drift-belongs-in-migration-ci):

```sh
# 1. Verify the Domain JSON matches the migrated database catalog
mix selecto.domain.drift --domain domains/orders.json --catalog catalog.json --json

# 2. Regenerate typed field constants / DTOs from domains/orders.json
mise run domains:codegen

# 3. Fail CI if generated files are stale, then typecheck / compile services
git diff --exit-code -- src/generated/ internal/domains/
```

This closes the loop cleanly:

- **Database migration → Domain JSON** is verified by `mix selecto.domain.drift`.
- **Domain JSON → Static backend callers** is verified at compile time via generated typed field constants and DTOs.
- **Domain JSON → Dynamic `<selecto-explorer>` UI & `/mcp` agents** continues to work with zero codegen and zero redeploys when new non-breaking columns are published.
