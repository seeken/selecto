defmodule Selecto.CallLimitTest do
  use ExUnit.Case, async: true

  # A caller's `:timeout` limits the whole call. An adapter that asks for the columns of a
  # table first gets what is left of it, and the statement after that the rest.
  defmodule Stub do
    @behaviour Selecto.DB.Adapter

    def name, do: :call_limit_test
    def connect(connection), do: {:ok, connection}
    def supports?(feature), do: feature == :execute_timeout
    def placeholder(_index), do: "?"
    def quote_identifier(name), do: ~s("#{name}")

    def prepare_read(selecto, {test, wait, answer}) do
      send(test, {:columns, Selecto.Executor.call_limit_options()})
      Process.sleep(wait)
      if answer == :ok, do: {:ok, selecto}, else: answer
    end

    def execute({test, _wait, _answer}, _sql, _params, opts) do
      send(test, {:rows, opts[:timeout], opts[:selecto_default_timeout]})
      {:ok, %{rows: [[1]], columns: ["id"]}}
    end
  end

  defp query(wait, answer \\ :ok) do
    connection = Selecto.Runtime.Context.new(Stub, {self(), wait, answer})

    %{
      name: "Notes",
      source: %{
        source_table: "notes",
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
    |> Selecto.configure!(connection, adapter: Stub)
    |> Selecto.select(["id"])
  end

  test "both statements share the caller's timeout" do
    for read <- [
          &Selecto.execute/2,
          &Selecto.execute_with_metadata/2,
          &Selecto.Executor.execute_count_with_metadata/2
        ] do
      read.(query(60), timeout: 5_000)
      assert_received {:columns, [timeout: columns]}
      assert columns in 4_500..5_000
      assert_received {:rows, rows, nil}
      assert rows in 4_000..4_940
    end
  end

  test "without a timeout each statement has a default of its own" do
    assert {:ok, _rows} = Selecto.execute(query(0))
    assert_received {:columns, []}
    assert_received {:rows, _timeout, true}
  end

  test "a call that ran out of time says so, and sends nothing more" do
    lost = {:error, Selecto.Error.connection_error("lost")}

    for answer <- [:ok, lost] do
      assert {:error, %Selecto.Error{type: :timeout_error, details: %{timeout: 30}}} =
               Selecto.execute(query(60, answer), timeout: 30)

      refute_received {:rows, _timeout, _default}
    end

    assert {:error, %Selecto.Error{type: :connection_error}} =
             Selecto.execute(query(0, lost), timeout: 5_000)
  end

  test "a write gets what is left, and its own callbacks run without the limit" do
    Selecto.Executor.with_call_limit([timeout: 5_000], fn ->
      Process.sleep(60)

      Selecto.Executor.with_time_left([timeout: 5_000], fn opts ->
        assert opts[:timeout] in 4_000..4_940
        assert Selecto.Executor.call_limit_options() == []
      end)
    end)

    assert {:error, %Selecto.Error{type: :timeout_error}} =
             Selecto.Executor.with_call_limit([timeout: 10], fn ->
               Process.sleep(30)
               Selecto.Executor.with_time_left([timeout: 10], fn _opts -> flunk("sent") end)
             end)
  end

  defmodule Writer do
    @behaviour Selecto.DB.Adapter
    @behaviour Selecto.DB.WriteAdapter

    def name, do: :call_limit_write_test
    def connect(connection), do: {:ok, connection}
    def execute(_connection, _sql, _params, _opts), do: {:ok, %{rows: [], columns: []}}
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(name), do: ~s("#{name}")
    def preview_write(_connection, command, _opts), do: {:ok, %{command: command}}

    def write_capabilities(_connection) do
      %{
        protocol_version: 1,
        insert: true,
        returning: true,
        generated_keys: :returning,
        transactions: true,
        atomic_batch: true
      }
    end

    def execute_write(_connection, write, opts) do
      send(self(), {:write, opts[:timeout]})
      result = %Selecto.Write.Result{operation: :insert, affected_rows: 1}
      {:ok, if(is_struct(write, Selecto.Write.Batch), do: [result, result], else: result)}
    end
  end

  test "the timeout an operation is made with holds where the call gives none" do
    engine =
      Selecto.configure!(
        %{
          name: "Notes",
          source: %{
            source_table: "notes",
            primary_key: :id,
            fields: [:id],
            columns: %{id: %{type: :integer}},
            associations: %{}
          },
          schemas: %{},
          joins: %{},
          writes: %{
            schema_version: 1,
            operations: %{insert: %{enabled: true}},
            fields: %{id: %{insertable: true}}
          }
        },
        self(),
        adapter: Writer
      )

    insert = fn opts -> engine |> SelectoUpdato.new(opts) |> SelectoUpdato.insert(%{id: 1}) end

    batch = fn all ->
      %{SelectoUpdato.multi() | operations: Enum.map(all, &{make_ref(), insert.(&1)})}
    end

    for {result, limit} <- [
          {fn -> SelectoUpdato.execute(insert.([]), engine) end, nil},
          {fn -> SelectoUpdato.execute(insert.(timeout: 5_000)) end, 5_000},
          {fn -> SelectoUpdato.execute(insert.(timeout: 5_000), engine, timeout: 9_000) end,
           9_000},
          {fn -> SelectoUpdato.run(batch.([[], []]), engine) end, nil},
          # The operations are one transaction, so the shortest limit counts.
          {fn -> SelectoUpdato.run(batch.([[timeout: 9_000], [timeout: 5_000]]), engine) end,
           5_000},
          {fn ->
             SelectoUpdato.run(batch.([[timeout: 5_000], []]), engine, timeout: 9_000)
           end, 9_000}
        ] do
      assert {:ok, _result} = result.()
      assert_received {:write, timeout}

      if limit,
        do: assert(timeout in (limit - 1_000)..limit),
        else: assert(timeout == nil)
    end
  end
end
