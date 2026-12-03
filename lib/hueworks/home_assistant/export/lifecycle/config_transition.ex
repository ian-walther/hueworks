defmodule Hueworks.HomeAssistant.Export.Lifecycle.ConfigTransition do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Connection
  alias Hueworks.HomeAssistant.Export.Config
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.ServerState
  alias Hueworks.HomeAssistant.Export.Sync

  def configure(%ServerState{} = state, config, client_id, publish_fun)
      when is_map(config) and is_binary(client_id) and is_function(publish_fun, 3) do
    state = maybe_unpublish_removed_entities(state, config, publish_fun)

    cond do
      not Config.export_enabled?(config) ->
        state
        |> publish_availability_if_connected("offline", publish_fun)
        |> stop_connection()
        |> reset_retry()
        |> Map.put(:config, config)

      Config.same_config?(state.config, config) and Connection.alive?(state.connection_pid) ->
        %{state | config: config}

      true ->
        state
        |> publish_availability_if_connected("offline", publish_fun)
        |> stop_connection()
        |> reset_retry_on_change(config)
        |> start_connection(config, client_id)
    end
  end

  # A configuration change starts the retry backoff over: a pending retry from the old
  # configuration is cancelled, so a new connection that fails waits the base delay, and a
  # disabled export is not reconfigured by a timer set before it was disabled. A retry of
  # the same configuration keeps its backoff.
  defp reset_retry_on_change(state, config) do
    if Config.same_config?(state.config, config), do: state, else: reset_retry(state)
  end

  defp reset_retry(%ServerState{retry_timer: nil} = state), do: %{state | retry_attempt: 0}

  defp reset_retry(%ServerState{retry_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | retry_timer: nil, retry_attempt: 0}
  end

  # Tombstones go out under the previous config: for each kind that is being turned off,
  # and, when the discovery prefix changes on a connected client, for everything it
  # published under the old prefix, which nothing could remove afterwards.
  defp maybe_unpublish_removed_entities(
         %ServerState{config: previous} = state,
         config,
         publish_fun
       ) do
    if Connection.alive?(state.connection_pid) and is_map(previous) do
      moved? = state.connected? and previous.discovery_prefix != config.discovery_prefix
      unpublish_removed_entities(previous, config, moved?, publish_fun)
    end

    state
  end

  defp unpublish_removed_entities(previous, config, moved?, publish_fun) do
    [
      {&Config.scenes_enabled?/1, &Sync.unpublish_all_scenes/2},
      {&Config.area_selects_enabled?/1, &Sync.unpublish_all_area_selects/2},
      {&Config.lights_enabled?/1, &Sync.unpublish_all_light_entities/2},
      {&Config.export_enabled?/1, &Sync.unpublish_all_presence_inputs/2},
      {&Config.export_enabled?/1, &Sync.unpublish_settings/2}
    ]
    |> Enum.each(fn {enabled?, unpublish} ->
      if enabled?.(previous) and (moved? or not enabled?.(config)),
        do: unpublish.(publish_fun, previous)
    end)
  end

  # Each client gets a token of its own; the export accepts reports and messages only from
  # the client whose token it holds.
  defp start_connection(state, config, client_id) do
    token = make_ref()

    case Connection.start(client_id, self(), config, Config.command_topic_filters(), token) do
      # The client is a temporary child: nothing restarts it, so the exporter monitors it
      # and starts a replacement itself when it stops.
      {:ok, pid} ->
        %{
          state
          | config: config,
            connection_pid: pid,
            connection_monitor: Process.monitor(pid),
            client_token: token,
            connected_once?: false,
            commands_held?: false
        }

      {:error, reason} ->
        _ = reason
        %{state | config: config, connection_pid: nil, connection_monitor: nil, client_token: nil}
    end
  end

  @doc "Stops the current client and forgets it, keeping the configuration."
  def drop_connection(%ServerState{} = state), do: stop_connection(state)

  defp stop_connection(%ServerState{connection_pid: nil} = state),
    do:
      %{
        state
        | settings_session: nil,
          connected?: false,
          connected_at: nil,
          client_token: nil,
          subscription_ref: nil
      }
      |> demonitor()

  defp stop_connection(%ServerState{connection_pid: pid} = state) do
    state = demonitor(state)
    _ = Connection.stop(pid)

    %{
      state
      | connection_pid: nil,
        settings_session: nil,
        connected?: false,
        connected_at: nil,
        client_token: nil,
        subscription_ref: nil
    }
  end

  defp demonitor(%ServerState{connection_monitor: nil} = state), do: state

  defp demonitor(%ServerState{connection_monitor: ref} = state) do
    Process.demonitor(ref, [:flush])
    %{state | connection_monitor: nil}
  end

  defp publish_availability_if_connected(state, value, publish_fun) do
    if Connection.alive?(state.connection_pid) do
      :ok = publish_fun.(Messages.availability_topic(), value, retain: true)
    end

    state
  end
end
