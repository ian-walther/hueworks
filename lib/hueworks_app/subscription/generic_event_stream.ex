defmodule Hueworks.Subscription.GenericEventStream do
  @moduledoc false

  use GenServer

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Hueworks.DomainEvents
  alias Hueworks.Repo
  alias Hueworks.Schemas.Bridge
  alias Hueworks.Subscription.Readiness

  @restart_delay_ms 1_000
  @max_restart_delay_ms 60_000
  @retry_delay_ms 2_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def refresh(server, bridge_id), do: GenServer.call(server, {:refresh, bridge_id}, 10_000)

  @impl true
  def handle_call({:refresh, bridge_id}, _from, state) do
    case Repo.get(Bridge, bridge_id) do
      %Bridge{enabled: true, type: type} = bridge when type == state.bridge_type ->
        refresh_bridge(state, bridge)

      _ ->
        {:reply, {:error, :bridge_unavailable}, state}
    end
  end

  defp refresh_bridge(state, bridge) do
    if Hueworks.RuntimeIO.disabled?() do
      {:reply, {:error, :runtime_io_disabled}, state}
    else
      state = start_connection(state, bridge)

      case connection_for(state, bridge.id) do
        nil -> {:reply, {:error, :connection_unavailable}, state}
        {ref, pid} -> refresh_tracked_connection(state, bridge, ref, pid)
      end
    end
  end

  defp refresh_tracked_connection(state, bridge, ref, pid) do
    case refresh_connection(state.connection_module, pid, bridge) do
      {:ok, ^pid} ->
        {:reply, :ok, state}

      {:ok, replacement} ->
        Process.demonitor(ref, [:flush])
        state = forget_connection(state, ref, pid)
        {:reply, :ok, track_connection(state, bridge, replacement)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Phoenix.PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())

    state = %{
      bridge_type: Keyword.fetch!(opts, :bridge_type),
      monitors: %{},
      connection_refs: %{},
      connection_module: Keyword.fetch!(opts, :connection_module),
      readiness_fun: Keyword.get(opts, :readiness_fun, &Readiness.bridges_table_ready?/0),
      restart_delay_ms: Keyword.get(opts, :restart_delay_ms, @restart_delay_ms),
      max_restart_delay_ms: Keyword.get(opts, :max_restart_delay_ms, @max_restart_delay_ms),
      # Consecutive failed starts per bridge.
      failed_starts: %{},
      # Consecutive connections per bridge that stopped before proving good.
      short_lived: %{},
      # When each tracked connection started, by monitor ref.
      started_at: %{},
      # The one pending restart per bridge: `{timer_ref, token}`.
      restart_timers: %{},
      retry_delay_ms: Keyword.get(opts, :retry_delay_ms, @retry_delay_ms)
    }

    {:ok, state, {:continue, :start_connections}}
  end

  @impl true
  def handle_continue(:start_connections, state) do
    {:noreply, maybe_start_connections(state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {started_at, started} = Map.pop(state.started_at, ref)

    case Map.pop(state.monitors, ref) do
      {nil, monitors} ->
        {:noreply,
         %{
           state
           | monitors: monitors,
             started_at: started,
             connection_refs: Map.delete(state.connection_refs, pid)
         }}

      {bridge, monitors} ->
        state = %{
          state
          | monitors: monitors,
            started_at: started,
            connection_refs: Map.delete(state.connection_refs, pid)
        }

        {:noreply, restart_after_down(state, bridge, started_at)}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, state) do
    if Map.has_key?(state.connection_refs, pid) do
      {:noreply, state}
    else
      {:stop, reason, state}
    end
  end

  # Only the restart the bridge's pending timer carries runs; a stale one (a timer that
  # was cancelled or replaced while its message was already queued) is ignored.
  @impl true
  def handle_info({:restart, bridge, token}, state) do
    case Map.get(state.restart_timers, bridge.id) do
      {_timer, ^token} ->
        state = %{state | restart_timers: Map.delete(state.restart_timers, bridge.id)}

        case Repo.get(Bridge, bridge.id) do
          %Bridge{enabled: true} = current -> {:noreply, start_connection(state, current)}
          _ -> {:noreply, forget_bridge_retries(state, bridge.id)}
        end

      _other ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:retry_bootstrap, state) do
    {:noreply, maybe_start_connections(state)}
  end

  def handle_info({:bridge_deleted, bridge_id}, state) do
    {:noreply, state |> stop_bridge_connections(bridge_id) |> forget_bridge_retries(bridge_id)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Unlinking first keeps the stop from arriving back here as an untracked EXIT. An EXIT
  # that was already queued before the unlink (the connection died while this process was
  # busy) is flushed after it: unlinking guarantees none arrives later, not that none came.
  defp stop_bridge_connections(state, bridge_id) do
    state.monitors
    |> Enum.filter(fn {_ref, bridge} -> bridge.id == bridge_id end)
    |> Enum.reduce(state, fn {ref, _bridge}, acc ->
      pid = Enum.find_value(acc.connection_refs, fn {pid, r} -> if r == ref, do: pid end)
      Process.demonitor(ref, [:flush])

      if pid do
        Process.unlink(pid)
        flush_exit(pid)
        stop_connection(acc.connection_module, pid)
      end

      %{
        acc
        | monitors: Map.delete(acc.monitors, ref),
          started_at: Map.delete(acc.started_at, ref),
          connection_refs: Map.delete(acc.connection_refs, pid)
      }
    end)
  end

  defp stop_connection(module, pid) do
    if function_exported?(module, :stop, 1) do
      module.stop(pid)
    else
      Process.exit(pid, :shutdown)
    end
  catch
    :exit, _ -> :ok
  end

  defp start_connection(state, bridge) do
    if connection_for(state, bridge.id) do
      state
    else
      do_start_connection(state, bridge)
    end
  end

  defp do_start_connection(state, bridge) do
    known = known_links()

    case start_link_connection(state.connection_module, bridge) do
      {:ok, pid} ->
        state
        |> forget_failed_starts(bridge.id)
        |> cancel_restart(bridge.id)
        |> track_connection(bridge, pid)

      {:error, _reason} ->
        release_failed_start(known)
        retry_failed_start(state, bridge)
    end
  end

  # Each consecutive failed start of a bridge's connection doubles the wait before the
  # next, up to the ceiling; a start that succeeds resets it. A refresh that tries a start
  # while a restart is already pending adds no second timer.
  defp retry_failed_start(state, bridge) do
    failures = Map.get(state.failed_starts, bridge.id, 0)

    state
    |> Map.put(:failed_starts, Map.put(state.failed_starts, bridge.id, failures + 1))
    |> schedule_restart(bridge, backoff_delay(state, failures))
  end

  # A connection that stops is restarted after the base delay when it had proved good: it
  # stayed up at least as long as the longest wait (`max_restart_delay_ms`). One that keeps
  # stopping sooner (a broker refusing the login, or turning the client away a while after
  # accepting it) waits twice as long each time, up to that ceiling. The DOWN path is shared
  # by every bridge type, so a connection that drops after hours of service still comes
  # back after the base delay.
  defp restart_after_down(state, bridge, started_at) do
    count = Map.get(state.short_lived, bridge.id, 0)
    delay = backoff_delay(state, count)
    lived_ms = if started_at, do: System.monotonic_time(:millisecond) - started_at, else: 0

    if lived_ms >= state.max_restart_delay_ms do
      state
      |> Map.put(:short_lived, Map.delete(state.short_lived, bridge.id))
      |> schedule_restart(bridge, state.restart_delay_ms)
    else
      state
      |> Map.put(:short_lived, Map.put(state.short_lived, bridge.id, count + 1))
      |> schedule_restart(bridge, delay)
    end
  end

  defp backoff_delay(state, count) do
    min(state.restart_delay_ms * Integer.pow(2, min(count, 16)), state.max_restart_delay_ms)
  end

  # At most one restart timer per bridge. Its message carries a token, so a message from a
  # timer that was cancelled after it fired starts nothing.
  defp schedule_restart(state, bridge, delay) do
    if Map.has_key?(state.restart_timers, bridge.id) do
      state
    else
      token = make_ref()
      timer = Process.send_after(self(), {:restart, bridge, token}, delay)
      %{state | restart_timers: Map.put(state.restart_timers, bridge.id, {timer, token})}
    end
  end

  defp cancel_restart(state, bridge_id) do
    case Map.pop(state.restart_timers, bridge_id) do
      {nil, _timers} ->
        state

      {{timer, _token}, timers} ->
        Process.cancel_timer(timer)
        %{state | restart_timers: timers}
    end
  end

  defp forget_failed_starts(state, bridge_id),
    do: %{state | failed_starts: Map.delete(state.failed_starts, bridge_id)}

  defp forget_bridge_retries(state, bridge_id) do
    state
    |> forget_failed_starts(bridge_id)
    |> cancel_restart(bridge_id)
    |> Map.put(:short_lived, Map.delete(state.short_lived, bridge_id))
  end

  # The start runs in this process, so a raise, or an exit from a call it makes, would
  # otherwise stop the manager with it.
  defp start_link_connection(module, bridge) do
    case module.start_link(bridge) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      {:error, _reason} = error -> error
      other -> {:error, {:unexpected_start_result, other}}
    end
  rescue
    exception ->
      log_failed_start(bridge, Exception.message(exception))
      {:error, exception}
  catch
    :exit, reason ->
      log_failed_start(bridge, inspect(reason))
      {:error, reason}
  end

  defp log_failed_start(bridge, reason) do
    Logger.warning("Event stream for #{bridge.name} (#{bridge.id}) could not start: #{reason}")
  end

  # A process the failed start linked to this one is stopped, and must not reach the
  # untracked-EXIT clause in handle_info/2. Any link, or EXIT, from a pid this process did
  # not already know of before the start came from the start.
  defp release_failed_start(known) do
    new_links = linked_pids() -- known

    Enum.each(new_links, fn pid ->
      Process.unlink(pid)
      Process.exit(pid, :shutdown)
    end)

    (new_links ++ pending_exit_pids())
    |> Enum.uniq()
    |> Enum.reject(&(&1 in known))
    |> Enum.each(&flush_exit/1)
  end

  defp known_links, do: Enum.uniq(linked_pids() ++ pending_exit_pids())

  defp linked_pids do
    {:links, links} = Process.info(self(), :links)
    Enum.filter(links, &is_pid/1)
  end

  defp pending_exit_pids do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.flat_map(messages, fn
      {:EXIT, pid, _reason} when is_pid(pid) -> [pid]
      _message -> []
    end)
  end

  defp flush_exit(pid) do
    receive do
      {:EXIT, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp connection_for(state, bridge_id) do
    Enum.find_value(state.connection_refs, fn {pid, ref} ->
      if state.monitors[ref].id == bridge_id and Process.alive?(pid), do: {ref, pid}
    end)
  end

  defp track_connection(state, bridge, pid) do
    ref = Process.monitor(pid)

    %{
      state
      | monitors: Map.put(state.monitors, ref, bridge),
        started_at: Map.put(state.started_at, ref, System.monotonic_time(:millisecond)),
        connection_refs: Map.put(state.connection_refs, pid, ref)
    }
  end

  defp forget_connection(state, ref, pid) do
    %{
      state
      | monitors: Map.delete(state.monitors, ref),
        started_at: Map.delete(state.started_at, ref),
        connection_refs: Map.delete(state.connection_refs, pid)
    }
  end

  defp refresh_connection(module, pid, bridge) do
    module.refresh(pid, bridge)
  catch
    :exit, _ -> {:error, :connection_unavailable}
  end

  defp maybe_start_connections(state) do
    if state.readiness_fun.() do
      state.bridge_type
      |> load_enabled_bridges()
      |> Enum.reduce(state, fn bridge, acc ->
        start_connection(acc, bridge)
      end)
    else
      Process.send_after(self(), :retry_bootstrap, state.retry_delay_ms)
      state
    end
  end

  defp load_enabled_bridges(type) do
    Repo.all(from(b in Bridge, where: b.type == ^type and b.enabled == true))
  end
end
