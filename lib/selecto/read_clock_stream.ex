defmodule Selecto.ReadClockStream do
  @moduledoc false

  # A producer owns the sample and cursor. Replies go only to the one-shot
  # alias for a currently waiting demand, never to the reducer's PID.
  #
  # `open` streams `query` itself here, so it samples only if it needs the clock.
  # open/3 serves responses built around the read and always samples.
  def new(query, opts, open) do
    context = Selecto.Telemetry.Context.capture()
    read = &Selecto.ReadClock.with_query_read(query, &1, &2)
    {:ok, resource(fn -> start(read, opts, open, context, self()) end, opts)}
  end

  # Transport preparation is eager. Retain bounded prefetched bytes and the
  # same live transaction for the first reduction; later reductions reopen.
  # An unused prepared stream retires on its ordinary demand timeout.
  def open(query, opts, open) do
    context = Selecto.Telemetry.Context.capture()
    read = &Selecto.ReadClock.with_read(query, &1, &2)
    state = start(read, opts, open, context, nil)

    watcher = watch_consumer(self(), state.pid)

    preparation =
      try do
        prefetch(state, Keyword.get(opts, :prepare_items, 1), opts, [])
      after
        # Detach before returning: a prepared stream may outlive its opener.
        monitor = Process.monitor(watcher)
        send(watcher, :stop)

        receive do
          {:DOWN, ^monitor, :process, ^watcher, _} -> :ok
        end
      end

    case preparation do
      {:ok, prepared} ->
        claimed = :atomics.new(1, [])

        stream =
          resource(
            fn ->
              if :atomics.compare_exchange(claimed, 1, 0, 1) == :ok do
                watch_consumer(self(), prepared.pid)
                prepared
              else
                start(read, opts, open, context, self())
              end
            end,
            opts
          )

        {:ok, stream, fn -> close(state, opts) end}

      {:error, error} ->
        close(state, opts)
        {:error, error}
    end
  end

  defp resource(start, opts) do
    Stream.resource(start, &next(&1, opts), &close(&1, opts))
  end

  defp start(read, opts, open, context, consumer) do
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(Selecto.TaskSupervisor, fn ->
        Selecto.Telemetry.Context.run(context, fn -> produce(ref, read, opts, open) end)
      end)

    if consumer, do: watch_consumer(consumer, pid)
    %{pid: pid, ref: ref, buffer: [], done: false}
  end

  defp prefetch(state, 0, _opts, items), do: {:ok, %{state | buffer: Enum.reverse(items)}}

  defp prefetch(state, count, opts, items) do
    case pull(state, opts) do
      {:item, item} -> prefetch(state, count - 1, opts, [item | items])
      :done -> {:ok, %{state | buffer: Enum.reverse(items), done: true}}
      {:error, error, _stack} -> {:error, error}
    end
  end

  defp next(%{buffer: [item | rest]} = state, _opts), do: {[item], %{state | buffer: rest}}
  defp next(%{done: true} = state, _opts), do: {:halt, state}

  defp next(state, opts) do
    case pull(state, opts) do
      {:item, item} -> {[item], state}
      :done -> {:halt, state}
      {:error, error, stack} -> :erlang.raise(:error, stream_error(error), stack)
    end
  end

  defp stream_error(error) when is_exception(error), do: error
  defp stream_error(error), do: Selecto.Error.from_reason(error)

  defp pull(state, opts) do
    reply = :erlang.alias([:reply])
    monitor = Process.monitor(state.pid)
    send(state.pid, {state.ref, :next, reply})

    try do
      receive do
        {^reply, response} ->
          response

        {:DOWN, ^monitor, :process, _pid, reason} ->
          {:error,
           Selecto.Error.connection_error("Read stream producer exited", %{
             reason: inspect(reason)
           }), []}
      after
        Keyword.get(opts, :receive_timeout, 60_000) ->
          {:error, Selecto.Error.timeout_error("Timed out waiting for read stream"), []}
      end
    after
      :erlang.unalias(reply)
      Process.demonitor(monitor, [:flush])
      # A reply may already have entered the mailbox between the receive
      # timeout and revocation. No further reply can arrive after unalias.
      receive do
        {^reply, _response} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp close(state, opts) do
    monitor = Process.monitor(state.pid)
    send(state.pid, {state.ref, :halt})

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    after
      Keyword.get(opts, :queue_timeout, 1_000) ->
        Process.exit(state.pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
        end
    end
  end

  defp produce(ref, read, opts, open) do
    try do
      demand(ref, opts)

      result =
        read.(
          opts
          |> Keyword.put(:read_clock_stream, true)
          |> Keyword.put_new(:timeout, Keyword.get(opts, :stream_timeout, 30_000)),
          fn scoped ->
            case open.(scoped) do
              {:ok, stream} ->
                Enum.each(stream, fn item ->
                  reply(ref, {:item, item})
                  demand(ref, opts)
                end)

                :ok

              {:error, error} ->
                # Preserve application preparation errors through rollback, so
                # the handler can retain its existing status/code mapping.
                throw({ref, :preparation_error, error})
            end
          end
        )

      case result do
        {:error, error} -> reply(ref, {:error, error, []})
        _ -> reply(ref, :done)
      end
    rescue
      error -> reply(ref, {:error, error, __STACKTRACE__})
    catch
      :throw, {^ref, :halt} -> :ok
      :throw, {^ref, :preparation_error, error} -> reply(ref, {:error, error, []})
    after
      Process.delete(ref)
    end
  end

  defp reply(ref, response) do
    if alias_ref = Process.get(ref), do: send(alias_ref, {alias_ref, response})
    :ok
  end

  defp demand(ref, opts) do
    receive do
      {^ref, :next, reply} -> Process.put(ref, reply)
      {^ref, :halt} -> throw({ref, :halt})
    after
      Keyword.get(opts, :stream_timeout, 30_000) -> throw({ref, :halt})
    end
  end

  # Watchers send no messages to a reducer, including after suspension. They
  # cancel its producer even while the driver is blocked.
  defp watch_consumer(consumer, worker) do
    spawn(fn ->
      owner_ref = Process.monitor(consumer)
      worker_ref = Process.monitor(worker)

      receive do
        {:DOWN, ^owner_ref, :process, _, _} -> Process.exit(worker, :kill)
        {:DOWN, ^worker_ref, :process, _, _} -> :ok
        :stop -> :ok
      end
    end)
  end
end
