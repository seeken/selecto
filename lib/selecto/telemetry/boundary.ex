defmodule Selecto.Telemetry.Boundary do
  @moduledoc """
  HTTP and MCP lifecycle helpers for hosts. Route and tool arguments must come
  from the host's finite registry. Context extraction never receives tool inputs.
  Existing HTTP spans can be reused by calling the boundary in their active scope.
  """
  alias Selecto.Telemetry.{Runtime, TraceContext}

  def http(headers, method, route, scheme, surface, fun) do
    options = host_options(surface)
    options = Map.update(options, :routes, List.wrap(route), &Enum.uniq(&1 ++ List.wrap(route)))

    Runtime.scope(options, fn ->
      existing = Runtime.current()

      if existing && Runtime.snapshot(existing).record.role == "http_server" do
        finish_http(existing, fun)
      else
        Runtime.run(
          "http_server",
          %{parent: TraceContext.extract(headers), method: method, route: route, scheme: scheme},
          fn ref -> finish_http(ref, fun) end
        )
      end
    end)
  end

  defp finish_http(ref, fun) do
    response = fun.()

    status =
      case response do
        %{status: status} when is_integer(status) -> status
        _ -> 200
      end

    Runtime.http_status(ref, status)
    response
  end

  def mcp(meta, name, registered_tools, version, transport, fun) do
    options = host_options("mcp") |> Map.put(:tools, registered_tools)

    Runtime.scope(options, fn ->
      ambient = TraceContext.current()
      remote = TraceContext.extract(meta)

      links =
        if remote && ambient && TraceContext.ids(remote) != TraceContext.ids(ambient),
          do: [ambient],
          else: []

      Runtime.run(
        "mcp_tool_call",
        %{
          parent: remote || ambient,
          links: links,
          tool: name,
          protocol_version: version,
          transport: transport
        },
        fn ref ->
          result = fun.(TraceContext.current().trace_id)

          case result do
            {:reply, %{"error" => %{"code" => code}}} ->
              Runtime.rpc_error(ref, code)

            {:reply, %{"result" => %{"isError" => true}}} ->
              if Runtime.snapshot(ref).attributes["selecto.outcome"] != "rejected",
                do: Runtime.fail(ref, "error", "unknown", "tool_error")

            _ ->
              :ok
          end

          result
        end
      )
    end)
  end

  def operation(kind, fun) do
    Runtime.run("operation", %{operation_kind: kind}, fn ref ->
      response = fun.()
      encoded_delivery(ref, response)
      code = response_error(response)

      if Runtime.snapshot(ref).attributes["selecto.outcome"] not in ~w(rejected timeout error) do
        case to_string(code || "") do
          "query_timeout" -> Runtime.fail(ref, "timeout", "connection", "timeout")
          "query_failed" -> Runtime.fail(ref, "error", "query")
          "database_unavailable" -> Runtime.fail(ref, "error", "connection")
          "" -> :ok
          _ -> Runtime.fail(ref, "rejected", "validation", "validation", refusal_code(code))
        end
      end

      data = Runtime.snapshot(ref)
      parent = data[:parent_ref]

      if parent && Runtime.snapshot(parent).record.role == "mcp_tool_call" &&
           data.attributes["selecto.refusal.code"] do
        Runtime.fail(
          parent,
          "rejected",
          "validation",
          "tool_error",
          data.attributes["selecto.refusal.code"]
        )
      end

      response
    end)
  end

  defp encoded_delivery(ref, %{status: status, body: body})
       when status in 200..299 and is_binary(body) do
    # CanonicalHost has already encoded these exact public bytes.
    with {:ok, %{"ok" => true, "data" => %{"rows" => rows}}} when is_list(rows) <-
           Jason.decode(body),
         kind when kind in ~w(execute execute_with_metadata execute_one count) <-
           Runtime.snapshot(ref).attributes["selecto.operation.kind"] do
      existing_rows = Runtime.snapshot(ref).attributes["selecto.rows"]
      Runtime.delivered(ref, if(existing_rows == nil, do: length(rows)), byte_size(body))
    else
      _ -> :ok
    end
  end

  defp encoded_delivery(_, _), do: :ok

  defp response_error(%{body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => code}}} -> code
      _ -> nil
    end
  end

  defp response_error({:reply, %{"result" => %{"isError" => true} = result}}),
    do: get_in(result, ["structuredContent", "error", "code"]) || "other"

  defp response_error({:error, %{code: code}}), do: code
  defp response_error({:error, %{type: type}}), do: type
  defp response_error(%{body: %{"error" => %{"code" => code}}}), do: code
  defp response_error(_), do: nil

  defp refusal_code(code) do
    case to_string(code) do
      value
      when value in ~w(invalid_intent invalid_field unauthorized fingerprint_mismatch budget_exhausted rate_limited write_conflict write_not_allowed) ->
        value

      "invalid_query" ->
        "invalid_intent"

      "domain_fingerprint_mismatch" ->
        "fingerprint_mismatch"

      "response_too_large" ->
        "budget_exhausted"

      _ ->
        "other"
    end
  end

  def refused(code) do
    ref = Runtime.current()

    if ref && Runtime.snapshot(ref).record.role == "operation" do
      Runtime.fail(ref, "rejected", "validation", "validation", code)
    else
      Runtime.run("operation", %{operation_kind: "validate"}, fn operation ->
        Runtime.fail(operation, "rejected", "validation", "validation", code)
      end)
    end
  end

  defp host_options(surface) do
    Application.get_env(:selecto, :telemetry, %{})
    |> Map.merge(Runtime.config())
    |> Map.put(:surface, surface)
  end
end
