defmodule Hueworks.DomainEvents do
  @moduledoc false

  alias Hueworks.Schemas.{PresenceInput, Scene}
  alias Phoenix.PubSub

  @topic "domain_events"

  def topic, do: @topic

  def bridge_import_applied(bridge_id) when is_integer(bridge_id),
    do: broadcast({:bridge_import_applied, bridge_id})

  def bridge_deleted(bridge_id) when is_integer(bridge_id),
    do: broadcast({:bridge_deleted, bridge_id})

  def bridge_calibration_changed(bridge_id) when is_integer(bridge_id),
    do: broadcast({:bridge_calibration_changed, bridge_id})

  def scene_saved(%Scene{} = scene), do: broadcast({:scene_saved, scene})
  def scene_deleted(%Scene{} = scene), do: broadcast({:scene_deleted, scene})
  def meta_scenes_changed, do: broadcast(:meta_scenes_changed)

  def presence_input_changed(%PresenceInput{} = input),
    do: broadcast({:presence_input_changed, input})

  def presence_input_deleted(input_id) when is_integer(input_id),
    do: broadcast({:presence_input_deleted, input_id})

  @doc """
  Announces which global settings fields a commit changed. Subscribers read the
  current values, so a late delivery cannot show them stale data.
  """
  def global_settings_changed(fields) when is_list(fields),
    do: broadcast({:global_settings_changed, fields})

  defp broadcast(message) do
    PubSub.broadcast(Hueworks.PubSub, @topic, message)
  end
end
