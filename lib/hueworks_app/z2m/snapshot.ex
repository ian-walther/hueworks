defmodule Hueworks.Z2M.Snapshot do
  @moduledoc false

  alias Hueworks.Control.Z2MConfig

  @snapshot_timeout 8_000

  def fetch(config) do
    topics = topics(config.base_topic)
    required_topics = [topics.devices, topics.groups]
    subscribe_topics = required_topics ++ [topics.info]

    case fetch_topics(config, required_topics, subscribe_topics) do
      {:ok, payloads} ->
        {:ok,
         %{
           bridge_info: Map.get(payloads, topics.info),
           devices: Map.fetch!(payloads, topics.devices),
           groups: Map.fetch!(payloads, topics.groups)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp topics(base_topic) do
    %{
      devices: "#{base_topic}/bridge/devices",
      groups: "#{base_topic}/bridge/groups",
      info: "#{base_topic}/bridge/info"
    }
  end

  defp fetch_topics(config, required_topics, subscribe_topics) do
    client_id = "hueworks_z2m_snapshot_#{System.unique_integer([:positive])}"

    start_opts =
      [
        client_id: client_id,
        handler: {Hueworks.Z2M.Snapshot.Handler, [self()]},
        server:
          {Tortoise.Transport.Tcp, host: String.to_charlist(config.host), port: config.port},
        subscriptions: Enum.map(subscribe_topics, &{&1, 0})
      ]
      |> Keyword.merge(Z2MConfig.tortoise_auth_opts(config))

    with {:ok, pid} <- Hueworks.Mqtt.ConnectionSupervisor.start_child(start_opts) do
      try do
        await_topics(
          MapSet.new(required_topics),
          MapSet.new(subscribe_topics),
          %{},
          %{deadline: deadline(), connected?: false, broker: "#{config.host}:#{config.port}"}
        )
      after
        Hueworks.Mqtt.ConnectionSupervisor.terminate_child(pid)
      end
    else
      {:error, reason} -> {:error, format_error(reason)}
      other -> {:error, format_error(other)}
    end
  end

  # `wait` carries the deadline and whether the connection ever came up. Tortoise does not
  # pass the connect reason to the handler, so "never connected" is all that can be told
  # apart from "connected, but nothing under this base topic".
  defp await_topics(pending, subscribed_topics, payloads, wait) do
    if MapSet.size(pending) == 0 do
      {:ok, payloads}
    else
      remaining = max(0, wait.deadline - System.monotonic_time(:millisecond))

      if remaining == 0 do
        {:error, timeout_message(pending, wait)}
      else
        receive do
          {:z2m_connection, :up} ->
            await_topics(pending, subscribed_topics, payloads, %{wait | connected?: true})

          {:z2m_connection, _status} ->
            await_topics(pending, subscribed_topics, payloads, wait)

          {:z2m_message, topic, raw_payload} ->
            handle_message(topic, raw_payload, pending, subscribed_topics, payloads, wait)
        after
          remaining -> {:error, timeout_message(pending, wait)}
        end
      end
    end
  end

  defp handle_message(topic, raw_payload, pending, subscribed_topics, payloads, wait) do
    if MapSet.member?(subscribed_topics, topic) do
      case Jason.decode(IO.iodata_to_binary(raw_payload)) do
        {:ok, decoded} ->
          await_topics(
            MapSet.delete(pending, topic),
            subscribed_topics,
            Map.put(payloads, topic, decoded),
            wait
          )

        {:error, reason} ->
          if MapSet.member?(pending, topic) do
            {:error, "invalid JSON on #{topic}: #{inspect(reason)}"}
          else
            await_topics(pending, subscribed_topics, payloads, wait)
          end
      end
    else
      await_topics(pending, subscribed_topics, payloads, wait)
    end
  end

  defp timeout_message(_pending, %{connected?: false, broker: broker}) do
    "could not connect to the MQTT broker at #{broker}. " <>
      "Check the broker host and port, then retry."
  end

  defp timeout_message(pending, _wait), do: missing_topics_message(pending)

  defp missing_topics_message(pending) do
    missing =
      pending
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.join(", ")

    "timed out waiting for MQTT snapshot topics: #{missing}"
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @snapshot_timeout

  defp format_error({:error, reason}), do: format_error(reason)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end

defmodule Hueworks.Z2M.Snapshot.Handler do
  @moduledoc false

  use Tortoise.Handler

  def init([owner]) when is_pid(owner), do: {:ok, owner}

  def connection(status, owner) do
    send(owner, {:z2m_connection, status})
    {:ok, owner}
  end

  def subscription(_status, _topic_filter, owner), do: {:ok, owner}

  def handle_message(topic_levels, payload, owner) do
    send(owner, {:z2m_message, Enum.join(topic_levels, "/"), payload})
    {:ok, owner}
  end

  def terminate(_reason, _owner), do: :ok
end
