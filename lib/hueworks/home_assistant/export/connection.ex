defmodule Hueworks.HomeAssistant.Export.Connection do
  @moduledoc false

  require Logger

  alias Hueworks.Mqtt.ConnectionSupervisor
  alias Hueworks.Mqtt.Options, as: MqttOptions
  alias Hueworks.Mqtt.Publish, as: MqttPublish
  alias Hueworks.HomeAssistant.Export.Messages

  # `token` marks this client's reports for the export (see `Export.Handler`); the export
  # passes its own.
  def start(client_id, server_pid, config, topic_filters, token \\ make_ref())
      when is_pid(server_pid) do
    start_opts =
      [
        client_id: client_id,
        handler:
          {Hueworks.HomeAssistant.Export.Handler, [server_pid, client_id, topic_filters, token]},
        server:
          {Tortoise.Transport.Tcp, host: String.to_charlist(config.host), port: config.port},
        will: offline_will()
      ]
      |> MqttOptions.put_auth(config)
      |> ConnectionSupervisor.temporary()

    case supervisor_module().start_child(start_opts) do
      {:ok, pid} ->
        {:ok, pid}

      # The surviving connection's handler still reports to the exporter
      # process that started it, so it has to be replaced.
      {:error, {:already_started, pid}} ->
        _ = stop(pid)
        supervisor_module().start_child(start_opts) |> connection_result()

      {:error, reason} ->
        connection_result({:error, reason})
    end
  end

  defp connection_result({:ok, pid}), do: {:ok, pid}

  defp connection_result({:error, reason}) do
    Logger.warning("Failed to start Home Assistant export MQTT connection: #{inspect(reason)}")

    {:error, reason}
  end

  # The broker reports HueWorks offline when the connection is lost uncleanly.
  defp offline_will do
    %Tortoise.Package.Publish{
      topic: Messages.availability_topic(),
      payload: "offline",
      qos: 0,
      retain: true
    }
  end

  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    dynamic_supervisor_module().terminate_child(tortoise_supervisor_name(), pid)
  end

  # Never waits for the broker: a message for a client that is still connecting is
  # dropped, since the connect handler republishes everything once it is up.
  def publish(client_id, topic, payload, opts) when is_binary(client_id) do
    publish_opts = [qos: 0, retain: Keyword.get(opts, :retain, false)]

    case MqttPublish.publish(client_id, topic, payload, publish_opts, tortoise_module()) do
      :ok ->
        :ok

      {:error, :not_connected} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to publish Home Assistant export MQTT payload: #{inspect(reason)}")
        :ok
    end
  end

  @doc """
  Subscribes the client to the command topic filters. The export calls it on connect, after
  deleting retained commands, so the broker has nothing to replay. Answers the reference
  the result arrives under, as `{{Tortoise, client_id}, ref, result}`.
  """
  def subscribe(client_id, topic_filters) when is_binary(client_id) and topic_filters != [] do
    {:ok, _ref} = Tortoise.Connection.subscribe(client_id, Enum.map(topic_filters, &{&1, 0}))
  end

  def alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  def alive?(_pid), do: false

  defp tortoise_module,
    do: Application.get_env(:hueworks, :ha_export_tortoise_module, Tortoise)

  defp supervisor_module,
    do:
      Application.get_env(
        :hueworks,
        :ha_export_tortoise_supervisor_module,
        ConnectionSupervisor
      )

  defp dynamic_supervisor_module,
    do: Application.get_env(:hueworks, :ha_export_dynamic_supervisor_module, DynamicSupervisor)

  defp tortoise_supervisor_name,
    do: Application.get_env(:hueworks, :ha_export_tortoise_supervisor_name, ConnectionSupervisor)
end
