Code.require_file("../scripts/lib/telemetry_corpus.exs", __DIR__)

defmodule Selecto.Telemetry.RuntimeTest do
  use ExUnit.Case, async: true
  alias Selecto.Telemetry.{Runtime, TraceContext, QueryText, Boundary}
  @trace "00-11111111111111111111111111111111-2222222222222222-01"

  defmodule Adapter do
    def name, do: :other_sql
    def connect(value), do: {:ok, value}
    def placeholder(_), do: "?"
    def quote_identifier(value), do: ~s("#{value}")
    def supports?(_), do: false
    def execute(_, _, _, _), do: {:ok, %{rows: [[1], [2]], columns: ["id"]}}
  end

  defp query do
    domain = %{
      name: "sample",
      source: %{
        source_table: "sample",
        primary_key: :id,
        fields: [:id],
        redact_fields: [],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    Selecto.configure!(domain, :memory_stub, adapter: Adapter) |> Selecto.select(["id"])
  end

  test "native executor binds canonical stages, preserves results, and restores task context" do
    parent = self()
    observer = fn record -> send(parent, {:record, record}) end

    result =
      Runtime.scope(%{observer: observer, shape: "detail"}, fn ->
        Selecto.execute(query(), analyze_complexity: false)
      end)

    assert {:ok, {[[1], [2]], ["id"], ["id"]}} = result
    assert TraceContext.current() == nil
    records = drain([])
    spans = for %{record_type: "span", state: "ended"} = r <- records, do: r
    assert Enum.sort(Enum.map(spans, & &1.role)) == ~w(compile execute operation transform)
    [operation] = Enum.filter(spans, &(&1.role == "operation"))

    for span <- spans,
        span.role != "operation",
        do: assert(span.parent_span_id == operation.span_id)

    assert operation.attributes["selecto.rows"] == 2
    refute inspect(records) =~ "memory_stub"
    assert Enum.sum(for %{name: "selecto.rows", value: n} <- records, do: n) == 2
  end

  test "native stream enumeration captures ended parent, restores context on suspend/cancel and tasks" do
    parent = self()

    {stream, operation} =
      Runtime.scope(%{observer: fn r -> send(parent, {:record, r}) end}, fn ->
        Runtime.run("operation", %{operation_kind: "stream_open"}, fn op ->
          {Selecto.Telemetry.Stream.wrap([1, 2, 3]), Runtime.snapshot(op).record.span_id}
        end)
      end)

    assert [1] = Task.async(fn -> Enum.take(stream, 1) end) |> Task.await()
    assert TraceContext.current() == nil
    records = drain([])
    [span] = for %{record_type: "span", role: "stream", state: "ended"} = r <- records, do: r
    assert span.parent_span_id == operation
    assert span.attributes["selecto.rows"] == 1
    assert span.attributes["selecto.stream.result"] == "cancelled"
  end

  test "native query text is opt-in and exactly proven against compiler output" do
    parent = self()

    options = %{
      observer: fn r -> send(parent, {:record, r}) end,
      capture_query_text: true,
      fields: ["id"],
      tables: ["sample"]
    }

    Runtime.scope(options, fn ->
      assert {:ok, _} = Selecto.execute(query(), analyze_complexity: false)
    end)

    records = drain([])
    [span] = for %{record_type: "span", role: "execute", state: "ended"} = r <- records, do: r
    assert span.attributes["db.query.text"] == elem(Selecto.to_sql(query()), 0)
  end

  test "native canonical callbacks reject disguised IDs and arbitrary numeric keys" do
    receiver = self()
    id = make_ref()

    handler = fn _, measures, metadata, _ ->
      send(receiver, {:safe_native, measures, metadata})
    end

    :telemetry.attach(id, [:selecto, :telemetry, :cache, :lookup], handler, nil)

    try do
      Selecto.Telemetry.emit([:cache, :lookup], %{count: 1, secret_key: 9}, %{
        operation_id: "secret_value",
        outcome: "secret_value",
        cache_result: :hit
      })

      assert_receive {:safe_native, %{count: 1} = measures, metadata}
      refute Map.has_key?(measures, :secret_key)
      refute inspect(metadata) =~ "secret_value"
    after
      :telemetry.detach(id)
    end
  end

  test "query proof rejects forged structs and raw SQL before observer delivery" do
    parent = self()

    options = %{
      observer: fn r -> send(parent, {:record, r}) end,
      capture_query_text: true,
      fields: ["id"],
      tables: ["sample"]
    }

    Runtime.scope(options, fn ->
      Runtime.run("execute", %{}, fn ref ->
        proof = QueryText.compile({:select, ["id"], "sample", {:eq, "id"}}, ["id"], ["sample"])
        Runtime.query_text(ref, %{proof | sql: "SELECT secret_canary"})
        Runtime.enrich(ref, %{"db.query.summary" => "secret_canary"})
      end)
    end)

    refute inspect(drain([])) =~ "secret_canary"
  end

  test "W3C propagation validates duplicates, future version and state; carrier injection drops baggage" do
    assert nil == TraceContext.extract([{"traceparent", @trace}, {"traceparent", @trace}])

    assert nil ==
             TraceContext.extract(%{
               "traceparent" => String.replace(@trace, "00-", "ff-", global: false)
             })

    ctx = TraceContext.extract(%{"traceparent" => @trace, "tracestate" => "BAD STATE"})
    assert ctx.tracestate == nil
    assert ctx.trace_id == String.duplicate("1", 32)

    future =
      TraceContext.extract(%{
        "traceparent" => String.replace(@trace, "00-", "01-", global: false) <> "-extension"
      })

    assert future.trace_id == ctx.trace_id
    carrier = TraceContext.inject(%{"baggage" => "secret", "tracestate" => "stale=one"}, ctx)
    refute Map.has_key?(carrier, "baggage")
    refute Map.has_key?(carrier, "tracestate")
  end

  test "HTTP boundary is reused, MCP remote parent wins and active HTTP becomes link" do
    parent = self()

    Runtime.scope(%{observer: fn r -> send(parent, {:record, r}) end}, fn ->
      Boundary.http(%{"traceparent" => @trace}, "POST", "/mcp", "https", "mcp", fn ->
        Boundary.http(%{}, "POST", "/mcp", "https", "mcp", fn ->
          Boundary.mcp(
            %{"traceparent" => "00-33333333333333333333333333333333-4444444444444444-00"},
            "run_query",
            ["run_query"],
            "2025-11-25",
            "tcp",
            fn id ->
              assert id == String.duplicate("3", 32)
              {:reply, %{"result" => %{}}}
            end
          )

          %{status: 200}
        end)
      end)
    end)

    spans = for %{record_type: "span", state: "ended"} = r <- drain([]), do: r
    assert [%{role: "http_server"}] = spans
    assert TraceContext.current() == nil
  end

  test "observer failures cannot affect real executor results" do
    assert Selecto.execute(query(), analyze_complexity: false) ==
             Runtime.scope(%{observer: fn _ -> throw(:observer_failure) end}, fn ->
               Selecto.execute(query(), analyze_complexity: false)
             end)
  end

  protocol =
    System.get_env("SELECTO_PROTOCOL_DIR") || Path.expand("../../selecto-protocol", __DIR__)

  for c <-
        Jason.decode!(File.read!(Path.join(protocol, "spec/fixtures/telemetry/cases.v1.json")))[
          "cases"
        ] do
    @case Map.take(c, ["id", "scenario"])
    test "corpus #{@case["id"]} records real paired execution evidence" do
      obs = Selecto.Telemetry.Corpus.observe(@case)
      assert obs.evidence.result.instrumented == obs.evidence.result.uninstrumented
      assert Enum.all?(obs.evidence.context, &(&1.before == &1.after))
    end
  end

  defp drain(records) do
    receive do
      {:record, record} -> drain([record | records])
    after
      0 -> Enum.reverse(records)
    end
  end
end
