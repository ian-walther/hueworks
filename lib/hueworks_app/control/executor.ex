defmodule Hueworks.Control.Executor do
  @moduledoc """
  Executes control plans with per-bridge throttling.

  The executor process owns the queues, the pacing clocks, the desired-revision check
  before each send, retries, and settlement. It never waits on a bridge: each dispatch
  runs in a task under the executor's own task supervisor, and its result comes back as a
  message. Each bridge has at most one request in flight, and its requests go out in
  queue order; a slow or unreachable bridge delays only its own commands, and accepting a
  command (`enqueue/2`) never waits on a dispatch. A dispatch that raises, exits, or
  outlives `:dispatch_timeout_ms` (default 30 000, a backstop above the clients' own
  timeouts) is treated as a failed request and retried like any other.
  """

  use GenServer
  require Logger

  alias Hueworks.Control.{
    DesiredState,
    DispatchReceipt,
    DispatchTarget,
    Operation,
    TransitionPolicy
  }

  alias Hueworks.Control.Executor.{Convergence, Pacing, Trace}
  alias Hueworks.Control.Group, as: ControlGroup
  alias Hueworks.Control.Light, as: ControlLight
  alias Hueworks.Repo
  alias Hueworks.Schemas.Bridge
  alias Hueworks.Schemas.Group, as: GroupSchema
  alias Hueworks.Schemas.Light, as: LightSchema

  # Commands per second per bridge. Hue's published guidance is roughly 10 per second to
  # /lights with a 100 ms gap, and at most 1 per second to /groups; group commands are
  # paced separately below. Both maps can be overridden with the :bridge_command_rates and
  # :bridge_group_command_rates application settings. See docs/hue-command-pacing.md.
  # A warm Caseta bridge reported successive dimmer changes about 125 ms apart.
  # Sending faster increased acknowledgement time without improving that cadence.
  @default_rates %{hue: 10, ha: 5, caseta: 8, z2m: 5}
  @default_group_rates %{hue: 1}
  @default_max_retries 3
  @default_backoff_ms 250
  @default_dispatch_timeout_ms 30_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Queues actions for dispatch. Returns as soon as the executor has queued them; it never
  waits on a bridge request. Returns `{:error, :executor_unavailable}`, and logs a
  warning, when the executor is not running or does not answer.
  """
  def enqueue(actions, opts \\ []) when is_list(actions) do
    if enabled?() do
      server = Keyword.get(opts, :server, default_server())
      mode = Keyword.get(opts, :mode, :replace_targets)

      try do
        GenServer.call(server, {:enqueue, actions, mode})
      catch
        :exit, reason ->
          Logger.warning(
            "executor_enqueue_failed server=#{inspect(server)} actions=#{length(actions)} reason=#{inspect(call_exit_reason(reason))}"
          )

          {:error, :executor_unavailable}
      end
    else
      {:ok, :disabled}
    end
  end

  @doc """
  Lights whose last observation may predate a write. Unlike stats, this never waits
  for a bridge. A queued retry may have already changed the light despite a
  lost reply. A queued first attempt hasn't, and dispatch checks its revision.
  """
  def unsettled_light_ids do
    if enabled?(), do: GenServer.call(default_server(), :unsettled_light_ids), else: MapSet.new()
  catch
    :exit, _ -> MapSet.new()
  end

  @doc """
  Reports queue lengths, rates, pacing clocks, and the settlement count. While a request
  is in flight the reply waits until none is, so it reflects what the dispatch left
  behind; the executor goes on accepting commands meanwhile.
  """
  def stats(server \\ nil) do
    GenServer.call(server || default_server(), :stats)
  end

  @doc """
  For tests and diagnostics; nothing in the application calls it. Waits for every request
  in flight and handles its result, then runs one round over the bridges in which each
  dispatch is sent and awaited before the next bridge is looked at (with `force: true`,
  regardless of pacing and backoff). The executor is blocked for as long as those
  dispatches take.
  """
  def tick(server \\ nil, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    GenServer.call(server || default_server(), {:tick, force})
  end

  @impl true
  def init(opts) do
    dispatch_fun = Keyword.get(opts, :dispatch_fun, &default_dispatch/1)
    now_fn = Keyword.get(opts, :now_fn, &System.monotonic_time/1)
    max_retries = Keyword.get(opts, :max_retries, @default_max_retries)
    backoff_ms = Keyword.get(opts, :backoff_ms, @default_backoff_ms)
    bridge_rate_fun = Keyword.get(opts, :bridge_rate_fun, &bridge_rate/1)
    group_rate_fun = Keyword.get(opts, :group_rate_fun, &group_rate/1)
    settlement_floor_ms = Keyword.get(opts, :settlement_floor_ms, 750)
    settlement_grace_ms = Keyword.get(opts, :settlement_grace_ms, 0)
    dispatch_timeout_ms = Keyword.get(opts, :dispatch_timeout_ms, @default_dispatch_timeout_ms)
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    {:ok,
     %{
       queues: %{},
       bridge_rates: %{},
       group_rates: %{},
       last_sent: %{},
       last_group_sent: %{},
       dispatched_revisions: %{},
       settlements: %{},
       timer: nil,
       dispatch_fun: dispatch_fun,
       now_fn: now_fn,
       max_retries: max_retries,
       backoff_ms: backoff_ms,
       bridge_rate_fun: bridge_rate_fun,
       group_rate_fun: group_rate_fun,
       settlement_floor_ms: settlement_floor_ms,
       settlement_grace_ms: settlement_grace_ms,
       dispatch_timeout_ms: dispatch_timeout_ms,
       task_supervisor: task_supervisor,
       in_flight: %{},
       stats_waiters: []
     }}
  end

  @impl true
  def handle_call({:enqueue, actions, mode}, _from, state) do
    state = enqueue_actions(state, actions, mode)
    state = schedule_next(state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:unsettled_light_ids, _from, state) do
    retries = Enum.filter(queued_actions(state), &(&1.attempts > 0))
    sent = covered_light_ids(in_flight_actions(state) ++ retries)
    unsettled = Enum.into(state.settlements, sent, fn {_, entry} -> entry.light_id end)
    {:reply, unsettled, state}
  end

  @impl true
  def handle_call(:stats, from, state) do
    if map_size(state.in_flight) == 0 do
      {:reply, stats_reply(state), state}
    else
      {:noreply, %{state | stats_waiters: [from | state.stats_waiters]}}
    end
  end

  @impl true
  def handle_call({:tick, force}, _from, state) do
    state = await_all_in_flight(state)
    {state, had_work, has_pending} = dispatch_tick(state, force, :await)
    {:reply, %{had_work: had_work, has_pending: has_pending}, schedule_next(state)}
  end

  @impl true
  def handle_info({:timeout, ref, :dispatch}, %{timer: {ref, _}} = state) do
    {state, _, _} = dispatch_tick(%{state | timer: nil}, false, :in_flight)
    {:noreply, schedule_next(state)}
  end

  # A canceled timer may already be in the mailbox.
  def handle_info({:timeout, _ref, :dispatch}, state), do: {:noreply, state}

  @impl true
  def handle_info({ref, {:dispatch_result, _result, _started_ms, _completed_ms} = reply}, state)
      when is_reference(ref) do
    {:noreply, handle_dispatch_message({ref, reply}, state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason} = message, state)
      when is_reference(ref) do
    {:noreply, handle_dispatch_message(message, state)}
  end

  @impl true
  def handle_info({:dispatch_timeout, _bridge_id, ref} = message, state)
      when is_reference(ref) do
    {:noreply, handle_dispatch_message(message, state)}
  end

  @impl true
  def handle_info({:verify_settlement, dispatch_id}, state) do
    pending =
      state
      |> queued_actions()
      |> Kernel.++(in_flight_actions(state))
      |> Enum.filter(&DesiredState.action_current?/1)
      |> covered_light_ids()

    state =
      Convergence.handle_verification(dispatch_id, state, pending, fn state, actions ->
        state
        |> enqueue_actions(actions, :append)
        |> schedule_next()
      end)

    {:noreply, state}
  end

  defp enabled? do
    Application.get_env(:hueworks, :control_executor_enabled, true) and
      not Hueworks.RuntimeIO.disabled?()
  end

  # The exit of a `GenServer.call` carries the call's arguments, here the whole batch of
  # actions; the log keeps only the reason.
  defp call_exit_reason({reason, {GenServer, :call, _args}}), do: reason
  defp call_exit_reason(reason), do: reason

  defp default_server do
    Application.get_env(:hueworks, :control_executor_server, __MODULE__)
  end

  defp enqueue_actions(state, actions, mode) do
    {current, stale} = Enum.split_with(actions, &DesiredState.action_current?/1)

    # A stale incoming action is replanned only for lights that nothing queued and nothing
    # current in this batch already covers (see `Convergence.stale_recovery_actions/3`).
    covered =
      state
      |> queued_actions()
      |> Kernel.++(current)
      |> covered_light_ids()

    replan_state = with_in_flight_revisions(state)

    actions_by_bridge =
      actions
      |> Enum.flat_map(fn action ->
        if action in stale do
          Convergence.stale_recovery_actions(action, replan_state, covered)
        else
          [action]
        end
      end)
      |> Enum.uniq_by(&action_target/1)
      |> Enum.group_by(& &1.bridge_id)

    Enum.reduce(actions_by_bridge, state, fn {bridge_id, bridge_actions}, acc ->
      now = acc.now_fn.(:millisecond)
      normalized = Enum.map(bridge_actions, &normalize_action(&1, now))

      existing_queue = Map.get(acc.queues, bridge_id, :queue.new())

      rate = Map.get(acc.bridge_rates, bridge_id) || acc.bridge_rate_fun.(bridge_id)

      group_rates = put_group_rate(acc, bridge_id, bridge_actions)

      queue =
        case mode do
          :append -> Enum.reduce(normalized, existing_queue, &:queue.in/2)
          :replace_targets -> replace_queued_targets(existing_queue, normalized)
        end

      queues = Map.put(acc.queues, bridge_id, queue)
      bridge_rates = Map.put(acc.bridge_rates, bridge_id, rate)

      %{
        acc
        | queues: queues,
          bridge_rates: bridge_rates,
          group_rates: group_rates
      }
    end)
  end

  defp normalize_action(action, now) do
    action
    |> ensure_operation()
    |> ensure_light_ids()
    |> Map.update(:attempts, 0, fn
      nil -> 0
      value -> value
    end)
    |> Map.update(:not_before, now, fn
      nil -> now
      value -> value
    end)
  end

  # A same-target action is replaced in place and keeps its queue position. Actions for
  # other targets stay queued: one that newer intent made obsolete fails the desired-
  # revision check at dispatch and is replanned there.
  defp replace_queued_targets(existing_queue, incoming_actions) do
    incoming_by_target = Map.new(incoming_actions, &{action_target(&1), &1})

    {replaced, remaining} =
      existing_queue
      |> :queue.to_list()
      |> Enum.map_reduce(incoming_by_target, fn existing, pending ->
        case Map.pop(pending, action_target(existing)) do
          {nil, _} -> {existing, pending}
          {incoming, rest} -> {replace_action(existing, incoming), rest}
        end
      end)

    appended = Enum.filter(incoming_actions, &Map.has_key?(remaining, action_target(&1)))
    :queue.from_list(replaced ++ appended)
  end

  # A delayed ordinary plan for the same revision must not clear a pending
  # calibration resend. Its logical Kelvin does not describe the wire color.
  defp replace_action(
         %{operation: %{origin: :recalibration}, desired_revisions: revisions} = pending,
         %{desired_revisions: revisions} = incoming
       ) do
    if Map.has_key?(incoming, :force_dispatch_light_ids), do: incoming, else: pending
  end

  defp replace_action(_pending, incoming), do: incoming

  defp action_target(action), do: {Map.get(action, :type), Map.get(action, :id)}

  defp queued_actions(state), do: Enum.flat_map(state.queues, fn {_, q} -> :queue.to_list(q) end)
  defp in_flight_actions(state), do: Enum.map(state.in_flight, fn {_, entry} -> entry.action end)

  defp covered_light_ids(actions) do
    actions
    |> Enum.flat_map(&(&1 |> ensure_light_ids() |> Map.fetch!(:light_ids)))
    |> MapSet.new()
  end

  # Appends the actions whose target nothing in the queue holds yet, in order.
  defp append_unqueued_targets(queue, actions) do
    queued_targets = queue |> :queue.to_list() |> MapSet.new(&action_target/1)

    actions
    |> Enum.reduce({queue, queued_targets}, fn action, {queue_acc, targets} ->
      target = action_target(action)

      if MapSet.member?(targets, target) do
        {queue_acc, targets}
      else
        {:queue.in(action, queue_acc), MapSet.put(targets, target)}
      end
    end)
    |> elem(0)
  end

  defp schedule_next(state) do
    now = state.now_fn.(:millisecond)

    deadline =
      Enum.reduce(state.queues, nil, fn {bridge_id, queue}, earliest ->
        case Pacing.next(state, bridge_id, queue, now) do
          :none -> earliest
          {at, _, _} when is_nil(earliest) -> at
          {at, _, _} -> min(at, earliest)
        end
      end)

    case state.timer do
      {_ref, at} when at == deadline or at <= now ->
        state

      timer ->
        if timer, do: Process.cancel_timer(elem(timer, 0))

        next =
          if deadline do
            ref = :erlang.start_timer(max(0, deadline - now), self(), :dispatch)
            {ref, deadline}
          end

        %{state | timer: next}
    end
  end

  # One round over the bridges. A bridge with a request in flight is skipped, so each
  # bridge has at most one request out and its requests go in queue order. In `:in_flight`
  # mode (the timer) a dispatch is started and left running; in `:await` mode (`tick/2`)
  # each dispatch is awaited and handled before the next bridge is looked at. Each bridge
  # is admitted against the clock as it stands when its turn comes, not the start of the
  # round: an awaited dispatch to one bridge must not give the next a stale timestamp.
  defp dispatch_tick(state, force, mode) do
    {state, had_work} =
      Enum.reduce(
        state.queues,
        {state, false},
        fn {bridge_id, queue}, {state_acc, worked} ->
          now = state_acc.now_fn.(:millisecond)

          case Pacing.next(state_acc, bridge_id, queue, now, force) do
            {at, action, rest} when at <= now ->
              {dispatch_or_replan(state_acc, action, rest, now, mode), true}

            _ ->
              {state_acc, worked}
          end
        end
      )

    {state, had_work, any_pending?(state)}
  end

  defp dispatch_or_replan(state, %{bridge_id: bridge_id} = action, queue, now, mode) do
    if DesiredState.action_current?(action) do
      state
      |> start_dispatch(bridge_id, action, queue, now)
      |> maybe_await_dispatch(bridge_id, mode)
    else
      replan(state, action, queue)
    end
  end

  defp replan(state, action, queue) do
    covered = queue |> :queue.to_list() |> covered_light_ids()

    recovery =
      Convergence.stale_recovery_actions(action, with_in_flight_revisions(state), covered)

    updated = append_unqueued_targets(queue, recovery)
    %{state | queues: Map.put(state.queues, action.bridge_id, updated)}
  end

  defp any_pending?(state) do
    Enum.any?(state.queues, fn {_bridge_id, queue} -> not :queue.is_empty(queue) end)
  end

  # Each bridge owns a single worker slot. A rejected projection consumes no
  # attempt or pacing budget; retries start with the original unsent action.
  defp start_dispatch(state, bridge_id, action, updated_queue, now) do
    dispatch_fun = state.dispatch_fun
    now_fn = state.now_fn
    remaining = :queue.len(updated_queue)

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        case DispatchTarget.prepare(action) do
          {:ok, prepared} ->
            sent_ms = now_fn.(:millisecond)
            Trace.log_dispatch_start(action, sent_ms, remaining)
            result = dispatch_fun.(prepared)
            {:dispatch_result, result, sent_ms, now_fn.(:millisecond)}

          :replan ->
            {:dispatch_result, :replan, nil, now_fn.(:millisecond)}
        end
      end)

    timer =
      Process.send_after(
        self(),
        {:dispatch_timeout, bridge_id, task.ref},
        state.dispatch_timeout_ms
      )

    entry = %{ref: task.ref, pid: task.pid, action: action, started_ms: now, timer: timer}

    %{state | queues: Map.put(state.queues, bridge_id, updated_queue)}
    |> Map.put(:in_flight, Map.put(state.in_flight, bridge_id, entry))
  end

  defp maybe_await_dispatch(state, bridge_id, :await), do: await_dispatch(state, bridge_id)
  defp maybe_await_dispatch(state, _bridge_id, :in_flight), do: state

  defp await_all_in_flight(state) do
    state.in_flight
    |> Map.keys()
    |> Enum.reduce(state, &await_dispatch(&2, &1))
  end

  # Waits for this bridge's request to finish, however it finishes. The timeout message
  # is one of the three, so the wait is bounded by `:dispatch_timeout_ms`.
  defp await_dispatch(state, bridge_id) do
    %{ref: ref} = Map.fetch!(state.in_flight, bridge_id)

    receive do
      {^ref, {:dispatch_result, _result, _started_ms, _completed_ms} = reply} ->
        handle_dispatch_message({ref, reply}, state)

      {:DOWN, ^ref, :process, _pid, _reason} = message ->
        handle_dispatch_message(message, state)

      {:dispatch_timeout, ^bridge_id, ^ref} = message ->
        handle_dispatch_message(message, state)
    end
  end

  # Messages for a request that is no longer in flight (a late reply after a timeout, a
  # timer that fired as the result arrived) are ignored.
  defp handle_dispatch_message({ref, {:dispatch_result, result, sent_ms, completed_ms}}, state) do
    case in_flight_bridge(state, ref) do
      nil ->
        state

      bridge_id ->
        Process.demonitor(ref, [:flush])
        finish_dispatch(state, bridge_id, result, completed_ms, sent_ms)
    end
  end

  defp handle_dispatch_message({:DOWN, ref, :process, _pid, reason}, state) do
    case in_flight_bridge(state, ref) do
      nil ->
        state

      bridge_id ->
        finish_dispatch(
          state,
          bridge_id,
          {:error, {:dispatch_crashed, reason}},
          state.now_fn.(:millisecond)
        )
    end
  end

  defp handle_dispatch_message({:dispatch_timeout, bridge_id, ref}, state) do
    case Map.get(state.in_flight, bridge_id) do
      %{ref: ^ref, pid: pid, action: action} ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])

        Logger.warning(
          "executor_dispatch_timeout type=#{inspect(action.type)} id=#{inspect(action.id)} bridge_id=#{inspect(bridge_id)} timeout_ms=#{state.dispatch_timeout_ms}"
        )

        finish_dispatch(
          state,
          bridge_id,
          {:error, :dispatch_timeout},
          state.now_fn.(:millisecond)
        )

      _ ->
        state
    end
  end

  defp in_flight_bridge(state, ref) do
    Enum.find_value(state.in_flight, fn
      {bridge_id, %{ref: ^ref}} -> bridge_id
      _ -> nil
    end)
  end

  # Handles a finished request, whichever path was waiting for it. A failure is requeued
  # into the queue as it stands now, with the backoff counted from the send, unless an
  # action for the same target was accepted during the flight: that one carries intent at
  # least as new.
  defp finish_dispatch(state, bridge_id, result, completed_ms, sent_ms \\ nil) do
    %{action: action, started_ms: worker_started_ms, timer: timer} =
      Map.fetch!(state.in_flight, bridge_id)

    Process.cancel_timer(timer)

    state = %{state | in_flight: Map.delete(state.in_flight, bridge_id)}

    state =
      if result == :replan do
        replan(state, action, Map.fetch!(state.queues, bridge_id))
      else
        started_ms = sent_ms || worker_started_ms
        Trace.log_dispatch_end(action, result, started_ms, completed_ms)
        request_started_ms = request_started_at(result, started_ms, completed_ms)

        state
        |> record_attempt(bridge_id, action, request_started_ms)
        |> complete_attempt(action, result, request_started_ms, completed_ms)
      end

    state = schedule_next(state)
    reply_stats_waiters(state)
  end

  # Connection setup and waiting on an idle keepalive precede the actual write.
  # Charge the pacing clock from that write, not the start of the worker.
  defp request_started_at({:ok, %DispatchReceipt{request_ms: duration}}, started, completed)
       when is_integer(duration), do: max(started, completed - duration)

  defp request_started_at(_, started, _completed), do: started

  defp complete_attempt(state, %{bridge_id: bridge_id} = action, result, started_ms, completed_ms) do
    case normalize_dispatch_result(result) do
      {:ok, receipt} ->
        state = Convergence.register_dispatch(action, receipt, completed_ms, state)

        %{
          state
          | dispatched_revisions: mark_dispatched(state.dispatched_revisions, action)
        }

      {:error, reason} ->
        queue = Map.get(state.queues, bridge_id, :queue.new())

        queue =
          cond do
            permanent_failure?(reason) ->
              log_rejected(action, reason)
              queue

            target_queued?(queue, action) ->
              queue

            true ->
              requeue_action(queue, action, started_ms, state)
          end

        %{state | queues: Map.put(state.queues, bridge_id, queue)}
    end
  end

  defp target_queued?(queue, action) do
    target = action_target(action)
    queue |> :queue.to_list() |> Enum.any?(&(action_target(&1) == target))
  end

  # A light whose current revision is on the wire counts as dispatched for a stale replan.
  # Revisions only grow, so the newer of the two is the one that can still be current.
  defp with_in_flight_revisions(%{in_flight: in_flight} = state) when map_size(in_flight) == 0,
    do: state

  defp with_in_flight_revisions(state) do
    revisions =
      state.in_flight
      |> Map.values()
      |> Enum.reduce(state.dispatched_revisions, fn
        %{action: %{desired_revisions: revisions}}, acc when is_map(revisions) ->
          Map.merge(acc, revisions, fn _key, left, right -> max(left, right) end)

        _entry, acc ->
          acc
      end)

    %{state | dispatched_revisions: revisions}
  end

  defp stats_reply(state) do
    queues =
      Enum.map(state.queues, fn {bridge_id, queue} ->
        {bridge_id, :queue.len(queue)}
      end)

    %{
      queues: Map.new(queues),
      bridge_rates: state.bridge_rates,
      group_rates: state.group_rates,
      last_sent: state.last_sent,
      last_group_sent: state.last_group_sent,
      settlements: map_size(state.settlements)
    }
  end

  defp reply_stats_waiters(%{stats_waiters: []} = state), do: state

  defp reply_stats_waiters(%{in_flight: in_flight} = state) when map_size(in_flight) > 0,
    do: state

  defp reply_stats_waiters(state) do
    reply = stats_reply(state)

    state.stats_waiters
    |> Enum.reverse()
    |> Enum.each(&GenServer.reply(&1, reply))

    %{state | stats_waiters: []}
  end

  # Looked up only when the bridge actually receives group commands, since the default
  # lookup reads the bridge record.
  defp put_group_rate(state, bridge_id, bridge_actions) do
    if Enum.any?(bridge_actions, &(&1.type == :group)) do
      Map.put_new_lazy(state.group_rates, bridge_id, fn -> state.group_rate_fun.(bridge_id) end)
    else
      state.group_rates
    end
  end

  # Pacing measures requests sent to the bridge, whatever the bridge answered. Actions
  # discarded as stale without a dispatch never reach here.
  defp record_attempt(state, bridge_id, action, now) do
    %{
      state
      | last_sent: Map.put(state.last_sent, bridge_id, now),
        last_group_sent: mark_group_sent(state.last_group_sent, action, bridge_id, now)
    }
  end

  defp mark_group_sent(last_group_sent, %{type: :group}, bridge_id, now),
    do: Map.put(last_group_sent, bridge_id, now)

  defp mark_group_sent(last_group_sent, _action, _bridge_id, _now), do: last_group_sent

  # Retry transient failures, not rejected commands or absent bridge configuration.
  defp permanent_failure?({:hue_rejected, _errors}), do: true
  defp permanent_failure?({:caseta_rejected, _code}), do: true

  defp permanent_failure?(reason),
    do: reason in [:bridge_disabled, :bridge_not_found, :missing_credentials]

  defp log_rejected(action, reason) do
    Logger.warning(
      "executor_dispatch_rejected type=#{inspect(action.type)} id=#{inspect(action.id)} bridge_id=#{inspect(action.bridge_id)} reason=#{inspect(reason)} desired=#{inspect(action.desired)}"
    )
  end

  defp mark_dispatched(dispatched_revisions, %{desired_revisions: revisions})
       when is_map(revisions) do
    Map.merge(dispatched_revisions, revisions)
  end

  defp mark_dispatched(dispatched_revisions, _action), do: dispatched_revisions

  defp default_dispatch(action), do: dispatch_action(action)

  defp dispatch_action(%{type: :light, id: id, desired: desired} = action) do
    apply_opts = Map.get(action, :apply_opts, %{})

    case Map.get_lazy(action, :dispatch_entity, fn ->
           LightSchema |> Repo.get(id) |> Repo.preload(:extended_warm_profile)
         end) do
      nil ->
        :ok

      light ->
        ControlLight.dispatch_state(light, desired, apply_opts)
    end
  end

  defp dispatch_action(%{type: :group, id: id, desired: desired} = action) do
    apply_opts = Map.get(action, :apply_opts, %{})

    case Map.get_lazy(action, :dispatch_entity, fn ->
           GroupSchema |> Repo.get(id) |> Repo.preload(:extended_warm_profile)
         end) do
      nil ->
        :ok

      group ->
        ControlGroup.dispatch_state(group, desired, apply_opts)
    end
  end

  defp normalize_dispatch_result({:ok, %DispatchReceipt{} = receipt}), do: {:ok, receipt}
  defp normalize_dispatch_result(:ok), do: {:ok, DispatchReceipt.new(0)}
  defp normalize_dispatch_result({:error, _} = error), do: error

  defp ensure_operation(%{operation: %Operation{}} = action), do: action

  defp ensure_operation(action) do
    trace = Trace.action_trace(action)

    Map.put(
      action,
      :operation,
      Operation.new(trace: trace, transition_policy: TransitionPolicy.new(0, :none))
    )
  end

  defp ensure_light_ids(%{light_ids: light_ids} = action) when is_list(light_ids), do: action

  defp ensure_light_ids(%{type: :light, id: id} = action) when is_integer(id),
    do: Map.put(action, :light_ids, [id])

  defp ensure_light_ids(action), do: Map.put_new(action, :light_ids, [])

  defp requeue_action(queue, action, now, state) do
    if action.attempts + 1 > state.max_retries do
      Logger.warning(
        "executor_retry_exhausted type=#{inspect(action.type)} id=#{inspect(action.id)} bridge_id=#{inspect(action.bridge_id)} attempts=#{inspect(action.attempts)} max_retries=#{inspect(state.max_retries)} desired=#{inspect(action.desired)}"
      )

      queue
    else
      delay = state.backoff_ms * trunc(:math.pow(2, action.attempts))

      updated =
        action
        |> Map.update!(:attempts, &(&1 + 1))
        |> Map.put(:not_before, now + delay)

      :queue.in(updated, queue)
    end
  end

  defp bridge_rate(bridge_id) do
    case Repo.get(Bridge, bridge_id) do
      nil -> default_rate()
      %{type: type} -> Map.get(command_rates(), type, default_rate())
    end
  end

  defp group_rate(bridge_id) do
    case Repo.get(Bridge, bridge_id) do
      nil -> nil
      %{type: type} -> Map.get(group_command_rates(), type)
    end
  end

  defp command_rates do
    Map.merge(@default_rates, Application.get_env(:hueworks, :bridge_command_rates, %{}))
  end

  defp group_command_rates do
    Map.merge(
      @default_group_rates,
      Application.get_env(:hueworks, :bridge_group_command_rates, %{})
    )
  end

  defp default_rate, do: 5
end
