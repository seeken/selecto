defmodule Selecto.UniformErrorIdentityTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defmodule Adapter do
    def connect(:missing_tenant) do
      {:error,
       %{
         code: "missing_tenant_scope",
         details: %{tenant_field: "tenant_id", password: "synthetic-fixture-secret"}
       }}
    end

    def connect(connection), do: {:ok, connection}
    def name, do: :uniform_error_fixture
    def supports?(_feature), do: false
    def placeholder(index), do: "$#{index}"
    def quote_identifier(identifier), do: ~s("#{identifier}")

    def write_capabilities(_connection) do
      %{
        protocol_version: 1,
        insert: true,
        update: true,
        delete: true,
        returning: true,
        transactions: true
      }
    end

    def execute(_connection, _query, _params, _opts),
      do: raise("missing-tenant read reached the database")

    def execute_write(_connection, _command, _opts),
      do: raise("missing-tenant write reached the database")

    def transaction(observer, callback, _opts) do
      tx = {__MODULE__, observer, make_ref()}

      try do
        {:ok, callback.(tx)}
      catch
        :throw, {__MODULE__, ^tx, reason} -> {:error, reason}
      end
    end

    def rollback({__MODULE__, observer, ref} = tx, reason) do
      send(observer, {:rolled_back, ref, reason})
      throw({__MODULE__, tx, reason})
    end
  end

  test "actual engine read, write, action, transaction and configuration share the tenant code" do
    engine = engine()
    assert {:error, read} = Selecto.execute(engine)
    assert {:error, write} = write(engine)
    assert {:error, action} = action(engine)

    assert {:error, transaction} =
             Selecto.transaction(engine, fn tx ->
               _ignored = Selecto.execute(tx)
               :done
             end)

    # Configuration deliberately permits unbound engines. An adapter's scoped
    # admission refusal, when one occurs, retains that same public code.
    assert {:error, configuration} =
             Selecto.configure(domain(), :missing_tenant,
               adapter: Adapter,
               validate: false,
               rollup_sort_fix: false
             )

    for error <- [read, write, action, transaction, configuration] do
      assert %Error{code: :missing_tenant_scope, details: details} = error
      assert is_map(details)
      refute inspect(error) =~ "synthetic-fixture-secret"
      refute Map.has_key?(details, :password)
      refute Map.has_key?(details, "password")
    end

    # The new native code does not rewrite the older wire type/detail fields.
    assert read.details.code == :tenant_scope_missing
    assert write.type == :missing_tenant_scope
  end

  test "ignored write and action refusals each abort their enclosing transaction" do
    for operation <- [&write/1, &action/1] do
      assert {:error, %Error{code: :missing_tenant_scope} = expected} = operation.(engine())

      assert {:error, ^expected} =
               Selecto.transaction(engine(), fn tx ->
                 _ignored = operation.(tx)
                 :done
               end)

      # Adapter rollback reasons are opaque; the public result above retains
      # the refusal identity while core carries private scope bookkeeping.
      assert_receive {:rolled_back, _ref, _opaque_reason}
    end
  end

  defp write(engine) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.update(%{state: "archived"})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.execute()
  end

  defp action(engine) do
    engine
    |> Selecto.action(:archive)
    |> SelectoUpdato.target(1)
    |> SelectoUpdato.execute(capability_resolver: fn _request, _plan, _context -> :enabled end)
  end

  defp engine do
    Selecto.configure!(domain(), self(),
      adapter: Adapter,
      validate: false,
      rollup_sort_fix: false
    )
  end

  defp domain do
    %{
      name: "Uniform tenant refusal",
      tenant_required: true,
      source: %{
        source_table: "uniform_error_fixture",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :state],
        redact_fields: [],
        associations: %{},
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          state: %{type: :string}
        }
      },
      schemas: %{},
      joins: %{},
      writes: %{
        scope: %{tenant: %{required: true, field: :tenant_id}},
        operations: %{insert: %{enabled: true}, update: %{enabled: true}},
        fields: %{
          id: %{insertable: true, updatable: false},
          tenant_id: %{insertable: true, updatable: false},
          state: %{insertable: true, updatable: true}
        },
        transitions: %{state: %{"done" => ["archived"]}}
      },
      capabilities: %{"fixture.archive" => %{operations: [:action, :update]}},
      actions: %{
        archive: %{
          type: :transition,
          capability: "fixture.archive",
          transition: %{field: :state, from: "done", to: "archived"},
          execution: %{kind: :updato, operation: :update, set: %{state: "archived"}}
        }
      }
    }
  end
end
