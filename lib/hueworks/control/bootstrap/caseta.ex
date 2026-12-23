defmodule Hueworks.Control.Bootstrap.Caseta do
  @moduledoc false

  alias Hueworks.Control.Bootstrap.Observations
  alias Hueworks.Control.{CasetaLeap, Indexes, StateParser}
  alias Hueworks.Schemas.Bridge

  def run(%Bridge{} = bridge, opts \\ []) do
    ssl = Keyword.get(opts, :ssl_module, :ssl)
    indexes = Indexes.observation_indexes(bridge.id, :caseta)
    snapshot = Observations.capture(indexes)

    with :ok <- Hueworks.RuntimeIO.ensure_enabled(),
         {:ok, socket} <- CasetaLeap.connect(bridge, ssl) do
      try do
        request = %{"CommuniqueType" => "ReadRequest", "Header" => %{"Url" => "/zone/status"}}

        with :ok <- CasetaLeap.set_socket_opts(ssl, socket),
             :ok <- CasetaLeap.send_request(ssl, socket, request),
             {:ok, decoded} <-
               CasetaLeap.read_until_match(ssl, socket, "/zone/status", 5_000, :message),
             {:ok, zones} <- CasetaLeap.zone_statuses(decoded) do
          unless Indexes.stale?(indexes, bridge.id) do
            zones |> Enum.reduce(snapshot, &hydrate/2) |> Observations.finish()
          end

          :ok
        end
      after
        ssl.close(socket)
      end
    end
  end

  defp hydrate(zone, snapshot) do
    source_id =
      zone |> get_in(["Zone", "href"]) |> to_string() |> String.split("/") |> List.last()

    case snapshot.lights[source_id] do
      nil -> snapshot
      entry -> Observations.light(snapshot, entry, StateParser.caseta_level_state(zone["Level"]))
    end
  end
end
