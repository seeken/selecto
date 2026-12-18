Code.require_file("support/physical_schema_fixtures.exs", __DIR__)

defmodule Selecto.PhysicalSchemaApplyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Selecto.PhysicalSchemaFixtures

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{Apply, Error, Introspection, Plan}
  alias Selecto.PhysicalSchemaFakeAdapter, as: Adapter

  defp connect(tables) do
    {:ok, connection} = Adapter.start(tables)
    connection
  end

  defp plan!(connection, desired) do
    {:ok, identities} = Apply.identities(Adapter, connection)
    scope = [desired: desired, identities: identities]
    {:ok, actual} = Introspection.introspect(Adapter, connection, scope)
    {:ok, plan} = Plan.plan(desired, actual)
    plan
  end

  defp without_index, do: put_in(postgresql_tables(), ["orders", :indexes], [])

  defp with_legacy do
    column = %{type: :string, physical_type: :text, nullable: true, default: nil}

    postgresql_tables()
    |> update_in(["orders", :fields], &(&1 ++ [:legacy]))
    |> put_in(["orders", :columns, :legacy], column)
  end

  defp ddl(connection), do: Enum.filter(Adapter.log(connection), &(&1 =~ ~r/\A(CREATE|ALTER)/))

  test "runs the plan and its ledger row in one transaction" do
    connection = connect(without_index())
    plan = plan!(connection, desired())

    assert {:ok, %{status: :applied, operations: 1, plan_hash: hash, verification: nil}} =
             Apply.apply(Adapter, connection, plan, [])

    assert hash == plan.plan_hash

    assert ["BEGIN", lock, index, create, insert, "COMMIT"] = Adapter.log(connection)
    assert lock =~ "pg_advisory_xact_lock"
    assert index =~ ~s|CREATE INDEX "orders_status_index"|
    assert create =~ ~s|CREATE TABLE IF NOT EXISTS "public"."_selecto_schema"|
    assert insert =~ "VALUES ($1, $2, $3, $4, $5, $6)"

    assert {:ok, entry} = Apply.last_entry(Adapter, connection)
    assert entry.manifest_fingerprint == plan.desired_fingerprint
    assert entry.plan_hash == hash
    assert entry.dialect == "postgresql"
    assert entry.classification == "compatible"
    assert {:ok, _time, 0} = DateTime.from_iso8601(entry.applied_at)
  end

  test "refuses a stale plan without running it" do
    connection = connect(without_index())
    plan = plan!(connection, desired())
    Adapter.update(connection, &%{&1 | tables: with_legacy()})

    assert Apply.apply(Adapter, connection, plan, []) == {:error, :stale_plan}
    assert ddl(connection) == []
    assert List.last(Adapter.log(connection)) == "ROLLBACK"
    assert Adapter.ledger(connection) == []
  end

  test "a breaking operation must be accepted by its key" do
    connection = connect(with_legacy())
    plan = plan!(connection, desired())
    key = "drop_column:public.orders.legacy"
    assert Apply.unaccepted_operations(plan, []) == [key]

    for acceptance <- [
          nil,
          [],
          ["drop_column:public.orders.other"],
          %{"operations" => [key], "plan_hash" => "sha256:other"}
        ] do
      assert Apply.apply(Adapter, connection, plan, acceptance: acceptance) ==
               {:error, :unaccepted_breaking_operations}
    end

    assert Adapter.log(connection) == []

    acceptance = %{"operations" => [key], "plan_hash" => plan.plan_hash}
    assert {:ok, _result} = Apply.apply(Adapter, connection, plan, acceptance: acceptance)
    assert [drop, _ledger] = ddl(connection)
    assert drop =~ ~s|DROP COLUMN "legacy"|
  end

  test "refuses an edited plan and one for another schema" do
    connection = connect(without_index())
    plan = plan!(connection, desired())

    assert {:error, %Error{code: :plan_hash_mismatch}} =
             Apply.apply(Adapter, connection, %{plan | operations: []}, [])

    other = manifest() |> put_field("status", %{"length" => 30}) |> desired()

    assert {:error, %Error{code: :desired_mismatch}} =
             Apply.apply(Adapter, connection, plan, desired: other)

    assert Adapter.log(connection) == []
  end

  test "a failed statement rolls back and names itself" do
    connection = connect(without_index())
    plan = plan!(connection, desired())
    Adapter.update(connection, &%{&1 | fail_on: "CREATE INDEX"})

    assert {:error, %Error{code: :apply_failed, details: %{statement: statement}}} =
             Apply.apply(Adapter, connection, plan, [])

    assert statement =~ "CREATE INDEX"
    assert List.last(Adapter.log(connection)) == "ROLLBACK"
    assert Adapter.ledger(connection) == []
  end

  test "a concurrent index is built after the transaction, then recorded" do
    index = %{"columns" => ["status"], "concurrently" => true}
    desired = manifest() |> put_orders(%{"indexes" => [index]}) |> desired()
    connection = connect(without_index())
    plan = plan!(connection, desired)

    Adapter.update(connection, &%{&1 | fail_on: "CONCURRENTLY"})

    assert {:error, %Error{details: %{committed: true}}} =
             Apply.apply(Adapter, connection, plan, [])

    assert Adapter.ledger(connection) == []

    Adapter.update(connection, &%{&1 | fail_on: nil, log: []})
    assert {:ok, _result} = Apply.apply(Adapter, connection, plan, [])

    assert ["BEGIN", _lock, "COMMIT", build, _create, _insert] = Adapter.log(connection)
    assert build =~ "CREATE INDEX CONCURRENTLY"
    assert [_row] = Adapter.ledger(connection)
  end

  test "a plan that changes nothing is recorded nowhere" do
    connection = connect(postgresql_tables())
    plan = plan!(connection, desired())

    assert {:ok, %{status: :noop, verification: %{status: :ok}}} =
             Apply.apply(Adapter, connection, plan, desired: desired())

    assert Adapter.ledger(connection) == []
  end

  test "recorded ids make a later rename recognizable" do
    named = manifest() |> put_field("status", %{"id" => "f_status"})
    connection = connect(without_index())
    plan = plan!(connection, desired(named))
    assert {:ok, _result} = Apply.apply(Adapter, connection, plan, [])

    renamed =
      named
      |> put_field("status", %{"column" => "state"})
      |> put_orders(%{"constraints" => %{}, "indexes" => []})

    keys = connection |> plan!(desired(renamed)) |> Map.fetch!(:operations) |> Enum.map(& &1.key)
    assert "rename_column:public.orders.status->state" in keys
    refute "drop_column:public.orders.status" in keys
  end

  describe "verify_on_boot/4" do
    test "passes for a matching database, whatever the ledger says" do
      connection = connect(postgresql_tables())

      assert {:ok, %{status: :ok, ledger: :missing}} =
               Apply.verify_on_boot(Adapter, connection, desired(), [])

      assert {:error, %{status: :drift, ledger: :missing}} =
               Apply.verify_on_boot(Adapter, connection, desired(), require_ledger: true)
    end

    test "fails closed on drift, and only warns on request" do
      connection = connect(without_index())

      assert {:error, %{status: :drift, differences: [%{kind: :missing_index}]}} =
               Apply.verify_on_boot(Adapter, connection, desired(), [])

      log =
        capture_log(fn ->
          assert {:ok, %{status: :drift}} =
                   Apply.verify_on_boot(Adapter, connection, desired(), warn_only: true)
        end)

      assert log =~ "missing_index"
    end

    test "reports whether the ledger is of this schema" do
      connection = connect(without_index())
      desired = desired()
      assert {:ok, _} = Apply.apply(Adapter, connection, plan!(connection, desired), [])
      Adapter.update(connection, &%{&1 | tables: postgresql_tables()})

      assert {:ok, %{ledger: :current}} =
               Apply.verify_on_boot(Adapter, connection, desired, require_ledger: true)

      other = PhysicalSchema.new(store_id: "shop", tables: [hd(desired.tables)])
      assert {:ok, %{ledger: :stale}} = Apply.verify_on_boot(Adapter, connection, other, [])
    end
  end
end
