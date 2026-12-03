defmodule Hueworks.HomeAssistant.Export.Handler do
  @moduledoc false

  use Tortoise.Handler

  # `token` is the export's own mark for the client this handler belongs to. Every client
  # shares one client ID, so the export tells its current client's reports from those of a
  # client it has replaced by the token, not by the sending process (the handler runs in
  # Tortoise's controller, not in the pid the supervisor returns).
  @type state :: %{
          server: pid(),
          client_id: String.t(),
          token: reference(),
          subscriptions: [{String.t(), non_neg_integer()}],
          subscribed?: boolean()
        }

  @spec init(list(term())) :: {:ok, state()}
  def init([server, client_id, topic_filters, token]) do
    subscriptions =
      topic_filters
      |> List.wrap()
      |> Enum.map(&{&1, 0})

    {:ok,
     %{
       server: server,
       client_id: client_id,
       token: token,
       subscriptions: subscriptions,
       subscribed?: false
     }}
  end

  @spec connection(atom(), state()) :: {:ok, state()}
  # The server subscribes once it has deleted any retained command, so the broker has
  # nothing to replay; subscribing here would let a replay arrive before those deletes.
  def connection(:up, state) do
    send(state.server, {:mqtt_connected, state.client_id, state.token})
    {:ok, state}
  end

  def connection(:down, state) do
    send(state.server, {:mqtt_disconnected, state.client_id, state.token})
    {:ok, %{state | subscribed?: false}}
  end

  def connection(_status, state), do: {:ok, state}

  @spec subscription(term(), term(), state()) :: {:ok, state()}
  def subscription(_status, _topic_filter, state), do: {:ok, state}

  @spec handle_message(list(String.t()), term(), state()) :: {:ok, state()}
  def handle_message(topic_levels, payload, state) do
    send(state.server, {:mqtt_message, state.token, topic_levels, payload})
    {:ok, state}
  end

  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, _state), do: :ok
end
