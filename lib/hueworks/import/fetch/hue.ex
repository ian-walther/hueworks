defmodule Hueworks.Import.Fetch.Hue do
  @moduledoc """
  Fetch minimal Hue data needed for import.
  """

  require Logger

  alias Hueworks.ConnectionTest
  alias Hueworks.Import.Fetch.Common
  alias Hueworks.Schemas.Bridge

  def fetch do
    bridges = Common.load_enabled_bridges(:hue)

    bridges =
      Enum.map(bridges, &fetch_bridge(&1, true))

    %{
      bridges: bridges,
      exported_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  def fetch_for_bridge(bridge) do
    fetch_bridge(bridge, false)
  end

  defp fetch_bridge(bridge, log?) do
    api_key = Bridge.credentials_struct(bridge).api_key

    if Common.invalid_credential?(api_key) do
      raise "Missing Hue api_key for bridge #{bridge.name} (#{bridge.host})"
    end

    if log? do
      Logger.info("Fetching Hue lights from #{bridge.name}...")
    end

    lights =
      fetch_endpoint(bridge.host, api_key, "/lights")
      |> add_hue_macs()
      |> simplify_hue_lights()

    groups =
      fetch_endpoint(bridge.host, api_key, "/groups")
      |> simplify_hue_groups()

    %{
      name: bridge.name,
      host: bridge.host,
      lights: lights,
      groups: groups
    }
  end

  # Every failure raises; `Pipeline.fetch_raw/1` turns the raise into `{:error, message}`.
  # A reply that is not a JSON object, or that carries Hue's error array (the v1 API answers
  # a revoked key with HTTP 200 and `[{"error": ...}]`), would otherwise read as an empty
  # bridge. Messages never include the request URL: it contains the API key.
  defp fetch_endpoint(host, api_key, endpoint) do
    url = "http://#{host}/api/#{api_key}#{endpoint}"

    case HTTPoison.get(url, [], recv_timeout: 10_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        body
        |> Jason.decode()
        |> decoded_reply!(host, endpoint)

      {:ok, %HTTPoison.Response{status_code: status_code}} ->
        raise "Hue at #{host} answered #{endpoint} with HTTP #{status_code}. " <>
                "Check the address and bridge type, then retry."

      {:error, %HTTPoison.Error{reason: reason}} ->
        raise transport_message(host, reason)
    end
  end

  defp decoded_reply!({:ok, %{"error" => _} = data}, host, _endpoint),
    do: raise(ConnectionTest.Hue.api_error_message(host, [data]))

  defp decoded_reply!({:ok, data}, _host, _endpoint) when is_map(data), do: data

  defp decoded_reply!({:ok, data}, host, endpoint) when is_list(data) do
    if Enum.any?(data, &match?(%{"error" => _}, &1)) do
      raise ConnectionTest.Hue.api_error_message(host, data)
    else
      raise unreadable_message(host, endpoint)
    end
  end

  defp decoded_reply!(_decoded, host, endpoint), do: raise(unreadable_message(host, endpoint))

  defp unreadable_message(host, endpoint) do
    "Hue at #{host} answered #{endpoint} with a reply HueWorks could not read. " <>
      "Check the address and bridge type, then retry."
  end

  defp transport_message(host, reason)
       when reason in [:nxdomain, :econnrefused, :timeout, :etimedout],
       do: ConnectionTest.Message.transport(:hue, host, reason)

  defp transport_message(host, _reason) do
    "Hue at #{host} could not be reached. Check the address and network, then retry."
  end

  defp add_hue_macs(lights) when is_map(lights) do
    Map.new(lights, fn {id, light} ->
      mac = hue_uniqueid_to_mac(light["uniqueid"])
      {id, Map.put(light, "mac", mac)}
    end)
  end

  defp hue_uniqueid_to_mac(uniqueid) when is_binary(uniqueid) do
    uniqueid
    |> String.split("-", parts: 2)
    |> List.first()
  end

  defp hue_uniqueid_to_mac(_uniqueid), do: nil

  defp simplify_hue_lights(lights) when is_map(lights) do
    Map.new(lights, fn {id, light} ->
      control = get_in(light, ["capabilities", "control"])
      ct = (is_map(control) && control["ct"]) || %{}
      state = light["state"] || %{}

      supports_brightness = Map.has_key?(state, "bri")
      {supports_color, supports_color_temp} = color_support(control, light["type"], state)
      ct_min = ct["min"]
      ct_max = ct["max"]

      {id,
       %{
         id: id,
         name: light["name"],
         uniqueid: light["uniqueid"],
         mac: light["mac"],
         modelid: light["modelid"],
         productname: light["productname"],
         type: light["type"],
         capabilities: %{
           brightness: supports_brightness,
           color: supports_color,
           color_temp: supports_color_temp,
           control: %{
             ct: %{
               min: ct_min,
               max: ct_max
             }
           }
         }
       }}
    end)
  end

  # The capabilities block is the first source. Only when a lamp reports none (some
  # third-party lamps) are color and temperature read from its type and its state.
  defp color_support(control, _type, _state) when is_map(control) do
    {Map.has_key?(control, "colorgamut") or Map.has_key?(control, "colorgamuttype"),
     Map.has_key?(control, "ct")}
  end

  defp color_support(_control, type, state) do
    type = if is_binary(type), do: String.downcase(type), else: ""

    {String.contains?(type, "color light") or Map.has_key?(state, "xy"),
     type in ["color temperature light", "extended color light"] or Map.has_key?(state, "ct")}
  end

  defp simplify_hue_groups(groups) when is_map(groups) do
    Map.new(groups, fn {id, group} ->
      {id,
       %{
         id: id,
         name: group["name"],
         type: group["type"],
         lights: group["lights"] || []
       }}
    end)
  end
end
