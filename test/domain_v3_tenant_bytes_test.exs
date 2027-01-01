Code.require_file("support/domain_v3_tenant_bytes_cases.exs", __DIR__)

defmodule Selecto.DomainV3TenantBytesTest do
  use ExUnit.Case, async: true
  use SelectoTest.DomainV3TenantBytesCases, database: "sqlite"

  defmodule Adapter do
    # The SQLite adapter of these tests, with the exact comparison of the real one.
    @behaviour Selecto.DB.Adapter

    alias SelectoDBSQLite.Adapter, as: SQLite

    def supports?(:exact_tenant_compare), do: true
    defdelegate supports?(feature), to: SQLite
    defdelegate name, to: SQLite
    defdelegate dialect, to: SQLite
    defdelegate connect(options), to: SQLite
    defdelegate execute(connection, query, params, options), to: SQLite
    defdelegate placeholder(index), to: SQLite
    defdelegate quote_identifier(name), to: SQLite
  end

  setup do
    {:ok, connection} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> Exqlite.Sqlite3.close(connection) end)
    %{db: %{adapter: Adapter, connection: connection}}
  end
end
