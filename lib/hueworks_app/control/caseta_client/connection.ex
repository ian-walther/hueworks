defmodule Hueworks.Control.CasetaClient.Connection do
  @moduledoc false
  use GenServer, restart: :temporary, shutdown: 1_000
  require Logger

  alias Hueworks.Control.{CasetaBridge, CasetaLeap}

  @timeout 5_000
  @idle_ms 30_000
  @initial_retry_ms 1_000
  @ping %{"CommuniqueType" => "ReadRequest", "Header" => %{"Url" => "/server/1/status/ping"}}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  def request(pid, payload), do: GenServer.call(pid, {:request, payload}, :infinity)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    ssl = Application.get_env(:hueworks, :caseta_client_ssl_module, :ssl)

    {:ok,
     %{
       bridge_id: Keyword.fetch!(opts, :bridge_id),
       ssl: Keyword.get(opts, :ssl, ssl),
       lookup: Keyword.get(opts, :lookup, &CasetaBridge.connection_for/1),
       idle_ms: Keyword.get(opts, :idle_ms, @idle_ms),
       retry_ms: @initial_retry_ms,
       endpoint: nil,
       socket: nil
     }}
  end

  @impl true
  def handle_call({:request, payload}, {caller, _} = from, state) do
    case ensure_connected(state) do
      {:ok, connected, connection_ms} ->
        # An executor timeout during a slow reconnect must not leave a queued write.
        if Process.alive?(caller) do
          dispatch(connected, from, payload, connection_ms)
        else
          idle(connected)
        end

      {:error, reason, disconnected} ->
        GenServer.reply(from, {:error, reason})
        reconnect(disconnected, reason)
    end
  end

  @impl true
  def handle_cast(:warm, state), do: maintain(state)

  @impl true
  def handle_info(:timeout, state), do: maintain(state)

  @impl true
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  defp dispatch(state, from, payload, connection_ms) do
    started = now()

    case CasetaLeap.exchange(state.ssl, state.socket, payload, @timeout) do
      :ok ->
        GenServer.reply(from, {:ok, %{connection_ms: connection_ms, request_ms: now() - started}})
        idle(state)

      {:error, {:http_error, _, _}} = error ->
        GenServer.reply(from, error)
        idle(state)

      # The bridge may already have accepted the command. Reconnect, but only
      # the executor can decide whether the command is still worth retrying.
      {:error, reason} = error ->
        GenServer.reply(from, error)
        reconnect(close(state), reason)
    end
  end

  defp maintain(state) do
    case ensure_connected(state) do
      {:ok, connected, _} when is_nil(state.socket) ->
        idle(connected)

      {:ok, connected, _} ->
        case CasetaLeap.exchange(connected.ssl, connected.socket, @ping, @timeout) do
          :ok -> idle(connected)
          {:error, reason} -> reconnect(close(connected), reason)
        end

      {:error, reason, disconnected} ->
        reconnect(disconnected, reason)
    end
  end

  defp idle(state), do: {:noreply, state, state.idle_ms}

  defp reconnect(state, reason)
       when reason in [:bridge_disabled, :bridge_not_found, :missing_credentials],
       do: {:stop, :normal, state}

  defp reconnect(state, reason) do
    if state.retry_ms == @initial_retry_ms do
      Logger.warning(
        "caseta_command_disconnected bridge_id=#{state.bridge_id} reason=#{inspect(reason_tag(reason))}"
      )
    end

    {:noreply, %{state | retry_ms: min(state.retry_ms * 2, 30_000)}, state.retry_ms}
  end

  # SSL errors can carry certificate paths and the full set of connection options.
  defp reason_tag({:ssl_send, reason}), do: reason_tag(reason)
  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag({tag, _}) when is_atom(tag), do: tag
  defp reason_tag({:http_error, _, _}), do: :http_error
  defp reason_tag(_), do: :unknown

  defp ensure_connected(state) do
    case state.lookup.(%{bridge_id: state.bridge_id}) do
      {:ok, host, opts} when state.endpoint == {host, opts} and not is_nil(state.socket) ->
        {:ok, state, 0}

      {:ok, host, opts} ->
        connect(close(state), host, opts)

      {:error, reason} ->
        {:error, reason, close(state)}
    end
  end

  defp connect(state, host, opts) do
    started = now()

    ssl_opts =
      [active: false, packet: :line, send_timeout: @timeout, send_timeout_close: true] ++ opts

    case CasetaLeap.connect(host, ssl_opts, state.ssl) do
      {:ok, socket} ->
        state = %{state | socket: socket, endpoint: {host, opts}, retry_ms: @initial_retry_ms}
        {:ok, state, now() - started}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp close(%{socket: nil} = state), do: state

  defp close(state) do
    state.ssl.close(state.socket)
    %{state | socket: nil, endpoint: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
