defmodule Hueworks.HomeAssistant.Export.Messages.State do
  @moduledoc false

  @doc """
  Retained state for an optional setting. The envelope is never empty, because
  an empty retained payload would delete the state instead of reporting unset.
  """
  def setting_state_payload(value) when is_binary(value) or is_nil(value) do
    Jason.encode!(%{"value" => value || ""})
  end

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.GroupState
  alias Hueworks.Control.State
  alias Hueworks.HomeAssistant.Export.Messages.AreaSceneOption
  alias Hueworks.Kelvin
  alias Hueworks.Schemas.{PresenceInput, Scene}
  alias Hueworks.Util

  def light_state_payload(:group, entity) when is_map(entity) do
    light_state_payload(entity, group_state_for_export(entity))
  end

  def light_state_payload(:light, entity) when is_map(entity) do
    light_state_payload(entity, State.get(:light, entity.id) || %{})
  end

  def light_state_payload(entity, state) when is_map(entity) and is_map(state) do
    power = state_power_value(state)

    brightness =
      state
      |> fetch_state_value(:brightness)
      |> normalize_export_brightness()

    kelvin =
      state
      |> fetch_state_value(:kelvin)
      |> normalize_export_kelvin()

    x =
      state
      |> fetch_state_value(:x)
      |> normalize_xy_value()

    y =
      state
      |> fetch_state_value(:y)
      |> normalize_xy_value()

    %{"state" => power_to_mqtt_json(power)}
    |> Util.put_unless_nil("brightness", brightness)
    |> maybe_put_color_state(entity, kelvin, x, y)
  end

  def switch_state_payload(kind, id) when kind in [:light, :group] and is_integer(id) do
    switch_state_payload(State.get(kind, id) || %{})
  end

  def switch_state_payload(state) when is_map(state) do
    case state_power_value(state) do
      :on -> "ON"
      :off -> "OFF"
      _ -> "None"
    end
  end

  def presence_input_state_payload(%PresenceInput{occupied: true}), do: "ON"
  def presence_input_state_payload(%PresenceInput{occupied: false}), do: "OFF"
  def presence_input_state_payload(_input), do: "None"

  def entity_export_mode(%{ha_export_mode: mode}) when mode in [:none, :switch, :light], do: mode
  def entity_export_mode(_entity), do: :none

  def normalize_power_payload(value) when value in [:on, :off], do: value
  def normalize_power_payload(value) when value in ["ON", "on"], do: :on
  def normalize_power_payload(value) when value in ["OFF", "off"], do: :off
  def normalize_power_payload(_value), do: nil

  def normalize_export_brightness(value) do
    case Util.to_number(value) do
      nil -> nil
      number -> Util.clamp(round(number), 0, 100)
    end
  end

  def normalize_export_kelvin(value) do
    case Util.to_number(value) do
      nil -> nil
      number -> round(number)
    end
  end

  def normalize_export_xy(%{} = color) do
    {normalize_xy_value(Map.get(color, "x")), normalize_xy_value(Map.get(color, "y"))}
  end

  def normalize_export_xy(_color), do: {nil, nil}

  def area_select_state_payload(area_id, scenes) when is_integer(area_id) and is_list(scenes) do
    active_scene_id =
      case ActiveScenes.get_for_area(area_id) do
        %{scene_id: scene_id} -> scene_id
        _ -> nil
      end

    scenes
    |> area_scene_options()
    |> Enum.find_value("Manual", fn %AreaSceneOption{label: label, scene: scene} ->
      if scene.id == active_scene_id, do: label, else: nil
    end)
  end

  def active_scene_name(area_id, scenes) when is_integer(area_id) and is_list(scenes) do
    case area_select_state_payload(area_id, scenes) do
      "Manual" -> nil
      value -> value
    end
  end

  # The selector's own "no scene" payloads; a scene labelled like one could not be picked.
  @reserved_option_labels ["Manual", "None", ""]

  @doc "Whether a selector payload means \"no scene\". No scene's option label is one."
  def no_scene_option?(label), do: label in @reserved_option_labels

  # Labels are trimmed, since a command payload is. One that is reserved or shared with
  # another scene after trimming gets the scene's ID as a suffix. A plain label that then
  # equals another option's label (a scene named like another's suffixed label) takes its
  # own ID too, so every option is unique and the same on every publish.
  def area_scene_options(scenes) when is_list(scenes) do
    duplicate_counts = Enum.frequencies_by(scenes, &option_base_label/1)

    scenes
    |> Enum.map(fn scene ->
      base_label = option_base_label(scene)

      if duplicate_counts[base_label] > 1 or base_label in @reserved_option_labels,
        do: {scene, suffixed_label(scene)},
        else: {scene, base_label}
    end)
    |> unique_labels()
    |> Enum.map(fn {scene, label} -> %AreaSceneOption{label: label, scene: scene} end)
  end

  # A suffixed label carries its scene's own ID, so two of them never match; only plain
  # labels can collide, and each round suffixes the colliding ones.
  defp unique_labels(labelled) do
    counts = Enum.frequencies_by(labelled, &elem(&1, 1))

    {labelled, changed?} =
      Enum.map_reduce(labelled, false, fn {scene, label} = pair, changed? ->
        if counts[label] > 1 and label != suffixed_label(scene),
          do: {{scene, suffixed_label(scene)}, true},
          else: {pair, changed?}
      end)

    if changed?, do: unique_labels(labelled), else: labelled
  end

  defp suffixed_label(scene), do: String.trim("#{option_base_label(scene)} (##{scene.id})")

  defp option_base_label(scene), do: scene |> scene_name() |> String.trim()

  defp fetch_state_value(state, key) when is_map(state) and is_atom(key) do
    Map.get(state, key)
  end

  defp maybe_put_color_state(payload, entity, kelvin, x, y) do
    cond do
      entity.supports_color == true and is_number(x) and is_number(y) ->
        payload
        |> Map.put("color_mode", "xy")
        |> Map.put("color", %{"x" => x, "y" => y})

      entity.supports_temp == true and is_number(kelvin) ->
        payload
        |> Map.put("color_mode", "color_temp")
        |> Map.put("color_temp", round(kelvin))

      is_number(Map.get(payload, "brightness")) ->
        if supported_color_modes(entity) == ["brightness"] do
          Map.put(payload, "color_mode", "brightness")
        else
          payload
        end

      true ->
        payload
    end
  end

  def maybe_put_kelvin_range(payload, entity) do
    if entity.supports_temp == true do
      {min_kelvin, max_kelvin} = Kelvin.derive_range(entity)

      payload
      |> Map.put("color_temp_kelvin", true)
      |> Map.put("min_kelvin", min_kelvin)
      |> Map.put("max_kelvin", max_kelvin)
    else
      payload
    end
  end

  def supported_color_modes(entity) do
    cond do
      entity.supports_color == true and entity.supports_temp == true -> ["xy", "color_temp"]
      entity.supports_color == true -> ["xy"]
      entity.supports_temp == true -> ["color_temp"]
      true -> ["brightness"]
    end
  end

  defp normalize_xy_value(value) do
    case Util.to_number(value) do
      nil -> nil
      # JSON has one number type, so a whole-number coordinate decodes as an integer.
      number -> Float.round(number / 1, 4)
    end
  end

  defp power_to_mqtt_json(:on), do: "ON"
  defp power_to_mqtt_json(:off), do: "OFF"
  defp power_to_mqtt_json(_value), do: nil

  defp state_power_value(state) when is_map(state) do
    case fetch_state_value(state, :power) do
      :on -> :on
      :off -> :off
      _ -> nil
    end
  end

  defp scene_name(%Scene{} = scene), do: scene.display_name || scene.name

  defp group_state_for_export(entity) do
    case group_member_light_ids(entity) do
      light_ids when light_ids != [] ->
        case GroupState.derive_from_light_ids(light_ids) do
          derived when derived != %{} -> derived
          _ -> State.get(:group, entity.id) || %{}
        end

      _ ->
        State.get(:group, entity.id) || %{}
    end
  end

  defp group_member_light_ids(%{lights: %Ecto.Association.NotLoaded{}}), do: []

  defp group_member_light_ids(%{lights: lights}) when is_list(lights) do
    lights
    |> Enum.map(&Map.get(&1, :id))
    |> Enum.filter(&is_integer/1)
  end

  defp group_member_light_ids(_entity), do: []
end
