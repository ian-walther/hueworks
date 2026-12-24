defmodule Hueworks.Control.BridgeRefresh do
  @moduledoc false

  alias Hueworks.Control.{Bootstrap, CasetaClient}
  alias Hueworks.{Bridges, RuntimeIO}
  alias Hueworks.Schemas.Bridge
  alias Hueworks.Subscription

  def run(bridge_id), do: run(bridge_id, :refresh)
  def observe(bridge_id), do: run(bridge_id, :observe)

  defp run(bridge_id, mode) do
    with :ok <- RuntimeIO.ensure_enabled(),
         %Bridge{enabled: true} = bridge <- Bridges.get_bridge(bridge_id),
         true <- mode == :refresh or Bridges.imported?(bridge) do
      refresh(bridge, mode)
    else
      {:error, :runtime_io_disabled} -> :disabled
      _ -> :skipped
    end
  end

  defp refresh(bridge, mode) do
    {stream, bootstrap} = modules(bridge.type)

    with :ok <- refresh_indexes(mode, stream, bridge),
         :ok <- bootstrap.run(bridge) do
      if bridge.type == :caseta, do: CasetaClient.warm(bridge.id)
      :ok
    else
      {:error, :indexes} = error -> error
      _ -> {:error, :observations}
    end
  end

  # The subscription is already live; replacing it here would open another gap.
  defp refresh_indexes(:observe, _, _), do: :ok

  defp refresh_indexes(:refresh, stream, bridge) do
    case Subscription.GenericEventStream.refresh(stream, bridge.id) do
      :ok -> :ok
      _ -> {:error, :indexes}
    end
  catch
    :exit, _ -> {:error, :indexes}
  end

  defp modules(:hue), do: {Subscription.HueEventStream, Bootstrap.Hue}
  defp modules(:ha), do: {Subscription.HomeAssistantEventStream, Bootstrap.HomeAssistant}
  defp modules(:z2m), do: {Subscription.Z2MEventStream, Bootstrap.Z2M}
  defp modules(:caseta), do: {Subscription.CasetaEventStream, Bootstrap.Caseta}
end
