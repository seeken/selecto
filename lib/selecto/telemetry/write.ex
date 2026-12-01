defmodule Selecto.Telemetry.Write do
  @moduledoc "Explicit write preview/execute lifecycle; only observed terminal results are counted."
  alias Selecto.Telemetry.{Runtime, Native}

  def operation(phase, _engine, fun) when phase in [:preview, :execute] do
    if Runtime.enabled?() do
      current = Runtime.current()
      role = "write_" <> to_string(phase)

      cond do
        current && Runtime.snapshot(current).record.role == role -> fun.()
        current && Runtime.snapshot(current).record.role == "operation" -> run(role, current, fun)
        true -> Runtime.run("operation", %{operation_kind: role}, fn op -> run(role, op, fun) end)
      end
    else
      fun.()
    end
  end

  defp run(role, op, fun) do
    phase = String.replace_prefix(role, "write_", "")

    Runtime.run(role, %{}, fn ref ->
      try do
        result = fun.()
        Native.annotate(ref, result)
        Native.annotate(op, result)

        if terminal_result = Runtime.snapshot(ref).attributes["selecto.write.result"] do
          if terminal_result == "rolled_back" do
            Runtime.fail(ref, "error", "query")
            Runtime.fail(op, "error", "query")
          end
        end

        terminal =
          Runtime.snapshot(ref).attributes["selecto.write.result"] || terminal(phase, result)

        if terminal do
          Runtime.write_result(ref, phase, terminal)
          Runtime.write_result(op, phase, terminal)
        end

        result
      rescue
        error ->
          Runtime.write_result(ref, phase, "error")
          Runtime.write_result(op, phase, "error")
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          Runtime.write_result(ref, phase, "error")
          Runtime.write_result(op, phase, "error")
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  defp terminal("preview", {:ok, _}), do: "previewed"
  defp terminal(_, {:error, _}), do: "error"
  defp terminal(_, _), do: nil
end
