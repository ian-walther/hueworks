defmodule Hueworks.Control.ExecutorDispatchTest do
  @moduledoc """
  Dispatches run outside the executor process, one in flight per bridge, and accepting a
  command never waits on a bridge (BH-EXE-2). The dispatch stub reports each dispatch to
  the test and blocks until the test releases it with the result to return.
  """

  use Hueworks.DataCase, async: false

  import ExUnit.CaptureLog

  alias Hueworks.Control.{DesiredState, Executor, State}
  alias Hueworks.Schemas.{Area, Light}

  setup do
    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    Application.put_env(:hueworks, :control_executor_enabled, true)

    on_exit(fn -> restore_app_env(:hueworks, :control_executor_enabled, original_enabled) end)

    :ok
  end

  test "a second bridge's command is dispatched while the first bridge's dispatch is blocked" do
    server = start_executor()

    assert :ok = Executor.enqueue([light(1, 101)], server: server, mode: :append)
    assert_receive {:dispatching, slow, %{id: 1}}, 1_000

    assert :ok = Executor.enqueue([light(2, 102)], server: server, mode: :append)
    assert_receive {:dispatching, fast, %{id: 2}}, 1_000

    assert Process.alive?(slow)
    release(fast, :ok)
    release(slow, :ok)
  end

  test "a bridge's next command waits for its request in flight, past the pacing interval" do
    server = start_executor()

    assert :ok =
             Executor.enqueue([light(1, 101), light(2, 101)], server: server, mode: :append)

    assert_receive {:dispatching, first, %{id: 1}}, 1_000

    # The bridge's pacing interval is 100 ms.
    refute_receive {:dispatching, _pid, %{id: 2}}, 350

    release(first, :ok)
    assert_receive {:dispatching, second, %{id: 2}}, 1_000
    release(second, :ok)
  end

  test "a command accepted during a flight is still queued after the flight succeeds" do
    server = start_executor()

    assert :ok = Executor.enqueue([light(1, 101)], server: server, mode: :append)
    assert_receive {:dispatching, first, %{id: 1}}, 1_000

    assert :ok = Executor.enqueue([light(2, 101)], server: server, mode: :append)
    release(first, :ok)

    assert_receive {:dispatching, second, %{id: 2}}, 1_000
    release(second, :ok)
    refute_receive {:dispatching, _pid, _action}, 300
  end

  test "a command accepted during a flight is still queued after the flight fails" do
    server = start_executor(backoff_ms: 20)

    assert :ok = Executor.enqueue([light(1, 101)], server: server, mode: :append)
    assert_receive {:dispatching, first, %{id: 1, attempts: 0}}, 1_000

    assert :ok = Executor.enqueue([light(2, 101)], server: server, mode: :append)
    release(first, {:error, :busy})

    assert_receive {:dispatching, second, %{id: 2}}, 1_000
    release(second, :ok)

    # The failed one is retried behind it.
    assert_receive {:dispatching, retry, %{id: 1, attempts: 1}}, 1_000
    release(retry, :ok)
  end

  test "a failed dispatch is not requeued over a newer action for its target" do
    server = start_executor(backoff_ms: 20)

    assert :ok = Executor.enqueue([light(1, 101, brightness: 10)], server: server)
    assert_receive {:dispatching, first, %{id: 1, desired: %{brightness: 10}}}, 1_000

    assert :ok = Executor.enqueue([light(1, 101, brightness: 20)], server: server)
    release(first, {:error, :busy})

    assert_receive {:dispatching, newer, %{id: 1, attempts: 0, desired: %{brightness: 20}}},
                   1_000

    release(newer, :ok)
    refute_receive {:dispatching, _pid, _action}, 300
    assert %{queues: %{101 => 0}} = Executor.stats(server)
  end

  @tag capture_log: true
  test "a dispatch that raises is retried and the executor keeps running" do
    {name, pid} = start_failing_once_executor(fn -> raise "dispatch blew up" end)

    assert :ok = Executor.enqueue([light(1, 101)], server: name)
    assert_receive {:dispatched, %{id: 1, attempts: 1}}, 1_000
    assert Process.whereis(name) == pid
  end

  @tag capture_log: true
  test "a dispatch that exits is retried and the executor keeps running" do
    {name, pid} = start_failing_once_executor(fn -> exit(:dispatch_gone) end)

    assert :ok = Executor.enqueue([light(1, 101)], server: name)
    assert_receive {:dispatched, %{id: 1, attempts: 1}}, 1_000
    assert Process.whereis(name) == pid
  end

  test "a dispatch that outlives the dispatch timeout is killed and retried" do
    test_pid = self()
    name = :"executor_dispatch_timeout_#{System.unique_integer([:positive])}"

    dispatch_fun = fn action ->
      if action.attempts == 0 do
        send(test_pid, {:hung, self()})

        receive do
          :never_sent -> :ok
        end
      else
        send(test_pid, {:dispatched, action})
        :ok
      end
    end

    pid =
      start_supervised!(
        {Executor,
         name: name,
         dispatch_fun: dispatch_fun,
         bridge_rate_fun: fn _ -> 10 end,
         backoff_ms: 10,
         dispatch_timeout_ms: 100}
      )

    log =
      capture_log(fn ->
        assert :ok = Executor.enqueue([light(1, 101)], server: name)
        assert_receive {:hung, task}, 1_000
        ref = Process.monitor(task)

        assert_receive {:DOWN, ^ref, :process, ^task, :killed}, 1_000
        assert_receive {:dispatched, %{id: 1, attempts: 1}}, 1_000
      end)

    assert log =~ "executor_dispatch_timeout"
    assert Process.whereis(name) == pid
  end

  test "enqueue to a name with no process returns an error instead of exiting" do
    log =
      capture_log(fn ->
        assert {:error, :executor_unavailable} =
                 Executor.enqueue([light(1, 101)], server: :no_such_executor_running)
      end)

    assert log =~ "executor_enqueue_failed"
  end

  test "a forced tick during a timer-driven flight returns after both dispatches complete" do
    server = start_executor()

    assert :ok =
             Executor.enqueue([light(1, 101), light(2, 101)], server: server, mode: :append)

    assert_receive {:dispatching, timer_driven, %{id: 1}}, 1_000

    tick = Task.async(fn -> Executor.tick(server, force: true) end)
    assert Task.yield(tick, 200) == nil

    release(timer_driven, :ok)
    assert_receive {:dispatching, forced, %{id: 2}}, 1_000
    assert Task.yield(tick, 200) == nil

    release(forced, :ok)
    assert %{had_work: true, has_pending: false} = Task.await(tick, 1_000)
  end

  test "stats waits for the flight's result while enqueue is answered meanwhile" do
    server = start_executor()

    assert :ok = Executor.enqueue([light(1, 101)], server: server, mode: :append)
    assert_receive {:dispatching, first, %{id: 1}}, 1_000

    stats = Task.async(fn -> Executor.stats(server) end)
    assert Task.yield(stats, 200) == nil

    assert :ok = Executor.enqueue([light(2, 101)], server: server, mode: :append)
    assert Task.yield(stats, 100) == nil

    release(first, :ok)
    assert %{queues: %{101 => 1}} = Task.await(stats, 1_000)

    assert_receive {:dispatching, second, %{id: 2}}, 1_000
    release(second, :ok)
  end

  test "a stale action accepted during a flight is not replanned for a light on the wire" do
    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.0.2.30",
        credentials: %{"api_key" => "test"}
      })

    area = Repo.insert!(%Area{name: "Hall"})

    light =
      Repo.insert!(%Light{
        name: "Hall Lamp",
        display_name: "Hall Lamp",
        source: :hue,
        source_id: "light-#{System.unique_integer([:positive])}",
        bridge_id: bridge.id,
        area_id: area.id,
        enabled: true
      })

    State.put(:light, light.id, %{power: :off})
    older_revision = commit_desired(light.id, %{power: :on, brightness: 40})
    current_revision = commit_desired(light.id, %{power: :on, brightness: 60})
    key = {:light, light.id}

    action = fn desired, revision ->
      %{
        type: :light,
        id: light.id,
        bridge_id: bridge.id,
        desired: desired,
        light_ids: [light.id],
        desired_revisions: %{key => revision}
      }
    end

    pid = start_executor()

    assert :ok =
             Executor.enqueue([action.(%{power: :on, brightness: 60}, current_revision)],
               server: pid
             )

    assert_receive {:dispatching, in_flight, %{id: id}}, 1_000
    assert id == light.id

    assert :ok =
             Executor.enqueue([action.(%{power: :on, brightness: 40}, older_revision)],
               server: pid
             )

    queued = pid |> :sys.get_state() |> Map.fetch!(:queues) |> Map.get(bridge.id)
    assert :queue.to_list(queued) == []

    release(in_flight, :ok)
    refute_receive {:dispatching, _pid, _action}, 300
  end

  defp start_executor(opts \\ []) do
    test_pid = self()

    dispatch_fun = fn action ->
      send(test_pid, {:dispatching, self(), action})

      receive do
        {:release, result} -> result
      after
        10_000 -> {:error, :test_stub_not_released}
      end
    end

    start_supervised!(
      {Executor,
       Keyword.merge(
         [name: nil, dispatch_fun: dispatch_fun, bridge_rate_fun: fn _ -> 10 end],
         opts
       )}
    )
  end

  defp start_failing_once_executor(fail) do
    test_pid = self()
    name = :"executor_dispatch_crash_#{System.unique_integer([:positive])}"

    dispatch_fun = fn action ->
      if action.attempts == 0 do
        fail.()
      else
        send(test_pid, {:dispatched, action})
        :ok
      end
    end

    pid =
      start_supervised!(
        {Executor,
         name: name, dispatch_fun: dispatch_fun, bridge_rate_fun: fn _ -> 10 end, backoff_ms: 10}
      )

    {name, pid}
  end

  defp release(dispatch_pid, result), do: send(dispatch_pid, {:release, result})

  defp light(id, bridge_id, desired \\ [power: :on]) do
    %{
      type: :light,
      id: id,
      bridge_id: bridge_id,
      desired: Map.new(desired),
      light_ids: [id]
    }
  end

  defp commit_desired(light_id, desired) do
    {:ok, %{revisions: revisions}} =
      nil
      |> DesiredState.begin()
      |> DesiredState.apply(:light, light_id, desired)
      |> DesiredState.commit()

    Map.fetch!(revisions, {:light, light_id})
  end
end
