defmodule Hueworks.ExportHarness do
  @moduledoc """
  Drives the Home Assistant export the way its current MQTT client's handler does: the
  real `Export.Handler`, started with the arguments the export gave that client, including
  its token. A report or message from a client the export has replaced is ignored, so tests
  fake the broker through the client the export holds now.
  """

  alias Hueworks.HomeAssistant.Export
  alias Hueworks.HomeAssistant.Export.Handler

  def report_connected(server \\ Export),
    do: with_handler(server, &Handler.connection(:up, &1))

  def report_disconnected(server \\ Export),
    do: with_handler(server, &Handler.connection(:down, &1))

  def deliver_message(topic_levels, payload, server \\ Export),
    do: with_handler(server, &Handler.handle_message(topic_levels, payload, &1))

  @doc "The handler state the export's current client was started with."
  def current_handler(server \\ Export) do
    pid = GenServer.whereis(server)
    %{client_token: token} = :sys.get_state(pid)
    {:ok, state} = Handler.init([pid, Export.client_id(), [], token])
    state
  end

  defp with_handler(server, fun) do
    {:ok, _state} = server |> current_handler() |> fun.()
    :ok
  end
end
