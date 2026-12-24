defmodule Hueworks.Control.State do
  @moduledoc """
  Shared in-memory control state backed by ETS.
  """

  use GenServer
  alias Hueworks.Control.GroupState
  alias Hueworks.Control.ImportRefresh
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

    # Cold start is covered by the coordinator's own recovery. If only
    # this store restarted, all four streams need fresh observations.
    ImportRefresh.observe_all(:restart)
    {:ok, nil}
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
  def refresh, do: ImportRefresh.observe_all(:manual)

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
    accept? = version == :any or version == report_version(:group, id)

    if accept? or Keyword.get(opts, :members_changed, false) do
      report = if accept?, do: Keyword.get(opts, :report, %{}), else: %{}
      current = get(:group, id) || %{}

      case GroupState.project(current, members, complete?) do
        nil when report == %{} -> :ok
        projected -> store_group(id, projected || current, report)
      end
    end

    {:reply, :ok, state}
  end

  def handle_call({:put, type, id, attrs}, _from, state) do
    key = {type, id}

    updated = merge_and_store(key, attrs)
    {:reply, updated, state}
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
