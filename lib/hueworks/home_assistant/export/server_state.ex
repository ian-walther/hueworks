defmodule Hueworks.HomeAssistant.Export.ServerState do
  @moduledoc false

  @enforce_keys [:config, :connection_pid, :settings_session]
  defstruct [
    :config,
    :connection_pid,
    :settings_session,
    connection_monitor: nil,
    # The mark the current client's handler puts on its reports; nil with no client.
    client_token: nil,
    # Whether the current client reported its connection up and has not reported it down.
    # A live client pid can still be connecting.
    connected?: false,
    # When the current client last reported its connection up (monotonic milliseconds).
    connected_at: nil,
    # The reference the current connection's command subscription result arrives under.
    subscription_ref: nil,
    # Whether the current client has connected before (a later connect is a reconnect in
    # place), and whether commands are held until the export's own subscription is
    # acknowledged after such a reconnect.
    connected_once?: false,
    commands_held?: false,
    retry_timer: nil,
    retry_attempt: 0
  ]

  def new do
    %__MODULE__{config: nil, connection_pid: nil, settings_session: nil}
  end
end
