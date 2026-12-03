defmodule Hueworks.HomeAssistant.Export.Sync do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Config
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Sync.Entities, as: EntitySync
  alias Hueworks.HomeAssistant.Export.Sync.PresenceInputs, as: PresenceInputSync
  alias Hueworks.HomeAssistant.Export.Sync.Areas, as: AreaSync
  alias Hueworks.HomeAssistant.Export.Sync.Scenes, as: SceneSync
  alias Hueworks.HomeAssistant.Export.Sync.Settings, as: SettingSync
  alias Hueworks.Schemas.Scene

  @doc """
  Deletes any retained message on every scene, Area selector, Presence Input, light, and
  group command topic (both the light and the switch form), so a subscription made after
  this has nothing to replay. A retained message is never a command.
  """
  def clear_retained_commands(publish_fun) when is_function(publish_fun, 3) do
    ids = Entities.command_target_ids()

    [
      Enum.map(ids.scenes, &Messages.command_topic/1),
      Enum.map(ids.areas, &Messages.area_select_command_topic/1),
      Enum.map(ids.presence_inputs, &Messages.presence_input_command_topic/1),
      entity_command_topics(:light, ids.lights),
      entity_command_topics(:group, ids.groups)
    ]
    |> List.flatten()
    |> Enum.each(fn topic -> :ok = publish_fun.(topic, "", retain: true) end)
  end

  defp entity_command_topics(kind, ids) do
    Enum.flat_map(ids, fn id ->
      [Messages.light_command_topic(kind, id), Messages.switch_command_topic(kind, id)]
    end)
  end

  def publish_all_entities(publish_fun, config) when is_function(publish_fun, 3) do
    :ok = SceneSync.publish_all(publish_fun, config)
    :ok = AreaSync.publish_all_selects(publish_fun, config)
    :ok = PresenceInputSync.publish_all(publish_fun, config)
    :ok = EntitySync.publish_all(publish_fun, config)

    :ok
  end

  def publish_area_entities(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    :ok = SceneSync.publish_area(publish_fun, area_id, config)
    :ok = AreaSync.publish_select(publish_fun, area_id, config)
    :ok = PresenceInputSync.publish_area(publish_fun, area_id, config)
    :ok = EntitySync.publish_area(publish_fun, area_id, config)

    :ok
  end

  def publish_scene(publish_fun, scene_id, config)
      when is_function(publish_fun, 3) and is_integer(scene_id) do
    case SceneSync.publish_one(publish_fun, scene_id, config) do
      {:ok, %Scene{} = scene} ->
        if Config.area_selects_enabled?(config) do
          :ok = AreaSync.publish_select(publish_fun, scene.area_id, config)
        end

      :ok ->
        :ok
    end

    :ok
  end

  def unpublish_scene(publish_fun, scene_id, config)
      when is_function(publish_fun, 3) and is_integer(scene_id) do
    if Config.export_enabled?(config) do
      area_id =
        case Entities.exportable_scene(scene_id) do
          %Scene{} = scene -> scene.area_id
          nil -> nil
        end

      :ok = SceneSync.unpublish_one(publish_fun, scene_id, config)

      if is_integer(area_id) and Config.area_selects_enabled?(config) do
        :ok = AreaSync.publish_select(publish_fun, area_id, config)
      end
    end

    :ok
  end

  def publish_area_select(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    AreaSync.publish_select(publish_fun, area_id, config)
  end

  def publish_entity(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    EntitySync.publish_one(publish_fun, kind, id, config)
  end

  def publish_entity_state(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    EntitySync.publish_exported(publish_fun, kind, id, config)
  end

  def publish_groups_for_light(publish_fun, light_id, config)
      when is_function(publish_fun, 3) and is_integer(light_id) do
    EntitySync.publish_groups_for_light(publish_fun, light_id, config)
  end

  def publish_settings(publish_fun, session, config) when is_function(publish_fun, 3) do
    SettingSync.publish_all(publish_fun, session, config)
  end

  def publish_setting_states(publish_fun, fields, config) when is_function(publish_fun, 3) do
    SettingSync.publish_states(publish_fun, fields, config)
  end

  def unpublish_settings(publish_fun, config) when is_function(publish_fun, 3) do
    SettingSync.unpublish_all(publish_fun, config)
  end

  def publish_presence_input(publish_fun, input_id, config)
      when is_function(publish_fun, 3) and is_integer(input_id) do
    PresenceInputSync.publish_one(publish_fun, input_id, config)
  end

  def publish_presence_inputs_for_area(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    PresenceInputSync.publish_area(publish_fun, area_id, config)
  end

  def unpublish_entity(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    EntitySync.unpublish_one(publish_fun, kind, id, config)
  end

  def unpublish_presence_input(publish_fun, input_id, config)
      when is_function(publish_fun, 3) and is_integer(input_id) do
    PresenceInputSync.unpublish_one(publish_fun, input_id, config)
  end

  def unpublish_area_select(publish_fun, area_id, identifier, config)
      when is_function(publish_fun, 3) and is_integer(area_id) and is_binary(identifier) do
    AreaSync.unpublish_select(publish_fun, area_id, identifier, config)
  end

  def unpublish_all_scenes(publish_fun, config) when is_function(publish_fun, 3) do
    SceneSync.unpublish_all(publish_fun, config)
  end

  def unpublish_all_area_selects(publish_fun, config) when is_function(publish_fun, 3) do
    AreaSync.unpublish_all_selects(publish_fun, config)
  end

  def unpublish_all_presence_inputs(publish_fun, config) when is_function(publish_fun, 3) do
    PresenceInputSync.unpublish_all(publish_fun, config)
  end

  def unpublish_all_light_entities(publish_fun, config) when is_function(publish_fun, 3) do
    EntitySync.unpublish_all(publish_fun, config)
  end
end
