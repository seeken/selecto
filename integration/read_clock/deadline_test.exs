# Run from the native PostgreSQL adapter project with MIX_ENV=test mix run.
ExUnit.start()

defmodule Selecto.ReadClockNativeDeadlineTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias SelectoDBPostgreSQL.Adapter

  defmodule SlowSampleAdapter do
    for {function, arity} <- Adapter.__info__(:functions), function != :execute do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(function)(unquote_splicing(args)),
        do: Adapter.unquote(function)(unquote_splicing(args))
    end

    def execute(connection, "SELECT current_setting('TimeZone'), CURRENT_DATE" = sql, [], opts),
      do: Adapter.execute(connection, sql <> " FROM pg_sleep(2)", [], opts)

    def execute(connection, sql, params, opts), do: Adapter.execute(connection, sql, params, opts)
  end

  defp domain(table) do
    %{
      name: "clock deadline",
      source: %{
        source_table: table,
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  test "clock sampling shares the caller deadline and cancellation releases its backend" do
    opts = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
    {:ok, connection} = Adapter.connect(Keyword.put(opts, :pool_size, 1))

    try do
      {:ok, _} = Adapter.execute(connection, "CREATE TEMP TABLE clock_fast(id INTEGER)", [], [])
      {:ok, %{rows: [[backend]]}} = Adapter.execute(connection, "SELECT pg_backend_pid()", [], [])

      query =
        Selecto.configure!(domain("clock_fast"), connection, adapter: SlowSampleAdapter)
        |> Selecto.select(["id"])

      started = System.monotonic_time(:millisecond)

      capture_log(fn ->
        assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 300}}} =
                 Selecto.execute(query, timeout: 300)
      end)

      assert System.monotonic_time(:millisecond) - started < 900

      assert {:ok, %{rows: [[^backend, "0"]]}} =
               Adapter.execute(
                 connection,
                 "SELECT pg_backend_pid(), current_setting('statement_timeout')",
                 [],
                 []
               )
    after
      Adapter.disconnect(connection)
    end
  end

  test "an omitted-zone read retains the full default thirty-second statement budget" do
    opts = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
    {:ok, connection} = Adapter.connect(Keyword.put(opts, :pool_size, 1))

    try do
      {:ok, _} =
        Adapter.execute(
          connection,
          "CREATE TEMP VIEW clock_default AS SELECT 1 AS id FROM pg_sleep(16)",
          [],
          []
        )

      query =
        Selecto.configure!(domain("clock_default"), connection, adapter: Adapter)
        |> Selecto.select(["id"])

      assert {:ok, {[[1]], _, _}} = Selecto.execute(query)
    after
      Adapter.disconnect(connection)
    end
  end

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
