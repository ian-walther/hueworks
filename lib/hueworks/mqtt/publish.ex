defmodule Hueworks.Mqtt.Publish do
  @moduledoc """
  QoS 0 publishing that never waits for a connection.

  `Tortoise.publish/4` blocks with no timeout while its client is still connecting, so a
  broker that cannot be reached would hold the caller until it answers. A message for a
  running client that is still connecting is dropped instead and reported as
  `{:error, :not_connected}`. Anything else is left to Tortoise, which reports an unknown
  client itself.
  """

  def publish(client_id, topic, payload, opts, tortoise \\ Tortoise) when is_list(opts) do
    if connecting?(client_id) do
      {:error, :not_connected}
    else
      tortoise.publish(client_id, topic, payload, opts)
    end
  end

  # Tortoise keeps the connection status as registry metadata under the client's name. It
  # is not cleared when a client is killed, so a status without a live client is ignored.
  defp connecting?(client_id) do
    name = Tortoise.Connection.via_name(client_id)

    is_pid(GenServer.whereis(name)) and Tortoise.Registry.meta(name) == {:ok, :connecting}
  end
end
