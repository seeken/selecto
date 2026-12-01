defmodule Selecto.Telemetry.Native do
  @moduledoc false
  alias Selecto.Telemetry.Runtime, as: R

  def operation_context do
    if ref = R.current() do
      attrs = R.snapshot(ref).attributes

      kinds =
        ~w(execute execute_with_metadata count execute_one stream_open validate write_preview write_execute)a

      kind = Enum.find(kinds, :execute, &(to_string(&1) == attrs["selecto.operation.kind"]))

      %{
        schema_version: 1,
        operation_id: attrs["selecto.operation.id"],
        operation_kind: kind,
        adapter: :unknown
      }
    else
      %{}
    end
  end

  def run([:selecto_updato, :telemetry, :operation], _metadata, fun), do: fun.()

  # This canonical adapter hook encloses an owned PostgreSQL transaction. Its
  # success means COMMIT was acknowledged; savepoint release uses another path.
  def run([:selecto_db_postgresql, :telemetry, :transaction], _metadata, fun) do
    result = fun.()
    if match?({:ok, _}, result), do: R.write_terminal("committed")
    result
  end

  def run(event, metadata, fun) do
    role =
      case List.last(event) do
        :adapter -> "execute"
        stage -> to_string(stage)
      end

    if role in ~w(operation compile execute transform) do
      options =
        if role == "operation",
          do: %{operation_kind: metadata[:operation_kind], operation_id: metadata[:operation_id]},
          else: %{}

      run_native(role, Map.put(options, :native_clock, true), fn ref ->
        host = R.config()
        if host[:domain], do: R.domain(ref, host.domain, host[:fingerprint])
        if host[:shape], do: R.shape(ref, host.shape)

        if role == "execute" do
          system = database_system(metadata[:adapter])
          R.database(ref, host[:db_system] || system, "SELECT")
          R.query_text(ref, host[:query_text_proof])
        end

        if role == "operation" and metadata[:operation_kind] != :stream_open and
             host[:validated_intent],
           do: R.validated(ref, host.validated_intent)

        result = fun.()
        annotate(ref, result)

        if role == "operation" and metadata[:operation_kind] != :stream_open do
          rows = rows(result, metadata[:operation_kind])
          if rows != nil and host[:defer_delivery] != true, do: R.delivered(ref, rows)

          if host[:validated_intent] &&
               R.snapshot(ref).attributes["selecto.outcome"] != "rejected",
             do: R.validated(ref, host.validated_intent)
        end

        result
      end)
    else
      fun.()
    end
  end

  defp database_system(module) when is_atom(module) and not is_nil(module) do
    if function_exported?(module, :name, 0), do: to_string(module.name()), else: "other_sql"
  rescue
    _ -> "other_sql"
  catch
    _, _ -> "other_sql"
  end

  defp database_system(_), do: "other_sql"

  defp run_native("operation", options, fun) do
    ref = R.current()

    if ref && R.snapshot(ref).record.role == "operation",
      do: fun.(ref),
      else: R.run("operation", options, fun)
  end

  defp run_native(role, options, fun), do: R.run(role, options, fun)

  def annotate(ref, result) do
    metadata = Selecto.Telemetry.result_metadata(result)

    if metadata[:outcome] != :ok do
      rejected = metadata[:outcome] == :rejected

      R.fail(
        ref,
        to_string(metadata.outcome),
        to_string(metadata[:error_category] || :unknown),
        if(metadata[:outcome] == :timeout, do: "timeout"),
        if(rejected, do: refusal(result))
      )
    end
  end

  defp refusal({:error, %{details: %{code: code}}}), do: to_string(code)
  defp refusal(_), do: "invalid_intent"
  defp rows({:ok, n, _}, :count) when is_integer(n), do: 1
  defp rows({:ok, {rows, _, _}}, _) when is_list(rows), do: length(rows)
  defp rows({:ok, {rows, _, _}, _}, _) when is_list(rows), do: length(rows)
  defp rows({:ok, rows, _}, _) when is_list(rows), do: length(rows)
  defp rows(_, _), do: nil
end
