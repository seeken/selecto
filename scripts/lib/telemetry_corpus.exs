defmodule Selecto.Telemetry.Corpus do
  @moduledoc false
  alias Selecto.Telemetry.Runtime, as: R
  alias Selecto.Telemetry.TraceContext, as: T

  def observe(%{"id" => id, "scenario" => s}) do
    origin = System.monotonic_time()

    {:ok, capture} =
      Agent.start_link(fn ->
        %{spans: %{}, metrics: [], audits: [], propagation: [], lifecycles: [], context: []}
      end)

    update = fn key, value ->
      Agent.update(capture, fn state ->
        if key == :response_trace,
          do: Map.put(state, key, value),
          else: Map.update!(state, key, fn xs -> xs ++ [value] end)
      end)
    end

    cfg = s["config"]
    stub = s["stub"]
    input = s["input"]

    observer =
      if cfg["observer"] and cfg["sdk"],
        do: fn record ->
          if stub["observer_throws"], do: raise("observer failure")

          if record.record_type == "span" do
            Agent.update(capture, &put_in(&1, [:spans, record.span_id], record))
          else
            update.(:metrics, record)
          end
        end

    audit =
      if cfg["audit"],
        do: fn record ->
          update.(:audits, record)
          if stub["audit_sink_throws"], do: raise("audit failure")
        end

    options = %{
      observer: observer,
      audit: audit,
      sampled: cfg["sampled"],
      surface: s["surface"],
      operation_kind: s["operation_kind"],
      operation_id: stub["operation_id"],
      domains: %{input["domain"] => input["fingerprint"]},
      fields: ["public_id"],
      tables: ["sample"],
      profiles: ["synthetic.read.v1"],
      tools: ["run_query"],
      routes: ["/query", "/mcp"],
      capture_query_text: cfg["capture_query_text"],
      tenant_hash: if(cfg["tenant_hash"], do: stub["tenant_hash"]),
      audit_metadata: fn ->
        %{audit_id: T.id(12), actor_ref: input["actor_ref"], occurred_at: "2026-12-01T00:00:00Z"}
      end,
      lifecycle: fn life ->
        life =
          %{
            role: life.role,
            operation_id: life.operation_id,
            start_offset_s: R.seconds(life.start_native - origin)
          }
          |> then(fn value ->
            if life[:end_native],
              do: Map.put(value, :end_offset_s, R.seconds(life.end_native - origin)),
              else: value
          end)

        update.(:lifecycles, life)
      end
    }

    before = T.ids(T.current())
    result = R.scope(options, fn -> invoke(s, update) end) |> normalize()
    after_ctx = T.ids(T.current())

    baseline =
      R.scope(
        Map.put(%{options | observer: nil, audit: nil, lifecycle: nil}, :disabled, true),
        fn -> invoke(s, fn _, _ -> :ok end) end
      )
      |> normalize()

    update.(:context, %{path: "return", before: before, after: after_ctx})
    data = Agent.get(capture, & &1)
    Agent.stop(capture)

    base = %{
      schema: "selecto.telemetry.observation.v1",
      case_id: id,
      spans: Map.values(data.spans),
      events: [],
      metrics: data.metrics,
      audit_records: data.audits,
      resources: %{},
      propagation: data.propagation,
      evidence: %{
        result: %{instrumented: digest(result), uninstrumented: digest(baseline)},
        context: data.context,
        lifecycles: data.lifecycles
      }
    }

    if s["action"] == "mcp_call",
      do: Map.put(base, :response_meta, %{"com.selecto/traceId" => data[:response_trace]}),
      else: base
  end

  defp invoke(s, update) do
    before = T.ids(T.current())
    contexts = s["contexts"]
    ambient = T.extract(%{"traceparent" => contexts["ambient_traceparent"]})

    try do
      T.with_context(ambient, fn ->
        http_parent =
          T.extract(
            Enum.map(
              contexts["duplicate_http_traceparent"] || List.wrap(contexts["http_traceparent"]),
              &{"traceparent", &1}
            )
          )

        work = fn ->
          if s["action"] == "mcp_call" do
            meta =
              T.extract(%{
                "traceparent" => contexts["mcp_traceparent"],
                "tracestate" => contexts["mcp_tracestate"]
              })

            active = T.current()
            links = if meta && active && T.ids(meta) != T.ids(active), do: [active], else: []

            R.run(
              "mcp_tool_call",
              Map.merge(
                if(s["stub"]["jsonrpc_error_code"],
                  do: Map.take(base(s), [:operation_id, :operation_kind]),
                  else: base(s)
                ),
                %{
                  parent: meta || active,
                  links: links,
                  tool: s["input"]["tool_name"],
                  protocol_version: "2025-11-25",
                  transport: if(contexts["http_traceparent"], do: "tcp", else: "pipe")
                }
              ),
              fn tool ->
                # Capture only the actual context injected into outbound carriers.
                ctx = T.current() || T.child()
                update.(:propagation, Map.put(T.inject(), "carrier", "http_headers"))

                update.(
                  :propagation,
                  Map.put(T.inject_mcp(%{})["_meta"], "carrier", "mcp_params_meta")
                )

                update.(:response_trace, ctx.trace_id)

                if code = s["stub"]["jsonrpc_error_code"] do
                  R.rpc_error(tool, code)
                  {:error, {:rpc, code}}
                else
                  result = read(s, update)

                  if match?({:error, _}, result),
                    do:
                      R.fail(
                        tool,
                        "rejected",
                        "validation",
                        "tool_error",
                        s["stub"]["refusal_code"]
                      )

                  result
                end
              end
            )
          else
            if s["action"] == "concurrent_reads" do
              for id <- s["stub"]["operation_ids"] do
                captured = R.capture()

                Task.async(fn ->
                  before_task = T.ids(T.current())

                  result =
                    R.attach(captured, fn ->
                      read(put_in(s, ["stub", "operation_id"], id), update)
                    end)

                  update.(:context, %{
                    path: "task",
                    before: before_task,
                    after: T.ids(T.current())
                  })

                  result
                end)
              end
              |> Enum.map(&Task.await/1)
            else
              read(s, update)
            end
          end
        end

        if s["action"] == "http_read" or contexts["http_traceparent"] do
          route = if s["action"] == "mcp_call", do: "/mcp", else: "/query"

          R.run(
            "http_server",
            Map.merge(base(s), %{
              parent: http_parent,
              method: "POST",
              route: route,
              scheme: "https"
            }),
            fn ref ->
              result = work.()
              R.http_status(ref, 200)
              result
            end
          )
        else
          work.()
        end
      end)
    rescue
      e ->
        update.(:context, %{path: "error", before: before, after: T.ids(T.current())})
        {:error, {:exception, e.__struct__}}
    end
  end

  defp base(s) do
    b = %{operation_kind: s["operation_kind"], operation_id: s["stub"]["operation_id"]}

    b =
      if s["stub"]["refusal_code"] == "unauthorized",
        do: b,
        else:
          Map.merge(b, %{domain: s["input"]["domain"], fingerprint: s["input"]["fingerprint"]})

    if s["stub"]["refusal_code"] && s["action"] != "mcp_call",
      do: b,
      else: Map.put(b, :shape, s["shape"])
  end

  defp read(s, update) do
    R.run("operation", base(s), fn op ->
      R.enrich(op, s["stub"]["attempted_attributes"] || %{})
      stub = s["stub"]

      cond do
        refusal = stub["refusal_code"] ->
          R.fail(op, "rejected", "validation", "validation", refusal)
          {:error, {:refusal, refusal}}

        String.starts_with?(s["action"], "write_") ->
          write(s, op)

        s["action"] == "stream" ->
          stage(s, "compile", fn _ -> :ok end)
          {:stream, %{parent: R.capture(), scenario: s}}

        true ->
          R.validated(op, s["input"]["validated_intent"])
          if cache = stub["cache_result"], do: R.cache(cache)

          result =
            with :ok <-
                   if(stub["cache_result"] == "hit",
                     do: :ok,
                     else: stage(s, "compile", fn _ -> :ok end)
                   ),
                 :ok <- if(stub["cache_result"] == "hit", do: :ok, else: dispatch(s)),
                 :ok <- stage(s, "transform", fn _ -> :ok end) do
              rows =
                if Map.has_key?(stub, "count_scalar"),
                  do: [stub["count_scalar"]],
                  else: List.duplicate(stub["row_value"], stub["delivered_rows"])

              R.delivered(op, length(rows), stub["encoded_bytes"])
              R.validated(op, s["input"]["validated_intent"])
              {:ok, rows}
            end

          if match?({:error, _}, result) do
            {outcome, cat, type} = failure(s)
            R.fail(op, outcome, cat, type)
            R.validated(op, s["input"]["validated_intent"])
          end

          result
      end
    end)
    |> then(fn value ->
      before = T.ids(T.current())
      result = enumerate(value)

      if s["action"] == "stream" and s["stub"]["stream_result"] != "unconsumed" do
        path =
          %{
            "completed" => "stream_complete",
            "cancelled" => "stream_cancel",
            "error" => "stream_error",
            "abandoned" => "stream_abandon"
          }[s["stub"]["stream_result"]]

        update.(:context, %{path: path, before: before, after: T.ids(T.current())})
      end

      result
    end)
  end

  defp stage(s, role, work) do
    R.run(
      role,
      if(role == "execute", do: %{db_system: s["stub"]["db_system_name"]}, else: %{}),
      fn ref ->
        if s["stub"]["fail_stage"] == role do
          {outcome, category, type} = failure(s)
          R.fail(ref, outcome, category, type)
          if s["stub"]["failure_mode"] == "exception", do: raise("synthetic failure")
          {:error, {outcome, category}}
        else
          work.(ref)
        end
      end
    )
  end

  defp failure(s) do
    outcome = s["stub"]["outcome"] || "error"

    category =
      case s["stub"]["fail_stage"] do
        "compile" -> "internal"
        "transform" -> "transformation"
        _ -> if outcome == "timeout", do: "connection", else: "query"
      end

    {outcome, category, if(outcome == "timeout", do: "timeout", else: category)}
  end

  defp dispatch(s) do
    attempts = s["stub"]["dispatch_attempts"] || 1

    Enum.reduce_while(1..attempts, :ok, fn n, _ ->
      result =
        stage(s, "execute", fn ref ->
          R.database(ref, s["stub"]["db_system_name"], "SELECT", if(attempts > 1, do: n))

          if s["config"]["capture_query_text"] do
            proof =
              Selecto.Telemetry.QueryText.prove(
                s["stub"]["compiled_sql"],
                {:select, ["public_id"], "sample", {:eq, "public_id"}},
                ["public_id"],
                ["sample"]
              )

            R.query_text(ref, proof)
          end

          if n < attempts do
            R.fail(ref, "error", "connection")
            {:error, :retry}
          else
            :ok
          end
        end)

      if result == {:error, :retry}, do: {:cont, result}, else: {:halt, result}
    end)
  end

  defp write(s, op) do
    phase = if s["action"] == "write_preview", do: "preview", else: "execute"
    result = s["stub"]["write_result"]
    R.write_result(op, phase, result)

    R.run(s["action"], %{}, fn ref ->
      R.write_result(ref, phase, result)

      if result in ["committed", "rolled_back"],
        do:
          R.run(
            "execute",
            %{db_system: s["stub"]["db_system_name"], db_operation: "UPDATE"},
            fn _ -> :ok end
          )

      if result in ["rolled_back", "rejected"] do
        outcome = if result == "rejected", do: "rejected", else: "error"
        category = if result == "rejected", do: "validation", else: "query"
        refusal = if result == "rejected", do: "write_conflict"
        R.fail(ref, outcome, category, category, refusal)
        R.fail(op, outcome, category, category, refusal)
        {:error, result}
      else
        {:ok, result}
      end
    end)
  end

  defp enumerate({:stream, %{scenario: s, parent: parent}}) do
    result = s["stub"]["stream_result"]

    if result == "unconsumed" do
      {:ok, :unconsumed}
    else
      R.attach(parent, fn ->
        ref = R.start("stream")

        R.activate(ref, fn ->
          for rows <- s["stub"]["chunk_rows"] do
            R.run("execute", %{db_system: s["stub"]["db_system_name"]}, fn _ -> :ok end)
            R.run("transform", %{}, fn _ -> :ok end)
            R.delivered(ref, rows, s["stub"]["encoded_bytes"])
          end

          case result do
            "abandoned" ->
              R.publish(ref)
              R.open_evidence(ref)

            "error" ->
              R.fail(ref, "error", "internal")
              R.validated(ref, s["input"]["validated_intent"])
              R.finish(ref, :exception)

            _ ->
              R.stream_result(ref, result)
              R.validated(ref, s["input"]["validated_intent"])
              R.finish(ref)
          end
        end)

        R.release(ref)
        if result in ["error", "cancelled"], do: {:error, result}, else: {:ok, result}
      end)
    end
  end

  defp enumerate(result), do: result
  defp normalize(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp digest(value),
    do:
      "sha256:" <>
        Base.encode16(:crypto.hash(:sha256, Jason.encode!(%{kind: "result", value: value})),
          case: :lower
        )
end
