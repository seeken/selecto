defmodule Selecto.TaskSupervisor do
  @moduledoc false

  @name __MODULE__

  @spec ensure_started() :: {:ok, pid()} | {:error, term()}
  def ensure_started do
    case Process.whereis(@name) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        {:error, :not_started}
    end
  end

  @spec async((-> term())) :: Task.t()
  def async(fun) when is_function(fun, 0) do
    context = Selecto.Telemetry.Context.capture()
    owner = self()

    case ensure_started() do
      {:ok, _pid} ->
        Task.Supervisor.async_nolink(@name, fn ->
          monitor_owner(owner, self())
          Selecto.Telemetry.Context.run(context, fun)
        end)

      {:error, reason} ->
        raise RuntimeError, "Selecto task supervisor is unavailable: #{inspect(reason)}"
    end
  end

  # A database worker can be blocked inside its driver and unable to receive
  # its owner's DOWN. This small watcher retires that worker on owner death;
  # DBConnection then discards its checked-out session before another checkout.
  # Monitoring the worker also makes the watcher end on every task outcome.
  defp monitor_owner(owner, worker) do
    ready = make_ref()

    watcher =
      spawn(fn ->
        owner_ref = Process.monitor(owner)
        worker_ref = Process.monitor(worker)
        send(worker, {ready, :owner_monitored})

        receive do
          {:DOWN, ^owner_ref, :process, ^owner, _reason} -> Process.exit(worker, :kill)
          {:DOWN, ^worker_ref, :process, ^worker, _reason} -> :ok
        end
      end)

    receive do
      {^ready, :owner_monitored} -> watcher
    end
  end

  @spec start_child((-> term())) :: {:ok, pid()} | {:error, term()}
  def start_child(fun) when is_function(fun, 0) do
    context = Selecto.Telemetry.Context.capture()

    case ensure_started() do
      {:ok, _pid} ->
        Task.Supervisor.start_child(@name, fn ->
          Selecto.Telemetry.Context.run(context, fun)
        end)

      {:error, _reason} = error ->
        error
    end
  end
end
