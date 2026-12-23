defmodule Hueworks.Control.Bootstrap.Hue do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Control.Bootstrap.Observations
  alias Hueworks.Control.Indexes
  alias Hueworks.Control.StateParser
  alias Hueworks.Repo
  alias Hueworks.Schemas.Bridge

  def run do
    bridges = Repo.all(from(b in Bridge, where: b.type == :hue and b.enabled == true))

    Enum.each(bridges, &run/1)
    :ok
  end

  def run(%Bridge{} = bridge, opts \\ []) do
    with :ok <- Hueworks.RuntimeIO.ensure_enabled(),
         key when is_binary(key) and key != "" <- Bridge.credentials_struct(bridge).api_key,
         indexes = Indexes.observation_indexes(bridge.id, :hue),
         snapshot = Observations.capture(indexes),
         get = Keyword.get(opts, :http_get, &HTTPoison.get/3),
         {:ok, light_states} <- fetch_hue_endpoint(bridge.host, key, "/lights", get),
         {:ok, group_states} <- fetch_hue_endpoint(bridge.host, key, "/groups", get) do
      unless Indexes.stale?(indexes, bridge.id) do
        snapshot = Enum.reduce(light_states, snapshot, &hydrate_light/2)

        group_states |> Enum.reduce(snapshot, &hydrate_group/2) |> Observations.finish()
      end

      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_credentials}
    end
  end

  defp hydrate_light({id, resource}, snapshot) do
    case snapshot.lights[to_string(id)] do
      nil -> snapshot
      entry -> Observations.light(snapshot, entry, StateParser.hue_v1_light_state(resource))
    end
  end

  # The v1 "action" object is the last group command, not an observation.
  # Until grouped_light reports a level or color, members supply those fields.
  defp hydrate_group({id, %{"state" => %{"any_on" => any_on}}}, snapshot) do
    Observations.group(snapshot, to_string(id), StateParser.power_map(any_on))
  end

  defp hydrate_group(_, snapshot), do: snapshot

  defp fetch_hue_endpoint(host, api_key, endpoint, get) do
    url = "http://#{host}/api/#{api_key}#{endpoint}"

    case get.(url, [], recv_timeout: 10_000, timeout: 5_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, data} when is_map(data) -> {:ok, data}
          _ -> {:error, :invalid_response}
        end

      _ ->
        {:error, :request_failed}
    end
  end
end
