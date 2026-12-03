defmodule Hueworks.Import.Fetch.Caseta do
  @moduledoc """
  Fetch minimal Lutron Caseta data needed for import.
  """

  require Logger

  alias Hueworks.ConnectionTest
  alias Hueworks.Control.CasetaLeap
  alias Hueworks.Import.Fetch.Common

  @expected_lists %{"/device" => "Devices", "/button" => "Buttons"}

  def fetch do
    :caseta
    |> Common.load_enabled_bridge!()
    |> fetch_snapshot(true)
    |> Map.put(:exported_at, DateTime.utc_now() |> DateTime.to_iso8601())
  end

  def fetch_for_bridge(bridge) do
    fetch_snapshot(bridge, false)
  end

  # Any failed connect or read raises. A partial snapshot would read as "this bridge has no
  # Picos or lights", which the Pico sync and reimport would act on by deleting rows.
  defp fetch_snapshot(bridge, log?) do
    socket = connect!(bridge)

    try do
      case CasetaLeap.set_socket_opts(:ssl, socket, active: false, packet: :line) do
        :ok -> :ok
        {:error, reason} -> raise ConnectionTest.Message.transport(:caseta, bridge.host, reason)
      end

      if log? do
        Logger.info("Fetching Lutron devices...")
      end

      devices = read_endpoint!(socket, bridge.host, "/device")

      if log? do
        Logger.info("Fetching Lutron buttons...")
      end

      buttons = read_endpoint!(socket, bridge.host, "/button")

      %{
        bridge_ip: bridge.host,
        lights: lutron_lights(devices),
        pico_buttons: lutron_buttons(devices, buttons)
      }
    after
      :ssl.close(socket)
    end
  end

  defp connect!(bridge) do
    case CasetaLeap.connect(bridge) do
      {:ok, socket} ->
        socket

      {:error, :missing_credentials} ->
        raise "Missing Caseta TLS credentials for bridge #{bridge.name} (#{bridge.host})"

      {:error, reason} ->
        Logger.warning("Lutron connection failed: #{inspect(reason)}")
        raise ConnectionTest.Caseta.connect_error_message(bridge.host, reason)
    end
  end

  defp read_endpoint!(socket, host, url) do
    case read_endpoint(socket, url) do
      # The reason (`:closed`, `:timeout`, a send error) is logged by `read_endpoint/5`;
      # the message names the bridge and the read only.
      %{error: _reason} ->
        raise "Caseta at #{host} stopped answering while HueWorks read #{url}. " <>
                "Retry once the bridge is idle."

      %{responses: responses} = result ->
        Enum.each(responses, &require_success!(&1, host, url))

        unless no_buttons_reply?(url, responses) do
          require_list!(result, host, url)
        end

        result
    end
  end

  # A bridge with no button devices answers `/button` with a successful status and no
  # Body. Only a missing Body means "no buttons": a Body without a Buttons list is still
  # refused, and when some pages carry a Body, those pages decide. `/device` gets no such
  # allowance, since the bridge lists itself as a device.
  defp no_buttons_reply?("/button", responses),
    do: not Enum.any?(responses, &is_map(&1["Body"]))

  defp no_buttons_reply?(_url, _responses), do: false

  defp require_success!(response, host, url) do
    case get_in(response, ["Header", "StatusCode"]) do
      "2" <> _rest ->
        :ok

      status when is_binary(status) and status != "" ->
        raise "Caseta at #{host} answered #{url} with LEAP status #{status}. " <>
                "Retry once the bridge is idle."

      _missing ->
        raise "Caseta at #{host} answered #{url} without a status. " <>
                "Retry once the bridge is idle."
    end
  end

  defp require_list!(%{merged_list_key: key}, host, url) do
    expected = Map.fetch!(@expected_lists, url)

    if key != expected do
      raise "Caseta at #{host} answered #{url} without a #{expected} list. " <>
              "Retry once the bridge is idle."
    end
  end

  defp read_endpoint(socket, url, timeout \\ 5000) do
    read_endpoint(socket, url, timeout, nil, [])
  end

  defp read_endpoint(socket, url, timeout, paging, acc) do
    header =
      if paging do
        %{"Url" => url, "Paging" => paging}
      else
        %{"Url" => url}
      end

    request = %{
      "CommuniqueType" => "ReadRequest",
      "Header" => header
    }

    with :ok <- CasetaLeap.send_request(:ssl, socket, request),
         {:ok, decoded} <- read_until_match(socket, url, timeout) do
      responses = acc ++ [decoded]

      case next_paging(decoded) do
        nil -> finalize_responses(responses)
        next -> read_endpoint(socket, url, timeout, next, responses)
      end
    else
      {:error, reason} ->
        Logger.warning("Failed to read #{url}: #{inspect(reason)}")
        %{error: inspect(reason)}
    end
  end

  defp next_paging(decoded) do
    paging = get_in(decoded, ["Header", "Paging"]) || %{}
    start = paging["Start"]
    limit = paging["Limit"]
    total = paging["Total"]

    cond do
      is_integer(start) and is_integer(limit) and is_integer(total) and start + limit < total ->
        %{"Start" => start + limit, "Limit" => limit}

      true ->
        nil
    end
  end

  defp finalize_responses(responses) do
    bodies = responses |> Enum.map(& &1["Body"]) |> Enum.filter(&is_map/1)
    {list_key, merged_list} = merge_bodies(bodies)
    base_body = List.first(bodies) || %{}

    %{
      responses: responses,
      merged_body:
        if list_key do
          Map.put(base_body, list_key, merged_list)
        else
          base_body
        end,
      merged_list_key: list_key
    }
  end

  defp merge_bodies(bodies) do
    list_keys =
      bodies
      |> Enum.map(&find_list_key/1)

    case Enum.uniq(list_keys) do
      [list_key] when not is_nil(list_key) ->
        merged =
          bodies
          |> Enum.flat_map(fn body -> Map.get(body, list_key, []) end)

        {list_key, merged}

      _ ->
        {nil, []}
    end
  end

  defp find_list_key(body) do
    body
    |> Enum.find_value(fn {key, value} ->
      if is_list(value), do: key, else: nil
    end)
  end

  defp read_until_match(socket, url, timeout) do
    CasetaLeap.read_until_match(socket, url, timeout, :message)
  end

  defp lutron_lights(devices) do
    device_list = get_in(devices, [:merged_body, "Devices"]) || []

    device_list
    |> Enum.filter(&is_list(&1["LocalZones"]))
    |> Enum.map(fn device ->
      zone_href = get_in(device, ["LocalZones", Access.at(0), "href"])
      area_href = get_in(device, ["AssociatedArea", "href"])

      %{
        device_id: href_id(device["href"], "device"),
        zone_id: href_id(zone_href, "zone"),
        name: lutron_device_name(device),
        area_id: href_id(area_href, "area"),
        type: device["DeviceType"],
        model: device["ModelNumber"],
        serial: device["SerialNumber"]
      }
    end)
    |> Enum.filter(& &1.zone_id)
  end

  defp lutron_buttons(devices, buttons) do
    device_list = get_in(devices, [:merged_body, "Devices"]) || []
    button_list = get_in(buttons, [:merged_body, "Buttons"]) || []

    button_group_devices =
      device_list
      |> Enum.filter(&is_list(&1["ButtonGroups"]))
      |> Enum.flat_map(fn device ->
        Enum.map(device["ButtonGroups"], fn group ->
          {href_id(group["href"], "buttongroup"), device}
        end)
      end)
      |> Enum.filter(fn {group_id, _device} -> group_id end)
      |> Map.new()

    button_list
    |> Enum.map(fn button ->
      parent_id = get_in(button, ["Parent", "href"]) |> href_id("buttongroup")
      device = button_group_devices[parent_id]
      area_href = get_in(device || %{}, ["AssociatedArea", "href"])

      %{
        button_id: href_id(button["href"], "button"),
        button_number: button["ButtonNumber"],
        parent_device_id: href_id(get_in(device || %{}, ["href"]), "device"),
        device_name: lutron_device_name(device || %{}),
        area_id: href_id(area_href, "area")
      }
    end)
    |> Enum.filter(& &1.button_id)
  end

  defp href_id(href, type) do
    case String.split(to_string(href || ""), "/", trim: true) do
      [^type, id] -> id
      _ -> nil
    end
  end

  defp lutron_device_name(device) do
    cond do
      is_list(device["FullyQualifiedName"]) ->
        Enum.join(device["FullyQualifiedName"], " / ")

      is_binary(device["Name"]) ->
        device["Name"]

      true ->
        "Unknown device"
    end
  end
end
