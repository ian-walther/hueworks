defmodule Hueworks.Import.EntityAttrs do
  @moduledoc false

  alias Hueworks.Import.{Identifiers, Normalize, NormalizeJson, Source}
  alias Hueworks.Schemas.{Group, Light}

  # Only creation sets placement, visibility and link identity. A hidden
  # group member is a real light with an Area; a duplicate is only a link.
  def new_light(bridge, light, area_id, canonical_id, entry) do
    attrs =
      bridge
      |> light_attrs(light)
      |> Map.put(:area_id, area_id)
      |> Map.put(:enabled, Normalize.resolution_of(entry) != "import_hidden")
      |> link(canonical_id, :canonical_light_id)

    Light.changeset(%Light{}, attrs)
  end

  def new_group(bridge, group, area_id, canonical_id) do
    attrs =
      bridge
      |> group_attrs(group)
      |> Map.put(:area_id, area_id)
      |> link(canonical_id, :canonical_group_id)

    Group.changeset(%Group{}, attrs)
  end

  def light_attrs(bridge, light) do
    capabilities = Normalize.fetch(light, :capabilities) || %{}

    %{
      name: Normalize.fetch(light, :name) || "Light",
      source: Source.normalize(Normalize.fetch(light, :source)),
      source_id: Normalize.entity_source_id(light),
      bridge_id: bridge.id,
      supports_color: capabilities |> Normalize.fetch(:color) |> Normalize.truthy?(),
      supports_brightness: supports_brightness?(capabilities),
      supports_temp: capabilities |> Normalize.fetch(:color_temp) |> Normalize.truthy?(),
      reported_min_kelvin: Normalize.fetch(capabilities, :reported_kelvin_min),
      reported_max_kelvin: Normalize.fetch(capabilities, :reported_kelvin_max),
      metadata: light_metadata(light),
      external_id: Identifiers.light_external_id(light),
      normalized_json: NormalizeJson.to_map(light)
    }
  end

  def group_attrs(bridge, group) do
    capabilities = Normalize.fetch(group, :capabilities) || %{}

    %{
      name: Normalize.fetch(group, :name) || "Group",
      source: Source.normalize(Normalize.fetch(group, :source)),
      source_id: Normalize.entity_source_id(group),
      bridge_id: bridge.id,
      supports_color: capabilities |> Normalize.fetch(:color) |> Normalize.truthy?(),
      supports_brightness: supports_brightness?(capabilities),
      supports_temp: capabilities |> Normalize.fetch(:color_temp) |> Normalize.truthy?(),
      reported_min_kelvin: Normalize.fetch(capabilities, :reported_kelvin_min),
      reported_max_kelvin: Normalize.fetch(capabilities, :reported_kelvin_max),
      metadata: group_metadata(group),
      external_id: Identifiers.group_external_id(group),
      normalized_json: NormalizeJson.to_map(group)
    }
  end

  defp link(attrs, nil, _key), do: attrs

  defp link(attrs, canonical_id, key) do
    Map.merge(attrs, %{
      key => canonical_id,
      area_id: nil,
      enabled: false,
      ha_export_mode: :none,
      homekit_export_mode: :none
    })
  end

  defp light_metadata(light) do
    base = Normalize.fetch(light, :metadata) || %{}
    identifiers = Normalize.fetch(light, :identifiers) || %{}

    base
    |> Map.put("identifiers", identifiers)
  end

  defp group_metadata(group), do: Normalize.fetch(group, :metadata) || %{}

  # Every normalizer computes `capabilities.brightness`; a source that omits it keeps the
  # "can dim" default rather than being treated as on/off only.
  defp supports_brightness?(capabilities) do
    case Normalize.fetch(capabilities, :brightness) do
      nil -> true
      value -> Normalize.truthy?(value)
    end
  end
end
