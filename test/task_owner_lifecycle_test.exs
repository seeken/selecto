defmodule Selecto.TaskOwnerLifecycleTest do
  use ExUnit.Case, async: true

  test "an owner killed during blocked work retires its unlinked worker" do
    parent = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        task =
          Selecto.TaskSupervisor.async(fn ->
            send(parent, {:worker_started, self()})
            Process.sleep(:infinity)
          end)

        send(parent, {:owned_worker, self(), task.pid})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

    assert_receive {:owned_worker, ^owner, worker}, 5_000
    assert_receive {:worker_started, ^worker}, 5_000
    worker_ref = Process.monitor(worker)
    watcher = watcher_for(worker, owner)
    assert is_pid(watcher)
    watcher_ref = Process.monitor(watcher)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 5_000
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 5_000
    assert_receive {:DOWN, ^watcher_ref, :process, ^watcher, :normal}, 5_000
  end

  test "the watcher retires when work completes and does not affect its owner" do
    parent = self()

    task =
      Selecto.TaskSupervisor.async(fn ->
        send(parent, {:worker_started, self()})

        receive do
          :finish -> :done
        end
      end)

    on_exit(fn -> if Process.alive?(task.pid), do: Process.exit(task.pid, :kill) end)

    assert_receive {:worker_started, worker}, 5_000
    assert worker == task.pid
    watcher = watcher_for(worker, parent)
    assert is_pid(watcher)
    watcher_ref = Process.monitor(watcher)
    send(worker, :finish)
    assert Task.await(task, 5_000) == :done
    assert_receive {:DOWN, ^watcher_ref, :process, ^watcher, :normal}, 5_000
    assert Process.alive?(parent)
  end

  defp watcher_for(worker, owner) do
    {:monitored_by, monitors} = Process.info(worker, :monitored_by)

    Enum.find(monitors, fn pid ->
      pid != self() and
        case Process.info(pid, :monitors) do
          {:monitors, targets} ->
            Enum.sort(targets) == Enum.sort([{:process, owner}, {:process, worker}])

          _ ->
            false
        end
    end)
  end
end
