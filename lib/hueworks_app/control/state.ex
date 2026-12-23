defmodule Hueworks.Control.State do
  @moduledoc """
  Shared in-memory control state backed by ETS.
  """

  use GenServer
  require Logger

  alias Hueworks.Control.Bootstrap.HomeAssistant
  alias Hueworks.Control.Bootstrap.Hue
  alias Hueworks.Control.Bootstrap.Z2M
  alias Hueworks.Control.GroupState
  alias Hueworks.Control.LightStateSemantics
  alias Phoenix.PubSub

  @table :hueworks_control_state
  @observed_at_table :hueworks_control_state_observed_at
  @topic "control_state"

  @type entity_type :: atom()
  @type entity_id :: term()
  @type state_map :: map()

  @spec start_link(term()) :: GenServer.on_start()

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @impl true
  def init(_state) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table)
    end

    if :ets.whereis(@observed_at_table) != :undefined do
      :ets.delete(@observed_at_table)
    end

    :ets.new(@table, [:named_table, :public, read_concurrency: true, write_concurrency: true])
    :ets.new(@observed_at_table, [:named_table, :public, read_concurrency: true])

    state = %{bootstrap_ref: nil, bootstrap_pid: nil}

    if Hueworks.RuntimeIO.disabled?() do
      {:ok, state}
    else
      {:ok, state, {:continue, :bootstrap}}
    end
  end

  @spec get(entity_type(), entity_id()) :: state_map() | nil
  def get(type, id) do
    case lookup(@table, {type, id}) do
      [{_key, state}] -> state
      [] -> nil
    end
  end

  # Only accepted bridge frames contribute here. A member projection must
  # neither manufacture a report nor advance the time of the last one.
  def group_report(id), do: get(:group_report, id)

  # A report with no readable state (Home Assistant's `unavailable`, a Hue event carrying no
  # power, level, or color) is no observation: it leaves the state, its observation
  # version, and its timestamp alone and broadcasts nothing.
  @spec put(entity_type(), entity_id(), state_map()) :: state_map()
  def put(type, id, attrs) when is_map(attrs) and map_size(attrs) == 0 do
    get(type, id) || %{}
  end

  def put(type, id, attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:put, type, id, attrs})
  end

  def project_group(id, members, complete?, opts \\ []) do
    GenServer.call(__MODULE__, {:project_group, id, members, complete?, opts})
  end

  def put_if_unobserved_since(type, id, attrs, version) when is_map(attrs) do
    GenServer.call(__MODULE__, {:put_if_unobserved_since, type, id, attrs, version})
  end

  def report_version(:group, id), do: observation_version(:group_report, id)
  def report_version(:light, id), do: observation_version(:light, id)

  def observation_version(type, id) do
    case lookup(@observed_at_table, {type, id}) do
      [{_key, _timestamp, version}] -> version
      [] -> nil
    end
  end

  def observed_at(type, id) do
    case lookup(@observed_at_table, {type, id}) do
      [{_key, timestamp, _version}] -> timestamp
      [] -> nil
    end
  end

  @spec refresh() :: :ok
  def refresh do
    GenServer.cast(__MODULE__, :refresh)
  end

  @impl true
  def handle_continue(:bootstrap, state) do
    {:noreply, start_bootstrap(state)}
  end

  @impl true
  def handle_cast(:refresh, state) do
    if Hueworks.RuntimeIO.disabled?() do
      {:noreply, state}
    else
      {:noreply, start_bootstrap(state)}
    end
  end

  @impl true
  def handle_call({:put_if_unobserved_since, type, id, attrs, version}, _from, state) do
    result =
      if report_version(type, id) == version do
        {:ok, merge_and_store({type, id}, attrs)}
      else
        :superseded
      end

    {:reply, result, state}
  end

  def handle_call({:project_group, id, members, complete?, opts}, _from, state) do
    version = Keyword.get(opts, :report_version, :any)
    current = get(:group, id) || %{}

    report =
      if version == :any or version == report_version(:group, id) do
        Keyword.get(opts, :report, %{})
      else
        %{}
      end

    case GroupState.project(current, members, complete?) do
      nil when report == %{} -> :ok
      projected -> store_group(id, projected || current, report)
    end

    {:reply, :ok, state}
  end

  def handle_call({:put, type, id, attrs}, _from, state) do
    key = {type, id}

    updated = merge_and_store(key, attrs)
    {:reply, updated, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{bootstrap_ref: ref} = state) do
    if reason != :normal, do: Logger.warning("Control state bootstrap exited: #{inspect(reason)}")
    {:noreply, %{state | bootstrap_ref: nil, bootstrap_pid: nil}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_pid(state.bootstrap_pid) and Process.alive?(state.bootstrap_pid) do
      Process.exit(state.bootstrap_pid, :shutdown)
    end

    :ok
  end

  defp do_bootstrap do
    bootstrap_modules()
    |> Enum.each(&run_bootstrap_module/1)

    :ok
  end

  defp start_bootstrap(%{bootstrap_ref: ref} = state) when not is_nil(ref), do: state

  defp start_bootstrap(state) do
    {pid, ref} =
      spawn_monitor(fn ->
        _ = do_bootstrap()
      end)

    %{state | bootstrap_pid: pid, bootstrap_ref: ref}
  end

  defp bootstrap_modules do
    Application.get_env(
      :hueworks,
      :control_state_bootstrap_modules,
      [Hue, HomeAssistant, Z2M]
    )
  end

  defp run_bootstrap_module(spec) do
    case spec do
      module when is_atom(module) -> module.run()
      {module, arg} when is_atom(module) -> module.run(arg)
    end
  rescue
    error ->
      Logger.error("""
      Control state bootstrap failed in #{inspect(spec)}: #{Exception.message(error)}
      #{Exception.format_stacktrace(__STACKTRACE__)}
      """)
  end

  defp merge_and_store({:group, id}, report) do
    store_group(id, get(:group, id) || %{}, report)
  end

  defp merge_and_store({kind, id} = key, attrs) do
    store(key, LightStateSemantics.merge_state(get(kind, id) || %{}, attrs))
  end

  # A member can fill a gap, never outvote the bridge. Merge color as a mode:
  # a reported xy pair must also displace an inferred Kelvin and vice versa.
  defp store_group(id, projected, report) do
    direct = LightStateSemantics.merge_state(group_report(id) || %{}, report)
    observed = LightStateSemantics.merge_state(projected, direct)
    reports = if report == %{}, do: [], else: [{{:group_report, id}, direct}]
    store({:group, id}, observed, reports)
  end

  defp store(key, updated, reports \\ []) do
    now = DateTime.utc_now()
    entries = [{key, updated} | reports]
    :ets.insert(@table, entries)
    :ets.insert(@observed_at_table, Enum.map(entries, fn {k, _} -> {k, now, make_ref()} end))
    broadcast_update(key, updated)
    updated
  end

  defp broadcast_update({type, id}, state) do
    PubSub.broadcast(Hueworks.PubSub, @topic, {:control_state, type, id, state})
  end

  # The tables exist only while the owning process is alive; a reader that runs while it is
  # down or restarting gets a miss instead of an `ArgumentError`.
  defp lookup(table, key) do
    if :ets.whereis(table) == :undefined, do: [], else: :ets.lookup(table, key)
  end
end
