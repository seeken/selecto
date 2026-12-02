defmodule SelectoUpdato.SharedCaseParityTest do
  use ExUnit.Case, async: true
  alias SelectoUpdato.{DirectWrite, PortableCommand}

  defp domain do
    %{
      source: %{
        source_table: "parity_rows",
        primary_key: :id,
        fields: [:id, :name],
        columns: %{id: %{type: :integer}, name: %{type: :string}}
      },
      schemas: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:id]]}
        },
        fields: %{
          id: %{insertable: true},
          name: %{insertable: true, updatable: true, required_on: [:update]}
        }
      }
    }
  end

  test "upsert requires update values and conflict mask membership" do
    for {values, mask} <- [{%{id: 1}, []}, {%{id: 1, name: "audit"}, []}] do
      op = domain() |> SelectoUpdato.new() |> SelectoUpdato.upsert(values)

      assert {:error, %{details: %{code: :missing_required_write_fields}}} =
               PortableCommand.compile(%{op | upsert_update_fields: mask})
    end

    op = domain() |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{id: 1, name: "audit"})
    assert {:ok, _, _} = PortableCommand.compile(%{op | upsert_update_fields: [:name]})
  end

  test "revision declarations refuse every upsert branch" do
    d = put_in(domain(), [:writes, :row_revision], %{column: :name, required: true})
    op = d |> SelectoUpdato.new() |> SelectoUpdato.upsert(%{id: 1, name: "bypass"})

    assert {:error, %{details: %{code: :row_revision_upsert_unsupported}}} =
             PortableCommand.compile(op)
  end

  test "direct bridge retains required update validation on an upsert" do
    raw = domain() |> Jason.encode!() |> Jason.decode!()

    assert {:error, %{details: %{code: :missing_required_write_fields}}} =
             DirectWrite.build(raw, %{
               "operation" => "upsert",
               "relation" => "root",
               "assignments" => %{"id" => 1},
               "conflict_target" => ["id"],
               "upsert_update_fields" => []
             })
  end

  defmodule NoPreviewIO do
    def name, do: :postgresql

    def write_capabilities(_) do
      send(self(), :preview_touched_adapter)
      raise "Preview must refuse before accessing the adapter"
    end
  end

  test "protected omitted collection preview refuses before adapter IO" do
    child = domain()

    d =
      put_in(domain(), [:writes, :relationships], %{
        items: %{
          writable: true,
          cardinality: :many,
          ownership: :owned,
          allowed_ops: [:insert, :update],
          parent_key: :id,
          child_key: :id,
          identity_fields: [:id],
          domain: child,
          rules: [[count: [min: 1]]]
        }
      })

    op =
      d
      |> SelectoUpdato.new()
      |> SelectoUpdato.filter({:id, 1})
      |> SelectoUpdato.update(%{name: "preview"})

    assert {:error, %Selecto.Error{code: :required_data_rule_pending}} =
             SelectoUpdato.preview(op, %Selecto{adapter: NoPreviewIO, connection: self()})

    refute_received :preview_touched_adapter
  end

  test "upsert conflict identity filters must match assigned conflict keys exactly" do
    for {filter, accepted} <- [{{:id, 1}, true}, {{:id, 2}, false}, {{:name, "audit"}, false}] do
      op =
        domain()
        |> SelectoUpdato.new()
        |> SelectoUpdato.filter(filter)
        |> SelectoUpdato.upsert(%{id: 1, name: "audit"})

      result = PortableCommand.compile(op)
      assert match?({:ok, _, _}, result) == accepted
    end
  end

  test "prepared loader transaction aborts keep their retry identity" do
    for {state, code} <- [{"40P01", "deadlock_detected"}, {"40001", "serialization_failure"}] do
      error =
        Selecto.Error.new(:candidate_state_load_failed, "Write failed",
          details: %{sqlstate: state}
        )

      assert error.code == code
      assert error.details.retryable
      assert Selecto.Error.normalize(error) == error
    end
  end
end
