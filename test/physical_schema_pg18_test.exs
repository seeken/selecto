defmodule Selecto.PhysicalSchemaPG18Test do
  use ExUnit.Case, async: true

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Manifest, Plan, SkipScan}
  alias Selecto.PhysicalSchema.Renderer.Postgresql

  describe "PG 18+ uuidv7() primary keys (SEL-316)" do
    test "renderer upgrades gen_random_uuid() UUID PK to uuidv7() on pg_version >= 18" do
      id_col = %{name: "id", type: "uuid", nullable: false, default: "gen_random_uuid()"}

      desired =
        PhysicalSchema.new(
          dialect: :postgresql,
          tables: [%{id: "events", table: "events", columns: [id_col], primary_key: ["id"]}]
        )

      {:ok, plan} = Plan.plan(desired, PhysicalSchema.new(dialect: :postgresql))

      {:ok, sql17} = Postgresql.to_sql(plan, pg_version: 17)
      assert sql17 =~ "DEFAULT gen_random_uuid()"
      refute sql17 =~ "uuidv7()"

      {:ok, sql18} = Postgresql.to_sql(plan, pg_version: 18)
      assert sql18 =~ "DEFAULT uuidv7()"
      refute sql18 =~ "gen_random_uuid()"

      {:ok, sql19} = Postgresql.to_sql(plan, pg_version: 19)
      assert sql19 =~ "DEFAULT uuidv7()"
    end

    test "synthesizer defaults single-column UUID PK to uuidv7() on pg_version >= 18" do
      domain = %{
        name: "LedgerEvents",
        source: %{
          source_table: "events",
          primary_key: :id,
          fields: [:id, :tenant_id, :kind],
          columns: %{
            id: %{type: :uuid},
            tenant_id: %{type: :integer},
            kind: %{type: :string}
          }
        }
      }

      {:ok, manifest17} = Manifest.synthesize(%{"events" => domain}, pg_version: 17)
      id17 = Enum.find(hd(manifest17["entities"])["fields"], &(&1["column"] == "id"))
      refute Map.has_key?(id17, "default")

      {:ok, manifest18} = Manifest.synthesize(%{"events" => domain}, pg_version: 18)
      id18 = Enum.find(hd(manifest18["entities"])["fields"], &(&1["column"] == "id"))
      assert id18["default"] == %{"expression" => "uuidv7()"}
    end
  end

  describe "PG 18+ B-tree Skip Scan index planner (SEL-316)" do
    test "flags redundant secondary B-tree index covered by wider composite index on pg_version >= 18" do
      cols = [
        %{name: "id", type: "integer", nullable: false, identity: :by_default},
        %{name: "tenant_id", type: "integer", nullable: false},
        %{name: "status", type: "string", nullable: false},
        %{name: "created_at", type: "utc_datetime", nullable: false}
      ]

      indexes = [
        %{name: "orders_t_status_created_idx", columns: ["tenant_id", "status", "created_at"]},
        %{name: "orders_t_created_idx", columns: ["tenant_id", "created_at"]},
        %{name: "orders_unique_t_created_idx", columns: ["tenant_id", "created_at"], unique: true}
      ]

      desired =
        PhysicalSchema.new(
          dialect: :postgresql,
          tables: [
            %{id: "orders", table: "orders", columns: cols, primary_key: ["id"], indexes: indexes}
          ]
        )

      empty = PhysicalSchema.new(dialect: :postgresql)

      # PG 17: no Skip Scan warnings, all 3 indexes planned
      {:ok, plan17} = Plan.plan(desired, empty, pg_version: 17)
      assert plan17.warnings == []
      add_idx17 = Enum.filter(plan17.operations, &(&1.op == :add_index))
      assert length(add_idx17) == 3

      # PG 18: emits Skip Scan advisory for non-unique orders_t_created_idx (never flags unique index!)
      {:ok, plan18} = Plan.plan(desired, empty, pg_version: 18)
      assert [finding] = plan18.warnings
      assert finding.kind == :skip_scan_redundant_index
      assert finding.name == "orders_t_created_idx"
      assert finding.covered_by == "orders_t_status_created_idx"
      assert finding.skipped_columns == ["status"]
      assert finding.min_pg_version == 18

      # Plan JSON round-trip preserves plan_hash and Skip Scan warning cleanly
      json = Plan.to_json(plan18)
      assert {:ok, decoded} = Plan.from_json(json)
      assert decoded.plan_hash == plan18.plan_hash
      assert length(decoded.warnings) == 1

      # PG 18 with deduplicate_skip_scan: true elides the redundant :add_index op
      {:ok, plan18_dedup} = Plan.plan(desired, empty, pg_version: 18, deduplicate_skip_scan: true)

      add_idx_names =
        plan18_dedup.operations
        |> Enum.filter(&(&1.op == :add_index))
        |> Enum.map(& &1.index.name)
        |> Enum.sort()

      assert add_idx_names == ["orders_t_status_created_idx", "orders_unique_t_created_idx"]

      assert SkipScan.covered_by_skip_scan?(["tenant_id", "status", "created_at"], [
               "tenant_id",
               "created_at"
             ])

      refute SkipScan.covered_by_skip_scan?(["tenant_id", "created_at"], ["status", "created_at"])
    end
  end
end
