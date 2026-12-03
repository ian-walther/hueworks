defmodule Hueworks.HomeAssistant.Export do
  @moduledoc false

  use GenServer

  require Logger

  alias Hueworks.ActiveScenes
  alias Hueworks.DomainEvents
  alias Hueworks.HomeAssistant.Export.Config
  alias Hueworks.HomeAssistant.Export.Connection
  alias Hueworks.HomeAssistant.Export.ServerState
  alias Hueworks.HomeAssistant.Export.Lifecycle
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Router
  alias Hueworks.Instance
  alias Hueworks.Schemas.{Area, Group, Light, PresenceInput, Scene}
  alias Phoenix.PubSub

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  def reload do
    maybe_cast(:reload)
  end

  def refresh_all_scenes do
    maybe_cast(:refresh_all_scenes)
  end

  def refresh_area(area_id) when is_integer(area_id) do
    maybe_cast({:refresh_area, area_id})
  end

  def refresh_area_select(area_id) when is_integer(area_id) do
    maybe_cast({:refresh_area_select, area_id})
  end

  def refresh_light(%Light{id: light_id}), do: refresh_light(light_id)

  def refresh_light(light_id) when is_integer(light_id) do
    maybe_cast({:refresh_light, light_id})
  end

  def refresh_group(%Group{id: group_id}), do: refresh_group(group_id)

  def refresh_group(group_id) when is_integer(group_id) do
    maybe_cast({:refresh_group, group_id})
  end

  def refresh_presence_input(%PresenceInput{id: input_id}), do: refresh_presence_input(input_id)

  def refresh_presence_input(input_id) when is_integer(input_id) do
    maybe_cast({:refresh_presence_input, input_id})
  end

  def refresh_presence_inputs_for_area(area_id) when is_integer(area_id) do
    maybe_cast({:refresh_presence_inputs_for_area, area_id})
  end

  def remove_light(%Light{id: light_id}), do: remove_light(light_id)

  def remove_light(light_id) when is_integer(light_id) do
    maybe_cast({:remove_light, light_id})
  end

  def remove_group(%Group{id: group_id}), do: remove_group(group_id)

  def remove_group(group_id) when is_integer(group_id) do
    maybe_cast({:remove_group, group_id})
  end

  def remove_presence_input(%PresenceInput{id: input_id}), do: remove_presence_input(input_id)

  def remove_presence_input(input_id) when is_integer(input_id) do
    maybe_cast({:remove_presence_input, input_id})
  end

  def refresh_scene(%Scene{id: scene_id}), do: refresh_scene(scene_id)

  def refresh_scene(scene_id) when is_integer(scene_id) do
    maybe_cast({:refresh_scene, scene_id})
  end

  def remove_scene(%Scene{id: scene_id}), do: remove_scene(scene_id)

  def remove_scene(scene_id) when is_integer(scene_id) do
    maybe_cast({:remove_scene, scene_id})
  end

  def remove_area(%Area{id: area_id, ha_scene_select_identifier: identifier})
      when is_integer(area_id) and is_binary(identifier) do
    maybe_cast({:remove_area, area_id, identifier})
  end

  def client_id do
    "hwhaexp-#{Instance.slug()}"
  end

  @doc """
  Whether the export is connected, named after `HomeKit.runtime_status/0`: `:disabled` when
  the process is not running or the export is off, `:connected` once the server has handled
  `:mqtt_connected` for its current client (and no drop since), `:disconnected` otherwise.
  """
  def runtime_status do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(pid, :runtime_status, 1_000)
        catch
          :exit, {:noproc, _call} -> :disabled
          :exit, _reason -> :disconnected
        end

      _ ->
        :disabled
    end
  end

  def export_config do
    Config.export_config()
  end

  @impl true
  def init(_state) do
    PubSub.subscribe(Hueworks.PubSub, "control_state")
    PubSub.subscribe(Hueworks.PubSub, ActiveScenes.topic())
    PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())
    {:ok, ServerState.new(), {:continue, :configure}}
  end

  @impl true
  def handle_continue(:configure, state) do
    {:noreply, state |> configure() |> announce_status(state)}
  end

  @impl true
  def handle_call(:runtime_status, _from, %ServerState{} = state) do
    {:reply, runtime_status(state), state}
  end

  @impl true
  def handle_cast(:reload, state) do
    {:noreply, state |> configure() |> announce_status(state)}
  end

  def handle_cast(message, state) do
    {:noreply, Lifecycle.handle_cast(message, state, &publish/3)}
  end

  # Reports and messages count only when they come from the client the export holds now
  # (its token); anything from a client it has stopped or replaced is ignored. An accepted
  # login does not by itself make the connection good, so the retry backoff is not reset
  # here; see the DOWN clause.
  #
  # A client's first connection has no subscription the broker could replay before the
  # export's deletes. A Tortoise client that reconnects in place after a drop resubscribes
  # by itself straight after the CONNACK, before those deletes, so a retained command is
  # replayed; the export then holds back every command until its own subscription is
  # acknowledged (`commands_held?`). The replay arrives first: the connection's report and
  # the replay both come from the client's handler, in that order, and the broker answers
  # the earlier SUBSCRIBE before the export's.
  @impl true
  def handle_info({:mqtt_connected, connection_client_id, token}, state) do
    if current_client?(state, token) do
      connected = %{
        state
        | connected_at: System.monotonic_time(:millisecond),
          commands_held?: state.connected_once?,
          connected_once?: true
      }

      {:noreply,
       connection_client_id
       |> Lifecycle.handle_connected(connected, client_id(), &publish/3)
       |> announce_status(state)}
    else
      {:noreply, state}
    end
  end

  # The client lost its broker and is reconnecting; it reports up again when it is back.
  def handle_info({:mqtt_disconnected, connection_client_id, token}, state) do
    if connection_client_id == client_id() and current_client?(state, token),
      do: {:noreply, %{state | connected?: false} |> announce_status(state)},
      else: {:noreply, state}
  end

  # The result of the subscription the current connection made on connect. Once it is
  # acknowledged, held commands are let through again. A refused one stops the client,
  # which the monitor handles. One that timed out leaves the client up with no
  # subscription, reporting "Connected" while it can receive no command, so the client is
  # replaced.
  def handle_info(
        {{Tortoise, _client_id}, ref, result},
        %ServerState{subscription_ref: ref} = state
      )
      when is_reference(ref) do
    cleared = %{state | subscription_ref: nil}

    case result do
      :ok ->
        {:noreply, %{cleared | commands_held?: false}}

      {:error, :timeout} ->
        Logger.warning("Home Assistant export MQTT subscription timed out; starting a new client")
        {:noreply, cleared |> replace_client() |> announce_status(state)}

      _refused ->
        {:noreply, cleared}
    end
  end

  # The export client stopped (a ping timeout, a refused login, a broker that went away).
  # Clear it so every liveness check sees it gone, and start a replacement after a delay.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %ServerState{connection_monitor: ref} = state
      ) do
    Logger.warning("Home Assistant export MQTT connection stopped: #{inspect(reason)}")

    stopped =
      %{
        state
        | connection_pid: nil,
          connection_monitor: nil,
          settings_session: nil,
          connected?: false,
          client_token: nil
      }
      |> reset_retry_if_proved_good()
      |> Map.put(:connected_at, nil)

    {:noreply, stopped |> schedule_retry() |> announce_status(state)}
  end

  def handle_info(:retry_connection, %ServerState{} = state) do
    cleared = %{state | retry_timer: nil}

    if is_nil(cleared.connection_pid) do
      {:noreply, cleared |> configure() |> announce_status(state)}
    else
      {:noreply, cleared}
    end
  end

  # An empty MQTT payload is a retained-message deletion, never a command.
  def handle_info({:mqtt_message, _token, _topic_levels, nil}, state), do: {:noreply, state}

  def handle_info({:mqtt_message, token, topic_levels, payload}, %ServerState{} = state) do
    if current_client?(state, token) and not held_command?(state, topic_levels) and
         Config.export_enabled?(state.config) do
      Router.dispatch(topic_levels, payload, state, &publish/3)
    end

    {:noreply, state}
  end

  def handle_info({:control_state, kind, id, _control_state}, state)
      when kind in [:light, :group] do
    {:noreply, Lifecycle.handle_control_state(kind, id, state, &publish/3)}
  end

  def handle_info({:active_scene_updated, area_id, _scene_id}, state) when is_integer(area_id) do
    {:noreply, handle_sync(state, {:refresh_area_select, area_id})}
  end

  def handle_info({:scene_saved, %Scene{id: scene_id, area_id: area_id}}, state) do
    state =
      state
      |> handle_sync({:refresh_scene, scene_id})
      |> handle_sync({:refresh_area, area_id})

    {:noreply, state}
  end

  def handle_info({:scene_deleted, %Scene{id: scene_id, area_id: area_id}}, state) do
    state =
      state
      |> handle_sync({:remove_scene, scene_id})
      |> handle_sync({:refresh_area, area_id})

    {:noreply, state}
  end

  def handle_info({:presence_input_changed, %PresenceInput{id: input_id}}, state) do
    {:noreply, handle_sync(state, {:refresh_presence_input, input_id})}
  end

  def handle_info({:presence_input_deleted, input_id}, state) when is_integer(input_id) do
    {:noreply, handle_sync(state, {:remove_presence_input, input_id})}
  end

  def handle_info({:global_settings_changed, fields}, state) when is_list(fields) do
    {:noreply, Lifecycle.handle_settings_changed(fields, state, &publish/3)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc """
  The PubSub topic on which the export broadcasts `{:ha_export_status, status}` whenever
  `runtime_status/0` would answer differently: its current client connects, drops, or
  stops, or the export is reconfigured.
  """
  def status_topic, do: "ha_export_status"

  defp announce_status(%ServerState{} = new_state, %ServerState{} = old_state) do
    status = runtime_status(new_state)

    if status != runtime_status(old_state) do
      PubSub.broadcast(Hueworks.PubSub, status_topic(), {:ha_export_status, status})
    end

    new_state
  end

  # Only the command topics the export deletes on connect are held after a reconnect;
  # settings commands keep their own session rule, which rejects a replayed one as stale.
  defp held_command?(%ServerState{commands_held?: true}, topic_levels),
    do: is_nil(Messages.command_setting_field(topic_levels))

  defp held_command?(_state, _topic_levels), do: false

  defp current_client?(%ServerState{client_token: token}, token) when is_reference(token),
    do: true

  defp current_client?(_state, _token), do: false

  defp runtime_status(%ServerState{config: config, connected?: connected?}) do
    cond do
      not Config.export_enabled?(config) -> :disabled
      connected? -> :connected
      true -> :disconnected
    end
  end

  defp configure(state) do
    state
    |> Lifecycle.configure(export_config(), client_id(), &publish/3)
    |> then(fn state ->
      if is_nil(state.connection_pid), do: schedule_retry(state), else: state
    end)
  end

  @retry_base_ms 1_000
  @retry_max_ms 30_000

  defp schedule_retry(%ServerState{retry_timer: timer} = state) when not is_nil(timer), do: state

  defp schedule_retry(%ServerState{} = state) do
    if Config.export_enabled?(state.config) do
      timer = Process.send_after(self(), :retry_connection, retry_delay(state))
      %{state | retry_timer: timer, retry_attempt: min(state.retry_attempt + 1, 5)}
    else
      state
    end
  end

  defp retry_delay(state),
    do: min(@retry_base_ms * Integer.pow(2, state.retry_attempt), @retry_max_ms)

  # A client that stayed connected at least as long as the longest wait (`@retry_max_ms`)
  # proved the connection good, so the next attempt starts again from the base delay. A
  # broker that accepts the login and then drops the client sooner (a denied subscription,
  # a second client with the same ID) keeps growing the delay, up to that ceiling.
  defp reset_retry_if_proved_good(%ServerState{connected_at: nil} = state), do: state

  defp reset_retry_if_proved_good(%ServerState{connected_at: connected_at} = state) do
    if System.monotonic_time(:millisecond) - connected_at >= @retry_max_ms,
      do: %{state | retry_attempt: 0},
      else: state
  end

  defp replace_client(state) do
    %{state | connected?: false}
    |> reset_retry_if_proved_good()
    |> Lifecycle.drop_connection()
    |> Map.put(:connected_at, nil)
    |> schedule_retry()
  end

  defp handle_sync(state, message) do
    Lifecycle.handle_cast(message, state, &publish/3)
  end

  defp publish(topic, payload, opts) do
    Connection.publish(client_id(), topic, payload, opts)
  end

  defp maybe_cast(message) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        GenServer.cast(pid, message)

      _ ->
        :ok
    end
  end
end
