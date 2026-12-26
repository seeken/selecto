defmodule SelectoUpdato.GuardingQueryTenantTest do
  @moduledoc """
  A query that guards a write is held to the rule for tenants that a read is.
  """
  use ExUnit.Case, async: true

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{engine: Selecto.configure!(domain(), connection, adapter: Adapter)}
  end

  test "it nests no query without the tenant beside one of a tenant", %{engine: engine} do
    body = Selecto.select(engine, ["id"])
    ten = Selecto.with_tenant(body, 10)

    for bodies <- [[ten, body], [body, ten]] do
      assert {:error, error} = engine |> nest(bodies) |> guarded(engine)

      assert {error.type, error.details} ==
               {:missing_tenant_scope, %{code: :missing_tenant_scope}}
    end

    assert {:ok, _command, _context} =
             engine |> Selecto.with_tenant(10) |> nest([ten, ten]) |> guarded(engine)

    # Without one tenant, the rows of two could be paired by `id`.
    for bodies <- [[ten, ten], [body, body]] do
      assert {:error, %{type: :missing_tenant_scope}} =
               engine |> nest(bodies) |> guarded(engine)
    end
  end

  defp nest(outer, bodies) do
    for {body, name} <- Enum.zip(bodies, ["one", "two"]),
        reduce: Selecto.filter(outer, {"id", 1}) do
      outer ->
        Selecto.with_cte(outer, name, fn -> body end,
          columns: ["id"],
          join: [type: :left, owner_key: :id, related_key: :id, fields: :infer]
        )
    end
  end

  defp guarded(query, engine) do
    engine.domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.update(%{name: "new"})
    |> SelectoUpdato.filter({"id", 1})
    |> SelectoUpdato.enforce_query(query)
    |> SelectoUpdato.PortableCommand.compile()
  end

  defp domain do
    %{
      name: "Items",
      source: %{
        source_table: "items",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :name],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          name: %{type: :string}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{operations: %{update: %{enabled: true}}, fields: %{name: %{updatable: true}}}
    }
  end
end
