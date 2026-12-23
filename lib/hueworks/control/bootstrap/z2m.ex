defmodule Hueworks.Control.Bootstrap.Z2M do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Hueworks.Control.Bootstrap.Observations
  alias Hueworks.Control.Indexes
  alias Hueworks.Control.StateParser
  alias Hueworks.Control.Z2MConfig
  alias Hueworks.Control.Z2MTopology
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Bridge, Group, Light}

  @connection_timeout 3_000
  @subscription_timeout 3_000
  @collect_timeout 2_000

  def run do
    bridges = Repo.all(from(b in Bridge, where: b.type == :z2m and b.enabled == true))
    Enum.each(bridges, &run/1)
    :ok
  end

  def run(%Bridge{} = bridge) do
    with :ok <- Hueworks.RuntimeIO.ensure_enabled() do
      bootstrap_bridge(bridge)
    end
  end

  defp bootstrap_bridge(bridge) do
    indexes = Indexes.observation_indexes(bridge.id, :z2m)

    snapshot = Observations.capture(indexes)

    entities =
      Map.values(indexes.lights) ++ Map.values(indexes.groups)

    if entities == [] do
      :ok
    else
      config = Z2MConfig.for_bridge(bridge)
      client_id = client_id(bridge.id)

      start_opts =
        [
          client_id: client_id,
          handler: {__MODULE__.Handler, [self()]},
          server:
            {Tortoise.Transport.Tcp, host: String.to_charlist(bridge.host), port: config.port},
          subscriptions: [{"#{config.base_topic}/#", 0}]
        ]
        |> Keyword.merge(Z2MConfig.tortoise_auth_opts(config))

      # This supervisor belongs to the bootstrap task, not the long-lived MQTT
      # runtime. Even an untrappable task exit tears down its temporary client.
      {:ok, supervisor} = Tortoise.Supervisor.start_link([])

      try do
        with {:ok, _pid} <- start_connection(start_opts, supervisor),
             :ok <- await_connection(client_id),
             :ok <- await_subscription(config.base_topic),
             :ok <- request_entity_states(client_id, config.base_topic, entities) do
          snapshot =
            collect_updates(
              snapshot,
              Z2MTopology.base_levels(config.base_topic),
              MapSet.new(entities, & &1.source_id)
            )

          unless Indexes.stale?(indexes, bridge.id) do
            Observations.finish(snapshot)
          end

          :ok
        end
      after
        Supervisor.stop(supervisor)
      end
    end
  end

  defp start_connection(start_opts, supervisor) do
    case supervisor_module().start_child(
           supervisor,
           Hueworks.Mqtt.ConnectionSupervisor.temporary(start_opts)
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_connection(client_id) do
    case connection_module().connection(client_id, timeout: @connection_timeout) do
      {:ok, _socket} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_subscription(base_topic) do
    topic_filter = "#{base_topic}/#"

    receive do
      {:z2m_bootstrap_subscription, :up, ^topic_filter} ->
        :ok
    after
      @subscription_timeout ->
        {:error, :subscription_timeout}
    end
  end

  defp request_entity_states(client_id, base_topic, entities) do
    Enum.reduce_while(entities, :ok, fn entity, :ok ->
      topic = "#{base_topic}/#{entity.source_id}/get"

      case tortoise_module().publish(client_id, topic, Jason.encode!(get_payload(entity)), qos: 0) do
        :ok -> {:cont, :ok}
        {:ok, _ref} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp get_payload(entity) do
    %{"state" => "", "brightness" => ""}
    |> maybe_put_color_temp_request(entity)
  end

  defp maybe_put_color_temp_request(payload, %{supports_temp: true}) do
    payload
    |> Map.put("color_temp", "")
    |> Map.put("color_mode", "")
    |> Map.put("color", "")
  end

  defp maybe_put_color_temp_request(payload, _entity), do: payload

  defp collect_updates(snapshot, base_levels, pending) do
    deadline = System.monotonic_time(:millisecond) + @collect_timeout
    do_collect(snapshot, base_levels, pending, deadline)
  end

  defp do_collect(snapshot, base_levels, pending, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    cond do
      MapSet.size(pending) == 0 ->
        snapshot

      remaining == 0 ->
        collect_window_closed(pending, snapshot)

      true ->
        receive do
          {:z2m_bootstrap_msg, topic_levels, payload} ->
            with id when is_binary(id) <- Z2MTopology.entity_from_topic(topic_levels, base_levels),
                 true <- MapSet.member?(pending, id),
                 {:ok, decoded} <- Z2MTopology.decode_state_payload(payload),
                 {:ok, updated} <- apply_observation(snapshot, id, decoded) do
              do_collect(updated, base_levels, MapSet.delete(pending, id), deadline)
            else
              _ -> do_collect(snapshot, base_levels, pending, deadline)
            end
        after
          remaining -> collect_window_closed(pending, snapshot)
        end
    end
  end

  # A device that does not answer (switched off at the wall, out of range) leaves its
  # state unhydrated; it is not a refresh failure. Only connect, subscribe, and publish
  # failures fail the refresh.
  defp collect_window_closed(pending, snapshot) do
    Logger.info(
      "Z2M bootstrap collect window closed with #{MapSet.size(pending)} entities unanswered"
    )

    snapshot
  end

  defp apply_observation(snapshot, id, payload) do
    {entity, _version} = entry = snapshot.lights[id] || Map.fetch!(snapshot.groups, id)

    with false <- Indexes.stale?(snapshot.indexes, entity.bridge_id),
         attrs when map_size(attrs) > 0 <- StateParser.z2m_state(payload, entity) do
      case entity do
        %Light{} -> {:ok, Observations.light(snapshot, entry, attrs)}
        %Group{} -> {:ok, Observations.group(snapshot, id, attrs)}
      end
    end
  end

  defp client_id(bridge_id), do: "hwz2mb#{bridge_id}_#{System.unique_integer([:positive])}"

  defp tortoise_module do
    Application.get_env(:hueworks, :z2m_bootstrap_tortoise_module, Tortoise)
  end

  defp supervisor_module do
    Application.get_env(:hueworks, :z2m_bootstrap_tortoise_supervisor_module, Tortoise.Supervisor)
  end

  defp connection_module do
    Application.get_env(:hueworks, :z2m_bootstrap_tortoise_connection_module, Tortoise.Connection)
  end

  defmodule Handler do
    @moduledoc false

    use Tortoise.Handler

    def init([owner]) when is_pid(owner), do: {:ok, owner}

    def connection(_status, owner), do: {:ok, owner}

    def subscription(status, topic_filter, owner) do
      send(owner, {:z2m_bootstrap_subscription, status, topic_filter})
      {:ok, owner}
    end

    def handle_message(topic_levels, payload, owner) do
      send(owner, {:z2m_bootstrap_msg, topic_levels, payload})
      {:ok, owner}
    end

    def terminate(_reason, _owner), do: :ok
  end
end
