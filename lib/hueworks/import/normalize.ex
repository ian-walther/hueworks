defmodule Hueworks.Import.Normalize do
  @moduledoc false

  alias Hueworks.Schemas.Bridge
  alias Hueworks.Util

  @schema_version 2

  def schema_version, do: @schema_version

  def normalize(%Bridge{} = bridge, raw_blob) do
    normalize(bridge, raw_blob, %{})
  end

  def normalize(%Bridge{} = bridge, raw_blob, opts) when is_map(opts) do
    case bridge.type do
      :hue -> Hueworks.Import.Normalize.Hue.normalize(bridge, raw_blob, opts)
      :ha -> Hueworks.Import.Normalize.HomeAssistant.normalize(bridge, raw_blob, opts)
      :caseta -> Hueworks.Import.Normalize.Caseta.normalize(bridge, raw_blob, opts)
      :z2m -> Hueworks.Import.Normalize.Z2M.normalize(bridge, raw_blob, opts)
    end
  end

  # `skipped` lists devices the source reported that are deliberately not imported, each
  # `%{source_id: _, name: _, reason: _}`, so the review can say what it left out.
  def base_normalized(bridge, areas, groups, lights, memberships, skipped \\ []) do
    %{
      schema_version: @schema_version,
      bridge: %{
        id: bridge.id,
        type: bridge.type,
        name: bridge.name,
        host: bridge.host
      },
      normalized_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      external_spaces: areas,
      areas: areas,
      groups: groups,
      lights: lights,
      memberships: memberships,
      skipped: skipped
    }
  end

  def skipped(normalized) when is_map(normalized) do
    normalized
    |> fetch(:skipped)
    |> normalize_list()
    |> Enum.map(fn entry ->
      %{
        source_id: fetch(entry, :source_id),
        name: fetch(entry, :name),
        reason: fetch(entry, :reason)
      }
    end)
  end

  def skipped(_normalized), do: []

  def external_spaces(normalized) when is_map(normalized) do
    fetch(normalized, :external_spaces) || fetch(normalized, :areas) || []
  end

  def space_ref(kind, external_id, relationship \\ "direct") do
    kind = normalize_space_kind(kind)
    external_id = normalize_source_id(external_id)

    if is_binary(kind) and is_binary(external_id) do
      %{kind: kind, external_id: external_id, relationship: relationship}
    end
  end

  def space_refs(refs) when is_list(refs) do
    refs
    |> Enum.filter(&is_map/1)
    |> Enum.uniq_by(fn ref -> {fetch(ref, :kind), fetch(ref, :external_id)} end)
  end

  def space_refs(_refs), do: []

  def entity_space_refs(entity) when is_map(entity) do
    entity
    |> fetch(:space_refs)
    |> space_refs()
  end

  def normalize_space_kind(kind) when is_atom(kind), do: Atom.to_string(kind)

  def normalize_space_kind(kind) when is_binary(kind) do
    case String.trim(kind) do
      "" -> nil
      value -> value
    end
  end

  def normalize_space_kind(_kind), do: nil

  def aggregate_capabilities(member_ids, light_capabilities_by_id) do
    capabilities =
      Enum.reduce(member_ids, %{}, fn id, acc ->
        case Map.get(light_capabilities_by_id, id) do
          nil -> acc
          caps -> Map.update(acc, :members, [caps], fn list -> [caps | list] end)
        end
      end)

    members = Map.get(capabilities, :members, [])
    {reported_min_kelvin, reported_max_kelvin} = shared_reported_kelvin_range(members)

    %{
      brightness: Enum.any?(members, &(fetch(&1, :brightness) |> truthy?())),
      color: Enum.any?(members, &(fetch(&1, :color) |> truthy?())),
      color_temp: Enum.any?(members, &(fetch(&1, :color_temp) |> truthy?())),
      reported_kelvin_min: reported_min_kelvin,
      reported_kelvin_max: reported_max_kelvin
    }
  end

  def truthy?(value) when value in [false, nil, "false", "nil"], do: false
  def truthy?(_value), do: true

  def normalize_cached_capabilities(capabilities) when is_map(capabilities) do
    capabilities
    |> Enum.map(fn {key, value} -> {key, normalize_cached_capability_value(value)} end)
    |> Map.new()
  end

  def normalize_cached_capabilities(capabilities), do: capabilities

  defp normalize_cached_capability_value("true"), do: true
  defp normalize_cached_capability_value("false"), do: false
  defp normalize_cached_capability_value("nil"), do: nil

  defp normalize_cached_capability_value(value) when is_list(value) do
    Enum.map(value, &normalize_cached_capability_value/1)
  end

  defp normalize_cached_capability_value(value) when is_map(value) do
    normalize_cached_capabilities(value)
  end

  defp normalize_cached_capability_value(value), do: value

  def min_reported_kelvin([]), do: nil

  def min_reported_kelvin(members) do
    case shared_reported_kelvin_range(members) do
      {min_kelvin, _max_kelvin} -> min_kelvin
    end
  end

  def max_reported_kelvin([]), do: nil

  def max_reported_kelvin(members) do
    case shared_reported_kelvin_range(members) do
      {_min_kelvin, max_kelvin} -> max_kelvin
    end
  end

  defp shared_reported_kelvin_range([]), do: {nil, nil}

  defp shared_reported_kelvin_range(members) do
    ranges =
      Enum.map(members, fn member ->
        min_kelvin = fetch(member, :reported_kelvin_min)
        max_kelvin = fetch(member, :reported_kelvin_max)

        if is_number(min_kelvin) and is_number(max_kelvin) do
          {round(min_kelvin), round(max_kelvin)}
        else
          nil
        end
      end)

    if Enum.any?(ranges, &is_nil/1) do
      {nil, nil}
    else
      mins = Enum.map(ranges, fn {min_kelvin, _max_kelvin} -> min_kelvin end)
      maxes = Enum.map(ranges, fn {_min_kelvin, max_kelvin} -> max_kelvin end)
      shared_min = Enum.max(mins, fn -> nil end)
      shared_max = Enum.min(maxes, fn -> nil end)

      if is_number(shared_min) and is_number(shared_max) and shared_min <= shared_max do
        {shared_min, shared_max}
      else
        {nil, nil}
      end
    end
  end

  def normalize_group_type("Room"), do: "area"
  def normalize_group_type("Zone"), do: "zone"
  def normalize_group_type("LightGroup"), do: "group"
  def normalize_group_type(_type), do: "group"

  def normalize_area_name(name), do: Util.normalize_area_name(name)
  def normalize_area_display(name), do: Util.normalize_area_display(name)

  def build_device_area_map(device_registry) do
    Enum.reduce(device_registry, %{}, fn device, acc ->
      id = fetch(device, :id)
      area_id = fetch(device, :area_id)

      if is_binary(id) and is_binary(area_id) do
        Map.put(acc, id, area_id)
      else
        acc
      end
    end)
  end

  def shared_area_for_members(members, light_area_by_id) do
    areas =
      members
      |> Enum.map(&Map.get(light_area_by_id, &1))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case areas do
      [area_id] -> area_id
      _ -> nil
    end
  end

  def mired_to_kelvin(mired) when is_binary(mired) do
    case Float.parse(mired) do
      {value, _rest} -> mired_to_kelvin(value)
      :error -> nil
    end
  end

  def mired_to_kelvin(mired) when (is_integer(mired) or is_float(mired)) and mired > 0 do
    round(1_000_000 / mired)
  end

  def mired_to_kelvin(_mired), do: nil

  def fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        if is_atom(key) do
          Map.get(map, Atom.to_string(key))
        else
          nil
        end
    end
  end

  def fetch(_map, _key), do: nil

  def normalize_list(value) when is_list(value), do: value
  def normalize_list(_value), do: []

  def normalize_map(value) when is_map(value), do: value
  def normalize_map(_value), do: %{}

  def normalize_source_id(id) when is_binary(id), do: id
  def normalize_source_id(id) when is_integer(id), do: Integer.to_string(id)
  def normalize_source_id(id) when is_float(id), do: Float.to_string(id)
  def normalize_source_id(_id), do: nil

  def entity_source_id(entity) when is_map(entity) do
    entity
    |> fetch(:source_id)
    |> normalize_source_id()
  end

  def entity_source_id(_entity), do: nil

  def resolution_of(entry) when is_map(entry),
    do: fetch(entry, :resolution) || fetch(entry, :action)

  def resolution_of(_entry), do: nil

  def extract_device_connection(light, type_or_types) do
    device = fetch(light, :device) || %{}
    connections = fetch(device, :connections) || []
    types = List.wrap(type_or_types)

    Enum.find_value(connections, fn
      [value_type, value] -> if value_type in types, do: value
      {value_type, value} -> if value_type in types, do: value
      _ -> nil
    end)
  end

  def extract_device_identifier(light, type_or_types) do
    device = fetch(light, :device) || %{}
    identifiers = fetch(device, :identifiers) || []
    types = List.wrap(type_or_types)

    Enum.find_value(identifiers, fn
      [value_type, value] -> if value_type in types, do: normalize_source_id(value)
      {value_type, value} -> if value_type in types, do: normalize_source_id(value)
      _ -> nil
    end)
  end
end
