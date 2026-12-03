defmodule Hueworks.Subscription.HueEventStream.Connection do
  @moduledoc false

  use GenServer

  require Logger

  alias Hueworks.Subscription.HueEventStream.{Mapper, Parser}
  alias Hueworks.Control.Indexes

  @refresh_interval_ms 2_000
  @reconnect_delay_ms 2_000
  @max_reconnect_delay_ms 60_000
  @idle_timeout_ms 300_000

  def start_link(bridge, opts \\ []) do
    GenServer.start_link(__MODULE__, {bridge, opts}, [])
  end

  def refresh(pid, _bridge) do
    :ok = GenServer.call(pid, :refresh_indexes)
    {:ok, pid}
  end

  @impl true
  def handle_call(:refresh_indexes, _from, state) do
    {:reply, :ok, refresh_indexes(state)}
  end

  @impl true
  def init({bridge, opts}) do
    lights_by_id = Indexes.lights_by_source_id(bridge.id, :hue)
    groups_by_id = Indexes.groups_by_source_id(bridge.id, :hue)
    {group_light_ids, group_lights} = Mapper.load_group_maps(bridge.id)

    state = %{
      bridge: bridge,
      http_get: Keyword.get(opts, :http_get, &HTTPoison.get/3),
      ref: nil,
      async_response: nil,
      buffer: "",
      lights_by_id: lights_by_id,
      groups_by_id: groups_by_id,
      group_light_ids: group_light_ids,
      group_lights: group_lights,
      last_refresh_at: 0,
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, @idle_timeout_ms),
      idle_timer: nil,
      refused_delay_ms: @reconnect_delay_ms,
      stream_pids: []
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_info(:connect, state) do
    api_key = Hueworks.Schemas.Bridge.credentials_struct(state.bridge).api_key

    if is_binary(api_key) and api_key != "" do
      url = "https://#{state.bridge.host}/eventstream/clip/v2"

      headers = [
        {"hue-application-key", api_key},
        {"Accept", "text/event-stream"},
        {"Connection", "keep-alive"}
      ]

      links_before = linked_pids()

      result =
        state.http_get.(
          url,
          headers,
          recv_timeout: :infinity,
          stream_to: self(),
          async: :once,
          # Hue bridge SSE certs are self-signed on the LAN.
          hackney: [insecure: true]
        )

      # HTTPoison streams the response through a process it spawns linked to this one (its
      # transformer). It ends on its own when the response ends or errors, but not when the
      # response is dropped, so it is remembered here and ended with the response. Other
      # links made during the request (hackney's own processes) are left alone.
      stream_pids = Enum.filter(linked_pids() -- links_before, &transformer?/1)

      case result do
        {:ok, %HTTPoison.AsyncResponse{id: ref} = async_response} ->
          state =
            Map.merge(state, %{
              ref: ref,
              async_response: async_response,
              buffer: "",
              stream_pids: stream_pids
            })

          {:noreply, arm_idle_timer(state)}

        {:error, reason} ->
          release_stream_pids(stream_pids)

          Logger.warning(
            "Hue SSE failed to connect to #{state.bridge.name} (#{state.bridge.host}): #{inspect(reason)}"
          )

          schedule_reconnect()
          {:noreply, state}
      end
    else
      Logger.warning("Hue SSE missing api_key for #{state.bridge.name} (#{state.bridge.host})")
      schedule_reconnect()
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(%HTTPoison.AsyncStatus{id: ref, code: 200}, %{ref: ref} = state) do
    HTTPoison.stream_next(state.async_response)
    {:noreply, state |> Map.put(:refused_delay_ms, @reconnect_delay_ms) |> arm_idle_timer()}
  end

  # The bridge answers 403 once the application key has been removed. The body is not an
  # event stream, so the response is dropped and asked for again, less often each time.
  @impl true
  def handle_info(%HTTPoison.AsyncStatus{id: ref, code: code}, %{ref: ref} = state) do
    delay = Map.get(state, :refused_delay_ms, @reconnect_delay_ms)

    Logger.warning(
      "Hue SSE refused by #{state.bridge.name} (#{state.bridge.host}) with HTTP #{code}; " <>
        "retrying in #{delay} ms"
    )

    schedule_reconnect(delay)

    state
    |> drop_response()
    |> Map.put(:refused_delay_ms, min(delay * 2, @max_reconnect_delay_ms))
    |> then(&{:noreply, &1})
  end

  @impl true
  def handle_info(%HTTPoison.AsyncHeaders{id: ref, headers: _headers}, %{ref: ref} = state) do
    HTTPoison.stream_next(state.async_response)
    {:noreply, arm_idle_timer(state)}
  end

  @impl true
  def handle_info(%HTTPoison.AsyncChunk{id: ref, chunk: chunk}, %{ref: ref} = state) do
    {resources, rest} = Parser.consume(state.buffer, chunk)
    state = maybe_refresh_indexes(state, resources)
    Enum.each(resources, &Mapper.handle_resource(&1, state))
    HTTPoison.stream_next(state.async_response)
    {:noreply, arm_idle_timer(%{state | buffer: rest})}
  end

  # The transformer ends by itself after delivering the end or the error.
  @impl true
  def handle_info(%HTTPoison.AsyncEnd{id: ref}, %{ref: ref} = state) do
    schedule_reconnect()

    {:noreply,
     state
     |> cancel_idle_timer()
     |> Map.merge(%{ref: nil, async_response: nil, stream_pids: []})}
  end

  @impl true
  def handle_info(%HTTPoison.Error{id: ref, reason: reason}, %{ref: ref} = state)
      when not is_nil(ref) do
    Logger.warning("Hue SSE error from #{state.bridge.name}: #{inspect(reason)}")
    schedule_reconnect()

    {:noreply,
     state
     |> cancel_idle_timer()
     |> Map.merge(%{ref: nil, async_response: nil, stream_pids: []})}
  end

  # A half-open socket (the bridge lost power) delivers nothing and never errors.
  @impl true
  def handle_info({:idle_timeout, token}, %{idle_timer: {_timer, token}} = state) do
    Logger.warning(
      "Hue SSE from #{state.bridge.name} (#{state.bridge.host}) delivered nothing for " <>
        "#{Map.get(state, :idle_timeout_ms, @idle_timeout_ms)} ms; reconnecting"
    )

    send(self(), :connect)
    {:noreply, drop_response(state)}
  end

  @impl true
  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp schedule_reconnect(delay \\ @reconnect_delay_ms) do
    Process.send_after(self(), :connect, delay)
  end

  defp arm_idle_timer(state) do
    state = cancel_idle_timer(state)
    token = make_ref()
    timeout = Map.get(state, :idle_timeout_ms, @idle_timeout_ms)
    timer = Process.send_after(self(), {:idle_timeout, token}, timeout)
    Map.put(state, :idle_timer, {timer, token})
  end

  # A timer message already in the mailbox carries a token that no longer matches.
  defp cancel_idle_timer(state) do
    case Map.get(state, :idle_timer) do
      {timer, _token} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    Map.put(state, :idle_timer, nil)
  end

  # Closing the response releases its socket and ending its transformer releases the
  # process HTTPoison started for it; anything still in flight from it carries a ref that
  # no longer matches and is ignored.
  defp drop_response(state) do
    close_response(state.async_response)
    release_stream_pids(Map.get(state, :stream_pids, []))

    state
    |> cancel_idle_timer()
    |> Map.merge(%{ref: nil, async_response: nil, buffer: "", stream_pids: []})
  end

  # Unlinked first: this process does not trap exits, so the end of a linked process must
  # not arrive here as an exit signal.
  defp release_stream_pids(pids) do
    Enum.each(pids, fn pid ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end)
  end

  defp transformer?(pid) do
    match?({:initial_call, {_module, :transformer, _arity}}, Process.info(pid, :initial_call))
  end

  defp linked_pids do
    {:links, links} = Process.info(self(), :links)
    Enum.filter(links, &is_pid/1)
  end

  defp close_response(%HTTPoison.AsyncResponse{id: ref}) do
    _ = :hackney_manager.with_async_response_pid(ref, &send(&1, {ref, :close}))
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp close_response(_async_response), do: :ok

  defp maybe_refresh_indexes(state, resources) do
    if Mapper.needs_refresh?(resources, state) and
         refresh_due?(System.monotonic_time(:millisecond), state.last_refresh_at) do
      refresh_indexes(state)
    else
      state
    end
  end

  # Monotonic time can be negative, so 0 cannot stand for "long ago"; it means never.
  defp refresh_due?(_now, last_refresh_at) when last_refresh_at in [nil, 0], do: true
  defp refresh_due?(now, last_refresh_at), do: now - last_refresh_at > @refresh_interval_ms

  defp refresh_indexes(state) do
    {group_light_ids, group_lights} = Mapper.load_group_maps(state.bridge.id)

    %{
      state
      | lights_by_id: Indexes.lights_by_source_id(state.bridge.id, :hue),
        groups_by_id: Indexes.groups_by_source_id(state.bridge.id, :hue),
        group_light_ids: group_light_ids,
        group_lights: group_lights,
        last_refresh_at: System.monotonic_time(:millisecond)
    }
  end
end
