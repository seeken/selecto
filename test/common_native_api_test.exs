defmodule SelectoUpdato.CommonNativeApiTest do
  use ExUnit.Case, async: false

  defmodule Adapter do
    def name, do: :common_api_test
    def connect(connection), do: {:ok, connection}
    def execute(_, _, _, _), do: {:ok, %{rows: [], columns: []}}
    def placeholder(index), do: "$#{index}"
    def quote_identifier(value), do: ~s("#{value}")
    def supports?(_), do: false

    def write_capabilities(_),
      do: %{
        protocol_version: 1,
        insert: true,
        update: true,
        delete: true,
        returning: true,
        transactions: true
      }

    def preview_write(_, command, _), do: {:ok, %{command: command}}

    def execute_write(_, command, _) do
      send(self(), {:write, command})
      {:ok, %Selecto.Write.Result{operation: command.operation, affected_rows: 1}}
    end
  end

  defp engine do
    Selecto.configure!(domain(), :recording,
      adapter: Adapter,
      validate: false,
      rollup_sort_fix: false
    )
    |> Selecto.with_tenant(8)
  end

  defp domain do
    %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        tenant_field: :org_id,
        fields: [:id, :org_id, :site_id, :name, :state],
        associations: %{},
        columns: %{
          id: %{type: :integer},
          org_id: %{type: :integer},
          site_id: %{type: :integer},
          name: %{type: :string},
          state: %{type: :string}
        }
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}, update: %{enabled: true, returning: :all}},
        fields:
          Map.new(
            [:id, :org_id, :site_id, :name, :state],
            &{&1, %{insertable: true, updatable: true}}
          ),
        transitions: %{state: %{"done" => ["archived"]}}
      },
      capabilities: %{"items.archive" => %{operations: [:action, :update]}},
      actions: %{
        archive: %{
          type: :transition,
          capability: "items.archive",
          transition: %{field: :state, from: "done", to: "archived"},
          execution: %{kind: :updato, operation: :update, set: %{state: "archived"}}
        }
      }
    }
  end

  test "engine-bound operations retain domain context and materialize the custom tenant" do
    engine = engine()
    operation = engine |> Selecto.write() |> SelectoUpdato.insert(%{id: 1, name: "Test"})
    assert operation.engine == engine
    assert operation.domain == engine.domain
    assert {:ok, _} = SelectoUpdato.preview(operation)
    refute_receive {:write, _}
    assert {:ok, _} = SelectoUpdato.execute(operation)
    assert_receive {:write, command}
    assert %{field: "org_id", value: {:literal, 8}} in command.assignments
    assert command.relation == "items"
  end

  test "only required engine filters can establish independent host scope" do
    engine = Selecto.require_tenant_filter(engine(), "site_id", 42)
    operation = Selecto.write(engine)
    limits = operation.query_enforcement.limits
    assert SelectoUpdato.Limits.at(limits, :match) == [{"site_id", 42}]
    assert SelectoUpdato.Limits.trusted(limits) == [{"site_id", 42}]

    error =
      assert_raise Selecto.Error, fn ->
        engine |> Selecto.filter({"name", "Optional"}) |> Selecto.write()
      end

    assert error.code == :query_rule_unsupported_source
    assert error.message =~ "an ordinary filter"
  end

  test "actions preserve compound required host scope without promoting optional read filters" do
    required = {:and, [{"site_id", 42}, {"name", "Eligible"}]}
    domain = Map.put(domain(), :required_filters, [required])

    engine =
      Selecto.configure!(domain, :recording,
        adapter: Adapter,
        validate: false,
        rollup_sort_fix: false
      )
      |> Selecto.with_tenant(8)
      |> Selecto.filter({"name", "Optional"})

    action = engine |> Selecto.action(:archive) |> SelectoUpdato.target(1)

    assert {:ok, _} =
             SelectoUpdato.execute(action, capability_resolver: fn _, _, _ -> :enabled end)

    assert_receive {:write, command}
    filters = inspect(command)
    assert filters =~ "Eligible"
    refute filters =~ "Optional"
  end

  test "actions keep to the host's filters and refuse joins of their engine" do
    engine = Selecto.with_tenant(engine(), 8)
    options = [capability_resolver: fn _, _, _ -> :enabled end]
    archive = &(&1 |> Selecto.action(:archive) |> SelectoUpdato.target(1))

    limited = Selecto.Tenant.host_filter(engine, {"site_id", 42})
    assert {:ok, _} = limited |> archive.() |> SelectoUpdato.execute(options)
    assert_receive {:write, command}
    assert inspect(command.predicate) =~ ~s({:eq, {:field, "site_id"}, {:literal, 42}})

    joined =
      Selecto.join(engine, :found,
        source: "found",
        type: :inner,
        on: [%{left: "id", right: "id"}],
        fields: %{id: %{type: :integer}}
      )

    assert {:error, %{code: :query_rule_unsupported_source}} =
             joined |> archive.() |> SelectoUpdato.execute(options)

    refute_receive {:write, _command}
  end

  test "actions keep to the required filters of with_tenant" do
    context = %{tenant_id: 8, required_filters: [{"site_id", {:in, [42, 43]}}]}
    action = engine() |> Selecto.with_tenant(context) |> Selecto.action(:archive)

    assert {:ok, _} =
             action
             |> SelectoUpdato.target(1)
             |> SelectoUpdato.execute(capability_resolver: fn _, _, _ -> :enabled end)

    assert_receive {:write, command}
    assert inspect(command.predicate) =~ ~s({:field, "site_id"}, [literal: 42, literal: 43])

    # Filters within the context's tenant apply as well.
    tenant = %{tenant_id: 8, tenant_field: "org_id", required_filters: [{"site_id", 43}]}

    for engine <- [engine() |> Selecto.with_tenant(context), engine()] do
      assert {:ok, _} =
               engine
               |> Selecto.action(:archive)
               |> SelectoUpdato.target(1)
               |> SelectoUpdato.execute(
                 context: %{tenant: tenant},
                 capability_resolver: fn _, _, _ -> :enabled end
               )

      assert_receive {:write, command}
      {:and, conditions} = command.predicate
      assert {:eq, {:field, "site_id"}, {:literal, 43}} in conditions
    end
  end

  test "action helper uses fresh native authorization and refuses conflicting context" do
    observer = self()

    policy = fn request, _, _ ->
      send(observer, {:phase, request.phase})
      :enabled
    end

    action =
      engine() |> Selecto.action(:archive) |> SelectoUpdato.target(1) |> SelectoUpdato.inputs(%{})

    assert {:ok, _} = SelectoUpdato.preview(action, capability_resolver: policy)
    assert_receive {:phase, :preview}
    refute_receive {:write, _}
    assert {:ok, _} = SelectoUpdato.execute(action, capability_resolver: policy)
    assert_receive {:phase, :execute}
    assert_receive {:write, _}
    assert {:error, _} = SelectoUpdato.execute(action)

    assert {:error, %Selecto.Error{type: :tenant_mismatch}} =
             SelectoUpdato.execute(action, context: %{tenant_id: 9}, capability_resolver: policy)

    refute_receive {:write, _}
  end
end
