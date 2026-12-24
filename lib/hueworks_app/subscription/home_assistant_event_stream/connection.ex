defmodule Hueworks.Subscription.HomeAssistantEventStream.Connection do
  @moduledoc false

  use WebSockex

  require Logger

  alias Hueworks.ExternalScenes
  alias Hueworks.HomeAssistant.Host
  alias Hueworks.HomeAssistant.TokenProvider
  alias Hueworks.Control.{GroupState, ImportRefresh, Indexes, StateParser}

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
    case TokenProvider.token_for(bridge.id) do
      {:ok, token} ->
        state = %{
          bridge: bridge,
          token: token,
          next_id: 1,
          pending_subscriptions: ["state_changed", "call_service"],
          lights: %{},
          groups: %{},
          group_members: %{},
          groups_by_light: %{},
          last_refresh_at: 0
        }

        websockex.start_link(Host.websocket_url(bridge.host, "/api/websocket"), __MODULE__, state,
          async: true
        )

      {:error, reason} = error ->
        Logger.warning("HA events unavailable for #{bridge.name} (#{bridge.host}): #{reason}")
        error
    end
  end

  @impl true
  def handle_connect(_conn, state) do
    state = refresh_indexes(state)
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

      {:ok, %{"type" => "result", "id" => id, "success" => success}} when is_boolean(success) ->
        subscription_result(id, success, state)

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

  defp subscription_result(id, success, %{awaiting: {id, event_type}} = state) do
    state = Map.delete(state, :awaiting)

    case {success, event_type} do
      {true, "state_changed"} ->
        ImportRefresh.stream_ready(state.bridge.id)
        subscribe_next_event_type(state)

      {true, _} ->
        subscribe_next_event_type(state)

      {false, _} ->
        Logger.warning("HA rejected #{event_type} subscription for bridge #{state.bridge.id}")
        # Scene calls are optional. Don't tear down a working state feed.
        if event_type == "state_changed", do: {:close, state}, else: {:ok, state}
    end
  end

  defp subscription_result(_id, _success, state), do: {:ok, state}

  defp subscribe_events(state, event_type) do
    {id, state} = next_id(state)
    payload = %{"id" => id, "type" => "subscribe_events", "event_type" => event_type}
    {:reply, {:text, Jason.encode!(payload)}, Map.put(state, :awaiting, {id, event_type})}
  end

  defp handle_event(
         %{
           "event_type" => "state_changed",
           "data" => %{"entity_id" => id, "new_state" => report}
         },
         state
       )
       when is_binary(id) and is_map(report) do
    state = maybe_refresh_indexes(state, id)

    case {state.lights[id], state.groups[id]} do
      {%{} = light, _} ->
        GroupState.observe_light(state, light.id, StateParser.home_assistant_state(report, light))

      {nil, %{} = group} ->
        update = StateParser.home_assistant_state(report, group)
        if update != %{}, do: GroupState.refresh_group(state, id, report: update)

      _ ->
        :ok
    end

    state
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
    cond do
      Indexes.stale?(state, state.bridge.id) -> refresh_indexes(state)
      Map.has_key?(state.lights, entity_id) or Map.has_key?(state.groups, entity_id) -> state
      true -> refresh_indexes_if_due(state)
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
    state
    |> Map.merge(Indexes.observation_indexes(state.bridge.id, :ha))
    |> Map.put(:last_refresh_at, System.monotonic_time(:millisecond))
  end

  defp refresh_due?(_now, last_refresh_at) when last_refresh_at in [nil, 0], do: true
  defp refresh_due?(now, last_refresh_at), do: now - last_refresh_at > @refresh_interval_ms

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
