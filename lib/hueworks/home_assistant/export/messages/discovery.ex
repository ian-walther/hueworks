defmodule Hueworks.HomeAssistant.Export.Messages.Discovery do
  @moduledoc false

  alias Hueworks.ActiveScenes
  alias Hueworks.HomeAssistant.Export.Messages.State
  alias Hueworks.HomeAssistant.Export.Messages.Topics
  alias Hueworks.PublishedIdentity
  alias Hueworks.Schemas.{Area, Group, Light, MetaScene, PresenceInput, Scene}
  alias Hueworks.Util

  # An empty string is honest for an optional bound; 00:00 is a real time.
  @setting_pattern "^$|^([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9])?$"

  @setting_names %{
    min_sunrise_time: "Sunrise minimum",
    max_sunrise_time: "Sunrise maximum",
    min_sunset_time: "Sunset minimum",
    max_sunset_time: "Sunset maximum"
  }

  def discovery_payload(%Scene{} = scene, config) do
    area_name = area_name(scene.area)

    %{
      "platform" => "scene",
      "name" => scene_name(scene),
      "unique_id" => "hueworks_scene_#{scene.id}",
      "command_topic" => Topics.command_topic(scene.id),
      "payload_on" => "ON",
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "json_attributes_topic" => Topics.attributes_topic(scene.id),
      "device" => %{
        "identifiers" => [area_device_identifier(scene.area)],
        "name" => "HueWorks #{area_name}",
        "manufacturer" => "HueWorks",
        "model" => "Area Scenes"
      }
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  def scene_attributes_payload(%Scene{} = scene) do
    %{
      "hueworks_managed" => true,
      "hueworks_scene_id" => scene.id,
      "hueworks_area_id" => scene.area_id,
      "area_name" => area_name(scene.area),
      "scene_name" => scene_name(scene)
    }
  end

  def area_select_discovery_payload(%Area{} = area, scenes, config) when is_list(scenes) do
    %{
      "platform" => "select",
      "name" => "Scene",
      "unique_id" => PublishedIdentity.fetch!(area, :ha_scene_select_identifier),
      "command_topic" => Topics.area_select_command_topic(area.id),
      "state_topic" => Topics.area_select_state_topic(area.id),
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "json_attributes_topic" => Topics.area_select_attributes_topic(area.id),
      "options" => area_select_option_labels(scenes),
      "device" => %{
        "identifiers" => [area_device_identifier(area)],
        "name" => "HueWorks #{area_name(area)}",
        "manufacturer" => "HueWorks",
        "model" => "Area Scenes"
      }
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  def meta_scene_discovery_payload(names, config) do
    %{
      "platform" => "select",
      "name" => "Meta Scene",
      "unique_id" => "hueworks_meta_scene",
      "default_entity_id" => "select.hueworks_meta_scene",
      "command_topic" => Topics.meta_scene_command_topic(),
      "state_topic" => Topics.meta_scene_state_topic(),
      "options" => [MetaScene.ready_option() | names],
      "retain" => false,
      "availability_topic" => Topics.availability_topic(),
      "device" => global_device()
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  def area_select_attributes_payload(%Area{} = area, scenes) when is_list(scenes) do
    active_scene = ActiveScenes.get_for_area(area.id)

    %{
      "hueworks_managed" => true,
      "hueworks_area_id" => area.id,
      "area_name" => area_name(area),
      "active_scene_id" => active_scene && active_scene.scene_id,
      "active_scene_name" => State.active_scene_name(area.id, scenes),
      "scene_options" => area_select_option_labels(scenes)
    }
  end

  def switch_discovery_payload(kind, entity, config)
      when kind in [:light, :group] and is_map(entity) do
    %{
      "platform" => "switch",
      "name" => entity_name(entity),
      "unique_id" => entity_unique_id(kind, :switch, entity.id),
      "command_topic" => Topics.switch_command_topic(kind, entity.id),
      "state_topic" => Topics.switch_state_topic(kind, entity.id),
      "payload_on" => "ON",
      "payload_off" => "OFF",
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "json_attributes_topic" => Topics.entity_attributes_topic(kind, entity.id),
      "device" => area_device(entity)
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  def light_discovery_payload(kind, entity, config)
      when kind in [:light, :group] and is_map(entity) do
    %{
      "platform" => "light",
      "schema" => "json",
      "name" => entity_name(entity),
      "unique_id" => entity_unique_id(kind, :light, entity.id),
      "command_topic" => Topics.light_command_topic(kind, entity.id),
      "state_topic" => Topics.light_state_topic(kind, entity.id),
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "json_attributes_topic" => Topics.entity_attributes_topic(kind, entity.id),
      "supported_color_modes" => State.supported_color_modes(entity),
      "transition" => false,
      "device" => area_device(entity)
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
    |> Util.put_unless_nil(
      "brightness_scale",
      if(Map.get(entity, :supports_brightness, true), do: 100)
    )
    |> State.maybe_put_kelvin_range(entity)
  end

  def entity_attributes_payload(kind, entity)
      when kind in [:light, :group] and is_map(entity) do
    %{
      "hueworks_managed" => true,
      "hueworks_entity_kind" => Atom.to_string(kind),
      "hueworks_entity_id" => entity.id,
      "hueworks_export_mode" => Atom.to_string(State.entity_export_mode(entity)),
      "hueworks_area_id" => entity.area_id,
      "area_name" => area_name(entity.area),
      "entity_name" => entity_name(entity),
      "source" => to_string(entity.source)
    }
  end

  def presence_input_discovery_payload(%PresenceInput{} = input, config) do
    %{
      "platform" => "switch",
      "name" => presence_input_name(input),
      "unique_id" => "hueworks_presence_input_#{input.id}_switch",
      "command_topic" => Topics.presence_input_command_topic(input.id),
      "state_topic" => Topics.presence_input_state_topic(input.id),
      "payload_on" => "ON",
      "payload_off" => "OFF",
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "json_attributes_topic" => Topics.presence_input_attributes_topic(input.id),
      "device" => %{
        "identifiers" => [area_device_identifier(input.area)],
        "name" => "HueWorks #{area_name(input.area)}",
        "manufacturer" => "HueWorks",
        "model" => "Presence Inputs"
      }
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  def presence_input_attributes_payload(%PresenceInput{} = input) do
    %{
      "hueworks_managed" => true,
      "hueworks_entity_kind" => "presence_input",
      "hueworks_presence_input_id" => input.id,
      "hueworks_area_id" => input.area_id,
      "area_name" => area_name(input.area),
      "presence_input_name" => presence_input_name(input)
    }
  end

  @doc """
  Discovery for one global timing bound. The session in the command template
  ties commands to this connection, so a retained command from an earlier one
  cannot replay over newer settings.
  """
  def setting_discovery_payload(field, session, config)
      when is_atom(field) and is_binary(session) do
    name = Map.fetch!(@setting_names, field)

    %{
      "platform" => "text",
      "name" => name,
      "unique_id" => "hueworks_setting_#{field}",
      "default_entity_id" =>
        "text.hueworks_#{name |> String.downcase() |> String.replace(" ", "_")}",
      "command_topic" => Topics.setting_command_topic(field),
      "command_template" => ~s({"value": {{ value | to_json }}, "session": "#{session}"}),
      "state_topic" => Topics.setting_state_topic(field),
      "value_template" => "{{ value_json.value }}",
      "retain" => false,
      "mode" => "text",
      "min" => 0,
      "max" => 8,
      "pattern" => @setting_pattern,
      "entity_category" => "config",
      "availability_topic" => Topics.availability_topic(),
      "payload_available" => "online",
      "payload_not_available" => "offline",
      "device" => global_device()
    }
    |> Util.put_unless_nil("configuration_url", configuration_url(config))
  end

  defp global_device do
    %{
      "identifiers" => ["hueworks_global_settings"],
      "name" => "HueWorks",
      "manufacturer" => "HueWorks",
      "model" => "Global Settings"
    }
  end

  def area_scene_options(scenes) when is_list(scenes), do: State.area_scene_options(scenes)

  def active_scene_name(area_id, scenes) when is_integer(area_id) and is_list(scenes),
    do: State.active_scene_name(area_id, scenes)

  defp area_device(entity) do
    %{
      "identifiers" => [area_device_identifier(entity.area)],
      "name" => "HueWorks #{area_name(entity.area)}",
      "manufacturer" => "HueWorks",
      "model" => "Area Controls"
    }
  end

  defp entity_unique_id(kind, mode, id)
       when kind in [:light, :group] and mode in [:switch, :light] do
    "hueworks_#{kind}_#{id}_#{mode}"
  end

  defp configuration_url(%{configuration_url: configuration_url}), do: configuration_url
  defp configuration_url(_config), do: nil

  defp area_name(%Area{} = area), do: area.display_name || area.name
  defp area_name(_area), do: "Unknown Area"

  defp area_device_identifier(%Area{} = area),
    do: PublishedIdentity.fetch!(area, :ha_device_identifier)

  defp area_device_identifier(_area), do: "hueworks_area_unassigned"

  defp scene_name(%Scene{} = scene), do: scene.display_name || scene.name

  defp entity_name(%Light{display_name: display_name}), do: display_name
  defp entity_name(%Group{display_name: display_name}), do: display_name
  defp entity_name(entity), do: entity.display_name || entity.name

  defp presence_input_name(%PresenceInput{} = input), do: input.name

  defp area_select_option_labels(scenes) when is_list(scenes) do
    scenes
    |> State.area_scene_options()
    |> Enum.map(& &1.label)
    |> then(&["Manual" | &1])
  end
end
