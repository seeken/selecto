defmodule SelectoUpdato.ReadOnlySourceTest do
  # A domain whose root source is `readonly: true` refuses every write and
  # action the core plans or executes, before the adapter sees anything: no
  # SQL, no prepared state read, no preview statement, no host callback.
  use ExUnit.Case, async: true

  alias Selecto.Domain.Examples
  alias Selecto.Write.{Authorization, Batch, Command, Graph, Result}
  alias SelectoUpdato.{DirectWrite, NestedGraph, PortableCommand}

  # Records every adapter callback, so a refusal can show none was reached.
  defmodule RecordingAdapter do
    @behaviour Selecto.DB.Adapter
    @behaviour Selecto.DB.WriteAdapter

    alias Selecto.Write.{Authorization, Batch, Command, Graph, Result}

    def name, do: :read_only_source_test

    def connect(connection), do: {:ok, connection}

    def execute({pid, _prepared?}, query, _params, _opts) do
      send(pid, {:adapter, :sql, query})
      {:ok, %{rows: [], columns: [], num_rows: 0}}
    end

    def placeholder(index), do: ["$", Integer.to_string(index)]
    def quote_identifier(identifier), do: ~s("#{identifier}")
    def supports?(_feature), do: false

    def write_capabilities({pid, prepared?}) do
      send(pid, {:adapter, :write_capabilities, nil})

      %{
        protocol_version: 1,
        insert: true,
        update: true,
        upsert: true,
        delete: true,
        returning: true,
        generated_keys: :returning,
        transactions: true,
        atomic_batch: true,
        write_graph: true,
        prepared_candidate_state: prepared?,
        graph_domain_inference: prepared?,
        native_rule_candidates: prepared?
      }
    end

    def preview_write({pid, _prepared?}, write, _opts) do
      send(pid, {:adapter, :preview, write})
      {:ok, %Selecto.Write.Preview{statements: [], metadata: %{write: write}}}
    end

    def preview_prepared_write({pid, _prepared?}, _prepare_fun, _opts) do
      send(pid, {:adapter, :preview_prepared, nil})
      {:error, Selecto.Write.Error.new(:unexpected, "preview reached the adapter")}
    end

    def execute_write(connection, write, opts) do
      with :ok <- Authorization.require_for(write, opts) do
        execute_write_unsafe(connection, write, opts)
      end
    end

    def execute_write_unsafe({pid, _prepared?}, write, _opts) do
      send(pid, {:adapter, :executed, write})
      {:ok, result(write)}
    end

    def execute_prepared_write({pid, _prepared?} = connection, prepare_fun, opts) do
      send(pid, {:adapter, :prepared, nil})

      execute_prepared_write_unsafe(
        connection,
        Authorization.governed_preparation(prepare_fun),
        opts
      )
    end

    def execute_prepared_write_unsafe({pid, _prepared?}, prepare_fun, _opts) do
      loader = fn request ->
        send(pid, {:adapter, :loader, request})
        {:error, Selecto.Write.Error.new(:unexpected, inspect(request))}
      end

      with {:ok, write, _context} <- prepare_fun.(loader) do
        send(pid, {:adapter, :executed, write})
        {:ok, result(write)}
      end
    end

    defp result(%Batch{commands: commands}),
      do: Enum.map(commands, &%Result{operation: &1.operation, affected_rows: 1})

    defp result(%Graph{}), do: %Result{operation: :graph, affected_rows: 1}

    defp result(%Command{operation: operation}),
      do: %Result{operation: operation, affected_rows: 1, rows: [%{"id" => 1}]}
  end

  # A host action adapter: it must never be called for a read-only source.
  defmodule HostActionAdapter do
    @behaviour SelectoUpdato.ActionExecutionAdapter

    @impl true
    def execute_action(plan, context, _opts) do
      send(context.test_pid, {:host_action, :execute, plan.action})
      {:ok, :executed}
    end

    @impl true
    def dry_run_action(plan, context, _opts) do
      send(context.test_pid, {:host_action, :dry_run, plan.action})
      {:ok, :dry_run}
    end
  end

  @message "the items source is read-only"

  setup do
    {:ok,
     selecto: %Selecto{adapter: RecordingAdapter, connection: {self(), false}},
     prepared: %Selecto{adapter: RecordingAdapter, connection: {self(), true}}}
  end

  describe "the flag" do
    test "a string or number flag does not load, so it never governs a write" do
      for flag <- ["true", 1] do
        domain = put_in(items_domain(), [:source, :readonly], flag)

        assert {:error, %Selecto.Write.Error{type: :invalid_domain}} =
                 Selecto.Domain.WriteContract.compile(domain)
      end
    end

    test "an unflagged domain and readonly: false write as before", ctx do
      for domain <- [items_domain(), put_in(items_domain(), [:source, :readonly], false)] do
        assert {:ok, %Result{operation: :insert}} =
                 SelectoUpdato.execute(insert(domain), ctx.selecto)

        assert_received {:adapter, :executed, %Command{operation: :insert}}
      end
    end

    test "a read-only related relation leaves the root writable", ctx do
      domain =
        put_in(items_domain(), [:schemas, :owners], %{
          source_table: "owners",
          primary_key: :id,
          fields: [:id, :name],
          columns: %{id: %{type: :integer}, name: %{type: :string}},
          associations: %{},
          readonly: true
        })

      assert {:ok, %Result{operation: :insert}} =
               SelectoUpdato.execute(insert(domain), ctx.selecto)

      assert_received {:adapter, :executed, _}
    end

    test "a source flagged under either key form is read-only", ctx do
      assert SelectoUpdato.ReadOnlySource.readonly?(%{:readonly => false, "readonly" => true})
      assert SelectoUpdato.ReadOnlySource.readonly?(%{:readonly => true, "readonly" => false})
      refute SelectoUpdato.ReadOnlySource.readonly?(%{:readonly => false, "readonly" => false})

      domain = put_in(items_domain(), [:source, "readonly"], true)
      domain = put_in(domain, [:source, :readonly], false)

      assert {:error, error} = SelectoUpdato.execute(insert(domain), ctx.selecto)
      assert_readonly(error, :insert)
      refute_adapter()
    end

    test "the relation is named by source_table before table" do
      source = %{source_table: "items", table: "other", readonly: true}
      assert SelectoUpdato.ReadOnlySource.relation(source) == "items"
      assert SelectoUpdato.ReadOnlySource.error(source, :insert).message == @message
      assert SelectoUpdato.ReadOnlySource.relation(%{table: "other"}) == "other"
    end
  end

  describe "single writes" do
    test "insert, update, delete and upsert are refused on execute", ctx do
      for {operation, type} <- writes(readonly(items_domain())) do
        assert {:error, error} = SelectoUpdato.execute(operation, ctx.selecto)
        assert_readonly(error, type)
        assert {:error, error} = SelectoUpdato.execute(operation, ctx.prepared)
        assert_readonly(error, type)
      end

      refute_adapter()
    end

    test "preview, dry run and write planning are refused", ctx do
      for {operation, type} <- writes(readonly(items_domain())) do
        assert {:error, error} = SelectoUpdato.preview(operation, ctx.selecto)
        assert_readonly(error, type)
        assert {:error, error} = SelectoUpdato.dry_run(operation, ctx.prepared)
        assert_readonly(error, type)

        assert {:error, error} =
                 SelectoUpdato.Executor.build_write_plan(operation, ctx.selecto)

        assert_readonly(error, type)
      end

      refute_adapter()
    end

    test "portable commands refuse to compile", _ctx do
      for {operation, type} <- writes(readonly(items_domain())) do
        assert {:error, error} = PortableCommand.compile(operation)
        assert_readonly(error, type)
        assert {:error, error} = PortableCommand.compile_flat(operation)
        assert_readonly(error, type)
      end
    end

    test "a query-enforced write is refused", ctx do
      {:ok, engine} =
        Selecto.configure(readonly(items_domain()), ctx.selecto.connection,
          adapter: RecordingAdapter
        )

      operation =
        readonly(items_domain())
        |> SelectoUpdato.new()
        |> SelectoUpdato.filters([{:id, 1}, {:tenant_id, 7}])
        |> SelectoUpdato.update(%{name: "renamed"})
        |> SelectoUpdato.enforce_query(engine)

      assert {:error, error} = SelectoUpdato.execute(operation, ctx.selecto)
      assert_readonly(error, :update)
      refute_adapter()
    end
  end

  describe "the order of answers" do
    test "a write that is not enabled keeps its answer", ctx do
      domain =
        readonly(items_domain()) |> update_in([:writes, :operations], &Map.delete(&1, :delete))

      assert {:error, %Selecto.Error{type: :write_operation_not_enabled, message: message}} =
               SelectoUpdato.execute(delete(domain), ctx.selecto)

      assert message == "operation is not enabled by the domain write contract"
      refute_adapter()
    end

    test "a write without a write policy keeps its answer", ctx do
      no_fields = readonly(items_domain()) |> update_in([:writes], &Map.delete(&1, :fields))
      no_writes = readonly(items_domain()) |> Map.delete(:writes)

      for domain <- [no_fields, no_writes] do
        assert {:error, %Selecto.Error{type: :write_policy_missing}} =
                 SelectoUpdato.execute(insert(domain), ctx.selecto)
      end

      refute_io()
    end

    test "a tenanted read-only source without a tenant answers read-only", ctx do
      domain =
        readonly(items_domain())
        |> put_in([:writes, :scope], %{tenant: %{required: true, field: :tenant_id}})

      operation = domain |> SelectoUpdato.new() |> SelectoUpdato.insert(%{name: "new"})
      assert {:error, error} = SelectoUpdato.execute(operation, ctx.selecto)
      assert_readonly(error, :insert)
      refute_adapter()

      assert {:error, %Selecto.Error{type: type}} =
               SelectoUpdato.execute(insert_without_tenant(items_domain()), ctx.selecto)

      refute type == :write_operation_not_enabled
      refute_io()
    end

    test "the read-only refusal comes before the engine tenant check", ctx do
      scoped =
        items_domain()
        |> put_in([:writes, :scope], %{tenant: %{required: true, field: :tenant_id}})
        |> put_in([:source, :tenant_field], :tenant_id)

      {:ok, engine} =
        Selecto.configure(scoped, ctx.prepared.connection, adapter: RecordingAdapter)

      # The engine's tenant names another field, which the engine check refuses.
      engine = Selecto.with_tenant(engine, %{tenant_id: 7, tenant_field: :name})

      assert {:error, %{type: :missing_tenant_scope, message: message}} =
               SelectoUpdato.Executor.build_write_plan(insert(scoped), engine)

      assert message == "the engine tenant does not name the tenant field"

      for {operation, type} <- writes(readonly(scoped)) do
        for result <- [
              SelectoUpdato.Executor.build_write_plan(operation, engine),
              SelectoUpdato.preview(operation, engine),
              SelectoUpdato.execute(operation, engine)
            ] do
          assert {:error, error} = result
          assert_readonly(error, type)
        end
      end

      refute_adapter()
    end
  end

  describe "batches" do
    test "a multi with one read-only member runs nothing", ctx do
      multi =
        SelectoUpdato.multi()
        |> SelectoUpdato.multi_insert(:created, items_domain(), %{name: "new", tenant_id: 7})
        |> SelectoUpdato.multi_update(:renamed, readonly(items_domain()),
          filters: [{:id, 1}, {:tenant_id, 7}],
          changes: %{name: "renamed"}
        )

      for target <- [ctx.selecto, ctx.prepared] do
        assert {:error, error} = SelectoUpdato.run(multi, target)
        assert_readonly(error, :update)
      end

      refute_adapter()
    end
  end

  describe "direct writes" do
    test "execute, execute_batch and build are refused", ctx do
      domain = json_domain(readonly(items_domain()))

      command = %{
        "operation" => "insert",
        "relation" => "root",
        "assignments" => %{"name" => "new", "tenant_id" => 7}
      }

      assert {:ok, imported} = DirectWrite.import_domain(domain)
      assert {:error, error} = DirectWrite.build(imported, command)
      assert_readonly(error, :insert)
      assert {:error, error} = DirectWrite.execute(imported, ctx.selecto, command)
      assert_readonly(error, :insert)
      assert {:error, error} = DirectWrite.execute_batch(imported, ctx.selecto, [command])
      assert_readonly(error, :insert)
      refute_adapter()
    end

    test "execute_graph on a read-only root that compiles is refused before the adapter", ctx do
      assert {:ok, imported} = DirectWrite.import_domain(json_domain(readonly(items_domain())))

      assert {:error, error} =
               DirectWrite.execute_graph(imported, ctx.prepared, %{
                 "name" => "new",
                 "tenant_id" => 7
               })

      assert_readonly(error, :insert)
      refute_adapter()
    end

    test "execute_graph with a read-only child is refused before the catalog is read", ctx do
      domain =
        order_domain()
        |> update_in([:writes, :operations], fn operations ->
          Map.new(operations, fn {name, spec} ->
            {name, Map.delete(spec, :expected_cardinality)}
          end)
        end)
        |> put_in([:writes, :relationships, :items, :domain, :writes, :operations], %{
          insert: %{enabled: true}
        })
        |> put_in([:writes, :relationships, :items, :domain, :source, :readonly], true)

      assert {:ok, imported} = DirectWrite.import_domain(json_domain(domain))

      values = %{
        "id" => "3",
        "tenant_id" => "7",
        "reference" => "G",
        "items" => [%{"id" => "31", "tenant_id" => "7", "sku" => "G1"}]
      }

      assert {:error, error} = DirectWrite.execute_graph(imported, ctx.prepared, values)
      assert error.type == :write_operation_not_enabled
      assert error.message == "the order_items source is read-only"
      assert error.details.relation == "order_items"
      assert error.details.readonly == true
      refute_adapter()
    end

    test "a read-only creation-graph root that compiles only after inference is refused first",
         ctx do
      domain = readonly_root(graph_domain())

      # The declared graph does not compile until the adapter infers it.
      assert {:error, _} = Selecto.Domain.WriteContract.compile(domain)

      for values <- [
            %{"label" => "g", "children" => [%{"note" => "c"}]},
            %{label: "g", children: [%{note: "c"}]}
          ] do
        assert {:error, error} = DirectWrite.execute_graph(domain, ctx.prepared, values)
        assert error.type == :write_operation_not_enabled
        assert error.message == "the dw_parents source is read-only"
        assert error.details.readonly == true
        assert error.details.operation == :insert
      end

      refute_adapter()
    end

    test "a read-only creation-graph root keeps the earlier answers, in order", ctx do
      values = %{"label" => "g"}
      domain = readonly_root(graph_domain())

      cases = [
        {Map.delete(domain, "writes"), :write_policy_missing,
         "domain does not declare a write contract"},
        {put_in(domain, ["writes", "operations"], %{}), :write_policy_missing,
         "domain declares no writes.operations"},
        {put_in(domain, ["writes", "fields"], %{}), :write_policy_missing,
         "domain declares no writes.fields"},
        {put_in(domain, ["writes", "operations", "insert", "enabled"], false),
         :write_operation_not_enabled, "operation is not enabled by the domain write contract"}
      ]

      for {domain, type, message} <- cases do
        assert {:error, error} = DirectWrite.execute_graph(domain, ctx.prepared, values)
        assert {error.type, error.message} == {type, message}
      end

      refute_adapter()
    end

    test "execute_graph refuses a read-only child or grandchild with either key form", ctx do
      child = ["writes", "relationships", "children", "domain"]
      grandchild = child ++ ["writes", "relationships", "toys", "domain"]

      for {path, relation, values, relationship_path} <- [
            {child, "dw_children", %{"label" => "g", "children" => [%{"note" => "c"}]},
             ["children"]},
            {child, "dw_children", %{label: "g", children: [%{note: "c"}]}, ["children"]},
            {grandchild, "dw_toys", %{label: "g", children: [%{note: "c", toys: [%{name: "t"}]}]},
             ["children", "toys"]},
            {grandchild, "dw_toys",
             %{"label" => "g", "children" => [%{"note" => "c", "toys" => [%{"name" => "t"}]}]},
             ["children", "toys"]}
          ] do
        domain = put_in(graph_domain(), path ++ ["source", "readonly"], true)

        assert {:error, error} = DirectWrite.execute_graph(domain, ctx.prepared, values)
        assert error.message == "the #{relation} source is read-only"
        assert Enum.map(error.details.path, &to_string/1) == relationship_path
        assert to_string(error.details.relationship) == List.last(relationship_path)
      end

      refute_adapter()
    end
  end

  describe "nested graphs" do
    test "a read-only root refuses the whole graph", ctx do
      domain = readonly(order_domain())

      for operation <- [
            order_insert(domain),
            order_update(domain, %{reference: "SO-2", items: [%{sku: "W"}]})
          ] do
        assert {:error, error} = SelectoUpdato.execute(operation, ctx.prepared)
        assert %Selecto.Error{type: :write_operation_not_enabled} = error
        assert error.details.readonly == true
        assert error.details.relation == "orders"
        assert {:error, _} = NestedGraph.compile(operation)
      end

      refute_adapter()
    end

    test "a read-only child source refuses the graph, cleanup included", ctx do
      domain =
        put_in(
          order_domain(),
          [:writes, :relationships, :items, :domain, :source, :readonly],
          true
        )

      for operation <- [
            order_insert(domain),
            order_update(domain, %{reference: "SO-2", items: []})
          ] do
        assert {:error, error} = NestedGraph.compile(operation)
        assert error.type == :write_operation_not_enabled
        assert error.details.relation == "order_items"
        assert error.details.readonly == true
        assert error.details.relationship == :items
        assert [:items | _] = error.details.path

        assert {:error, %Selecto.Error{type: :write_operation_not_enabled}} =
                 SelectoUpdato.execute(operation, ctx.prepared)
      end

      refute_adapter()
    end

    test "a read-only child or grandchild is refused before the adapter, either key form",
         ctx do
      for {domain, values, relation, relationship_path} <- key_form_cases() do
        operation = order_insert(domain, values)

        assert {:error, error} = SelectoUpdato.execute(operation, ctx.prepared)
        assert error.type == :write_operation_not_enabled
        assert error.message == "the #{relation} source is read-only"
        assert error.details.readonly == true
        assert Enum.map(error.details.path, &to_string/1) == relationship_path
        assert to_string(error.details.relationship) == List.last(relationship_path)

        for result <- [
              SelectoUpdato.preview(operation, ctx.prepared),
              SelectoUpdato.Executor.build_write_plan(operation, ctx.prepared)
            ] do
          assert {:error, %{type: :write_operation_not_enabled}} = result
        end
      end

      refute_adapter()
    end

    test "a relationship authored beside its association is walked", ctx do
      domain = colocated(readonly_child(order_domain()))

      assert {:error, error} = SelectoUpdato.execute(order_insert(domain), ctx.prepared)
      assert error.message == "the order_items source is read-only"
      assert error.details.path == [:items]
      refute_adapter()

      assert {:ok, %Result{operation: :graph}} =
               SelectoUpdato.execute(order_insert(colocated(order_domain())), ctx.prepared)
    end

    test "rows are found in lists, single rows and wrapped deltas", _ctx do
      domain = readonly_grandchild(order_tree())
      row = %{sku: "W", parts: [%{code: "P"}]}

      for items <- [[row], row, %{create: [row]}, %{upsert: [row]}, %{"items" => [row]}] do
        operation = order_update(domain, %{reference: "SO-2", items: items})

        assert {:error, error} = SelectoUpdato.ReadOnlySource.check_operation(operation)
        assert error.message == "the item_parts source is read-only"
        assert error.details.path == [:items, :parts]
      end
    end

    test "an upsert payload is walked", _ctx do
      operation =
        readonly_child(order_domain())
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.upsert(%{id: "1", reference: "SO-1", items: [%{sku: "W"}]})

      assert {:error, error} = SelectoUpdato.ReadOnlySource.check_operation(operation)
      assert error.details.operation == :upsert
      assert error.details.relation == "order_items"
    end

    test "the walk reaches the depth the graph compiler admits, and no deeper", ctx do
      max = NestedGraph.max_nesting_depth()
      deepest = chain(max + 1, max)

      assert {:error, error} = SelectoUpdato.execute(chain_insert(deepest, max), ctx.prepared)
      assert error.message == "the level_#{max} source is read-only"
      assert length(error.details.path) == max
      refute_adapter()

      too_deep = chain(max + 2, max + 1)
      assert {:ok, _visits} = walk(too_deep, chain_values(max + 1), :insert)

      assert {:error, error} = NestedGraph.compile(chain_insert(too_deep, max + 1))
      assert error.message == "nested write exceeds the maximum relationship depth"
    end

    test "the walk visits each payload row once", _ctx do
      # A domain that repeats one relationship name at every level, and a
      # full binary tree of rows: each row is visited once.
      depth = 12
      domain = repeating(depth)
      values = tree(depth)
      rows = Integer.pow(2, depth) - 1

      assert {:ok, ^rows} = walk(domain, values, :insert)
      assert {:ok, ^rows} = walk(json_domain(jsonable(domain)), json_domain(values), :insert)
    end

    test "a read-only child the compiler answers otherwise keeps that answer", ctx do
      no_writes =
        readonly_child(order_domain())
        |> update_in([:writes, :relationships, :items, :domain], &Map.delete(&1, :writes))

      not_writable =
        readonly_child(order_domain())
        |> put_in([:writes, :relationships, :items, :writable], false)

      for {domain, type} <- [
            {no_writes, :write_policy_missing},
            {not_writable, :write_relation_mismatch}
          ] do
        operation = order_insert(domain)
        assert {:error, %{type: ^type}} = PortableCommand.compile(operation)
        assert {:error, %{type: ^type}} = SelectoUpdato.execute(operation, ctx.prepared)
        assert :ok = SelectoUpdato.ReadOnlySource.check_operation(operation)
      end
    end

    test "the same graph with writable sources still executes", ctx do
      assert {:ok, %Result{operation: :graph}} =
               SelectoUpdato.execute(order_insert(order_domain()), ctx.prepared)

      assert_received {:adapter, :executed, %Graph{}}
    end
  end

  describe "actions" do
    test "a read-only source plans no action", _ctx do
      domain = readonly(Examples.work_items())

      assert {:error, error} =
               SelectoUpdato.plan_domain_action(domain, %{action: :archive, target: 7})

      assert error.code == :write_operation_not_enabled
      assert error.message == "the work_items source is read-only"
      assert error.details.readonly == true
      assert error.details.action == "archive"

      assert {:ok, _plan} =
               SelectoUpdato.plan_domain_action(Examples.work_items(), %{
                 action: :archive,
                 target: 7
               })
    end

    test "a contract-only plan of a read-only source is refused" do
      {:ok, contract, _} = SelectoUpdato.domain_contract(readonly(Examples.work_items()))

      assert {:error, %{code: :write_operation_not_enabled}} =
               SelectoUpdato.plan_domain_action(contract, %{action: :archive, target: 7})
    end

    test "a native action never reaches its host adapter", ctx do
      {:ok, engine} =
        Selecto.configure(readonly(work_items()), ctx.selecto.connection,
          adapter: RecordingAdapter
        )

      engine =
        engine
        |> Selecto.with_tenant(%{tenant_id: 7, tenant_field: :tenant_id})

      action = SelectoUpdato.action(engine, :archive) |> SelectoUpdato.target(7)
      opts = [action_execution_adapter: HostActionAdapter, context: %{test_pid: self()}]

      # Planner refusals reach native callers as the code, with the details.
      for result <- [
            SelectoUpdato.NativeAction.execute(action, opts),
            SelectoUpdato.NativeAction.preview(action, opts),
            SelectoUpdato.execute(action)
          ] do
        assert {:error, %Selecto.Error{code: :write_operation_not_enabled, details: details}} =
                 result

        assert details.readonly == true
        assert details.relation == "work_items"
      end

      refute_received {:host_action, _, _}
      refute_adapter()
    end

    test "an action whose operation is disabled keeps that answer" do
      domain =
        readonly(Examples.work_items())
        |> put_in([:writes, :operations, :update, :enabled], false)

      assert {:error, error} =
               SelectoUpdato.plan_domain_action(domain, %{action: :archive, target: 7})

      assert error.code == :disabled_operation
    end

    test "an event-stream action of a read-only source is refused as :action" do
      domain = event_stream(Examples.work_items())
      input = %{action: :log_note, target: %{id: 7}, inputs: %{expected_version: 1, note: "n"}}

      assert {:ok, _plan} = SelectoUpdato.plan_domain_action(domain, input)
      assert {:error, error} = SelectoUpdato.plan_domain_action(readonly(domain), input)
      assert error.code == :write_operation_not_enabled
      assert error.details.operation == :action
      assert error.details.action == "log_note"
    end
  end

  # The example without its published views, which need a real dialect.
  defp work_items, do: Map.delete(Examples.work_items(), :published_views)

  defp assert_readonly(%{} = error, operation) do
    assert error.type == :write_operation_not_enabled
    assert error.message == @message

    assert Map.take(error.details, [:relation, :operation, :readonly]) == %{
             relation: "items",
             operation: operation,
             readonly: true
           }
  end

  defp refute_adapter, do: refute_received({:adapter, _, _})

  # No statement, preview, transaction or loader; the capability map, a pure
  # read every write route takes first, may be consulted.
  defp refute_io do
    receive do
      {:adapter, :write_capabilities, _} -> refute_io()
      {:adapter, kind, _} -> flunk("the adapter saw #{inspect(kind)}")
    after
      0 -> :ok
    end
  end

  defp readonly(domain), do: put_in(domain, [:source, :readonly], true)

  defp writes(domain) do
    [
      {insert(domain), :insert},
      {update(domain), :update},
      {delete(domain), :delete},
      {upsert(domain), :upsert}
    ]
  end

  defp insert(domain),
    do: domain |> SelectoUpdato.new() |> SelectoUpdato.insert(%{name: "new", tenant_id: 7})

  defp insert_without_tenant(domain) do
    domain
    |> put_in([:writes, :scope], %{tenant: %{required: true, field: :tenant_id}})
    |> SelectoUpdato.new()
    |> SelectoUpdato.insert(%{name: "new"})
  end

  defp update(domain) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filters([{:id, 1}, {:tenant_id, 7}])
    |> SelectoUpdato.update(%{name: "renamed"})
  end

  defp upsert(domain) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(%{id: 1, name: "renamed", tenant_id: 7})
    |> SelectoUpdato.conflict_target([:id])
  end

  defp delete(domain) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filters([{:id, 2}, {:tenant_id, 7}])
    |> SelectoUpdato.delete()
  end

  defp order_insert(domain) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 7})
    |> SelectoUpdato.insert(%{reference: "SO-1", items: [%{sku: "WIDGET"}]})
  end

  defp order_update(domain, changes) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 7})
    |> SelectoUpdato.filters([{:id, "1"}])
    |> SelectoUpdato.update(changes)
  end

  defp json_domain(domain) do
    domain
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp items_domain do
    %{
      name: "items",
      source: %{
        source_table: "items",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :name],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}, name: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true, require_filter: true},
          delete: %{enabled: true, require_filter: true},
          upsert: %{enabled: true, conflict_targets: [[:id]]}
        },
        fields: %{
          tenant_id: %{insertable: true, immutable: true},
          name: %{insertable: true, updatable: true}
        }
      }
    }
  end

  defp order_domain do
    items =
      nested_domain("order_items", [:id, :tenant_id, :order_id, :sku], %{
        sku: %{insertable: true, updatable: true}
      })

    nested_domain("orders", [:id, :tenant_id, :reference], %{
      reference: %{insertable: true, updatable: true}
    })
    |> put_in([:writes, :relationships], %{
      items: %{
        writable: true,
        cardinality: :many,
        ownership: :owned,
        allowed_ops: [:insert, :update, :delete],
        domain: items,
        child_key: :order_id,
        parent_key: :id,
        strategy: :sync,
        identity_fields: [:id],
        delete_missing: true
      }
    })
  end

  defp nested_domain(relation, fields, write_fields) do
    %{
      name: relation,
      source: %{
        source_table: relation,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: fields,
        columns: Map.new(fields, &{&1, %{type: :string}}),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, expected_cardinality: {:exactly, 1}},
          update: %{enabled: true, require_filter: true, expected_cardinality: {:exactly, 1}}
        },
        fields: Map.merge(%{tenant_id: %{insertable: true, immutable: true}}, write_fields),
        scope: %{tenant: %{required: true, field: :tenant_id}},
        relationships: %{}
      }
    }
  end

  defp walk(domain, values, type), do: SelectoUpdato.ReadOnlySource.walk(domain, values, type)

  defp readonly_child(domain),
    do: put_in(domain, [:writes, :relationships, :items, :domain, :source, :readonly], true)

  defp readonly_grandchild(domain) do
    put_in(
      domain,
      [:writes, :relationships, :items, :domain, :writes, :relationships, :parts, :domain] ++
        [:source, :readonly],
      true
    )
  end

  defp order_insert(domain, values) do
    domain
    |> SelectoUpdato.new(tenant: %{tenant_id: 7})
    |> SelectoUpdato.insert(values)
  end

  # orders -> items -> parts, all owned.
  defp order_tree do
    parts =
      nested_domain("item_parts", [:id, :tenant_id, :item_id, :code], %{
        code: %{insertable: true, updatable: true}
      })

    order_domain()
    |> put_in([:writes, :relationships, :items, :domain, :writes, :relationships], %{
      parts: owned_edge(parts, :item_id)
    })
  end

  defp owned_edge(domain, child_key) do
    %{
      writable: true,
      cardinality: :many,
      ownership: :owned,
      allowed_ops: [:insert, :update, :delete],
      domain: domain,
      child_key: child_key,
      parent_key: :id,
      strategy: :sync,
      identity_fields: [:id],
      delete_missing: true
    }
  end

  # Atom- and string-keyed domains, each with payloads of the other key form.
  defp key_form_cases do
    child = readonly_child(order_domain())
    grandchild = readonly_grandchild(order_tree())
    atom_child = %{reference: "SO-1", items: [%{sku: "W"}]}
    string_child = %{"reference" => "SO-1", "items" => [%{"sku" => "W"}]}
    atom_grandchild = %{reference: "SO-1", items: [%{sku: "W", parts: [%{code: "P"}]}]}

    string_grandchild = %{
      "reference" => "SO-1",
      "items" => [%{"sku" => "W", "parts" => [%{"code" => "P"}]}]
    }

    [
      {child, string_child, "order_items", ["items"]},
      {json_domain(jsonable(child)), atom_child, "order_items", ["items"]},
      {grandchild, string_grandchild, "item_parts", ["items", "parts"]},
      {json_domain(jsonable(grandchild)), atom_grandchild, "item_parts", ["items", "parts"]}
    ]
  end

  # expected_cardinality tuples do not encode as JSON.
  defp jsonable(%{} = map) when not is_struct(map) do
    map
    |> Map.delete(:expected_cardinality)
    |> Map.new(fn {key, value} -> {key, jsonable(value)} end)
  end

  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(value), do: value

  defp colocated(domain) do
    spec = domain.writes.relationships.items

    domain
    |> put_in([:source, :associations], %{
      items: %{
        queryable: :order_items,
        field: :items,
        owner_key: :id,
        related_key: :order_id,
        write: spec
      }
    })
    |> put_in([:schemas], %{order_items: Map.drop(spec.domain.source, [:readonly])})
    |> update_in([:writes], &Map.delete(&1, :relationships))
  end

  # level_0 -> level_1 -> ... -> level_(count - 1) through `next`; the level
  # at `readonly` is read-only.
  defp chain(count, readonly) do
    Enum.reduce((count - 1)..0//-1, nil, fn level, child ->
      domain =
        nested_domain("level_#{level}", [:id, :tenant_id, :parent_id, :name], %{
          name: %{insertable: true, updatable: true}
        })

      domain =
        if child,
          do: put_in(domain, [:writes, :relationships], %{next: owned_edge(child, :parent_id)}),
          else: domain

      if level == readonly, do: readonly(domain), else: domain
    end)
  end

  defp chain_values(0), do: %{name: "n"}
  defp chain_values(depth), do: %{name: "n", next: [chain_values(depth - 1)]}

  defp chain_insert(domain, depth), do: order_insert(domain, chain_values(depth))

  # A domain whose `children` relationship repeats down `depth` levels.
  defp repeating(1), do: nested_domain("nodes", [:id, :tenant_id, :parent_id, :name], %{})

  defp repeating(depth) do
    put_in(repeating(1), [:writes, :relationships], %{
      children: owned_edge(repeating(depth - 1), :parent_id)
    })
  end

  defp tree(1), do: %{name: "leaf"}
  defp tree(depth), do: %{name: "node", children: [tree(depth - 1), tree(depth - 1)]}

  defp readonly_root(domain), do: put_in(domain, ["source", "readonly"], true)

  # The creation-graph shape a direct-write adapter infers: relationships
  # without a declared cardinality.
  defp graph_domain do
    toys = graph_node("dw_toys", %{"name" => "string", "child_id" => "integer"})

    children =
      graph_node("dw_children", %{"note" => "string", "parent_id" => "integer"}, %{
        "toys" => graph_edge(toys, "child_id")
      })

    graph_node("dw_parents", %{"label" => "string"}, %{
      "children" => graph_edge(children, "parent_id")
    })
  end

  defp graph_node(table, types, relationships \\ %{}) do
    types = Map.put(types, "id", "integer")

    %{
      "schema_version" => 1,
      "name" => table,
      "source" => %{
        "source_table" => table,
        "primary_key" => "id",
        "fields" => Map.keys(types),
        "columns" => Map.new(types, fn {field, type} -> {field, %{"type" => type}} end),
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{},
      "writes" => %{
        "operations" => %{"insert" => %{"enabled" => true}, "update" => %{"enabled" => true}},
        "fields" =>
          Map.new(types, fn {field, _type} ->
            {field, %{"insertable" => true, "updatable" => true}}
          end),
        "relationships" => relationships
      }
    }
  end

  defp graph_edge(domain, child_key) do
    %{
      "writable" => true,
      "allowed_ops" => ["insert"],
      "parent_key" => "id",
      "child_key" => child_key,
      "domain" => domain
    }
  end

  defp event_stream(domain) do
    domain
    |> Map.put(:events, %{
      note_logged: %{schema_version: 1, data: %{note: %{type: :string, required: true}}}
    })
    |> put_in([:actions, :log_note], %{
      type: :detail_action,
      inputs: %{
        expected_version: %{type: :integer, required: true},
        note: %{type: :string, required: true}
      },
      execution: %{
        kind: :event_stream,
        aggregate: :work_item,
        bounded_context: :work,
        stream_id: {:target, :id},
        consistency: :expected_version,
        possible_events: [:note_logged]
      }
    })
  end

  # Silence unused-alias warnings for types referenced only in patterns.
  _ = Batch
end
