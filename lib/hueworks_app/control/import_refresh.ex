defmodule Hueworks.Control.ImportRefresh do
  @moduledoc """
  Reconciles a bridge's runtime after import or stream recovery. One task
  per bridge runs at a time. An import refreshes the subscription and reads
  observations; a connected stream needs only the latter.
  """
  use GenServer
  require Logger

  alias Hueworks.Bridges
  alias Hueworks.Control.BridgeRefresh
  alias Hueworks.DomainEvents
  alias Hueworks.RuntimeIO
  alias Hueworks.Subscription.Readiness

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def status(bridge_id, server \\ __MODULE__), do: GenServer.call(server, {:status, bridge_id})

  def stream_ready(bridge_id, mode \\ :catch_up) do
    GenServer.cast(__MODULE__, {:stream_ready, bridge_id, mode})
  end

  def observe_all(reason) when reason in [:restart, :manual] do
    GenServer.cast(__MODULE__, {:observe_all, reason})
  end

  def task_supervisor, do: Hueworks.Control.ImportRefresh.Tasks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Phoenix.PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())

    {:ok,
     %{
       jobs: %{},
       refresh: Keyword.get(opts, :refresh_fun, &BridgeRefresh.run/1),
       observe: Keyword.get(opts, :observe_fun, &BridgeRefresh.observe/1),
       tasks: Keyword.get(opts, :task_supervisor, task_supervisor()),
       timeout: Keyword.get(opts, :timeout_ms, 30_000),
       retry: Keyword.get(opts, :retry_ms, 1_000),
       max_retry: Keyword.get(opts, :max_retry_ms, 30_000),
       recover?: Keyword.get(opts, :recover_on_start, true)
     }, {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, state), do: recover(state)

  @impl true
  def handle_call({:status, id}, _from, state) do
    {:reply, state.jobs |> Map.get(id, %{}) |> Map.get(:status), state}
  end

  @impl true
  def handle_cast({:stream_ready, id, mode}, state) do
    case state.jobs[id] do
      %{kind: :refresh, task: %Task{}} when mode == :join_import ->
        {:noreply, state}

      _ ->
        {:noreply, request(state, id, :observe)}
    end
  end

  def handle_cast({:observe_all, reason}, state) do
    # A manual refresh can join a running read. After State loses its tables
    # even an in-flight snapshot may already have written to them.
    next =
      Enum.reduce(imported_ids() || [], state, fn id, acc ->
        if reason == :manual && acc.jobs[id][:task],
          do: acc,
          else: request(acc, id, :observe)
      end)

    {:noreply, next}
  end

  @impl true
  def handle_info(:recover, state), do: recover(state)

  def handle_info({:bridge_import_applied, id}, state),
    do: {:noreply, request(state, id, :refresh)}

  def handle_info({ref, result}, state) when is_reference(ref) do
    case task_job(state, ref) do
      {id, job} ->
        Process.demonitor(ref, [:flush])
        {:noreply, finish(state, id, job, result)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case task_job(state, ref) do
      {id, job} -> {:noreply, finish(state, id, job, {:error, :task_exit})}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:timeout, id, ref}, state) do
    case Map.get(state.jobs, id) do
      %{task: %Task{ref: ^ref} = task} = job ->
        Task.shutdown(task, :brutal_kill)
        {:noreply, finish(state, id, job, {:error, :timeout})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry, id, tag}, state) do
    case Map.get(state.jobs, id) do
      %{task: nil, timer: {_timer, ^tag}} = job ->
        {:noreply, start_job(state, id, %{job | timer: nil})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.jobs, fn {_id, job} ->
      cancel_timer(job.timer)
      if job.task, do: Task.shutdown(job.task, :brutal_kill)
    end)
  end

  defp new_job(kind), do: %{kind: kind, task: nil, timer: nil, next: nil, attempt: 0, status: nil}

  defp request(state, id, kind) do
    case state.jobs[id] do
      %{task: %Task{}} = job ->
        # A snapshot started before subscription can miss an event in the gap.
        # A queued import always includes a new snapshot.
        next = if job.next == :refresh, do: :refresh, else: kind
        put_job(state, id, %{job | next: next})

      %{timer: {_, _}} when kind == :observe ->
        state

      job ->
        if job, do: cancel_timer(job.timer)
        start_job(state, id, new_job(kind))
    end
  end

  defp imported_ids do
    cond do
      RuntimeIO.disabled?() ->
        []

      not Readiness.bridges_table_ready?() ->
        nil

      true ->
        for bridge <- Bridges.list_bridges(),
            bridge.enabled and Bridges.imported?(bridge),
            do: bridge.id
    end
  end

  defp recover(%{recover?: false} = state), do: {:noreply, state}

  defp recover(state) do
    case imported_ids() do
      nil ->
        Process.send_after(self(), :recover, 2_000)
        {:noreply, state}

      ids ->
        next = Enum.reduce(ids, state, &request(&2, &1, :refresh))
        {:noreply, %{next | recover?: false}}
    end
  end

  defp start_job(state, id, job) do
    if RuntimeIO.disabled?() do
      report(state, id, job, :disabled)
    else
      run = if job.kind == :refresh, do: state.refresh, else: state.observe
      task = Task.Supervisor.async_nolink(state.tasks, fn -> safely_refresh(run, id) end)

      timer = Process.send_after(self(), {:timeout, id, task.ref}, state.timeout)
      job = %{job | task: task, timer: {timer, task.ref}, attempt: job.attempt + 1}
      report(state, id, job, :refreshing)
    end
  end

  defp safely_refresh(refresh, id) do
    refresh.(id)
  rescue
    _ -> {:error, :refresh_failed}
  catch
    _kind, _reason -> {:error, :task_exit}
  end

  defp finish(state, id, job, result) do
    cancel_timer(job.timer)
    job = %{job | task: nil, timer: nil}

    cond do
      job.next == :refresh or (job.next == :observe and result == :ok) ->
        start_job(state, id, new_job(job.next))

      result == :ok ->
        report(state, id, job, :ready)

      result in [:disabled, :skipped] ->
        report(state, id, job, result)

      true ->
        delay = min(state.max_retry, state.retry * Integer.pow(2, min(job.attempt - 1, 10)))
        tag = make_ref()
        timer = Process.send_after(self(), {:retry, id, tag}, delay)
        error = error_code(result)

        Logger.warning(
          "Bridge runtime refresh retry bridge_id=#{id} attempt=#{job.attempt} reason=#{error} retry_ms=#{delay}"
        )

        report(state, id, %{job | timer: {timer, tag}, next: nil}, :retrying, error)
    end
  end

  defp report(state, id, job, phase, error \\ nil) do
    status = %{state: phase, attempt: job.attempt, error: error, updated_at: DateTime.utc_now()}

    Phoenix.PubSub.broadcast(
      Hueworks.PubSub,
      "bridge_runtime_refresh",
      {:bridge_runtime_refresh, id, status}
    )

    put_job(state, id, %{job | status: status})
  end

  defp error_code({:error, code}) when code in [:indexes, :observations, :timeout, :task_exit],
    do: code

  defp error_code(_), do: :refresh_failed

  defp put_job(state, id, job), do: %{state | jobs: Map.put(state.jobs, id, job)}

  defp task_job(state, ref) do
    Enum.find(state.jobs, fn {_id, job} -> match?(%Task{ref: ^ref}, job.task) end)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({timer, _tag}), do: Process.cancel_timer(timer)
end
