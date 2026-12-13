defmodule HueworksWeb.LightsLive.Editor do
  @moduledoc false

  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Groups
  alias Hueworks.Kelvin
  alias Hueworks.Lights
  alias HueworksWeb.LightsLive.Entities
  alias Hueworks.Util

  def default_assigns do
    %{
      edit_modal_open: false,
      edit_target_type: nil,
      edit_target_id: nil,
      edit_target: nil,
      edit_name: nil,
      edit_display_name: "",
      edit_show_link_selector: false,
      edit_canonical_light_id: nil,
      edit_link_targets: [],
      edit_area_id: nil,
      edit_actual_min_kelvin: "",
      edit_actual_max_kelvin: "",
      edit_reported_min_kelvin: "",
      edit_reported_max_kelvin: "",
      edit_enabled: true,
      edit_ha_export_mode: "none",
      edit_homekit_export_mode: "none",
      edit_mapping_supported: false,
      edit_profile_supported: false,
      edit_extended_warm_profile_id: nil,
      edit_profiles: [],
      edit_group_members: []
    }
  end

  def open_assigns(type, id) do
    with {:ok, target} <- Entities.fetch(type, id) do
      profile_supported = Kelvin.profile_supported?(target)

      {:ok,
       default_assigns()
       |> Map.merge(%{
         edit_modal_open: true,
         edit_target_type: type,
         edit_target_id: target.id,
         edit_target: target,
         edit_name: Util.display_name(target),
         edit_display_name: target.display_name || "",
         edit_show_link_selector: type == "light" and not is_nil(target.canonical_light_id),
         edit_canonical_light_id: canonical_light_id_for(type, target),
         edit_link_targets: link_targets(type, target),
         edit_area_id: target.area_id,
         edit_actual_min_kelvin: Util.format_integer(target.actual_min_kelvin),
         edit_actual_max_kelvin: Util.format_integer(target.actual_max_kelvin),
         edit_reported_min_kelvin: Util.format_integer(target.reported_min_kelvin),
         edit_reported_max_kelvin: Util.format_integer(target.reported_max_kelvin),
         edit_enabled: target.enabled,
         edit_ha_export_mode: Atom.to_string(target.ha_export_mode || :none),
         edit_homekit_export_mode: Atom.to_string(target.homekit_export_mode || :none),
         edit_mapping_supported: Kelvin.mapping_supported?(target),
         edit_profile_supported: profile_supported,
         edit_extended_warm_profile_id: target.extended_warm_profile_id,
         edit_profiles:
           cond do
             profile_supported -> ExtendedWarmProfiles.list_profiles()
             target.extended_warm_profile_id -> [target.extended_warm_profile]
             true -> []
           end,
         edit_group_members: group_members(type, target)
       })}
    end
  end

  def update_assigns(assigns, params) do
    %{
      edit_display_name: Map.get(params, "display_name", assigns.edit_display_name),
      edit_canonical_light_id:
        Util.parse_optional_integer(
          Map.get(params, "canonical_light_id", assigns.edit_canonical_light_id)
        ),
      edit_actual_min_kelvin:
        Map.get(params, "actual_min_kelvin", assigns.edit_actual_min_kelvin),
      edit_actual_max_kelvin:
        Map.get(params, "actual_max_kelvin", assigns.edit_actual_max_kelvin),
      edit_area_id: Util.parse_optional_integer(Map.get(params, "area_id", assigns.edit_area_id)),
      edit_enabled: Util.parse_optional_bool(Map.get(params, "enabled", assigns.edit_enabled)),
      edit_ha_export_mode:
        normalize_export_mode(Map.get(params, "ha_export_mode", assigns.edit_ha_export_mode)),
      edit_homekit_export_mode:
        normalize_export_mode(
          Map.get(params, "homekit_export_mode", assigns.edit_homekit_export_mode)
        ),
      edit_extended_warm_profile_id:
        Util.parse_optional_integer(
          Map.get(params, "extended_warm_profile_id", assigns.edit_extended_warm_profile_id)
        )
    }
  end

  def selected_profile(assigns), do: assigns |> draft() |> Kelvin.extended_warm_profile()

  defp draft(assigns) do
    profile = Enum.find(assigns.edit_profiles, &(&1.id == assigns.edit_extended_warm_profile_id))

    %{
      assigns.edit_target
      | actual_min_kelvin: Util.parse_optional_integer(assigns.edit_actual_min_kelvin),
        actual_max_kelvin: Util.parse_optional_integer(assigns.edit_actual_max_kelvin),
        extended_warm_profile_id: profile && profile.id,
        extended_warm_profile: profile
    }
  end

  def profile_notes(assigns) do
    target = draft(assigns)

    [range_note(target), member_note(target, assigns.edit_group_members)]
    |> Enum.reject(&is_nil/1)
  end

  defp range_note(%{extended_warm_profile: nil}), do: nil

  defp range_note(target) do
    profile = target.extended_warm_profile
    {floor, ceiling} = Kelvin.native_range(target)

    cond do
      not Kelvin.profile_supported?(target) ->
        "The saved profile is inactive. This device needs both color and temperature support."

      floor > profile.crossover_kelvin ->
        "The native range starts at #{floor}K, above this profile's #{profile.crossover_kelvin}K " <>
          "crossover. This device will use the curve up to #{floor}K."

      profile.min_kelvin > ceiling ->
        "The entire simulated band is above this device's range."

      floor < profile.min_kelvin ->
        "Below #{profile.min_kelvin}K this device uses native temperature down to #{floor}K."

      true ->
        nil
    end
  end

  defp member_note(_target, []), do: nil

  defp member_note(target, members) do
    calibration = Kelvin.calibration(target)

    case Enum.reject(members, &(&1.supports_temp and Kelvin.calibration(&1) == calibration)) do
      [] ->
        nil

      mismatched ->
        names =
          Enum.map_join(mismatched, ", ", fn light ->
            "#{light.display_name || light.name} (#{profile_name(light.extended_warm_profile)})"
          end)

        "Members with different temperature settings: #{names}. " <>
          "The group slider may offer whites they cannot reproduce. " <>
          "HueWorks uses smaller groups or individual commands where needed."
    end
  end

  defp profile_name(nil), do: "none"
  defp profile_name(profile), do: profile.name

  def save(type, id, params) do
    with {:ok, target} <- Entities.fetch(type, id) do
      apply_update(type, target, normalize_attrs(params))
    end
  end

  defp apply_update("light", light, attrs), do: Lights.update_settings(light, attrs)
  defp apply_update("group", group, attrs), do: Groups.update_settings(group, attrs)
  defp apply_update(_type, _target, _attrs), do: {:error, :invalid_type}

  defp link_targets("light", light), do: Lights.list_link_targets(light)
  defp link_targets(_type, _target), do: []

  defp canonical_light_id_for("light", light), do: light.canonical_light_id
  defp canonical_light_id_for(_type, _target), do: nil

  defp group_members("group", group), do: ExtendedWarmProfiles.group_members(group.id)
  defp group_members(_type, _target), do: []

  @edit_fields ~w(display_name canonical_light_id area_id actual_min_kelvin actual_max_kelvin
                  extended_warm_profile_id ha_export_mode homekit_export_mode enabled)a

  # Omitted fields are untouched. Let Ecto distinguish blank calibration fields
  # (clear the value) from malformed input (reject the edit).
  defp normalize_attrs(params) do
    attrs =
      for field <- @edit_fields,
          key = Atom.to_string(field),
          Map.has_key?(params, key),
          into: %{} do
        {field, params[key]}
      end

    attrs
    |> Map.replace_lazy(:area_id, &Util.parse_optional_integer/1)
    |> Map.replace_lazy(:canonical_light_id, &Util.parse_optional_integer/1)
    |> Map.replace_lazy(:ha_export_mode, &normalize_export_mode/1)
    |> Map.replace_lazy(:homekit_export_mode, &normalize_export_mode/1)
    |> Map.replace_lazy(:enabled, &Util.parse_optional_bool/1)
  end

  defp normalize_export_mode(value) when value in ["none", "switch", "light"], do: value

  defp normalize_export_mode(value) when value in [:none, :switch, :light],
    do: Atom.to_string(value)

  defp normalize_export_mode(_value), do: "none"
end
