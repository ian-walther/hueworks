defmodule Hueworks.Import.Normalize.HomeAssistant do
  @moduledoc false

  alias Hueworks.Import.Normalize

  @brightness_color_modes ~w(
    brightness
    color_temp
    hs
    rgb
    rgbw
    rgbww
    xy
  )

  @color_color_modes ~w(hs rgb rgbw rgbww xy)
  @temp_color_modes ~w(color_temp)

  def normalize(bridge, raw, _opts \\ %{}) do
    areas = Normalize.fetch(raw, :areas) |> Normalize.normalize_list()
    floors = Normalize.fetch(raw, :floors) |> Normalize.normalize_list()
    device_registry = Normalize.fetch(raw, :device_registry) |> Normalize.normalize_list()
    light_states = Normalize.fetch(raw, :light_states) || %{}

    lights_raw =
      raw
      |> Normalize.fetch(:light_entities)
      |> Normalize.normalize_list()
      |> Enum.reject(&hueworks_managed_light_entity?(&1, light_states))

    groups_raw = Normalize.fetch(raw, :group_entities) |> Normalize.normalize_list()
    zha_groups = Normalize.fetch(raw, :zha_groups) |> Normalize.normalize_list()
    state_members_by_entity_id = state_members_by_entity_id(light_states)
    zha_members_by_entity_id = zha_members_by_entity_id(zha_groups, lights_raw)

    floor_by_area_id =
      Map.new(areas, fn area ->
        {Normalize.fetch(area, :area_id), Normalize.fetch(area, :floor_id)}
      end)

    areas =
      Enum.map(areas, fn area ->
        name = Normalize.fetch(area, :name) || Normalize.fetch(area, :area_id) || "Area"

        %{
          source: :ha,
          source_id: Normalize.fetch(area, :area_id),
          kind: "ha_area",
          external_id: Normalize.fetch(area, :area_id),
          parent_kind: "ha_floor",
          parent_external_id: Normalize.fetch(area, :floor_id),
          name: Normalize.normalize_area_display(name),
          normalized_name: Normalize.normalize_area_name(name),
          metadata: %{"raw" => area}
        }
      end)

    device_area_by_id = Normalize.build_device_area_map(device_registry)

    {lights, derived_groups} =
      lights_raw
      |> Enum.reduce({[], []}, fn light, {lights_acc, groups_acc} ->
        name = ha_entity_name(light, light_states, "HA Light")

        device_area_id =
          Normalize.fetch(light, :device_id)
          |> then(fn device_id ->
            if is_binary(device_id), do: Map.get(device_area_by_id, device_id), else: nil
          end)

        area_source_id = Normalize.fetch(light, :area_id) || device_area_id
        floor_source_id = Map.get(floor_by_area_id, area_source_id)

        platform = Normalize.fetch(light, :platform)
        device = Normalize.fetch(light, :device) || %{}

        members =
          Normalize.fetch(light, :members) ||
            Map.get(state_members_by_entity_id, Normalize.fetch(light, :entity_id)) ||
            Map.get(zha_members_by_entity_id, Normalize.fetch(light, :entity_id))

        members = Normalize.normalize_list(members)

        classification = ha_light_classification(platform)

        base_light = %{
          source: :ha,
          source_id: Normalize.fetch(light, :entity_id),
          name: name,
          classification: classification,
          area_source_id: area_source_id,
          space_refs:
            Normalize.space_refs([
              Normalize.space_ref("ha_area", area_source_id, "direct"),
              Normalize.space_ref("ha_floor", floor_source_id, "inherited")
            ]),
          capabilities: normalize_ha_capabilities(light),
          identifiers: %{
            "mac" => Normalize.extract_device_connection(light, "mac"),
            "serial" => Normalize.extract_device_identifier(light, ["serial", "lutron_caseta"]),
            "ieee" =>
              Normalize.extract_device_identifier(light, ["ieee", "zha"]) ||
                z2m_ieee_identifier(light)
          },
          metadata: %{
            "entity_id" => Normalize.fetch(light, :entity_id),
            "platform" => platform,
            "config_entry_id" => Normalize.fetch(light, :config_entry_id),
            "device_id" => Normalize.fetch(light, :device_id),
            "source" => Normalize.fetch(light, :source),
            "unique_id" => Normalize.fetch(light, :unique_id),
            "members" => members,
            "is_template" => platform == "template",
            "device_model" => Normalize.fetch(device, :model),
            "device_name" => Normalize.fetch(device, :name),
            "device_manufacturer" => Normalize.fetch(device, :manufacturer)
          }
        }

        group = maybe_group_from_light(base_light, members)

        cond do
          platform in ["group", "light_group"] ->
            {lights_acc, groups_acc}

          is_map(group) ->
            {lights_acc, [group | groups_acc]}

          true ->
            {[base_light | lights_acc], groups_acc}
        end
      end)

    lights = Enum.reverse(lights)
    derived_groups = Enum.reverse(derived_groups)

    light_capabilities_by_id =
      Map.new(lights, fn light -> {light.source_id, light.capabilities} end)

    light_area_by_id =
      Map.new(lights, fn light -> {light.source_id, light.area_source_id} end)

    members_by_group = group_members_by_source_id(groups_raw, derived_groups)

    groups =
      groups_raw
      |> Enum.map(fn group ->
        members =
          group
          |> Normalize.fetch(:members)
          |> Normalize.normalize_list()
          |> expand_members(members_by_group, MapSet.new([Normalize.fetch(group, :entity_id)]))

        area_source_id = Normalize.shared_area_for_members(members, light_area_by_id)
        capabilities = Normalize.aggregate_capabilities(members, light_capabilities_by_id)

        group_area_source_id = Normalize.fetch(group, :area_id) || area_source_id

        %{
          source: :ha,
          source_id: Normalize.fetch(group, :entity_id),
          name: ha_entity_name(group, light_states, "HA Group"),
          classification: "ha_group",
          area_source_id: group_area_source_id,
          space_refs: group_space_refs(group_area_source_id, floor_by_area_id),
          type: "group",
          capabilities: capabilities,
          metadata: %{
            "platform" => Normalize.fetch(group, :platform),
            "config_entry_id" => Normalize.fetch(group, :config_entry_id),
            "unique_id" => Normalize.fetch(group, :unique_id),
            "entity_id" => Normalize.fetch(group, :entity_id),
            "members" => members
          }
        }
      end)
      |> Kernel.++(Enum.map(derived_groups, &expand_derived_group(&1, members_by_group)))

    memberships = %{
      area_groups:
        groups
        |> Enum.filter(& &1.area_source_id)
        |> Enum.map(fn group ->
          %{
            area_source_id: group.area_source_id,
            group_source_id: group.source_id
          }
        end),
      area_lights:
        lights
        |> Enum.filter(& &1.area_source_id)
        |> Enum.map(fn light ->
          %{
            area_source_id: light.area_source_id,
            light_source_id: light.source_id
          }
        end),
      group_lights: group_lights_from_groups(groups)
    }

    floor_spaces =
      Enum.map(floors, fn floor ->
        id = Normalize.fetch(floor, :floor_id)
        name = Normalize.fetch(floor, :name) || id || "Floor"

        %{
          source: :ha,
          source_id: id,
          kind: "ha_floor",
          external_id: id,
          name: Normalize.normalize_area_display(name),
          normalized_name: Normalize.normalize_area_name(name),
          metadata: %{"raw" => floor}
        }
      end)

    bridge
    |> Normalize.base_normalized(areas, groups, lights, memberships, skipped(raw))
    |> Map.put(:external_spaces, floor_spaces ++ areas)
  end

  defp normalize_ha_capabilities(light) do
    modes = Normalize.fetch(light, :supported_color_modes) || []
    temp_range = Normalize.fetch(light, :temp_range) || %{}

    {min_kelvin, max_kelvin} =
      cond do
        is_number(Normalize.fetch(temp_range, :min_kelvin)) and
            is_number(Normalize.fetch(temp_range, :max_kelvin)) ->
          {round(Normalize.fetch(temp_range, :min_kelvin)),
           round(Normalize.fetch(temp_range, :max_kelvin))}

        is_number(Normalize.fetch(temp_range, :min_mireds)) and
            is_number(Normalize.fetch(temp_range, :max_mireds)) ->
          {Normalize.mired_to_kelvin(Normalize.fetch(temp_range, :max_mireds)),
           Normalize.mired_to_kelvin(Normalize.fetch(temp_range, :min_mireds))}

        true ->
          {nil, nil}
      end

    %{
      brightness: Enum.any?(modes, &(&1 in @brightness_color_modes)),
      color: Enum.any?(modes, &(&1 in @color_color_modes)),
      color_temp: Enum.any?(modes, &(&1 in @temp_color_modes)),
      reported_kelvin_min: min_kelvin,
      reported_kelvin_max: max_kelvin
    }
  end

  defp z2m_ieee_identifier(light) do
    [
      Normalize.extract_device_identifier(light, "mqtt"),
      Normalize.fetch(light, :unique_id)
    ]
    |> Enum.find_value(&extract_z2m_ieee/1)
  end

  defp extract_z2m_ieee(value) when is_binary(value) do
    normalized = String.downcase(value)

    if String.contains?(normalized, "zigbee2mqtt") do
      case Regex.run(~r/0x[0-9a-f]{16}/, normalized) do
        [ieee] -> ieee
        _ -> nil
      end
    end
  end

  defp extract_z2m_ieee(_value), do: nil

  defp maybe_group_from_light(light, members) do
    metadata = Normalize.fetch(light, :metadata) || %{}
    platform = Normalize.fetch(metadata, :platform)
    device_model = Normalize.fetch(metadata, :device_model)
    unique_id = Normalize.fetch(metadata, :unique_id)
    source = Normalize.fetch(light, :source)
    members_list = Normalize.normalize_list(members)

    cond do
      source != :ha ->
        nil

      platform == "hue" and device_model in ["Room", "Zone"] and members_list != [] ->
        build_group_from_light(light, members_list, "hue_group")

      platform == "zha" and is_binary(unique_id) and
          String.starts_with?(unique_id, "light_zha_group_") ->
        build_group_from_light(light, members_list, "zha_group")

      true ->
        nil
    end
  end

  defp build_group_from_light(light, members, group_type) do
    metadata = Normalize.fetch(light, :metadata) || %{}

    %{
      source: :ha,
      source_id: Normalize.fetch(light, :source_id),
      name: Normalize.fetch(light, :name) || "HA Group",
      classification: group_type,
      area_source_id: Normalize.fetch(light, :area_source_id),
      space_refs: Normalize.fetch(light, :space_refs) || [],
      type: "group",
      capabilities: Normalize.fetch(light, :capabilities) || %{},
      metadata:
        metadata
        |> Map.put("members", members)
        |> Map.put("type", group_type)
    }
  end

  # A group member may itself be a group (a helper of helpers, a Hue room or ZHA group
  # entity). Home Assistant applies a group command to every leaf light, so members are
  # expanded to leaves. A nested group whose own members are unknown stays in the list
  # unresolved, which marks the outer group incomplete. A group already on the path is
  # skipped, so cycles terminate.
  defp group_members_by_source_id(groups_raw, derived_groups) do
    raw =
      Map.new(groups_raw, fn group ->
        {Normalize.fetch(group, :entity_id),
         group |> Normalize.fetch(:members) |> Normalize.normalize_list()}
      end)

    derived =
      Map.new(derived_groups, fn group ->
        metadata = Normalize.fetch(group, :metadata) || %{}
        {Normalize.fetch(group, :source_id), Normalize.normalize_list(metadata["members"])}
      end)

    Map.merge(derived, raw)
  end

  defp expand_members(members, members_by_group, visited) do
    members
    |> Enum.flat_map(fn member ->
      cond do
        MapSet.member?(visited, member) ->
          []

        Map.has_key?(members_by_group, member) ->
          case Map.fetch!(members_by_group, member) do
            [] -> [member]
            nested -> expand_members(nested, members_by_group, MapSet.put(visited, member))
          end

        true ->
          [member]
      end
    end)
    |> Enum.uniq()
  end

  defp expand_derived_group(group, members_by_group) do
    metadata = Normalize.fetch(group, :metadata) || %{}

    members =
      metadata
      |> Map.get("members")
      |> Normalize.normalize_list()
      |> expand_members(members_by_group, MapSet.new([Normalize.fetch(group, :source_id)]))

    Map.put(group, :metadata, Map.put(metadata, "members", members))
  end

  # One list, one reason per entry: lights disabled in Home Assistant, then lights with no
  # unique ID (no registry entry).
  @skipped_reasons [
    disabled_light_entities: "Disabled in Home Assistant, so it is not imported.",
    unregistered_light_entities:
      "Has no unique ID in Home Assistant, so it is not imported. " <>
        "Add a unique_id to the entity's YAML to import it."
  ]

  defp skipped(raw) do
    Enum.flat_map(@skipped_reasons, fn {key, reason} ->
      raw
      |> Normalize.fetch(key)
      |> Normalize.normalize_list()
      |> Enum.map(fn entry ->
        entity_id = Normalize.fetch(entry, :entity_id)

        %{
          source_id: entity_id,
          name: Normalize.fetch(entry, :name) || entity_id,
          reason: reason
        }
      end)
    end)
  end

  defp group_lights_from_groups(groups) do
    Enum.flat_map(groups, fn group ->
      metadata = Normalize.fetch(group, :metadata) || %{}
      members = Map.get(metadata, "members") |> Normalize.normalize_list()

      Enum.map(members, fn light_id ->
        %{group_source_id: group.source_id, light_source_id: light_id}
      end)
    end)
  end

  defp ha_light_classification("template"), do: "template"
  defp ha_light_classification("zha"), do: "zha_light"
  defp ha_light_classification(_platform), do: "light"

  defp hueworks_managed_light_entity?(light, light_states) when is_map(light) do
    entity_id = Normalize.fetch(light, :entity_id)

    attrs =
      if is_binary(entity_id) and is_map(light_states) do
        Map.get(light_states, entity_id, %{})
      else
        %{}
      end

    attrs["hueworks_managed"] == true or
      Normalize.fetch(light, :hueworks_managed) == true
  end

  defp hueworks_managed_light_entity?(_light, _light_states), do: false

  defp state_members_by_entity_id(light_states) when is_map(light_states) do
    Enum.reduce(light_states, %{}, fn {entity_id, attrs}, acc ->
      members = extract_members(attrs)

      if is_binary(entity_id) and is_list(members) do
        Map.put(acc, entity_id, members)
      else
        acc
      end
    end)
  end

  defp state_members_by_entity_id(light_states) when is_list(light_states) do
    Enum.reduce(light_states, %{}, fn state, acc ->
      entity_id = Normalize.fetch(state, :entity_id)
      attrs = Normalize.fetch(state, :attributes) || %{}
      members = extract_members(attrs)

      if is_binary(entity_id) and is_list(members) do
        Map.put(acc, entity_id, members)
      else
        acc
      end
    end)
  end

  defp state_members_by_entity_id(_light_states), do: %{}

  defp extract_members(attrs) when is_map(attrs) do
    Normalize.fetch(attrs, :entity_id) ||
      Normalize.fetch(attrs, :entities) ||
      Normalize.fetch(attrs, :members)
  end

  defp extract_members(_attrs), do: nil

  defp zha_members_by_entity_id(zha_groups, lights_raw) do
    entity_by_group_id = zha_group_entity_by_group_id(lights_raw)
    entity_by_ieee = zha_entity_by_ieee(lights_raw)

    Enum.reduce(zha_groups, %{}, fn group, acc ->
      group_id = Normalize.fetch(group, :group_id)
      group_entity_id = Map.get(entity_by_group_id, group_id)
      members = zha_member_entities(group, entity_by_ieee)

      if is_binary(group_entity_id) do
        Map.put(acc, group_entity_id, members)
      else
        acc
      end
    end)
  end

  defp zha_group_entity_by_group_id(lights_raw) do
    Enum.reduce(lights_raw, %{}, fn light, acc ->
      unique_id = Normalize.fetch(light, :unique_id)

      case zha_group_id_from_unique_id(unique_id) do
        nil ->
          acc

        group_id ->
          Map.put(acc, group_id, Normalize.fetch(light, :entity_id))
      end
    end)
  end

  defp zha_group_id_from_unique_id(unique_id) when is_binary(unique_id) do
    case Regex.run(~r/^light_zha_group_0x([0-9a-fA-F]+)$/, unique_id) do
      [_, hex] ->
        case Integer.parse(hex, 16) do
          {value, _} -> value
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp zha_group_id_from_unique_id(_unique_id), do: nil

  defp zha_entity_by_ieee(lights_raw) do
    Enum.reduce(lights_raw, %{}, fn light, acc ->
      device = Normalize.fetch(light, :device) || %{}
      identifiers = Normalize.fetch(device, :identifiers) || []

      Enum.reduce(identifiers, acc, fn
        ["zha", ieee], inner when is_binary(ieee) ->
          Map.update(inner, ieee, [Normalize.fetch(light, :entity_id)], fn list ->
            [Normalize.fetch(light, :entity_id) | list]
          end)

        _other, inner ->
          inner
      end)
    end)
  end

  # A zha/groups member is `%{"endpoint_id" => _, "device" => %{"ieee" => _, ...},
  # "entities" => [%{"entity_id" => _, ...}]}`. The device's IEEE resolves it to the light
  # entities on that device; the member's own entity list is the fallback.
  defp zha_member_entities(group, entity_by_ieee) do
    group
    |> Normalize.fetch(:members)
    |> Normalize.normalize_list()
    |> Enum.flat_map(fn member ->
      ieee = member |> Normalize.fetch(:device) |> Normalize.fetch(:ieee)

      case Map.get(entity_by_ieee, ieee, []) do
        [] -> zha_member_entity_ids(member)
        entity_ids -> entity_ids
      end
    end)
    |> Enum.uniq()
  end

  defp zha_member_entity_ids(member) do
    member
    |> Normalize.fetch(:entities)
    |> Normalize.normalize_list()
    |> Enum.map(&Normalize.fetch(&1, :entity_id))
    |> Enum.filter(&is_binary/1)
  end

  defp group_space_refs(area_source_id, floor_by_area_id) do
    Normalize.space_refs([
      Normalize.space_ref("ha_area", area_source_id, "direct"),
      Normalize.space_ref("ha_floor", Map.get(floor_by_area_id, area_source_id), "inherited")
    ])
  end

  # The name Home Assistant shows: the registry name the user set, then the state's
  # friendly_name, then the registry original_name (for entity-naming integrations only a
  # suffix such as "Light", or nil), then the entity ID.
  defp ha_entity_name(entity, light_states, fallback) do
    entity_id = Normalize.fetch(entity, :entity_id)

    state_friendly_name =
      light_states
      |> Normalize.fetch(entity_id)
      |> Normalize.fetch(:friendly_name)

    first_present([
      Normalize.fetch(entity, :name),
      state_friendly_name,
      Normalize.fetch(entity, :friendly_name),
      Normalize.fetch(entity, :original_name),
      entity_id,
      fallback
    ])
  end

  defp first_present(values) do
    Enum.find_value(values, fn
      value when is_binary(value) ->
        value = String.trim(value)
        if value == "", do: nil, else: value

      nil ->
        nil

      value ->
        value
    end)
  end
end
