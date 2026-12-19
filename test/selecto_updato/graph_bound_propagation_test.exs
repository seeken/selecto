defmodule SelectoUpdato.GraphBoundPropagationTest do
  # bound status flows from the root (engine tenant, QE)
  # to every descendant node and delete row at every depth.
  use ExUnit.Case, async: true

  alias Selecto.Write.Graph
  alias SelectoUpdato.{PortableCommand, Tenant}

  defp mk(table, tenant?, fks, rels, ops) do
    fields = [:id] ++ if(tenant?, do: [:tenant_id], else: []) ++ fks ++ [:note]

    source =
      %{
        source_table: table,
        primary_key: :id,
        fields: fields,
        columns:
          Map.new(fields, &{&1, %{type: if(&1 == :id or &1 in fks, do: :integer, else: :string)}}),
        associations: %{}
      }
      |> then(&if(tenant?, do: Map.put(&1, :tenant_field, :tenant_id), else: &1))

    fields_spec =
      fks
      |> Map.new(&{&1, %{insertable: true}})
      |> Map.put(:note, %{insertable: true, updatable: true})
      |> then(
        &if(tenant?, do: Map.put(&1, :tenant_id, %{insertable: true, immutable: true}), else: &1)
      )

    writes =
      %{operations: ops, fields: fields_spec, relationships: rels}
      |> then(
        &if(tenant?,
          do: Map.put(&1, :scope, %{tenant: %{required: true, field: :tenant_id}}),
          else: &1
        )
      )

    %{name: table, source: source, schemas: %{}, joins: %{}, writes: writes}
  end

  @child_ops %{
    insert: %{enabled: true, expected_cardinality: {:exactly, 1}},
    update: %{enabled: true, require_filter: true, expected_cardinality: {:exactly, 1}},
    delete: %{enabled: true}
  }
  @root_ops %{update: %{enabled: true, require_filter: true, expected_cardinality: {:exactly, 1}}}

  defp rel(domain, key, extra),
    do:
      Map.merge(
        %{
          writable: true,
          cardinality: :many,
          ownership: :owned,
          allowed_ops: [:insert, :update, :delete],
          domain: domain,
          child_key: key,
          parent_key: :id,
          strategy: :sync,
          identity_fields: [:id],
          delete_missing: true
        },
        extra
      )

  defp bound?(%Graph{nodes: [_root | children]}) do
    Enum.all?(children, &(&1.metadata[:bound_scope] == true)) and
      Enum.all?(Enum.flat_map(children, & &1.rows), &(&1.command.metadata[:bound_scope] == true))
  end

  test "a tenant root's delta delete on a child without a tenant field is bound" do
    gi = mk("gi", false, [:order_id], %{}, @child_ops)

    delta = %{
      delete_missing: false,
      write: %{modes: [:delta], create: true, update: true, delete: true}
    }

    go = mk("go", true, [], %{items: rel(gi, :order_id, delta)}, @root_ops)
    ctx = %{tenant_id: "T7"}

    assert {:ok, %Graph{} = graph, _} =
             go
             |> SelectoUpdato.new(tenant: ctx)
             |> SelectoUpdato.filters([{"id", 50}])
             |> SelectoUpdato.update(%{note: "SO2", items: %{mode: :delta, delete: [%{id: 61}]}})
             |> Tenant.apply_execution_scope(context: ctx)
             |> PortableCommand.compile(context: ctx)

    assert Enum.any?(Enum.flat_map(graph.nodes, & &1.rows), &(&1.command.operation == :delete))
    assert bound?(graph)
  end

  test "a QE root binds a grandchild's cleanup node" do
    gg = mk("gg", false, [:item_id], %{}, @child_ops)
    gi = mk("gi", false, [:order_id], %{parts: rel(gg, :item_id, %{})}, @child_ops)
    go = mk("go", false, [], %{items: rel(gi, :order_id, %{delete_missing: false})}, @root_ops)

    host = %Selecto{
      domain: go,
      set: %{
        selected: [],
        filtered: [{"note", "SO"}],
        required_filters: [],
        post_retarget_filters: [],
        order_by: [],
        group_by: []
      }
    }

    assert {:ok, %Graph{} = graph, _} =
             go
             |> SelectoUpdato.new()
             |> SelectoUpdato.filters([{"id", 50}])
             |> SelectoUpdato.update(%{
               note: "SO",
               items: [%{id: 60, note: "k", parts: [%{id: 70, note: "k"}]}]
             })
             |> SelectoUpdato.enforce_query(host)
             |> PortableCommand.compile()

    assert Enum.find(graph.nodes, &String.ends_with?(&1.id, "parts")).delete_missing?
    assert bound?(graph)
  end

  # Adapters compare these columns exactly, whatever their collation.
  test "every command of a graph names the columns that limit its relation" do
    ctx = %{tenant_id: "T7", required_filters: [{"site_id", "S1"}]}

    # Its own tenant is the department; it also holds the parent's columns.
    items =
      "items"
      |> mk(true, [:order_id], %{}, @child_ops)
      |> update_in([:source, :fields], &[:site_id, :dept_id | &1])
      |> update_in(
        [:source, :columns],
        &Map.merge(&1, %{site_id: %{type: :string}, dept_id: %{type: :string}})
      )
      |> put_in([:source, :tenant_field], :dept_id)
      |> put_in([:writes, :scope, :tenant, :field], :dept_id)
      |> put_in([:writes, :fields, :dept_id], %{insertable: true})

    orders =
      "orders"
      |> mk(true, [:site_id], %{items: rel(items, :order_id, %{})}, @root_ops)
      |> put_in([:writes, :scope, :tenant, :field], :site_id)

    for rows <- [[], [%{id: 1, note: "a"}]] do
      assert {:ok, %Graph{nodes: [_root, node]}, _} =
               orders
               |> SelectoUpdato.new(tenant: ctx)
               |> SelectoUpdato.filters([{"id", 50}])
               |> SelectoUpdato.update(%{note: "seen", items: rows})
               |> Tenant.apply_execution_scope(context: ctx)
               |> PortableCommand.compile(context: ctx)

      for metadata <- [node.metadata | Enum.map(node.rows, & &1.command.metadata)],
          do: assert(Enum.sort(metadata.tenant_fields) == ["dept_id", "site_id", "tenant_id"])

      # The delete of the rows left out is under each of their conditions.
      {:and, conditions} = node.sync_predicate
      sync = inspect(conditions)
      for column <- ["dept_id", "site_id", "tenant_id"], do: assert(sync =~ inspect(column))
    end
  end
end
