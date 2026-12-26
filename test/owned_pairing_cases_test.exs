Code.require_file("support/owned_pairing_cases.exs", __DIR__)

defmodule Selecto.OwnedPairingCasesTest do
  use ExUnit.Case, async: true
  use SelectoTest.OwnedPairingCases

  alias SelectoDBSQLite.Adapter

  setup do
    {:ok, connection} = Adapter.connect(database: ":memory:")
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{db: %{adapter: Adapter, connection: connection}}
  end
end
