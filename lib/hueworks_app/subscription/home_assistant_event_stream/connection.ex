defmodule Hueworks.Subscription.HomeAssistantEventStream.Connection do
  @moduledoc false

  use WebSockex

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ExternalScenes
  alias Hueworks.HomeAssistant.Host
  alias Hueworks.HomeAssistant.TokenProvider
  alias Hueworks.Control.{GroupState, State}
  alias Hueworks.Control.StateParser
  alias Hueworks.Repo
  alias Hueworks.Schemas.Group
  alias Hueworks.Schemas.Light

  @refresh_interval_ms 2_000
  @default_keepalive_ms 30_000
  # Kept outside the WebSockex state, which handle_frame/2 returns unchanged.
  @keepalive_key {__MODULE__, :keepalive}

  def refresh(pid, _bridge) do
    reply_to = :erlang.alias()

    try do
      WebSockex.cast(pid, {:refresh_indexes, reply_to, reply_to})

      receive do
        {^reply_to, :refreshed} -> {:ok, pid}
      after
        5_000 -> {:error, :refresh_timeout}
      end
    after
      :erlang.unalias(reply_to)
    end
  end

  @impl true
  def handle_cast({:refresh_indexes, caller, ref}, state) do
    state = refresh_indexes(state)
    send(caller, {ref, :refreshed})
    {:ok, state}
  end

  def start_link(bridge, websockex \\ WebSockex) do
    with {:ok, token} <- TokenProvider.token_for(bridge.id) do
      state = %{
        bridge: bridge,
        token: token,
        next_id: 1,
        pending_subscriptions: ["state_changed", "call_service"],
        lights: %{},
        groups: %{},
        group_members: %{},
        last_refresh_at: 0
      }

      websockex.start_link(Host.websocket_url(bridge.host, "/api/websocket"), __MODULE__, state,
        async: true
      )
    else
      {:error, reason} ->
        Logger.warning("HA events unavailable for #{bridge.name} (#{bridge.host}): #{reason}")
        {:error, reason}
    end
  end

  @impl true
  def handle_connect(_conn, state) do
    lights = load_lights(state.bridge.id)
    {groups, group_members} = load_groups(state.bridge.id, lights)

    state = %{state | lights: lights, groups: groups, group_members: group_members}

    arm_keepalive(:quiet)
    {:ok, state}
  end

  # Any frame received shows the bridge is still there.
  @impl true
  def handle_frame(frame, state) do
    rearm_keepalive()
    receive_frame(frame, state)
  end

  @impl true
  def handle_ping(ping, state) do
    rearm_keepalive()
    super(ping, state)
  end

  # A Home Assistant host that loses power can leave the socket half-open: nothing arrives
  # and nothing errors. After one quiet interval the bridge is pinged; after a second the
  # process exits so GenericEventStream starts a new connection. Exiting here closes the
  # socket at once; a close handshake would wait on a peer that never answers.
  @impl true
  def handle_info({:keepalive, token}, state) do
    case Process.get(@keepalive_key) do
      {_timer, ^token, :quiet} ->
        {id, state} = next_id(state)
        arm_keepalive(:pinged)
        {:reply, {:text, Jason.encode!(%{"id" => id, "type" => "ping"})}, state}

      {_timer, ^token, :pinged} ->
        Logger.warning(
          "HA events from #{state.bridge.name} (#{state.bridge.host}) went silent; reconnecting"
        )

        exit({:shutdown, :keepalive_timeout})

      _stale ->
        {:ok, state}
    end
  end

  def handle_info(message, state), do: super(message, state)

  defp receive_frame({:text, message}, state) do
    case Jason.decode(message) do
      {:ok, %{"type" => "auth_required"}} ->
        auth = %{"type" => "auth", "access_token" => state.token}
        {:reply, {:text, Jason.encode!(auth)}, state}

      {:ok, %{"type" => "auth_ok"}} ->
        subscribe_next_event_type(state)

      {:ok, %{"type" => "auth_invalid"}} ->
        _ = TokenProvider.refresh(state.bridge.id)
        {:close, state}

      {:ok, %{"type" => "result", "success" => true}} ->
        subscribe_next_event_type(state)

      {:ok, %{"type" => "result"}} ->
        {:ok, state}

      {:ok, %{"type" => "event", "event" => event}} ->
        {:ok, handle_event(event, state)}

      {:ok, _payload} ->
        {:ok, state}

      {:error, _reason} ->
        {:ok, state}
    end
  end

  defp subscribe_next_event_type(%{pending_subscriptions: [event_type | rest]} = state) do
    state = %{state | pending_subscriptions: rest}
    subscribe_events(state, event_type)
  end

  defp subscribe_next_event_type(state), do: {:ok, state}

  defp subscribe_events(state, event_type) do
    {id, state} = next_id(state)
    payload = %{"id" => id, "type" => "subscribe_events", "event_type" => event_type}
    {:reply, {:text, Jason.encode!(payload)}, state}
  end

  defp handle_event(%{"event_type" => "state_changed", "data" => data}, state) do
    entity_id = data["entity_id"]
    new_state = data["new_state"]

    if is_binary(entity_id) and is_map(new_state) do
      state = maybe_refresh_indexes(state, entity_id)

      case Map.get(state.lights, entity_id) do
        nil ->
          case Map.get(state.groups, entity_id) do
            nil ->
              state

            group ->
              state_update = StateParser.home_assistant_state(new_state, group)
              State.put(:group, group.id, state_update)
              project_group_from_members(state, entity_id, group.id)
              state
          end

        light ->
          State.put(:light, light.id, StateParser.home_assistant_state(new_state, light))
          state
      end
    else
      state
    end
  end

  defp handle_event(%{"event_type" => "call_service", "data" => data}, state) do
    if data["domain"] == "scene" and data["service"] == "turn_on" do
      data
      |> scene_entity_ids_from_service_data()
      |> then(&ExternalScenes.activate_home_assistant_scenes(state.bridge.id, &1))
    end

    state
  end

  defp handle_event(_event, state), do: state

  defp maybe_refresh_indexes(state, entity_id) do
    if Map.has_key?(state.lights, entity_id) or Map.has_key?(state.groups, entity_id) do
      state
    else
      refresh_indexes_if_due(state)
    end
  end

  defp refresh_indexes_if_due(state) do
    now = System.monotonic_time(:millisecond)
    last_refresh_at = Map.get(state, :last_refresh_at)

    if refresh_due?(now, last_refresh_at) do
      refresh_indexes(state)
    else
      state
    end
  end

  defp refresh_indexes(state) do
    lights = load_lights(state.bridge.id)
    {groups, group_members} = load_groups(state.bridge.id, lights)

    %{
      state
      | lights: lights,
        groups: groups,
        group_members: group_members,
        last_refresh_at: System.monotonic_time(:millisecond)
    }
  end

  defp refresh_due?(_now, last_refresh_at) when last_refresh_at in [nil, 0], do: true
  defp refresh_due?(now, last_refresh_at), do: now - last_refresh_at > @refresh_interval_ms

  # A group report is the group's own state. Members' observed state comes only from their
  # own reports; once they have any, the group's state is the projection derived from them.
  defp project_group_from_members(state, entity_id, group_id) do
    light_ids = Map.get(state.group_members, entity_id, [])

    case GroupState.derive_from_light_ids(light_ids) do
      derived when derived != %{} -> State.put(:group, group_id, derived)
      _ -> :ok
    end
  end

  defp scene_entity_ids_from_service_data(%{"service_data" => service_data})
       when is_map(service_data) do
    direct_ids = normalize_entity_ids(service_data["entity_id"])

    target_ids =
      service_data |> Map.get("target", %{}) |> Map.get("entity_id") |> normalize_entity_ids()

    Enum.uniq(direct_ids ++ target_ids)
  end

  defp scene_entity_ids_from_service_data(_data), do: []

  defp normalize_entity_ids(nil), do: []
  defp normalize_entity_ids(value) when is_binary(value), do: [value]
  defp normalize_entity_ids(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp normalize_entity_ids(_value), do: []

  defp load_lights(bridge_id) do
    Repo.all(
      from(l in Light,
        where:
          l.bridge_id == ^bridge_id and l.source == :ha and l.enabled == true and
            is_nil(l.canonical_light_id)
      )
    )
    |> Enum.reduce(%{}, fn light, acc -> Map.put(acc, light.source_id, light) end)
  end

  defp load_groups(bridge_id, lights_by_source_id) do
    groups =
      Repo.all(
        from(g in Group,
          where:
            g.bridge_id == ^bridge_id and g.source == :ha and g.enabled == true and
              is_nil(g.canonical_group_id)
        )
      )

    group_map =
      Enum.reduce(groups, %{}, fn group, acc -> Map.put(acc, group.source_id, group) end)

    members_map =
      Enum.reduce(groups, %{}, fn group, acc ->
        members = get_in(group.metadata, ["members"]) || []

        light_ids =
          members
          |> Enum.map(&Map.get(lights_by_source_id, to_string(&1)))
          |> Enum.filter(&is_map/1)
          |> Enum.map(& &1.id)

        Map.put(acc, group.source_id, light_ids)
      end)

    {group_map, members_map}
  end

  defp next_id(state) do
    {state.next_id, %{state | next_id: state.next_id + 1}}
  end

  defp arm_keepalive(stage) do
    case Process.get(@keepalive_key) do
      {timer, _token, _stage} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    token = make_ref()

    interval =
      Application.get_env(:hueworks, :ha_event_stream_keepalive_ms, @default_keepalive_ms)

    timer = Process.send_after(self(), {:keepalive, token}, interval)
    Process.put(@keepalive_key, {timer, token, stage})
  end

  # Only a connection that has connected keeps a keepalive.
  defp rearm_keepalive do
    if Process.get(@keepalive_key), do: arm_keepalive(:quiet)
  end
end
