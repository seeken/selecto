defmodule Selecto.StreamBatchesTest do
  # The telemetry handler is global, so the suite runs alone.
  use ExUnit.Case, async: false

  @rows [[1, "Alpha"], [2, "Beta"], [3, "Gamma"], [4, "Delta"], [5, "Epsilon"]]

  # Streams rows only, with the columns returned beside the stream.
  defmodule RowAdapter do
    def placeholder(_index), do: "?"

    def stream(test_pid, _query, _params, opts) do
      send(test_pid, {:row_adapter_opts, opts})

      {:ok,
       Stream.map([[1, "Alpha"], [2, "Beta"], [3, "Gamma"], [4, "Delta"], [5, "Epsilon"]], & &1),
       ["id", "name"]}
    end

    def supports?(:stream), do: true
    def supports?(_feature), do: false
  end

  # Streams `{row, columns}` items, as the PostgreSQL adapter's row mode does.
  defmodule TupleRowAdapter do
    def placeholder(_index), do: "?"

    def stream(_connection, _query, _params, _opts) do
      rows = [[1, "Alpha"], [2, "Beta"], [3, "Gamma"]]
      {:ok, Stream.map(rows, &{&1, ["id", "name"]})}
    end

    def supports?(:stream), do: true
    def supports?(_feature), do: false
  end

  # Hands over driver batches (`{rows, columns}`), including an empty fetch,
  # only when asked for batches.
  defmodule BatchAdapter do
    def placeholder(_index), do: "?"

    def stream(test_pid, _query, _params, opts) do
      send(test_pid, {:batch_adapter_opts, opts})

      if opts[:selecto_stream_batches] do
        batches = [
          {[[1, "Alpha"], [2, "Beta"]], ["id", "name"]},
          {[[3, "Gamma"], [4, "Delta"]], ["id", "name"]},
          {[[5, "Epsilon"]], ["id", "name"]},
          {[], ["id", "name"]}
        ]

        {:ok, Stream.map(batches, & &1)}
      else
        rows = [[1, "Alpha"], [2, "Beta"], [3, "Gamma"], [4, "Delta"], [5, "Epsilon"]]
        {:ok, Stream.map(rows, &{&1, ["id", "name"]})}
      end
    end

    def supports?(feature), do: feature in [:stream, :stream_batches]
  end

  defp domain do
    %{
      name: "Stream batches test",
      source: %{
        source_table: "users",
        primary_key: :id,
        fields: [:id, :name],
        redact_fields: [],
        columns: %{id: %{type: :integer}, name: %{type: :string}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp selecto(adapter) do
    domain()
    |> Selecto.configure!(nil, validate: false)
    |> Selecto.select(["id", "name"])
    |> Map.put(:adapter, adapter)
    |> Map.put(:connection, self())
  end

  defp rows_of(batches), do: Enum.flat_map(batches, fn {rows, _columns, _aliases} -> rows end)

  test "a batch-capable adapter hands over its driver batches whole, skipping empty ones" do
    assert {:ok, stream} =
             Selecto.stream_batches(selecto(BatchAdapter), analyze_complexity: false, max_rows: 2)

    batches = Enum.to_list(stream)

    assert [{[[1, "Alpha"], [2, "Beta"]], ["id", "name"], aliases} | _] = batches
    assert Enum.map(batches, fn {rows, _, _} -> length(rows) end) == [2, 2, 1]

    assert Enum.all?(batches, fn {_rows, columns, batch_aliases} ->
             columns == ["id", "name"] and batch_aliases == aliases
           end)

    assert rows_of(batches) == @rows
    assert_received {:batch_adapter_opts, opts}
    assert opts[:selecto_stream_batches] == true
    assert opts[:max_rows] == 2
  end

  test "a row-only adapter is batched from its rows and never sees the batch flag" do
    assert {:ok, stream} =
             Selecto.stream_batches(selecto(RowAdapter), analyze_complexity: false, max_rows: 2)

    batches = Enum.to_list(stream)

    assert Enum.map(batches, fn {rows, columns, _} -> {length(rows), columns} end) ==
             [{2, ["id", "name"]}, {2, ["id", "name"]}, {1, ["id", "name"]}]

    assert rows_of(batches) == @rows
    assert_received {:row_adapter_opts, opts}
    refute Keyword.has_key?(opts, :selecto_stream_batches)
  end

  test "rows streamed as {row, columns} items are unwrapped into batches" do
    assert {:ok, stream} =
             Selecto.stream_batches(selecto(TupleRowAdapter), analyze_complexity: false)

    assert [{[[1, "Alpha"], [2, "Beta"], [3, "Gamma"]], ["id", "name"], _aliases}] =
             Enum.to_list(stream)
  end

  test "the default batch size is 500 rows" do
    assert {:ok, stream} =
             Selecto.stream_batches(selecto(BatchAdapter), analyze_complexity: false)

    assert length(rows_of(Enum.to_list(stream))) == 5
    assert_received {:batch_adapter_opts, opts}
    assert opts[:max_rows] == 500
  end

  test "batches carry exactly the rows execute_stream/2 yields" do
    assert {:ok, row_stream} =
             Selecto.execute_stream(selecto(BatchAdapter), analyze_complexity: false)

    streamed =
      Enum.map(row_stream, fn
        {{row, _columns}, _, _aliases} -> row
        {row, _columns, _aliases} -> row
      end)

    assert {:ok, stream} =
             Selecto.stream_batches(selecto(BatchAdapter), analyze_complexity: false, max_rows: 2)

    assert rows_of(Enum.to_list(stream)) == streamed
  end

  test "stream telemetry counts the rows of each batch" do
    handler_id = "selecto-stream-batches-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:selecto, :telemetry, :stream, :stop],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:stream_stop, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, stream} =
             Selecto.stream_batches(selecto(BatchAdapter), analyze_complexity: false, max_rows: 2)

    assert length(Enum.to_list(stream)) == 3
    assert_receive {:stream_stop, %{row_count: 5}, %{stream_result: :completed}}

    assert {:ok, stream} =
             Selecto.stream_batches(selecto(BatchAdapter), analyze_complexity: false, max_rows: 2)

    assert [_first] = Enum.take(stream, 1)
    assert_receive {:stream_stop, %{row_count: 2}, %{stream_result: :cancelled}}

    # Batched from a row stream: the same row count and outcome.
    assert {:ok, stream} =
             Selecto.stream_batches(selecto(RowAdapter), analyze_complexity: false, max_rows: 2)

    assert length(Enum.to_list(stream)) == 3
    assert_receive {:stream_stop, %{row_count: 5}, %{stream_result: :completed}}
  end

  test "stream_batches validates its options as execute_stream/2 does" do
    assert_raise NimbleOptions.ValidationError, fn ->
      Selecto.stream_batches(selecto(BatchAdapter), max_rows: 0)
    end
  end
end
