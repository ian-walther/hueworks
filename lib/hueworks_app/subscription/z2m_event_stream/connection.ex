defmodule Hueworks.Subscription.Z2MEventStream.Connection do
  @moduledoc false

  alias Hueworks.Control.Z2MConfig
  alias Hueworks.Mqtt.ConnectionSupervisor
  alias Hueworks.Schemas.Bridge

  # Tortoise owns the handler process and exposes no handler-refresh callback.
  # Terminate its supervised child before replacing it, preserving the client ID.
  def refresh(pid, bridge) do
    tree = registered(Tortoise.Connection.Supervisor, subscription_client_id(bridge.id))
    monitor = if tree, do: Process.monitor(tree)

    try do
      with :ok <- ConnectionSupervisor.terminate_child(pid),
           :ok <- await_tree_shutdown(monitor) do
        start_link(bridge)
      end
    after
      if monitor, do: Process.demonitor(monitor, [:flush])
    end
  end

  def start_link(%Bridge{} = bridge) do
    client_id = subscription_client_id(bridge.id)

    # Tortoise's linked handler subtree can outlive the connection briefly. Its
    # already-started fallback would silently reuse the old handler's indexes.
    if registered(Tortoise.Connection.Supervisor, client_id) &&
         is_nil(registered(Tortoise.Connection, client_id)) do
      {:error, :previous_connection_still_stopping}
    else
      start_connection(bridge)
    end
  end

  defp start_connection(bridge) do
    config = Z2MConfig.for_bridge(bridge)

    start_opts =
      [
        client_id: subscription_client_id(bridge.id),
        handler: {__MODULE__.Handler, [bridge.id, config.base_topic]},
        server: {Tortoise.Transport.Tcp, host: String.to_charlist(bridge.host), port: config.port}
      ]
      |> Keyword.merge(Z2MConfig.tortoise_auth_opts(config))

    case ConnectionSupervisor.start_child(start_opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  def stop(pid) when is_pid(pid), do: ConnectionSupervisor.terminate_child(pid)

  def subscription_client_id(bridge_id),
    do: Hueworks.Instance.z2m_client_id("hwz2ms", bridge_id)

  defp registered(module, client_id),
    do: GenServer.whereis(Tortoise.Registry.via_name(module, client_id))

  defp await_tree_shutdown(nil), do: :ok

  defp await_tree_shutdown(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      5_000 -> {:error, :connection_shutdown_timeout}
    end
  end

  defmodule Handler do
    @moduledoc false

    use Tortoise.Handler

    alias Hueworks.Control.GroupState
    alias Hueworks.Control.Indexes
    alias Hueworks.Control.State
    alias Hueworks.Control.StateParser
    alias Hueworks.Control.Z2MTopology
    alias Hueworks.Schemas.{Group, Light}

    @index_refresh_ms 2_000

    def init([bridge_id, base_topic]) do
      indexes = Z2MTopology.load_indexes(bridge_id)

      {:ok,
       Map.merge(indexes, %{
         bridge_id: bridge_id,
         client_id:
           Hueworks.Subscription.Z2MEventStream.Connection.subscription_client_id(bridge_id),
         base_topic: base_topic,
         base_levels: Z2MTopology.base_levels(base_topic),
         last_refresh_at: System.monotonic_time(:millisecond),
         subscriptions: [{"#{base_topic}/#", 0}],
         subscribed?: false
       })}
    end

    def connection(:up, state) do
      client_id = state.client_id

      case Tortoise.Connection.subscribe(client_id, state.subscriptions) do
        {:ok, _ref} ->
          {:ok, %{state | subscribed?: true}}

        {:error, _reason} ->
          {:ok, %{state | subscribed?: false}}
      end
    end

    def connection(:down, state), do: {:ok, %{state | subscribed?: false}}
    def connection(_status, state), do: {:ok, state}

    def subscription(_status, _topic_filter, state), do: {:ok, state}

    def handle_message(topic_levels, payload, state) do
      with entity_source_id when is_binary(entity_source_id) <-
             Z2MTopology.entity_from_topic(topic_levels, state.base_levels),
           {:ok, decoded} <- Z2MTopology.decode_state_payload(payload) do
        {:ok, handle_entity_state(entity_source_id, decoded, state)}
      else
        _ -> {:ok, state}
      end
    end

    def terminate(_reason, _state), do: :ok

    defp handle_entity_state(entity_source_id, payload, state) do
      state =
        if Indexes.version(state.bridge_id) == state.index_version, do: state, else: reload(state)

      case lookup_and_put(entity_source_id, payload, state) do
        {:hit, state} -> state
        :miss -> maybe_refresh_and_retry(entity_source_id, payload, state)
      end
    end

    defp reload(state) do
      state
      |> Map.merge(Z2MTopology.load_indexes(state.bridge_id))
      |> Map.put(:last_refresh_at, System.monotonic_time(:millisecond))
    end

    defp maybe_refresh_and_retry(entity_source_id, payload, state) do
      now = System.monotonic_time(:millisecond)

      if now - state.last_refresh_at < @index_refresh_ms do
        state
      else
        refreshed = reload(state)

        case lookup_and_put(entity_source_id, payload, refreshed) do
          {:hit, refreshed} -> refreshed
          :miss -> refreshed
        end
      end
    end

    defp lookup_and_put(entity_source_id, payload, state) do
      case Map.get(state.lights_by_source_id, entity_source_id) do
        %Light{} = light ->
          maybe_put_light(light, payload, state)
          {:hit, state}

        nil ->
          case Map.get(state.groups_by_source_id, entity_source_id) do
            %Group{} = group ->
              maybe_put_group(group, payload, state)
              {:hit, state}

            nil ->
              :miss
          end
      end
    end

    defp maybe_put_light(light, payload, state) do
      update = StateParser.z2m_state(payload, light)

      if update != %{} do
        State.put(:light, light.id, update)
        refresh_groups_for_light(light.source_id, state)
      end
    end

    defp maybe_put_group(group, payload, state) do
      update = StateParser.z2m_state(payload, group)

      if update != %{} do
        State.put(:group, group.id, update)
        refresh_group_from_members(group.source_id, state)
      end
    end

    defp refresh_groups_for_light(light_source_id, state) do
      state.group_source_ids_by_light_source_id
      |> Map.get(light_source_id, [])
      |> Enum.each(&refresh_group_from_members(&1, state))
    end

    defp refresh_group_from_members(group_source_id, state) when is_binary(group_source_id) do
      with %Group{id: group_id} <- Map.get(state.groups_by_source_id, group_source_id),
           lights when is_list(lights) <- Map.get(state.group_member_lights, group_source_id),
           derived when derived != %{} <-
             lights |> Enum.map(& &1.id) |> GroupState.derive_from_light_ids() do
        State.put(:group, group_id, derived)
      else
        _ -> :ok
      end
    end
  end
end
