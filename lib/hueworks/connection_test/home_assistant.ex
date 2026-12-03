defmodule Hueworks.ConnectionTest.HomeAssistant do
  @moduledoc false

  alias Hueworks.ConnectionTest.Message
  alias Hueworks.HomeAssistant.Host

  def test(host, token) do
    case Host.validate(host) do
      {:ok, _base_url} -> request_config(host, token)
      {:error, :invalid_host} -> {:error, invalid_host_message()}
    end
  end

  defp request_config(host, token) do
    url = Host.http_url(host, "/api/config")
    headers = [{"Authorization", "Bearer #{token}"}]

    case HTTPoison.get(url, headers, recv_timeout: 5_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        body
        |> Jason.decode()
        |> config_result(host)

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        {:error, Message.http(:ha, host, status, body)}

      {:error, %HTTPoison.Error{reason: reason}} ->
        {:error, Message.transport(:ha, host, reason)}
    end
  end

  # Only Home Assistant's configuration carries `version`; another web application on the
  # address answers 200 with its own page. A blank location name still passes.
  defp config_result({:ok, %{"version" => version} = config}, _host)
       when is_binary(version) and version != "" do
    case config["location_name"] do
      name when is_binary(name) and name != "" -> {:ok, name}
      _name -> :ok
    end
  end

  defp config_result(_decoded, host), do: {:error, Message.http(:ha, host, 404, "")}

  defp invalid_host_message do
    "Enter the Home Assistant address as scheme, host, and port only " <>
      "(for example http://homeassistant.local:8123), then retry."
  end
end
