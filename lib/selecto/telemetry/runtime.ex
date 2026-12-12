defmodule Selecto.Telemetry.Runtime do
  @moduledoc """
  Optional telemetry.v1 portable binding. The host owns callbacks, public alias
  registries, sampling, queued export and audit storage. Callbacks receive only
  typed, producer-sanitized records. No SDK or exporter is installed.
  """
  alias Selecto.Telemetry.TraceContext, as: Trace

  @durations %{
    "operation" => "selecto.operation.duration",
    "compile" => "selecto.compile.duration",
    "execute" => "db.client.operation.duration",
    "transform" => "selecto.transform.duration",
    "stream" => "selecto.stream.duration",
    "cache_lookup" => "selecto.cache.lookup.duration",
    "write_preview" => "selecto.write.preview.duration",
    "write_execute" => "selecto.write.execute.duration",
    "mcp_tool_call" => "mcp.server.operation.duration",
    "http_server" => "http.server.request.duration"
  }
  @names %{
    "operation" => "selecto.operation",
    "compile" => "selecto.compile",
    "transform" => "selecto.transform",
    "stream" => "selecto.stream",
    "cache_lookup" => "selecto.cache.lookup",
    "write_preview" => "selecto.write.preview",
    "write_execute" => "selecto.write.execute"
  }
  @shapes ~w(detail aggregate grouping_sets pivot window set_operation nested other)
  @kinds ~w(execute execute_with_metadata count execute_one stream_open validate write_preview write_execute)
  @refusals ~w(invalid_intent invalid_field unauthorized fingerprint_mismatch budget_exhausted rate_limited write_conflict write_not_allowed invalid_db_context db_context_required db_context_role_refused db_context_tenant_mismatch db_context_mismatch db_context_refused other)
  @categories ~w(validation connection query transformation configuration unknown internal)
  @dimensions ~w(selecto.surface selecto.operation.kind selecto.query.shape selecto.outcome selecto.error.category error.type selecto.refusal.code selecto.budget.exhausted selecto.cache.result selecto.stream.result selecto.write.phase selecto.write.result db.system.name db.operation.name http.request.method http.route http.response.status_code url.scheme mcp.method.name gen_ai.tool.name gen_ai.operation.name network.transport mcp.protocol.version)

  def config, do: Process.get({__MODULE__, :config}, %{})

  def enabled? do
    case Process.get({__MODULE__, :config}) do
      %{} = config when map_size(config) > 0 -> true
      _ -> false
    end
  end

  @doc false
  def db_context_role(role) when is_binary(role) do
    if ref = current(), do: put(ref, "selecto.db_context.role", role)
    :ok
  end

  def db_context_role(_), do: :ok

  def current, do: Process.get({__MODULE__, :span})

  def scope(options, fun) when is_map(options) do
    old = config()
    Process.put({__MODULE__, :config}, options)

    try do
      fun.()
    after
      Process.put({__MODULE__, :config}, old)
    end
  end

  def capture,
    do: %{
      config: config(),
      span: current(),
      snapshot: if(current(), do: snapshot(current())),
      trace: Trace.current()
    }

  def attach(captured, fun) do
    scope(captured.config, fn ->
      if captured.span do
        resume(captured.span, captured.snapshot, fn -> Trace.with_context(captured.trace, fun) end)
      else
        Trace.with_context(captured.trace, fun)
      end
    end)
  end

  def start(role, options \\ %{}) do
    if config()[:disabled], do: nil, else: start_observed(role, options)
  end

  defp start_observed(role, options) do
    parent = Map.get(options, :parent, Trace.current())
    ctx = Trace.child(parent, Map.get(config(), :sampled, true))

    inherited =
      case current() do
        nil ->
          %{}

        ref ->
          Map.take(
            get(ref).attributes,
            ~w(selecto.schema.version selecto.surface selecto.operation.id selecto.operation.kind selecto.domain selecto.domain.fingerprint selecto.query.shape selecto.tenant.hash selecto.db_context.role)
          )
      end

    kind =
      to_string(Map.get(options, :operation_kind, Map.get(config(), :operation_kind, "execute")))

    attributes =
      Map.merge(
        %{
          "selecto.schema.version" => 1,
          "selecto.surface" =>
            enum(Map.get(config(), :surface, "library"), ~w(library api explorer mcp), "library"),
          "selecto.operation.id" =>
            Map.get(options, :operation_id, Map.get(config(), :operation_id, Trace.id(16))),
          "selecto.operation.kind" => enum(kind, @kinds, "execute")
        },
        inherited
      )

    attributes =
      if Map.has_key?(options, :operation_kind),
        do: Map.put(attributes, "selecto.operation.kind", enum(kind, @kinds, "execute")),
        else: attributes

    ref = make_ref()
    started = options[:started_native] || System.monotonic_time()

    record = %{
      record_type: "span",
      role: role,
      name: Map.get(@names, role, role),
      kind: span_kind(role),
      trace_id: ctx.trace_id,
      span_id: ctx.span_id,
      parent_span_id: if(parent, do: parent.span_id),
      state: "open",
      status: "UNSET",
      start_time_unix_seconds:
        if(options[:started_system],
          do: seconds(options.started_system),
          else: System.system_time(:nanosecond) / 1.0e9
        ),
      attributes: attributes,
      events: [],
      links: Enum.map(Map.get(options, :links, []), &Trace.ids/1)
    }

    Process.put({__MODULE__, ref}, %{
      record: record,
      attributes: attributes,
      context: ctx,
      started: started,
      audit: nil,
      parent_ref: current(),
      native_clock: options[:native_clock],
      ended: nil
    })

    if Map.get(config(), :tenant_hash) && valid_hash?(config().tenant_hash),
      do: put(ref, "selecto.tenant.hash", config().tenant_hash)

    if options[:domain], do: domain(ref, options.domain, options[:fingerprint])
    if options[:shape], do: shape(ref, options.shape)

    case role do
      "execute" ->
        database(
          ref,
          options[:db_system] || "other_sql",
          options[:db_operation] || "SELECT",
          options[:attempt]
        )

      "mcp_tool_call" ->
        tool(ref, options[:tool], options[:protocol_version], options[:transport] || "pipe")

      "http_server" ->
        http(ref, options[:method] || "POST", options[:route], options[:scheme] || "https")

      _ ->
        :ok
    end

    publish(ref)
    ref
  end

  def run(role, options \\ %{}, fun) do
    if config()[:disabled], do: fun.(nil), else: run_observed(role, options, fun)
  end

  defp run_observed(role, options, fun) do
    ref = start(role, options)

    try do
      activate(ref, fn ->
        try do
          result = fun.(ref)
          finish(ref)
          result
        rescue
          exception ->
            fail(ref, "error", "internal")
            finish(ref, :exception)
            reraise exception, __STACKTRACE__
        catch
          kind, reason ->
            fail(ref, "error", "internal")
            finish(ref, :exception)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end)
    after
      release(ref)
    end
  end

  def release(nil), do: :ok
  def release(ref), do: Process.delete({__MODULE__, ref})

  def activate(nil, fun), do: fun.()

  def activate(ref, fun) do
    old = current()
    Process.put({__MODULE__, :span}, ref)
    ctx = if ref, do: get(ref).context, else: Trace.current()

    try do
      Trace.with_context(ctx, fun)
    after
      if old, do: Process.put({__MODULE__, :span}, old), else: Process.delete({__MODULE__, :span})
    end
  end

  @doc false
  def native_clock(event, started, system_time) do
    if ref = current() do
      data = snapshot(ref)
      expected = if List.last(event) == :adapter, do: "execute", else: to_string(List.last(event))

      if data.native_clock && data.record.role == expected do
        update(ref, fn d ->
          %{
            d
            | started: started,
              record: %{d.record | start_time_unix_seconds: seconds(system_time)}
          }
        end)
      end
    end
  end

  @doc false
  def native_end(event, ended) do
    if ref = current() do
      data = snapshot(ref)
      expected = if List.last(event) == :adapter, do: "execute", else: to_string(List.last(event))
      if data.native_clock && data.record.role == expected, do: update(ref, &%{&1 | ended: ended})
    end
  end

  def snapshot(ref), do: get(ref)

  def resume(ref, snapshot, fun) do
    previous = Process.get({__MODULE__, ref})
    Process.put({__MODULE__, ref}, snapshot)

    try do
      activate(ref, fun)
    after
      if previous,
        do: Process.put({__MODULE__, ref}, previous),
        else: Process.delete({__MODULE__, ref})
    end
  end

  def finish(ref, phase \\ :stop)
  def finish(nil, _), do: :ok

  def finish(ref, _phase) do
    data = get(ref)

    if data.record.state == "open" do
      ended = data.ended || System.monotonic_time()
      duration = seconds(ended - data.started)
      attrs = Map.put_new(data.attributes, "selecto.outcome", "ok")
      events = data.record.events

      record =
        %{data.record | state: "ended", attributes: attrs, events: events}
        |> Map.put(:duration_seconds, duration)

      data = %{data | record: record, attributes: attrs}
      Process.put({__MODULE__, ref}, data)
      publish(ref)

      safe(config()[:lifecycle], %{
        role: record.role,
        operation_id: attrs["selecto.operation.id"],
        start_native: data.started,
        end_native: ended
      })

      metric(@durations[record.role], "Histogram", "s", duration, attrs)

      if record.role == "operation" and attrs["selecto.refusal.code"] do
        metric("selecto.refusals", "Counter", "{refusal}", 1, attrs)

        if attrs["selecto.refusal.code"] == "rate_limited",
          do: metric("selecto.rate_limit.hits", "Counter", "{hit}", 1, attrs)
      end

      if record.role in ["write_preview", "write_execute"] and attrs["selecto.write.result"],
        do: metric("selecto.write.lifecycle", "Counter", "{write}", 1, attrs)

      if data.audit, do: audit(ref, data.audit)
    end

    :ok
  end

  def publish(nil), do: :ok

  def publish(ref) do
    data = get(ref)

    if data.context.sampled,
      do: safe(config()[:observer], %{data.record | attributes: data.attributes})
  end

  def open_evidence(nil), do: :ok

  def open_evidence(ref),
    do:
      safe(config()[:lifecycle], %{
        role: get(ref).record.role,
        operation_id: get(ref).attributes["selecto.operation.id"],
        start_native: get(ref).started
      })

  def seconds(native), do: System.convert_time_unit(native, :native, :nanosecond) / 1.0e9

  def domain(nil, _, _), do: :ok

  def domain(ref, name, fingerprint) do
    approved = config()[:domains] || %{}

    if is_binary(name) and approved[name] == fingerprint and is_binary(fingerprint) and
         Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, fingerprint) do
      put(ref, "selecto.domain", name)
      put(ref, "selecto.domain.fingerprint", fingerprint)
    end
  end

  def shape(nil, _), do: :ok
  def shape(ref, value), do: put(ref, "selecto.query.shape", enum(value, @shapes, "other"))
  def database(ref, system, operation, attempt \\ nil)
  def database(nil, _, _, _), do: :ok

  def database(ref, system, operation, attempt) do
    system =
      if system in ~w(postgresql sqlite mysql mariadb mssql other_sql),
        do: system,
        else: "other_sql"

    operation =
      enum(operation, ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK OTHER), "OTHER")

    put(ref, "db.system.name", system)
    put(ref, "db.operation.name", operation)
    put(ref, "db.query.summary", operation)
    update(ref, fn d -> %{d | record: %{d.record | name: operation}} end)
    if is_integer(attempt) and attempt > 0, do: put(ref, "selecto.attempt", attempt)
  end

  def query_text(nil, _), do: :ok

  def query_text(ref, %Selecto.Telemetry.QueryText{sql: sql} = proof) do
    if config()[:capture_query_text] == true and get(ref).record.role == "execute" and
         Selecto.Telemetry.QueryText.verify(
           %Selecto.Telemetry.QueryText{sql: sql, ast: proof.ast},
           config()[:fields] || [],
           config()[:tables] || []
         ),
       do: put(ref, "db.query.text", sql)
  end

  def query_text(_, _), do: :ok
  def enrich(_ref, _arbitrary), do: :ok

  def fail(ref, outcome, category, type \\ nil, refusal \\ nil)
  def fail(nil, _, _, _, _), do: :ok

  def fail(ref, outcome, category, type, refusal) do
    outcome = enum(outcome, ~w(rejected timeout error cancelled), "error")
    category = enum(category, @categories, "unknown")

    type =
      enum(type || category, @categories ++ ~w(timeout cancelled tool_error _OTHER), "_OTHER")

    put(ref, "selecto.outcome", outcome)
    if outcome == "rejected", do: update(ref, &%{&1 | audit: nil})
    put(ref, "selecto.error.category", category)
    put(ref, "error.type", type)
    update(ref, fn d -> %{d | record: %{d.record | status: "ERROR"}} end)

    if refusal do
      refusal = enum(refusal, @refusals, "other")
      put(ref, "selecto.refusal.code", refusal)
      if refusal == "budget_exhausted", do: put(ref, "selecto.budget.exhausted", true)
    end
  end

  def delivered(ref, rows, bytes \\ nil)
  def delivered(nil, _, _), do: :ok

  def delivered(ref, rows, bytes) do
    add_count(ref, "selecto.rows", "{row}", rows)
    add_count(ref, "selecto.bytes", "By", bytes)
  end

  defp add_count(ref, key, unit, n) when is_integer(n) and n >= 0 do
    put(ref, key, Map.get(get(ref).attributes, key, 0) + n)

    if get(ref).record.role in ["operation", "stream"],
      do: metric(key, "Counter", unit, n, get(ref).attributes)
  end

  defp add_count(_, _, _, _), do: :ok
  def stream_result(nil, _), do: :ok

  def stream_result(ref, result) when result in ["completed", "cancelled"] do
    put(ref, "selecto.stream.result", result)
    put(ref, "selecto.outcome", if(result == "completed", do: "ok", else: "cancelled"))
  end

  def write_result(nil, _, _), do: :ok

  def write_result(ref, phase, result) do
    legal =
      if phase == "preview",
        do: ~w(previewed rejected error),
        else: ~w(committed rolled_back rejected error replayed)

    if phase in ["preview", "execute"] and result in legal do
      put(ref, "selecto.write.phase", phase)
      put(ref, "selecto.write.result", result)
    end
  end

  def cache(result) when result in ["hit", "miss"] do
    if config()[:disabled], do: :ok, else: cache_observed(result)
  end

  defp cache_observed(result) do
    ref = start("cache_lookup")
    put(ref, "selecto.cache.result", result)

    update(ref, fn d ->
      %{
        d
        | record: %{
            d.record
            | events: [
                %{
                  name: "selecto.telemetry.cache.lookup",
                  attributes: %{"selecto.cache.result" => result},
                  measurements: %{count: 1}
                }
              ]
          }
      }
    end)

    # Canonical lookup is a point: project the same instant at both ends.
    data = get(ref)
    attrs = Map.put(data.attributes, "selecto.outcome", "ok")
    record = %{data.record | state: "ended", attributes: attrs} |> Map.put(:duration_seconds, 0)
    Process.put({__MODULE__, ref}, %{data | record: record, attributes: attrs})
    publish(ref)
    metric(@durations["cache_lookup"], "Histogram", "s", 0, attrs)

    safe(config()[:lifecycle], %{
      role: "cache_lookup",
      operation_id: attrs["selecto.operation.id"],
      start_native: data.started,
      end_native: data.started
    })

    release(ref)
    :ok
  end

  def write_terminal(result), do: write_terminal(current(), result)
  defp write_terminal(nil, _), do: :ok

  defp write_terminal(ref, result) do
    data = snapshot(ref)

    if data do
      if data.record.role in ["write_execute", "operation"],
        do: write_result(ref, "execute", result)

      write_terminal(data[:parent_ref], result)
    end
  end

  def tool(ref, name, version, transport) do
    name = if name in (config()[:tools] || []), do: name, else: "_OTHER"
    put(ref, "mcp.method.name", "tools/call")
    put(ref, "gen_ai.operation.name", "execute_tool")
    put(ref, "gen_ai.tool.name", name)
    put(ref, "network.transport", enum(transport, ~w(pipe tcp quic), "pipe"))

    if is_binary(version) and Regex.match?(~r/\A\d{4}-\d{2}-\d{2}\z/, version),
      do: put(ref, "mcp.protocol.version", version)

    update(ref, fn d -> %{d | record: %{d.record | name: "tools/call " <> name}} end)
  end

  def rpc_error(nil, _), do: :ok

  def rpc_error(ref, code) when is_integer(code) and code in -999_999..-1000 do
    put(ref, "rpc.status_code", to_string(code))
    put(ref, "error.type", to_string(code))
    put(ref, "selecto.outcome", "error")
    update(ref, fn d -> %{d | record: %{d.record | status: "ERROR"}} end)
  end

  def http(ref, method, route, scheme) do
    method = enum(method, ~w(CONNECT DELETE GET HEAD OPTIONS PATCH POST PUT TRACE), "_OTHER")
    put(ref, "http.request.method", method)
    put(ref, "url.scheme", enum(scheme, ~w(http https), "http"))
    route = if route in (config()[:routes] || []), do: route
    if route, do: put(ref, "http.route", route)

    update(ref, fn d ->
      %{d | record: %{d.record | name: method <> if(route, do: " " <> route, else: "")}}
    end)
  end

  def http_status(nil, _), do: :ok

  def http_status(ref, status) when is_integer(status) and status in 100..599 do
    put(ref, "http.response.status_code", status)

    if status >= 500 do
      put(ref, "selecto.outcome", "error")
      put(ref, "error.type", to_string(status))
      update(ref, fn d -> %{d | record: %{d.record | status: "ERROR"}} end)
    end
  end

  def validated(nil, _), do: :ok

  def validated(ref, projection) do
    case Selecto.Telemetry.Projection.sanitize(
           projection,
           config()[:fields] || [],
           config()[:profiles] || []
         ) do
      nil -> :ok
      safe -> update(ref, &%{&1 | audit: safe})
    end
  end

  defp audit(ref, projection) do
    data = get(ref)
    attrs = data.attributes
    host = config()[:audit_metadata]
    host = if is_function(host, 0), do: host.(), else: host

    if is_map(host) and attrs["selecto.domain"] do
      record = Map.take(host, [:actor_ref, :audit_id, :occurred_at, :intent_hmac])

      record =
        Map.merge(record, %{
          schema: "selecto.read_audit.v1",
          domain: attrs["selecto.domain"],
          domain_fingerprint: attrs["selecto.domain.fingerprint"],
          surface: attrs["selecto.surface"],
          operation_id: attrs["selecto.operation.id"],
          trace_id: data.context.trace_id,
          outcome: attrs["selecto.outcome"],
          validated_intent: projection
        })

      record =
        Enum.reduce(
          [
            {"selecto.rows", :rows},
            {"selecto.bytes", :bytes},
            {"selecto.db_context.role", :db_context_role}
          ],
          record,
          fn {key, out}, acc ->
            if Map.has_key?(attrs, key), do: Map.put(acc, out, attrs[key]), else: acc
          end
        )

      safe(config()[:audit], record)
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Host opt-in keyed tenant alias; keys and canonical identity bytes never enter records."
  def tenant_alias(identity, key, key_id)
      when is_binary(identity) and is_binary(key) and byte_size(key) >= 16 do
    if is_binary(key_id) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,32}\z/, key_id) do
      "hmac-sha256:" <>
        key_id <> ":" <> Base.encode16(:crypto.mac(:hmac, :sha256, key, identity), case: :lower)
    end
  end

  defp metric(name, instrument, unit, value, attrs) do
    safe(config()[:observer], %{
      record_type: "metric",
      name: name,
      instrument: instrument,
      unit: unit,
      value: value,
      attributes: Map.take(attrs, @dimensions)
    })
  end

  defp get(ref), do: Process.get({__MODULE__, ref})

  defp put(ref, key, value),
    do: update(ref, fn data -> %{data | attributes: Map.put(data.attributes, key, value)} end)

  defp update(ref, fun), do: Process.put({__MODULE__, ref}, fun.(get(ref)))
  defp span_kind("execute"), do: "CLIENT"
  defp span_kind(role) when role in ["mcp_tool_call", "http_server"], do: "SERVER"
  defp span_kind(_), do: "INTERNAL"

  defp enum(value, allowed, fallback),
    do: if(to_string(value) in allowed, do: to_string(value), else: fallback)

  defp valid_hash?(value),
    do:
      is_binary(value) and
        Regex.match?(~r/\Ahmac-sha256:[A-Za-z0-9_-]{1,32}:[0-9a-f]{64}\z/, value)

  defp safe(fun, record) when is_function(fun, 1) do
    fun.(record)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe(_, _), do: :ok
end
