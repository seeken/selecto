# Run from the selected adapter project with MIX_ENV=test mix run and this file's
# path, so Core's legacy test stand-in does not shadow the native adapter.
ExUnit.start()

defmodule Selecto.ReadClockNativeStreamTest do
  use ExUnit.Case, async: false

  defmodule Adapter do
    @base SelectoDBPostgreSQL.Adapter
    def execute(connection, "SELECT current_setting('TimeZone'), CURRENT_DATE", params, opts) do
      {:ok, result} =
        @base.execute(
          connection,
          "SELECT current_setting('TimeZone'), CURRENT_DATE, pg_backend_pid(), txid_current()",
          params,
          opts
        )

      [[zone, date, pid, tx]] = result.rows
      Agent.update(__MODULE__, &[{pid, tx} | &1])
      {:ok, %{result | rows: [[zone, date]]}}
    end

    def execute(connection, sql, params, opts), do: @base.execute(connection, sql, params, opts)

    for {name, arity} <- @base.__info__(:functions), name != :execute do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
    end
  end

  setup do
    start_supervised!(%{
      id: :samples,
      start: {Agent, :start_link, [fn -> [] end, [name: Adapter]]}
    })

    opts = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()

    {:ok, connection} =
      Adapter.connect(
        Keyword.merge(opts,
          pool_size: 2,
          after_connect: {Postgrex, :query!, ["SET TIME ZONE 'America/Los_Angeles'", []]}
        )
      )

    Process.unlink(connection)
    on_exit(fn -> Adapter.disconnect(connection) end)

    domain = %{
      name: "Catalog",
      source: %{
        source_table: "pg_am",
        source_schema: "pg_catalog",
        primary_key: :oid,
        fields: [:amname],
        columns: %{amname: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      custom_columns: %{
        "backend" => %{type: :integer, select: "pg_catalog.pg_backend_pid()"},
        "read_tx" => %{type: :integer, select: "pg_catalog.txid_current()"}
      }
    }

    base = Selecto.configure!(domain, connection, adapter: Adapter)
    %{base: base}
  end

  test "ordinary native streams sample once on the cursor's backend and transaction", %{
    base: base
  } do
    assert {:ok, stream} = Selecto.execute_stream(Selecto.select(base, ["backend", "read_tx"]))
    rows = Enum.to_list(stream)
    assert rows != []
    assert [{pid, tx}] = Agent.get(Adapter, & &1)

    for {{[backend, transaction], _}, _, _} <- rows,
        do: assert({backend, transaction} == {pid, tx})
  end

  test "ordinary native streams halt a suspended cursor and release the checkout", %{base: base} do
    assert {:ok, stream} = Selecto.execute_stream(Selecto.select(base, ["backend", "read_tx"]))

    assert {:suspended, [{{[pid, tx], _}, _, _}], stop} =
             Enumerable.reduce(stream, {:cont, []}, fn row, _ -> {:suspend, [row]} end)

    assert [{^pid, ^tx}] = Agent.get(Adapter, & &1)
    assert {:halted, []} = stop.({:halt, []})
    assert {:ok, %{rows: [[1]]}} = Adapter.execute(base.connection, "SELECT 1", [], [])
  end

  test "a stream may be handed to another process for complete consumption", %{base: base} do
    assert {:ok, stream} = Selecto.execute_stream(Selecto.select(base, ["backend", "read_tx"]))
    rows = Task.async(fn -> Enum.to_list(stream) end) |> Task.await(5_000)
    assert rows != []
    assert [{pid, tx}] = Agent.get(Adapter, & &1)

    for {{[backend, transaction], _}, _, _} <- rows,
        do: assert({backend, transaction} == {pid, tx})
  end

  test "a short-lived opener can return a stream to its recipient", %{base: base} do
    assert {:ok, stream} =
             Task.async(fn ->
               Selecto.execute_stream(Selecto.select(base, ["backend", "read_tx"]))
             end)
             |> Task.await(5_000)

    Process.sleep(100)
    rows = Enum.to_list(stream)
    assert rows != []
    assert [{pid, tx}] = Agent.get(Adapter, & &1)

    for {{[backend, transaction], _}, _, _} <- rows,
        do: assert({backend, transaction} == {pid, tx})
  end

  test "abandoned streams acquire nothing and leave no protocol messages", %{base: base} do
    children = Task.Supervisor.children(Selecto.TaskSupervisor)
    {:messages, messages} = Process.info(self(), :messages)

    for _ <- 1..5 do
      assert {:ok, _unused} =
               Selecto.execute_stream(Selecto.select(base, ["backend"]),
                 stream_timeout: 50,
                 timeout: 2_000
               )
    end

    unopened_children = Task.Supervisor.children(Selecto.TaskSupervisor)
    Process.sleep(150)
    assert Process.info(self(), :messages) == {:messages, messages}
    assert unopened_children == children
    assert Agent.get(Adapter, & &1) == []
    assert {:ok, %{rows: [[1]]}} = Adapter.execute(base.connection, "SELECT 1", [], [])
  end

  test "abandoned suspended reductions retire without messaging their former reducer", %{
    base: base
  } do
    {:messages, messages} = Process.info(self(), :messages)
    children = Task.Supervisor.children(Selecto.TaskSupervisor)

    for _ <- 1..3 do
      assert {:ok, stream} =
               Selecto.execute_stream(Selecto.select(base, ["backend"]),
                 stream_timeout: 50,
                 timeout: 2_000
               )

      assert {:suspended, _, _abandoned} =
               Enumerable.reduce(stream, {:cont, nil}, fn row, _ -> {:suspend, row} end)

      Process.sleep(150)
    end

    assert Process.info(self(), :messages) == {:messages, messages}
    assert Task.Supervisor.children(Selecto.TaskSupervisor) == children
    assert {:ok, %{rows: [[1]]}} = Adapter.execute(base.connection, "SELECT 1", [], [])
  end

  test "each reduction opens a fresh sampled transaction after completion or halt", %{base: base} do
    assert {:ok, stream} = Selecto.execute_stream(Selecto.select(base, ["backend", "read_tx"]))
    first = Enum.to_list(stream)
    second = Enum.to_list(stream)
    assert length(first) == length(second)
    refute Enum.empty?(stream)
    assert [_] = Enum.take(stream, 1)
    assert length(Enum.to_list(stream)) == length(first)
    samples = Agent.get(Adapter, &Enum.reverse/1)
    assert length(samples) == 5
    assert length(Enum.uniq(samples)) == 5

    for {rows, sample} <- Enum.zip([first, second], samples),
        {{[pid, tx], _}, _, _} <- rows,
        do: assert({pid, tx} == sample)
  end

  test "connection-free stream validation still returns errors at open", %{base: base} do
    query = Selecto.select(base, ["backend"])
    assert {:error, %Selecto.Error{}} = Selecto.execute_stream(query, max_complexity: 0)

    assert {:error, %Selecto.Error{}} =
             Selecto.execute_stream(query,
               db_context: [settings: %{"unapproved_setting" => "value"}]
             )

    invalid = put_in(query.set[:selected], [{:field, "missing_field"}])
    assert {:error, %Selecto.Error{}} = Selecto.execute_stream(invalid)
    assert Agent.get(Adapter, & &1) == []
  end

  test "death during preparation cancels a blocked producer and returns its checkout", %{
    base: base
  } do
    parent = self()

    # Exercise death both inside open and during a later prefetch demand.
    for stage <- [:open, :prefetch] do
      {:ok, db} =
        Adapter.connect(
          Keyword.put(SelectoDBPostgreSQL.Verification.ConnectionOptions.options(), :pool_size, 1)
        )

      query = Selecto.configure!(base.domain, db, adapter: Adapter)

      caller =
        spawn(fn ->
          Selecto.ReadClockStream.open(query, [prepare_items: 2, timeout: 10_000], fn scoped ->
            block = fn ->
              send(parent, {:preparing, self()})
              Adapter.execute(scoped.connection, "SELECT pg_sleep(5)", [], timeout: 10_000)
            end

            if stage == :open, do: block.()

            {:ok,
             Stream.map([1, 2], fn item ->
               if stage == :prefetch and item == 2, do: block.()
               item
             end)}
          end)
        end)

      assert_receive {:preparing, producer}, 5_000
      monitor = Process.monitor(producer)
      Process.exit(caller, :kill)

      try do
        assert_receive {:DOWN, ^monitor, :process, ^producer, _}, 1_000
        assert {:ok, %{rows: [[1]]}} = Adapter.execute(db, "SELECT 1", [], timeout: 1_000)
      after
        Process.exit(producer, :kill)
        Process.demonitor(monitor, [:flush])
        Adapter.disconnect(db)
      end
    end
  end

  test "a killed reducer retires its suspended producer", %{base: base} do
    parent = self()
    assert {:ok, stream} = Selecto.execute_stream(Selecto.select(base, ["backend"]))

    consumer =
      spawn(fn ->
        assert {:suspended, _, _continuation} =
                 Enumerable.reduce(stream, {:cont, []}, fn row, _ -> {:suspend, [row]} end)

        send(parent, :suspended)
        Process.sleep(:infinity)
      end)

    assert_receive :suspended, 5_000
    assert [producer] = Task.Supervisor.children(Selecto.TaskSupervisor)
    monitor = Process.monitor(producer)
    Process.exit(consumer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^producer, _}, 5_000
    assert {:ok, %{rows: [[1]]}} = Adapter.execute(base.connection, "SELECT 1", [], [])
  end
end
