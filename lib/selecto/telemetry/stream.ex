defmodule Selecto.Telemetry.Stream do
  @moduledoc false
  alias Selecto.Telemetry.Context
  defstruct [:enumerable, :metadata, :context, unit: :row]

  # `unit` is what one element is: a row, or a `{rows, columns, aliases}`
  # batch (Selecto.stream_batches/2), whose rows are what is counted.
  def wrap(enumerable, unit \\ :row) when unit in [:row, :batch] do
    operation = Context.current_operation() || %{}

    %__MODULE__{
      enumerable: enumerable,
      metadata: Map.take(operation, [:operation_id, :operation_kind, :adapter]),
      context: Context.capture(),
      unit: unit
    }
  end
end

defimpl Enumerable, for: Selecto.Telemetry.Stream do
  alias Selecto.Telemetry.{Context, Runtime}

  def reduce(stream, accumulator, reducer) do
    Context.run(stream.context, fn ->
      ref = make_ref()
      started = System.monotonic_time()
      system_time = System.system_time()

      runtime =
        if Runtime.enabled?(),
          do:
            Runtime.start("stream", %{
              native_clock: true,
              started_native: started,
              started_system: system_time
            })

      state = %{
        ref: ref,
        started_at: started,
        count: 0,
        metadata: Map.put(stream.metadata, :telemetry_span_context, ref),
        runtime: runtime,
        snapshot: if(runtime, do: Runtime.snapshot(runtime)),
        context: stream.context
      }

      put_state(state)

      Selecto.Telemetry.emit_for(
        [:selecto, :telemetry, :stream, :start],
        %{system_time: system_time, monotonic_time: state.started_at},
        state.metadata
      )

      try do
        run(
          fn ->
            Enumerable.reduce(
              stream.enumerable,
              accumulator,
              wrapped_reducer(ref, reducer, stream.unit)
            )
          end,
          state
        )
      after
        Runtime.release(runtime)
      end
    end)
  end

  def member?(_, _), do: {:error, __MODULE__}
  def count(_), do: {:error, __MODULE__}
  def slice(_), do: {:error, __MODULE__}

  defp run(fun, state) do
    Context.run(state.context, fn ->
      with_runtime(state, fn ->
        try do
          case fun.() do
            {:done, accumulator} ->
              finish(state, :completed)
              {:done, accumulator}

            {:halted, accumulator} ->
              finish(state, :cancelled)
              {:halted, accumulator}

            {:suspended, accumulator, continuation} ->
              state = current_state(state)
              state = %{state | snapshot: if(state.runtime, do: Runtime.snapshot(state.runtime))}

              if state.runtime do
                Runtime.publish(state.runtime)
                Runtime.open_evidence(state.runtime)
              end

              delete_state(state.ref)

              {:suspended, accumulator,
               fn next ->
                 put_state(state)
                 run(fn -> continuation.(next) end, state)
               end}
          end
        rescue
          exception ->
            fail(state, :error, exception.__struct__)
            reraise exception, __STACKTRACE__
        catch
          kind, reason ->
            fail(state, kind, reason_type(reason))
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end)
    end)
  end

  defp with_runtime(%{runtime: nil}, fun), do: fun.()
  defp with_runtime(state, fun), do: Runtime.resume(state.runtime, state.snapshot, fun)

  defp wrapped_reducer(ref, reducer, unit) do
    fn item, accumulator ->
      rows = delivered_rows(item, unit)
      state = Process.get({__MODULE__, ref})
      put_state(%{state | count: state.count + rows})
      if state.runtime, do: Runtime.delivered(state.runtime, rows)
      reducer.(item, accumulator)
    end
  end

  defp delivered_rows({rows, _columns, _aliases}, :batch) when is_list(rows), do: length(rows)
  defp delivered_rows(_item, _unit), do: 1

  defp finish(state, result) do
    state = current_state(state)
    delete_state(state.ref)
    ended = System.monotonic_time()

    if state.runtime do
      Runtime.native_end([:selecto, :telemetry, :stream], ended)
      Runtime.stream_result(state.runtime, to_string(result))

      if Runtime.config()[:validated_intent],
        do: Runtime.validated(state.runtime, Runtime.config().validated_intent)

      Runtime.finish(state.runtime)
    end

    Selecto.Telemetry.emit_for(
      [:selecto, :telemetry, :stream, :stop],
      %{duration: ended - state.started_at, row_count: state.count},
      Map.merge(state.metadata, %{
        outcome: if(result == :completed, do: :ok, else: :cancelled),
        stream_result: result
      })
    )
  end

  defp fail(state, kind, reason) do
    state = current_state(state)
    delete_state(state.ref)
    ended = System.monotonic_time()

    if state.runtime do
      Runtime.native_end([:selecto, :telemetry, :stream], ended)
      Runtime.fail(state.runtime, "error", "internal")

      if Runtime.config()[:validated_intent],
        do: Runtime.validated(state.runtime, Runtime.config().validated_intent)

      Runtime.finish(state.runtime, :exception)
    end

    Selecto.Telemetry.emit_for(
      [:selecto, :telemetry, :stream, :exception],
      %{duration: ended - state.started_at, row_count: state.count},
      Map.merge(state.metadata, %{
        outcome: :error,
        error_category: :internal,
        stream_result: normalize_kind(kind),
        status: reason
      })
    )
  end

  defp current_state(state), do: Process.get({__MODULE__, state.ref}, state)
  defp put_state(state), do: Process.put({__MODULE__, state.ref}, state)
  defp delete_state(ref), do: Process.delete({__MODULE__, ref})
  defp normalize_kind(kind) when kind in [:error, :exit, :throw], do: kind
  defp normalize_kind(_), do: :error
  defp reason_type(%{__struct__: module}), do: module
  defp reason_type(reason) when is_atom(reason), do: reason
  defp reason_type(_), do: :unknown
end
