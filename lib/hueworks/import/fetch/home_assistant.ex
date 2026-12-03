defmodule Hueworks.Import.Fetch.HomeAssistant do
  @moduledoc """
  Fetch minimal Home Assistant data needed for import.
  """

  require Logger

  alias Hueworks.Import.Fetch.Common
  alias Hueworks.Import.Fetch.HomeAssistant.Client
  alias Hueworks.HomeAssistant.TokenProvider

  def fetch do
    :ha
    |> Common.load_enabled_bridge!()
    |> fetch_snapshot(true)
    |> Map.put(:exported_at, DateTime.utc_now() |> DateTime.to_iso8601())
  end

  def fetch_for_bridge(bridge) do
    fetch_snapshot(bridge, false)
  end

  defp fetch_snapshot(bridge, log?) do
    token = token_for_bridge!(bridge)

    if log? do
      Logger.info("Connecting to Home Assistant...")
    end

    with_client(bridge, token, client_module(), &read_snapshot(&1, bridge, log?))
  end

  defp read_snapshot(pid, bridge, log?) do
    if log? do
      Logger.info("Fetching entity registry...")
    end

    entity_registry = required_read!(pid, bridge.host, "config/entity_registry/list")

    if log? do
      Logger.info("Fetching device registry...")
    end

    device_registry = required_read!(pid, bridge.host, "config/device_registry/list")

    if log? do
      Logger.info("Fetching area registry...")
    end

    area_registry = required_read!(pid, bridge.host, "config/area_registry/list")

    if log? do
      Logger.info("Fetching floor registry...")
    end

    floor_registry = get_floor_registry(pid)

    if log? do
      Logger.info("Fetching integration registry...")
    end

    config_entries = get_config_entries(pid)

    if log? do
      Logger.info("Fetching light states...")
    end

    states = required_read!(pid, bridge.host, "get_states")
    zone_by_entity_id = zone_by_entity_id(states)
    group_members_by_entity_id = group_members_by_entity_id(states)
    temp_range_by_entity_id = temp_range_by_entity_id(states)
    color_modes_by_entity_id = supported_color_modes_by_entity_id(states)
    light_states = light_state_attributes_by_entity_id(states)
    zha_groups = get_zha_groups(pid)

    # An entity disabled in Home Assistant has no state and can do nothing; it is set
    # aside here and listed as skipped by the normalizer.
    {disabled_entries, enabled_registry} =
      Enum.split_with(entity_registry, fn entry ->
        String.starts_with?(entry["entity_id"], "light.") and not is_nil(entry["disabled_by"])
      end)

    light_entities =
      enabled_registry
      |> Enum.filter(fn entry ->
        String.starts_with?(entry["entity_id"], "light.")
      end)
      |> merge_entity_registry(entity_registry)
      |> merge_device_registry(device_registry)
      |> merge_zone_ids(zone_by_entity_id)
      |> merge_temp_ranges(temp_range_by_entity_id)
      |> merge_color_modes(color_modes_by_entity_id)
      |> merge_group_members(group_members_by_entity_id)
      |> tag_entity_sources()
      |> simplify_lights()

    group_entities =
      enabled_registry
      |> Enum.filter(fn entry ->
        String.starts_with?(entry["entity_id"], "light.") and
          entry["platform"] in ["group", "light_group"]
      end)
      |> simplify_groups(group_members_by_entity_id)

    %{
      host: bridge.host,
      areas: area_registry,
      floors: floor_registry,
      config_entries: config_entries,
      entity_registry: entity_registry,
      device_registry: device_registry,
      light_entities: light_entities,
      group_entities: group_entities,
      disabled_light_entities: simplify_disabled(disabled_entries),
      unregistered_light_entities: unregistered_lights(states, entity_registry),
      light_states: light_states,
      zha_groups: zha_groups,
      light_count: length(light_entities),
      total_entity_count: length(entity_registry)
    }
  end

  def fetch_scene_entities_for_bridge(bridge) do
    token = token_for_bridge!(bridge)

    bridge
    |> with_client(token, Client, &required_read!(&1, bridge.host, "get_states"))
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state ->
      entity_id = state["entity_id"] || ""
      String.starts_with?(entity_id, "scene.") and not hueworks_managed_scene?(state)
    end)
    |> Enum.map(&simplify_scene/1)
    |> Enum.filter(&is_map/1)
  end

  # The fetch owns its client: the connection is closed when the reads end, on success or on
  # a raise, so nothing that happens to Home Assistant afterwards reaches the caller (the
  # import page's process, or the guided-setup refresh task).
  defp with_client(bridge, token, client, fun) do
    {:ok, pid} = connect_client(bridge, token, client)

    try do
      fun.(pid)
    after
      close_client(client, pid)
    end
  end

  defp close_client(client, pid) do
    if function_exported?(client, :close, 1), do: client.close(pid)
  end

  defp token_for_bridge!(bridge) do
    case TokenProvider.token_for(bridge) do
      {:ok, token} ->
        token

      {:error, :missing_token} ->
        raise "Missing Home Assistant token"

      {:error, :reauthorization_required} ->
        raise "Home Assistant authorization required"

      {:error, :temporarily_unavailable} ->
        raise "Home Assistant authorization temporarily unavailable"

      {:error, _reason} ->
        raise "Home Assistant authorization unavailable"
    end
  end

  defp connect_client(bridge, token, client) do
    case client.connect(bridge.host, token) do
      {:error, :unauthorized} ->
        with {:ok, refreshed} <- TokenProvider.refresh(bridge) do
          client.connect(bridge.host, refreshed)
        end

      result ->
        result
    end
  end

  # The entity, device, and area registries and the states are required: an empty list
  # from a failed read would read as "this Home Assistant has nothing", which reimport and
  # the External Scenes sync act on. The floor registry (older Home Assistant has none),
  # the config entries, and `zha/groups` stay optional.
  @required_reads %{
    "config/entity_registry/list" => "its entity registry",
    "config/device_registry/list" => "its device registry",
    "config/area_registry/list" => "its area registry",
    "get_states" => "its entity states"
  }

  defp required_read!(pid, host, type) do
    what = Map.fetch!(@required_reads, type)

    case request(pid, type, %{}) do
      {:ok, result} when is_list(result) ->
        result

      {:ok, _result} ->
        raise "Home Assistant at #{host} answered with #{what} in a form HueWorks could not read. Retry."

      {:error, reason} ->
        raise read_failure_message(host, what, reason)
    end
  end

  defp read_failure_message(host, what, :timeout) do
    "Home Assistant at #{host} did not return #{what} before the timeout. " <>
      "Retry once Home Assistant is responsive."
  end

  defp read_failure_message(host, what, %{"message" => message})
       when is_binary(message) and message != "" do
    "Home Assistant at #{host} could not return #{what}: #{message}. Retry."
  end

  defp read_failure_message(host, what, _reason) do
    "Home Assistant at #{host} could not return #{what}. Retry."
  end

  defp get_floor_registry(pid) do
    case request(pid, "config/floor_registry/list", %{}) do
      {:ok, floors} when is_list(floors) -> floors
      _ -> []
    end
  end

  defp get_config_entries(pid) do
    case request(pid, "config_entries/get", %{}) do
      {:ok, entries} when is_list(entries) -> entries
      _ -> []
    end
  end

  defp get_zha_groups(pid) do
    case request(pid, "zha/groups", %{}) do
      {:ok, groups} when is_list(groups) -> groups
      _ -> []
    end
  end

  defp zone_by_entity_id(states) do
    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state -> String.starts_with?(state["entity_id"], "light.") end)
    |> Enum.reduce(%{}, fn state, acc ->
      zone_id = get_in(state, ["attributes", "zone_id"])

      if zone_id do
        Map.put(acc, state["entity_id"], zone_id)
      else
        acc
      end
    end)
  end

  defp group_members_by_entity_id(states) do
    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state -> String.starts_with?(state["entity_id"], "light.") end)
    |> Enum.reduce(%{}, fn state, acc ->
      members = get_in(state, ["attributes", "entity_id"])

      if is_list(members) do
        Map.put(acc, state["entity_id"], members)
      else
        acc
      end
    end)
  end

  defp light_state_attributes_by_entity_id(states) do
    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state -> String.starts_with?(state["entity_id"], "light.") end)
    |> Enum.reduce(%{}, fn state, acc ->
      Map.put(acc, state["entity_id"], state["attributes"] || %{})
    end)
  end

  defp temp_range_by_entity_id(states) do
    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state -> String.starts_with?(state["entity_id"], "light.") end)
    |> Enum.reduce(%{}, fn state, acc ->
      attrs = state["attributes"] || %{}
      min_mireds = Map.get(attrs, "min_mireds")
      max_mireds = Map.get(attrs, "max_mireds")
      min_kelvin = Map.get(attrs, "min_color_temp_kelvin")
      max_kelvin = Map.get(attrs, "max_color_temp_kelvin")

      range =
        cond do
          is_number(min_kelvin) and is_number(max_kelvin) ->
            %{
              "min_kelvin" => round(min_kelvin),
              "max_kelvin" => round(max_kelvin)
            }

          is_number(min_mireds) and is_number(max_mireds) ->
            %{
              "min_mireds" => round(min_mireds),
              "max_mireds" => round(max_mireds)
            }

          true ->
            nil
        end

      if range do
        Map.put(acc, state["entity_id"], range)
      else
        acc
      end
    end)
  end

  defp merge_entity_registry(light_entities, entity_registry) do
    registry_by_entity_id =
      entity_registry
      |> Enum.filter(&is_map/1)
      |> Map.new(fn entity -> {entity["entity_id"], entity} end)

    Enum.map(light_entities, fn entity ->
      registry_entry = Map.get(registry_by_entity_id, entity["entity_id"])
      Map.put(entity, "registry", registry_entry)
    end)
  end

  defp merge_device_registry(light_entities, device_registry) do
    devices_by_id =
      device_registry
      |> Enum.filter(&is_map/1)
      |> Map.new(fn device -> {device["id"], device} end)

    Enum.map(light_entities, fn entity ->
      device_id = entity["device_id"]
      device = if device_id, do: Map.get(devices_by_id, device_id), else: nil
      Map.put(entity, "device", device)
    end)
  end

  defp merge_zone_ids(light_entities, zone_by_entity_id) do
    Enum.map(light_entities, fn entity ->
      zone_id = Map.get(zone_by_entity_id, entity["entity_id"])
      if zone_id, do: Map.put(entity, "zone_id", zone_id), else: entity
    end)
  end

  defp merge_temp_ranges(light_entities, temp_range_by_entity_id) do
    Enum.map(light_entities, fn entity ->
      range = Map.get(temp_range_by_entity_id, entity["entity_id"])
      if range, do: Map.put(entity, "temp_range", range), else: entity
    end)
  end

  defp supported_color_modes_by_entity_id(states) do
    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state -> String.starts_with?(state["entity_id"], "light.") end)
    |> Enum.reduce(%{}, fn state, acc ->
      modes = get_in(state, ["attributes", "supported_color_modes"])

      if is_list(modes) do
        Map.put(acc, state["entity_id"], modes)
      else
        acc
      end
    end)
  end

  defp merge_color_modes(light_entities, color_modes_by_entity_id) do
    Enum.map(light_entities, fn entity ->
      modes = Map.get(color_modes_by_entity_id, entity["entity_id"])
      if modes, do: Map.put(entity, "supported_color_modes", modes), else: entity
    end)
  end

  defp merge_group_members(light_entities, group_members_by_entity_id) do
    Enum.map(light_entities, fn entity ->
      members = Map.get(group_members_by_entity_id, entity["entity_id"])
      if members, do: Map.put(entity, "members", members), else: entity
    end)
  end

  defp tag_entity_sources(light_entities) do
    Enum.map(light_entities, fn entity ->
      source =
        entity_source(
          get_in(entity, ["registry", "platform"]),
          entity["device"]
        )

      Map.put(entity, "source", source)
    end)
  end

  defp entity_source(platform, device) do
    case platform do
      "hue" -> "hue"
      "lutron_caseta" -> "lutron"
      _ -> source_from_device(device) || "unknown"
    end
  end

  defp source_from_device(device) do
    identifiers = device_identifiers(device)

    cond do
      Enum.any?(identifiers, &match?({"hue", _}, &1)) -> "hue"
      Enum.any?(identifiers, &match?({"lutron_caseta", _}, &1)) -> "lutron"
      true -> nil
    end
  end

  defp device_identifiers(%{"identifiers" => identifiers}) when is_list(identifiers) do
    Enum.map(identifiers, fn
      [domain, value] -> {domain, value}
      {domain, value} -> {domain, value}
      _ -> nil
    end)
    |> Enum.filter(& &1)
  end

  defp device_identifiers(_device), do: []

  defp simplify_disabled(entries) do
    Enum.map(entries, fn entry ->
      %{
        entity_id: entry["entity_id"],
        name: entry["name"] || entry["original_name"] || entry["entity_id"]
      }
    end)
  end

  # A light configured in YAML without a `unique_id` has a state and no registry entry. It
  # is not imported (its entity ID changes on rename), and the normalizer lists it as
  # skipped.
  defp unregistered_lights(states, entity_registry) do
    registered =
      entity_registry
      |> Enum.filter(&is_map/1)
      |> MapSet.new(& &1["entity_id"])

    states
    |> Enum.filter(&is_map/1)
    |> Enum.filter(fn state ->
      entity_id = state["entity_id"]

      is_binary(entity_id) and String.starts_with?(entity_id, "light.") and
        not MapSet.member?(registered, entity_id)
    end)
    |> Enum.map(fn state ->
      %{
        entity_id: state["entity_id"],
        name: get_in(state, ["attributes", "friendly_name"]) || state["entity_id"]
      }
    end)
  end

  defp simplify_lights(light_entities) do
    Enum.map(light_entities, fn entity ->
      registry = entity["registry"] || %{}
      device = entity["device"]

      %{
        entity_id: entity["entity_id"],
        name: registry["name"],
        original_name: registry["original_name"],
        unique_id: registry["unique_id"],
        platform: registry["platform"],
        area_id: registry["area_id"],
        config_entry_id: registry["config_entry_id"],
        device_id: entity["device_id"],
        zone_id: entity["zone_id"],
        source: entity["source"],
        temp_range: entity["temp_range"],
        supported_color_modes: entity["supported_color_modes"],
        members: entity["members"],
        device: simplify_device(device)
      }
    end)
  end

  defp simplify_device(device) when is_map(device) do
    %{
      id: device["id"],
      name: device["name"],
      manufacturer: device["manufacturer"],
      model: device["model"],
      identifiers: device["identifiers"],
      connections: device["connections"],
      via_device_id: device["via_device_id"]
    }
  end

  defp simplify_device(_device), do: nil

  defp simplify_groups(groups, group_members_by_entity_id) do
    Enum.map(groups, fn entity ->
      members = Map.get(group_members_by_entity_id, entity["entity_id"], [])

      %{
        entity_id: entity["entity_id"],
        name: entity["name"],
        original_name: entity["original_name"],
        unique_id: entity["unique_id"],
        platform: entity["platform"],
        area_id: entity["area_id"],
        config_entry_id: entity["config_entry_id"],
        members: members
      }
    end)
  end

  defp simplify_scene(scene) when is_map(scene) do
    attrs = scene["attributes"] || %{}
    entity_id = scene["entity_id"]

    %{
      source_id: entity_id,
      name: attrs["friendly_name"] || entity_id,
      display_name: attrs["friendly_name"],
      metadata: %{
        "state" => scene["state"],
        "attributes" => attrs
      }
    }
  end

  defp simplify_scene(_scene), do: nil

  defp hueworks_managed_scene?(scene) when is_map(scene) do
    attrs = scene["attributes"] || %{}
    attrs["hueworks_managed"] == true
  end

  defp hueworks_managed_scene?(_scene), do: false

  defp request(pid, type, params) do
    client_module().request(pid, type, params)
  end

  defp client_module do
    Application.get_env(:hueworks, :ha_import_client, Client)
  end
end
