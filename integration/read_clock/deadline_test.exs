# Run from the native PostgreSQL adapter project with MIX_ENV=test mix run.
ExUnit.start()

defmodule Selecto.ReadClockNativeDeadlineTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias SelectoDBPostgreSQL.Adapter

  test "an omitted-zone read returns its exact timeout without retiring the sampled connection" do
    opts = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
    {:ok, connection} = Adapter.connect(Keyword.put(opts, :pool_size, 1))
    view = "selecto_clock_deadline_#{System.unique_integer([:positive])}"

    try do
      {:ok, _} =
        Adapter.execute(
          connection,
          "CREATE TEMP VIEW #{view} AS SELECT 1 AS id FROM pg_sleep(2)",
          [],
          []
        )

      {:ok, %{rows: [[backend]]}} = Adapter.execute(connection, "SELECT pg_backend_pid()", [], [])

      domain = %{
        name: "clock deadline",
        source: %{
          source_table: view,
          primary_key: :id,
          fields: [:id],
          columns: %{id: %{type: :integer}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }

      query = Selecto.configure!(domain, connection, adapter: Adapter) |> Selecto.select(["id"])

      for _ <- 1..3 do
        capture_log(fn ->
          assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 300}}} =
                   Selecto.execute(query, timeout: 300)
        end)

        assert {:ok, %{rows: [[^backend, "0"]]}} =
                 Adapter.execute(
                   connection,
                   "SELECT pg_backend_pid(), current_setting('statement_timeout')",
                   [],
                   []
                 )
      end
    after
      Adapter.disconnect(connection)
    end
  end
end
