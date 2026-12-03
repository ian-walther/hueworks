defmodule Hueworks.ConnectionTest.Hue do
  @moduledoc false

  alias Hueworks.ConnectionTest.Message

  # `/config` is the one Hue v1 resource an unknown key may read: the bridge answers it with
  # the short public config. Only a key it accepts gets the full config, which carries these.
  @authorized_config_keys ~w(ipaddress linkbutton whitelist)

  def test(host, api_key, opts \\ []) do
    url = "http://#{host}/api/#{api_key}/config"
    http = Keyword.get(opts, :http, HTTPoison)

    case http.get(url, [], recv_timeout: 5_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        body
        |> Jason.decode()
        |> config_result(host)

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        {:error, Message.http(:hue, host, status, body)}

      {:error, %HTTPoison.Error{reason: reason}} ->
        {:error, Message.transport(:hue, host, reason)}
    end
  end

  defp config_result({:ok, errors}, host) when is_list(errors),
    do: {:error, api_error_message(host, errors)}

  defp config_result({:ok, %{"error" => _} = error}, host),
    do: {:error, api_error_message(host, [error])}

  defp config_result({:ok, config}, host) when is_map(config) do
    cond do
      not Enum.any?(@authorized_config_keys, &Map.has_key?(config, &1)) ->
        {:error, Message.http(:hue, host, 401, "")}

      is_binary(config["name"]) and config["name"] != "" ->
        {:ok, %{name: config["name"], external_id: normalize_external_id(config["bridgeid"])}}

      true ->
        :ok
    end
  end

  # A body that is not JSON, or JSON that is not an object or an error list.
  defp config_result(_decoded, host), do: {:error, Message.not_a_bridge(:hue, host)}

  @doc """
  The message for a Hue v1 error array. The bridge answers a key it does not accept with
  HTTP 200 and `[{"error": {"type": 1, ...}}]`, so type 1 reads as a rejected key.
  """
  def api_error_message(host, errors) when is_list(errors) do
    errors
    |> Enum.find_value(fn
      %{"error" => error} when is_map(error) -> error
      _entry -> nil
    end)
    |> case do
      %{"type" => 1} ->
        Message.http(:hue, host, 401, "")

      %{"description" => description} when is_binary(description) and description != "" ->
        "Hue at #{host} answered with an error: #{String.slice(description, 0, 160)}. Retry the request."

      _error ->
        "Hue at #{host} answered with an error. Retry the request."
    end
  end

  defp normalize_external_id(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      external_id -> external_id
    end
  end

  defp normalize_external_id(_value), do: nil
end
