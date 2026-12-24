defmodule Selecto.Telemetry do
  @moduledoc """
  Vendor-neutral, privacy-safe telemetry for Selecto's Elixir runtime.

  Canonical events use the `[:selecto, :telemetry, ...]` namespace and schema
  version 1. SQL, parameters, result data, connection configuration, and raw
  error values are deliberately excluded.
  """

  alias Selecto.Telemetry.Context

  @schema_version 1
  @spec operation(atom(), Selecto.t(), (-> result)) :: result when result: term()
  def operation(kind, selecto, fun) when is_atom(kind) and is_function(fun, 0) do
    runtime_enabled? = Selecto.Telemetry.Runtime.enabled?()

    if runtime_enabled? or has_prefix_handlers?([:selecto, :telemetry]) do
      context = %{
        operation_id: {__MODULE__, correlated_operation_id()},
        operation_kind: kind,
        adapter: adapter_name(selecto),
        schema_version: @schema_version
      }

      if runtime_enabled? do
        options = Selecto.Telemetry.Runtime.config()

        options =
          options
          |> Map.put_new(:shape, Selecto.Telemetry.QueryShape.of(selecto))
          |> Map.put(:native_query, selecto)

        Selecto.Telemetry.Runtime.scope(options, fn -> span([:operation], context, fun) end)
      else
        if has_span_handlers?([:selecto, :telemetry, :operation]) do
          span([:operation], context, fun)
        else
          Context.with_operation(context, fun)
        end
      end
    else
      fun.()
    end
  end

  @doc false
  def adapter_query(selecto, sql, fun) do
    if Selecto.Telemetry.Runtime.enabled?() do
      options = Selecto.Telemetry.Runtime.config()

      proof =
        if options[:capture_query_text],
          do:
            Selecto.Telemetry.QueryText.native(
              selecto,
              sql,
              options[:fields] || [],
              options[:tables] || []
            )

      Selecto.Telemetry.Runtime.scope(Map.put(options, :query_text_proof, proof), fun)
    else
      fun.()
    end
  end

  @doc false
  def write_dispatch(fun) do
    if Selecto.Telemetry.Runtime.enabled?() do
      Selecto.Telemetry.Runtime.run("execute", %{db_operation: "OTHER"}, fn ref ->
        result = fun.()
        Selecto.Telemetry.Native.annotate(ref, result)
        result
      end)
    else
      fun.()
    end
  end

  @spec span([atom()], map(), (-> result)) :: result when result: term()
  def span(suffix, metadata, fun)
      when is_list(suffix) and is_map(metadata) and is_function(fun, 0) do
    span_for(telemetry_event(suffix), metadata, fun)
  end

  @doc false
  # span/3 that emits nothing until `fun` has returned or raised, then reports it
  # with the time it began. A throw from `fun` abandons the span unreported.
  def deferred_span(suffix, metadata, fun)
      when is_list(suffix) and is_map(metadata) and is_function(fun, 0) do
    event = telemetry_event(suffix)

    if Selecto.Telemetry.Runtime.enabled?() or has_span_handlers?(event) do
      started = {System.monotonic_time(), System.system_time()}

      finish =
        try do
          result = fun.()
          fn -> result end
        rescue
          exception ->
            stacktrace = __STACKTRACE__
            fn -> reraise exception, stacktrace end
        end

      do_span(event, metadata, finish, started)
    else
      fun.()
    end
  end

  @doc "Emits a safe span in another Selecto Elixir package namespace."
  def span_for(event, metadata, fun)
      when is_list(event) and is_map(metadata) and is_function(fun, 0),
      do: do_span(event, metadata, fun, nil)

  defp do_span(event, metadata, fun, started) do
    if Selecto.Telemetry.Runtime.enabled?() do
      Selecto.Telemetry.Native.run(
        event,
        Map.merge(Context.current_operation() || %{}, sanitize_metadata(metadata)),
        fn -> native_span(event, metadata, fun, started, true) end
      )
    else
      if has_span_handlers?(event) do
        native_span(event, metadata, fun, started, false)
      else
        fun.()
      end
    end
  end

  @doc false
  def has_prefix_handlers?(prefix) when is_list(prefix) do
    case :persistent_term.get(:telemetry, nil) do
      {:telemetry_ets, _fun, tid} ->
        try do
          :ets.info(tid, :size) != 0 and :telemetry.list_handlers(prefix) != []
        catch
          :error, :badarg -> false
        end

      {:telemetry_pt, _fun, map} when is_map(map) ->
        map_size(map) != 0 and :telemetry.list_handlers(prefix) != []

      _ ->
        :telemetry.list_handlers(prefix) != []
    end
  end

  @doc false
  def has_exact_handlers?(events) when is_list(events) do
    case :persistent_term.get(:telemetry, nil) do
      {:telemetry_ets, _fun, tid} ->
        try do
          :ets.info(tid, :size) != 0 and any_ets_member?(tid, events)
        catch
          :error, :badarg -> false
        end

      {:telemetry_pt, _fun, map} when is_map(map) ->
        map_size(map) != 0 and any_map_key?(map, events)

      _ ->
        Enum.any?(events, fn ev -> :telemetry.list_handlers(ev) != [] end)
    end
  end

  @doc false
  def has_span_handlers?([:selecto, :telemetry, :operation]),
    do:
      has_exact_handlers?([
        [:selecto, :telemetry, :operation, :start],
        [:selecto, :telemetry, :operation, :stop],
        [:selecto, :telemetry, :operation, :exception]
      ])

  def has_span_handlers?([:selecto, :telemetry, :compile]),
    do:
      has_exact_handlers?([
        [:selecto, :telemetry, :compile, :start],
        [:selecto, :telemetry, :compile, :stop],
        [:selecto, :telemetry, :compile, :exception]
      ])

  def has_span_handlers?([:selecto, :telemetry, :adapter]),
    do:
      has_exact_handlers?([
        [:selecto, :telemetry, :adapter, :start],
        [:selecto, :telemetry, :adapter, :stop],
        [:selecto, :telemetry, :adapter, :exception]
      ])

  def has_span_handlers?([:selecto, :telemetry, :transform]),
    do:
      has_exact_handlers?([
        [:selecto, :telemetry, :transform, :start],
        [:selecto, :telemetry, :transform, :stop],
        [:selecto, :telemetry, :transform, :exception]
      ])

  def has_span_handlers?(event) when is_list(event) do
    case :persistent_term.get(:telemetry, nil) do
      {:telemetry_ets, _fun, tid} ->
        try do
          :ets.info(tid, :size) != 0 and
            (:ets.member(tid, event ++ [:start]) or
               :ets.member(tid, event ++ [:stop]) or
               :ets.member(tid, event ++ [:exception]))
        catch
          :error, :badarg -> false
        end

      {:telemetry_pt, _fun, map} when is_map(map) ->
        map_size(map) != 0 and
          (is_map_key(map, event ++ [:start]) or
             is_map_key(map, event ++ [:stop]) or
             is_map_key(map, event ++ [:exception]))

      _ ->
        :telemetry.list_handlers(event) != []
    end
  end

  defp telemetry_event([:operation]), do: [:selecto, :telemetry, :operation]
  defp telemetry_event([:compile]), do: [:selecto, :telemetry, :compile]
  defp telemetry_event([:adapter]), do: [:selecto, :telemetry, :adapter]
  defp telemetry_event([:transform]), do: [:selecto, :telemetry, :transform]
  defp telemetry_event(suffix), do: [:selecto, :telemetry] ++ suffix

  defp any_ets_member?(_tid, []), do: false
  defp any_ets_member?(tid, [ev | rest]), do: :ets.member(tid, ev) or any_ets_member?(tid, rest)

  defp any_map_key?(_map, []), do: false
  defp any_map_key?(map, [ev | rest]), do: is_map_key(map, ev) or any_map_key?(map, rest)

  defp native_span(event, metadata, fun, started, runtime_enabled?) do
    inherited = Context.current_operation() || Selecto.Telemetry.Native.operation_context()

    metadata =
      if map_size(metadata) == 0 do
        Map.put_new(inherited, :schema_version, 1)
      else
        inherited |> Map.merge(sanitize_metadata(metadata)) |> Map.put_new(:schema_version, 1)
      end

    {started_at, system_time} = started || {System.monotonic_time(), System.system_time()}

    if runtime_enabled?,
      do: Selecto.Telemetry.Runtime.native_clock(event, started_at, system_time)

    span_context = make_ref()
    metadata = Map.put(metadata, :telemetry_span_context, span_context)

    :telemetry.execute(
      event ++ [:start],
      %{system_time: system_time, monotonic_time: started_at},
      metadata
    )

    Context.with_operation(metadata, fn ->
      try do
        result = fun.()
        stop = Map.merge(metadata, result_metadata(result))
        ended_at = System.monotonic_time()

        if runtime_enabled?,
          do: Selecto.Telemetry.Runtime.native_end(event, ended_at)

        :telemetry.execute(
          event ++ [:stop],
          %{
            duration: ended_at - started_at,
            monotonic_time: ended_at
          },
          stop
        )

        result
      rescue
        exception ->
          emit_exception(
            event,
            started_at,
            metadata,
            :error,
            exception.__struct__,
            runtime_enabled?
          )

          reraise exception, __STACKTRACE__
      catch
        kind, reason ->
          emit_exception(event, started_at, metadata, kind, reason_type(reason), runtime_enabled?)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  def emit(suffix, measurements, metadata \\ %{}) do
    emit_for([:selecto, :telemetry] ++ suffix, measurements, metadata)
  end

  @doc "Emits a safe single event in another Selecto Elixir package namespace."
  def emit_for(event, measurements, metadata \\ %{}) do
    if event == [:selecto, :telemetry, :cache, :lookup] and
         Selecto.Telemetry.Runtime.enabled?() and metadata[:cache_result] in [:hit, :miss] do
      Selecto.Telemetry.Runtime.cache(to_string(metadata.cache_result))
    end

    inherited = Context.current_operation() || Selecto.Telemetry.Native.operation_context()

    :telemetry.execute(
      event,
      sanitize_measurements(measurements),
      inherited |> Map.merge(sanitize_metadata(metadata)) |> Map.put_new(:schema_version, 1)
    )
  end

  def result_metadata({:ok, {rows, _columns, _aliases}}) when is_list(rows),
    do: %{outcome: :ok, row_count: length(rows)}

  def result_metadata({:ok, count, _metadata}) when is_integer(count) and count >= 0,
    do: %{outcome: :ok, row_count: count}

  def result_metadata({:ok, _result, _metadata}), do: %{outcome: :ok}
  def result_metadata({:ok, _result}), do: %{outcome: :ok}
  def result_metadata(:ok), do: %{outcome: :ok}

  def result_metadata({:error, %Selecto.Error{type: type}}) do
    %{outcome: outcome(type), error_category: error_category(type)}
  end

  def result_metadata({:error, %{__struct__: _module, type: type}}) when is_atom(type) do
    %{outcome: outcome(type), error_category: error_category(type)}
  end

  def result_metadata({:error, _reason}), do: %{outcome: :error, error_category: :unknown}
  def result_metadata(_result), do: %{outcome: :ok}

  defp emit_exception(event, started_at, metadata, kind, reason_type, runtime_enabled?) do
    ended_at = System.monotonic_time()

    if runtime_enabled?,
      do: Selecto.Telemetry.Runtime.native_end(event, ended_at)

    :telemetry.execute(
      event ++ [:exception],
      %{duration: ended_at - started_at, monotonic_time: ended_at},
      Map.merge(metadata, %{
        outcome: :error,
        error_category: :internal,
        kind: normalize_kind(kind),
        reason_type: safe_reason_type(reason_type)
      })
    )
  end

  defp safe_reason_type(type)
       when type in [
              RuntimeError,
              ArgumentError,
              FunctionClauseError,
              MatchError,
              KeyError,
              ArithmeticError
            ],
       do: type

  defp safe_reason_type(_), do: :unknown

  defp outcome(type) when type in [:validation_error, :no_results, :multiple_results],
    do: :rejected

  defp outcome(:timeout_error), do: :timeout
  defp outcome(_type), do: :error

  defp error_category(type) when type in [:validation_error, :no_results, :multiple_results],
    do: :validation

  defp error_category(:connection_error), do: :connection
  defp error_category(:timeout_error), do: :connection
  defp error_category(:transaction_outcome_unknown), do: :connection
  defp error_category(:query_error), do: :query
  defp error_category(:transformation_error), do: :transformation
  defp error_category(:configuration_error), do: :configuration
  defp error_category(_type), do: :unknown

  defp adapter_name(%{adapter: adapter}) when is_atom(adapter) do
    if function_exported?(adapter, :name, 0), do: normalize_atom(adapter.name()), else: :unknown
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp adapter_name(_), do: :unknown

  @metadata_vocabularies %{
    outcome: [:ok, :rejected, :timeout, :error, :cancelled],
    error_category: [
      :validation,
      :connection,
      :query,
      :transformation,
      :configuration,
      :unknown,
      :internal
    ],
    operation_kind: [
      :execute,
      :execute_with_metadata,
      :count,
      :execute_one,
      :stream_open,
      :validate,
      :projection_sum,
      :write_preview,
      :write_execute,
      :dry_run
    ],
    cache_result: [:hit, :miss],
    stream_result: [:completed, :cancelled, :error, :exit, :throw],
    result: [:committed, :rolled_back, :replayed, :previewed, :rejected, :error],
    status: [:ok, :error, :unknown],
    authoritative: [true, false]
  }

  defp sanitize_metadata(metadata) when map_size(metadata) == 0, do: %{}

  defp sanitize_metadata(metadata) do
    Enum.reduce(metadata, %{}, fn {key, value}, acc ->
      cond do
        Map.has_key?(@metadata_vocabularies, key) and value in @metadata_vocabularies[key] ->
          Map.put(acc, key, value)

        key == :status and
            value in [
              RuntimeError,
              ArgumentError,
              FunctionClauseError,
              MatchError,
              KeyError,
              ArithmeticError
            ] ->
          Map.put(acc, key, value)

        key == :telemetry_span_context and is_reference(value) ->
          Map.put(acc, key, value)

        key == :schema_version and value == 1 ->
          Map.put(acc, key, value)

        key == :attempt and is_integer(value) and value > 0 ->
          Map.put(acc, key, value)

        key == :operation_id and match?({__MODULE__, id} when is_binary(id), value) ->
          {__MODULE__, id} = value
          Map.put(acc, key, id)

        key == :adapter and is_atom(value) ->
          Map.put(acc, key, value)

        true ->
          acc
      end
    end)
  end

  defp sanitize_measurements(measurements) when is_map(measurements) do
    Enum.reduce(measurements, %{}, fn
      {key, value}, acc
      when key in [:duration, :system_time, :monotonic_time, :count, :row_count, :byte_count] and
             (is_integer(value) or is_float(value)) ->
        Map.put(acc, key, value)

      _entry, acc ->
        acc
    end)
  end

  defp sanitize_measurements(_measurements), do: %{}

  defp normalize_atom(value) when is_atom(value), do: value
  defp normalize_atom(_value), do: :unknown
  defp normalize_kind(kind) when kind in [:error, :exit, :throw], do: kind
  defp normalize_kind(_kind), do: :error
  defp reason_type(%{__struct__: module}) when is_atom(module), do: module
  defp reason_type(reason) when is_atom(reason), do: reason
  defp reason_type(_reason), do: :unknown

  defp correlated_operation_id do
    case Selecto.Telemetry.Runtime.current() do
      nil ->
        operation_id()

      ref ->
        data = Selecto.Telemetry.Runtime.snapshot(ref)

        if data.record.role == "operation",
          do: data.attributes["selecto.operation.id"],
          else: operation_id()
    end
  end

  defp operation_id, do: :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
end
