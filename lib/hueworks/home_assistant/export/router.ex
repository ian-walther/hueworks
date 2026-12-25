defmodule Hueworks.HomeAssistant.Export.Router do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Config
  alias Hueworks.HomeAssistant.Export.Messages.CommandTarget
  alias Hueworks.HomeAssistant.Export.Router.EntityCommands
  alias Hueworks.HomeAssistant.Export.Router.SceneCommands
  alias Hueworks.HomeAssistant.Export.Router.SettingCommands
  alias Hueworks.HomeAssistant.Export.ServerState

  @meta_scene_command String.split(Messages.meta_scene_command_topic(), "/")

  def dispatch(@meta_scene_command, payload, %ServerState{config: config}, publish_fun) do
    if Config.area_selects_enabled?(config) do
      SceneCommands.handle_meta_scene_command(Config.normalize_payload(payload), publish_fun)
    else
      :ok
    end
  end

  def dispatch(topic_levels, payload, %ServerState{} = state, publish_fun)
      when is_list(topic_levels) and is_function(publish_fun, 3) do
    case Messages.command_setting_field(topic_levels) do
      nil -> dispatch_entity_command(topic_levels, payload, state.config, publish_fun)
      field -> SettingCommands.handle_command(field, payload, state, publish_fun)
    end
  end

  # A command is applied only for what is exported in that form: scene and selector
  # commands need their export on, light and group commands need light export on (the row
  # itself is checked where it is read). Presence Inputs answer whenever the export is on.
  defp dispatch_entity_command(topic_levels, payload, config, publish_fun) do
    normalized_payload = Config.normalize_payload(payload)

    case {Messages.command_scene_id(topic_levels), Messages.command_area_id(topic_levels),
          Messages.command_export_target(topic_levels), normalized_payload} do
      {scene_id, _area_id, _entity_command, command_payload} when is_integer(scene_id) ->
        if Config.scenes_enabled?(config),
          do: SceneCommands.handle_scene_command(scene_id, command_payload),
          else: :ok

      {_scene_id, area_id, _entity_command, option_label} when is_integer(area_id) ->
        if Config.area_selects_enabled?(config),
          do: SceneCommands.handle_area_select_command(area_id, option_label),
          else: :ok

      {_scene_id, _area_id, %CommandTarget{kind: :presence_input, id: id, mode: :switch},
       command_payload} ->
        EntityCommands.handle_switch_command(
          :presence_input,
          id,
          command_payload,
          config,
          publish_fun
        )

      {_scene_id, _area_id, %CommandTarget{kind: kind, id: id, mode: mode}, command_payload} ->
        if Config.lights_enabled?(config),
          do: dispatch_light_command(mode, kind, id, command_payload, config, publish_fun),
          else: :ok

      _ ->
        :ok
    end
  end

  defp dispatch_light_command(:switch, kind, id, payload, config, publish_fun),
    do: EntityCommands.handle_switch_command(kind, id, payload, config, publish_fun)

  defp dispatch_light_command(:light, kind, id, payload, _config, publish_fun),
    do: EntityCommands.handle_light_command(kind, id, payload, publish_fun)

  defp dispatch_light_command(_mode, _kind, _id, _payload, _config, _publish_fun), do: :ok
end
