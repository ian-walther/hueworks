defmodule Hueworks.Control.Z2MClient do
  @moduledoc false

  alias Hueworks.Control.Z2MConfig

  @connection_timeout 5_000

  def request(config, entity, payload) when is_map(config) and is_map(payload) do
    topic = "#{config.base_topic}/#{entity.source_id}/set"
    encoded = Jason.encode!(payload)
    client_id = control_client_id(config.bridge_id)

    with :ok <- ensure_connection(client_id, config),
         :ok <- publish(client_id, topic, encoded) do
      :ok
    end
  end

  def control_client_id(bridge_id), do: Hueworks.Instance.z2m_client_id("hwz2mc", bridge_id)

  @doc "Closes the bridge's control client, if one was started."
  def stop(bridge_id) do
    case GenServer.whereis(Tortoise.Connection.via_name(control_client_id(bridge_id))) do
      pid when is_pid(pid) ->
        _ = Hueworks.Mqtt.ConnectionSupervisor.terminate_child(pid)
        :ok

      _ ->
        :ok
    end
  end

  defp ensure_connection(client_id, config) do
    connection_mod = connection_module()

    case connection_mod.connection(client_id, timeout: 50) do
      {:ok, _socket} ->
        :ok

      {:error, :unknown_connection} ->
        start_connection(client_id, config)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_connection(client_id, config) do
    start_opts =
      [
        client_id: client_id,
        handler: {Tortoise.Handler.Default, []},
        server: {Tortoise.Transport.Tcp, host: String.to_charlist(config.host), port: config.port}
      ]
      |> Keyword.merge(Z2MConfig.tortoise_auth_opts(config))

    case start_opts
         |> Hueworks.Mqtt.ConnectionSupervisor.temporary()
         |> supervisor_module().start_child() do
      {:ok, _pid} ->
        await_connection(client_id)

      {:error, {:already_started, _pid}} ->
        await_connection(client_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_connection(client_id) do
    case connection_module().connection(client_id, timeout: @connection_timeout) do
      {:ok, _socket} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A connection that drops between the check above and this publish is not waited for.
  defp publish(client_id, topic, payload) do
    case Hueworks.Mqtt.Publish.publish(client_id, topic, payload, [qos: 0], tortoise_module()) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp tortoise_module do
    Application.get_env(:hueworks, :z2m_tortoise_module, Tortoise)
  end

  defp supervisor_module do
    Application.get_env(
      :hueworks,
      :z2m_tortoise_supervisor_module,
      Hueworks.Mqtt.ConnectionSupervisor
    )
  end

  defp connection_module do
    Application.get_env(:hueworks, :z2m_tortoise_connection_module, Tortoise.Connection)
  end
end
