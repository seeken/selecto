defmodule Selecto.E0RepoPrerequisitesTest do
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Write.{Capabilities, Command, Graph}
  alias Selecto.Write.Graph.{Binding, Node, Row}

  defmodule TxAdapterA do
    def connect(store), do: {:ok, store}
    def supports?(_feature), do: false

    def in_transaction?({:host_tx, _store}), do: true
    def in_transaction?(_conn), do: false

    def transaction(store, callback, _opts) do
      conn = {__MODULE__, store, make_ref()}
      Process.put(conn, [])
      Agent.update(store, &%{&1 | events: &1.events ++ [:begin]})

      try do
        value = callback.(conn)
        staged = Process.get(conn)
        Agent.update(store, &%{&1 | rows: &1.rows ++ staged, events: &1.events ++ [:commit]})
        {:ok, value}
      catch
        :throw, {__MODULE__, ^conn, reason} ->
          Agent.update(store, &%{&1 | events: &1.events ++ [:rollback]})
          {:error, reason}
      after
        Process.delete(conn)
      end
    end

    def rollback(conn, reason), do: throw({__MODULE__, conn, reason})

    def execute({__MODULE__, _store, _ref} = conn, sql, params, _opts) do
      if sql == "FAIL" do
        {:error, Error.query_error("forced failure", sql, params, %{code: :query_error})}
      else
        Process.put(conn, Process.get(conn) ++ [{sql, params}])
        {:ok, %{rows: [[1]], columns: ["id"]}}
      end
    end

    def execute(_conn, _sql, _params, _opts), do: {:ok, %{rows: [[1]], columns: ["id"]}}
  end

  defmodule TxAdapterB do
    def connect(store), do: {:ok, store}
    def supports?(_feature), do: false
  end

  defp simple_domain(name, table) do
    %{
      name: name,
      source: %{
        source_table: table,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :title],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          title: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp order_domain(opts \\ []) do
    read_only? = Keyword.get(opts, :read_only, false)
    row_revision = Keyword.get(opts, :row_revision)

    item_domain = %{
      name: "order_items",
      source: %{
        source_table: "order_items",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :order_id, :sku, :quantity],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          order_id: %{type: :integer},
          sku: %{type: :string},
          quantity: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          sku: %{insertable: true, updatable: true, required_on: [:insert]},
          quantity: %{insertable: true, updatable: true, required_on: [:insert]},
          order_id: %{insertable: true, updatable: false},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        }
      }
    }

    writes =
      %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          status: %{insertable: true, updatable: true, required_on: [:update]},
          version: %{insertable: true, updatable: true},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        },
        relationships: %{
          items: %{
            writable: true,
            cardinality: :many,
            ownership: :composition,
            domain: item_domain,
            parent_key: :id,
            child_key: :order_id,
            identity_fields: [:id],
            allowed_ops: [:insert, :update, :delete],
            write: %{modes: [:delta, :append_only]}
          }
        }
      }
      |> then(fn w ->
        if row_revision, do: Map.put(w, :row_revision, row_revision), else: w
      end)

    %{
      name: "orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        readonly: read_only?,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :status, :version],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          status: %{type: :string},
          version: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: writes
    }
  end

  describe "Selecto.Error.Codes repo_* registration" do
    test "preserves all repo_* and transaction join error codes as atoms" do
      codes = [
        :repo_ambiguous_key,
        :repo_child_omitted,
        :repo_compound_identity,
        :repo_detached_record,
        :repo_domain_incompatible_root,
        :repo_duplicate_identity,
        :repo_empty_update,
        :repo_empty_update_mask,
        :repo_error,
        :repo_field_not_loaded,
        :repo_field_not_updatable,
        :repo_identity_change,
        :repo_identity_mismatch,
        :repo_invalid_argument,
        :repo_invalid_cursor,
        :repo_invalid_identity,
        :repo_mapping_failed,
        :repo_missing_required_field,
        :repo_missing_tenant,
        :repo_multiple_matches,
        :repo_parent_reassignment_forbidden,
        :repo_query_not_updatable,
        :repo_record_not_found,
        :repo_relationship_delete_forbidden,
        :repo_relationship_not_loaded,
        :repo_relationship_not_selected,
        :repo_relationship_not_writable,
        :repo_returning_unavailable,
        :repo_scope_change_forbidden,
        :repo_transaction_expired,
        :repo_transaction_required,
        :repo_unknown_child_identity,
        :repo_unknown_field,
        :repo_unknown_key,
        :repo_unknown_relationship,
        :repo_unordered_first,
        :repo_unordered_page,
        :repo_unsupported_relationship,
        :row_revision_mismatch,
        :transaction_adapter_mismatch,
        :transaction_not_active
      ]

      for code <- codes do
        assert Selecto.Error.Codes.normalize(code) == code
        assert Selecto.Error.Codes.normalize(Atom.to_string(code)) == code
      end
    end
  end

  describe "Selecto.join_transaction/2" do
    setup do
      {:ok, store} = Agent.start_link(fn -> %{rows: [], events: []} end)

      {:ok, orders} =
        Selecto.configure(simple_domain("orders", "orders"), store, adapter: TxAdapterA)

      {:ok, items} =
        Selecto.configure(simple_domain("items", "items"), store, adapter: TxAdapterA)

      {:ok, other} =
        Selecto.configure(simple_domain("other", "other"), store, adapter: TxAdapterB)

      %{store: store, orders: orders, items: items, other: other}
    end

    test "joins another domain onto the active transaction connection and scope", %{
      store: store,
      orders: orders,
      items: items
    } do
      items_with_tenant = Selecto.with_tenant(items, %{tenant_id: 7})

      {:ok, joined_escaped} =
        Selecto.transaction(orders, fn tx_orders ->
          assert {:ok, tx_items} = Selecto.join_transaction(items_with_tenant, tx_orders)
          assert tx_items.connection == tx_orders.connection
          assert tx_items.domain.name == "items"
          assert Selecto.tenant(tx_items).tenant_id == 7

          assert tx_items.runtime.metadata.transaction_scope ==
                   tx_orders.runtime.metadata.transaction_scope

          assert :ok == Selecto.Transaction.validate_scope(tx_items)
          tx_items
        end)

      assert Agent.get(store, & &1.events) == [:begin, :commit]

      # Escaped joined engine expires immediately when the transaction returns
      assert {:error, %Error{code: :stale_transaction}} =
               Selecto.Transaction.validate_scope(joined_escaped)
    end

    test "failure observed on joined engine poisons and rolls back the shared transaction", %{
      store: store,
      orders: orders,
      items: items
    } do
      assert {:error, %Error{code: :query_error}} =
               Selecto.transaction(orders, fn tx_orders ->
                 tx_items = Selecto.join_transaction!(items, tx_orders)

                 _ =
                   Selecto.Transaction.observe(
                     tx_items,
                     {:error, Error.query_error("boom", nil, [], %{})}
                   )

                 :ignored_return_value
               end)

      assert Agent.get(store, & &1.events) == [:begin, :rollback]
    end

    test "rollback/2 on joined engine aborts the shared transaction", %{
      store: store,
      orders: orders,
      items: items
    } do
      assert {:error, %Error{code: :rolled_back, details: %{reason: :abort_from_child}}} =
               Selecto.transaction(orders, fn tx_orders ->
                 tx_items = Selecto.join_transaction!(items, tx_orders)
                 Selecto.rollback(tx_items, :abort_from_child)
               end)

      assert Agent.get(store, & &1.events) == [:begin, :rollback]
    end

    test "refuses non-active transactions, stale scopes, and mismatched adapters", %{
      orders: orders,
      items: items,
      other: other
    } do
      assert {:error, %Error{code: :transaction_not_active}} =
               Selecto.join_transaction(items, orders)

      assert {:error, %Error{code: :transaction_adapter_mismatch}} =
               Selecto.transaction(orders, fn tx_orders ->
                 Selecto.join_transaction(other, tx_orders)
               end)
               |> elem(1)

      {:ok, stale_tx} = Selecto.transaction(orders, fn tx -> tx end)

      assert {:error, %Error{code: :stale_transaction}} =
               Selecto.join_transaction(items, stale_tx)
    end

    test "supports host-managed transactions when adapter reports in_transaction?/1", %{
      store: store,
      orders: orders,
      items: items
    } do
      host_tx_orders = Selecto.with_runtime_connection(orders, {:host_tx, store})
      assert {:ok, joined} = Selecto.join_transaction(items, host_tx_orders)
      assert joined.connection == {:host_tx, store}
      assert joined.domain.name == "items"
    end
  end

  describe "SelectoUpdato.anchor/2 and reference_only write graphs" do
    test "compiles child-only delta with a reference_only anchor root" do
      op =
        order_domain()
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.filter({:id, 42})
        |> SelectoUpdato.anchor(%{
          items: %{
            create: [%{sku: "SKU-NEW", quantity: 2}],
            update: [%{id: 11, quantity: 5}],
            delete: [%{id: 12}]
          }
        })

      assert {:ok, %Graph{nodes: [root_node, items_node]} = graph, _context} =
               SelectoUpdato.PortableCommand.compile(op)

      assert :ok == Graph.validate(graph)
      assert [%Row{id: "root", reference_only: true, command: root_cmd}] = root_node.rows
      assert root_cmd.operation == :update
      assert root_cmd.assignments == []
      assert root_cmd.returning == :all
      assert root_cmd.metadata.reference_only == true
      assert graph.metadata.membership_parent_lock == %{parent_key: :id}
      assert length(items_node.rows) == 3

      # Capability requirement fails closed on adapters that do not advertise :reference_only_root
      assert :reference_only_root in Capabilities.requirements(graph)

      assert {:error,
              %{type: :write_capability_missing, details: %{missing: [:reference_only_root]}}} =
               Capabilities.require(
                 %{
                   protocol_version: 1,
                   transactions: true,
                   write_graph: true,
                   insert: true,
                   update: true,
                   delete: true,
                   returning: true,
                   generated_keys: :returning
                 },
                 graph
               )
    end

    test "refuses anchor with root scalar changes or without nested changes" do
      with_scalar =
        order_domain()
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.filter({:id, 42})
        |> SelectoUpdato.anchor(%{status: "shipped", items: [%{id: 11, quantity: 3}]})

      assert {:error, %{type: :invalid_graph, message: msg1}} =
               SelectoUpdato.PortableCommand.compile(with_scalar)

      assert msg1 =~ "must not include root scalar changes"

      without_nested =
        order_domain()
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.filter({:id, 42})
        |> SelectoUpdato.anchor(%{})

      assert {:error, %{type: :invalid_graph, message: msg2}} =
               SelectoUpdato.PortableCommand.compile(without_nested)

      assert msg2 =~ "at least one nested relationship change"
    end

    test "refuses anchor on a read-only root source" do
      op =
        order_domain(read_only: true)
        |> SelectoUpdato.new(tenant: %{tenant_id: 7})
        |> SelectoUpdato.filter({:id, 42})
        |> SelectoUpdato.anchor(%{items: %{create: [%{sku: "X", quantity: 1}]}})

      assert {:error, %{type: :write_operation_not_enabled, details: %{readonly: true}}} =
               SelectoUpdato.PortableCommand.compile(op)
    end

    test "Graph.validate/1 refuses invalid reference_only placement" do
      {:ok, valid_root_cmd} =
        Command.new(%{
          operation: :update,
          relation: :orders,
          assignments: [],
          predicate: {:eq, {:field, :id}, {:literal, 1}},
          returning: [:id],
          metadata: %{reference_only: true}
        })

      {:ok, bad_child_cmd} =
        Command.new(%{
          operation: :update,
          relation: :order_items,
          assignments: [],
          predicate: {:eq, {:field, :id}, {:literal, 2}},
          returning: [:id],
          metadata: %{reference_only: true}
        })

      graph = %Graph{
        root: {"root", "root"},
        nodes: [
          %Node{
            id: "root",
            path: [],
            relation: :orders,
            strategy: :ordered,
            rows: [%Row{id: "root", path: [], command: valid_root_cmd, reference_only: true}]
          },
          %Node{
            id: "items",
            path: [:items],
            relation: :order_items,
            strategy: :ordered,
            rows: [
              %Row{
                id: "item-0",
                path: [:items, 0],
                command: bad_child_cmd,
                reference_only: true,
                bindings: [
                  %Binding{field: :order_id, from_node: "root", from_row: "root", from_field: :id}
                ]
              }
            ]
          }
        ]
      }

      assert {:error, %{type: :invalid_graph}} = Graph.validate(graph)
    end
  end
end
