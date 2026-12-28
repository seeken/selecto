Code.require_file("support/parent_type_cases.exs", __DIR__)

defmodule Selecto.WriteReferenceConditionsTest do
  # A check of the written row that the adapter does not know is refused by the core. An
  # adapter that ignored it would store the row unchecked.
  use ExUnit.Case, async: true

  alias Selecto.Write

  alias Selecto.Write.{
    Batch,
    Capabilities,
    Command,
    Error,
    Graph,
    Preview,
    ReferenceConditions,
    Result
  }

  alias SelectoTest.ParentTypeCases, as: Cases
  alias SelectoUpdato.PortableCommand

  defmodule OtherAdapter do
    @behaviour Selecto.DB.Adapter
    @behaviour Selecto.DB.WriteAdapter

    def name, do: :other
    def connect(connection), do: {:ok, connection}
    def execute(_connection, _query, _params, _opts), do: {:ok, %{rows: [], columns: []}}
    def placeholder(index), do: ["$", Integer.to_string(index)]
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def supports?(_feature), do: false

    def write_capabilities({_pid, known}) do
      Map.merge(
        %{
          protocol_version: 1,
          insert: true,
          update: true,
          upsert: true,
          delete: true,
          write_graph: true,
          returning: true,
          generated_keys: :returning,
          atomic_batch: true,
          transactions: true,
          prepared_candidate_state: true
        },
        known
      )
    end

    def preview_write(_connection, _write, _opts), do: {:ok, %Preview{statements: []}}
    def execute_write(connection, write, _opts), do: written(connection, write)
    def execute_write_unsafe(connection, write, _opts), do: written(connection, write)

    def execute_prepared_write_unsafe(connection, prepare, _opts) do
      with {:ok, write, _context} <- prepare.(fn _request -> {:error, :unused} end),
           do: written(connection, write)
    end

    defp written({pid, _known}, write) do
      send(pid, {:written, write})
      {:ok, %Result{operation: :update, affected_rows: 1}}
    end
  end

  test "one command, a batch, a graph and a prepared write are refused before the adapter" do
    command = command(update(%{"parent_type" => "vendor"}))
    graph = graph(%{"create" => [%{"id" => 100, "parent_type" => "vendor"}]})

    for write <- [command, %Batch{commands: [command]}, graph] do
      assert :reference_conditions in Capabilities.requirements(write)

      for run <- [&Write.execute_unsafe/2, &Write.preview/2, &prepared/2] do
        assert {:error,
                %Error{
                  type: :write_capability_missing,
                  details: %{missing: [:reference_conditions]}
                }} = run.(engine(%{}), write)

        refute_received {:written, _write}
      end

      assert {:ok, _result} = Write.execute_unsafe(engine(%{reference_conditions: true}), write)
      assert_received {:written, ^write}
      assert {:ok, _result} = prepared(engine(%{reference_conditions: true}), write)
      assert_received {:written, ^write}
    end
  end

  test "the governed entry point answers the same" do
    engine =
      Selecto.configure!(
        strip_schema_version(Cases.notes("choice")),
        {self(), %{}},
        adapter: OtherAdapter
      )

    assert {:error, %{type: :write_capability_missing}} =
             %{"parent_type" => "vendor"}
             |> update()
             |> SelectoUpdato.execute(Selecto.with_tenant(engine, 7))

    refute_received {:written, _write}
  end

  test "an upsert needs the check for the row that it may update" do
    upsert = fn values ->
      Cases.notes("choice")
      |> strip_schema_version()
      |> SelectoUpdato.new()
      |> SelectoUpdato.upsert(Map.put(values, "tenant_id", 7))
      |> SelectoUpdato.conflict_target([:tenant_id, :id])
      |> command()
    end

    assert :reference_conditions in Capabilities.requirements(
             upsert.(%{"id" => 10, "parent_type" => "vendor"})
           )

    refute :reference_conditions in Capabilities.requirements(
             upsert.(%{"id" => 10, "body" => "x"})
           )
  end

  test "an upsert that writes the tenant column needs an adapter that keeps the tenant" do
    allowed = %{insertable: true, updatable: true}

    orders = %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :body],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}, body: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations: %{upsert: %{enabled: true, conflict_targets: [[:id]]}},
        fields: %{id: allowed, tenant_id: allowed, body: allowed}
      }
    }

    write =
      orders
      |> SelectoUpdato.new()
      |> SelectoUpdato.upsert(%{"id" => 10, "tenant_id" => 7, "body" => "x"})
      |> SelectoUpdato.conflict_target([:id])

    {:ok, write, _context} = PortableCommand.compile(write, [])

    assert write.metadata.stored_tenants == ["tenant_id"]

    for run <- [&Write.execute_unsafe/2, &prepared/2] do
      assert {:error, %Error{type: :write_capability_missing, details: details}} =
               run.(engine(%{}), write)

      assert details.missing == [:stored_tenants]
      refute_received {:written, _write}

      assert {:ok, _result} = run.(engine(%{stored_tenants: true}), write)
      assert_received {:written, ^write}
    end
  end

  test "a declared foreign key beside conditions needs the check" do
    both = %{"parent_id" => 3, "parent_type" => "vendor"}

    for write <- [
          insert(both),
          update(both, "choice_fk_customers"),
          update(%{"parent_id" => 3}, "choice_fk_customers")
        ],
        do: assert(:reference_conditions in Capabilities.requirements(command(write)))
  end

  test "a kind of check that the adapter does not name is refused" do
    write = command(insert(%{"parent_id" => 3, "parent_type" => "vendor"}))
    update = command(update(%{"parent_type" => "vendor"}))

    for known <- [true, [update: :stored]], kinds = %{reference_conditions: known} do
      for refused <- [write, %Batch{commands: [update, write]}],
          run <- [&Write.execute_unsafe/2, &Write.preview/2, &prepared/2] do
        assert {:error, %Error{type: :write_capability_missing, details: details}} =
                 run.(engine(kinds), refused)

        assert details.missing == [{:reference_conditions, {:insert, :stored}}]
        refute_received {:written, _write}
      end

      assert {:ok, _result} = Write.execute_unsafe(engine(kinds), update)
      assert_received {:written, ^update}
    end

    for known <- [[insert: :stored], ReferenceConditions.kinds()] do
      assert {:ok, _result} =
               Write.execute_unsafe(engine(%{reference_conditions: known}), write)

      assert_received {:written, ^write}
    end
  end

  test "a write with nothing to check needs no support" do
    for write <- [
          command(insert(%{"parent_id" => nil, "parent_type" => "vendor"})),
          command(insert(%{"body" => "x"})),
          command(update(%{"body" => "x"})),
          command(update(%{"parent_id" => nil}, "choice_fk_customers")),
          graph(%{"update" => [%{"id" => 10, "body" => "x"}]})
        ] do
      refute :reference_conditions in Capabilities.requirements(write)
      assert {:ok, _result} = Write.execute_unsafe(engine(%{}), write)
      assert_received {:written, ^write}
    end
  end

  test "a field that chooses the table of a key needs a value" do
    from_body = SelectoUpdato.Mutation.field("body")

    for operation <- [
          insert(%{"parent_id" => 1}),
          update(%{"parent_type" => from_body}),
          update(%{"parent_id" => 3, "parent_type" => from_body}, "choice_fk_customers")
        ] do
      assert {:error, %{type: :invalid_domain, message: message, details: details}} =
               PortableCommand.compile(operation, context: %{tenant_id: 7})

      assert message == "give parent_type as a value: it says which table parent_id refers to"

      assert details == %{
               code: :foreign_key_condition_unknown,
               relation: "notes",
               field: "parent_id",
               missing: "parent_type"
             }
    end
  end

  defp insert(values) do
    Cases.notes("choice_fk_customers")
    |> strip_schema_version()
    |> SelectoUpdato.new()
    |> SelectoUpdato.insert(Map.merge(%{"id" => 100, "tenant_id" => 7}, values))
  end

  defp prepared(engine, write),
    do: Write.execute_prepared_unsafe(engine, fn _loader -> {:ok, write, %{}} end)

  defp engine(known), do: %Selecto{adapter: OtherAdapter, connection: {self(), known}}

  defp update(values, domain \\ "choice") do
    Cases.notes(domain)
    |> strip_schema_version()
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(values)
    |> SelectoUpdato.filter({"id", 10})
  end

  defp command(operation) do
    assert {:ok, %Command{} = command, _context} =
             PortableCommand.compile(operation, context: %{tenant_id: 7})

    command
  end

  defp graph(notes) do
    assert {:ok, %Graph{} = graph, _context} =
             Cases.all()["domains"]["choice"]["customers"]
             |> Cases.domain("graph", false)
             |> strip_schema_version()
             |> SelectoUpdato.new()
             |> SelectoUpdato.update(%{"name" => "x", "notes" => notes})
             |> SelectoUpdato.filter({"id", 1})
             |> PortableCommand.compile(context: %{tenant_id: 7})

    graph
  end

  defp strip_schema_version(map) when is_map(map) and not is_struct(map) do
    map
    |> Map.drop(["schema_version", :schema_version])
    |> Map.new(fn {k, v} -> {k, strip_schema_version(v)} end)
  end

  defp strip_schema_version(list) when is_list(list), do: Enum.map(list, &strip_schema_version/1)
  defp strip_schema_version(other), do: other
end
