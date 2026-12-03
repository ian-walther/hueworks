defmodule Hueworks.StreamLivenessBugHuntTest do
  @moduledoc """
  Failing tests for BH-OBS-14 (Home Assistant) and BH-OBS-15 (Lutron Caseta): neither event
  stream notices a bridge that has gone silent. Every test here is expected to fail until
  its finding is fixed.

      mix test test/hueworks/stream_liveness_bug_hunt_test.exs --only bug_hunt

  Ian, 2026-11-29: an event stream notices a bridge that has gone silent (for example a
  half-open socket after the bridge loses power) and replaces itself. "Replaces itself"
  means the connection process exits; `Hueworks.Subscription.GenericEventStream` monitors
  it and starts a new one. The design pinned here, for both streams:

    * after one keepalive interval with nothing received, the stream sends the bridge's own
      application-level ping;
    * anything received counts as an answer, and the stream stays connected;
    * after one further interval with nothing received, the connection process exits.

  Both streams run as real processes against a loopback server on an ephemeral port. The
  servers forward what the stream sends to the test and write only what the test pushes, so
  a silent bridge here is silent the way a powered-off one is: no pong, no close handshake,
  no TCP close.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Schemas.Light
  alias Hueworks.Subscription.CasetaEventStream.Connection, as: CasetaConnection
  alias Hueworks.Subscription.HomeAssistantEventStream.Connection, as: HAConnection

  @moduletag capture_log: true

  @keepalive_ms 150
  # "Within a generous bound": ten keepalive intervals.
  @bound_ms 10 * @keepalive_ms

  # -- BH-OBS-14: Home Assistant websocket -------------------------------------------------

  describe "Home Assistant event stream" do
    setup do
      previous = Application.get_env(:hueworks, :ha_event_stream_keepalive_ms)
      Application.put_env(:hueworks, :ha_event_stream_keepalive_ms, @keepalive_ms)
      on_exit(fn -> restore_app_env(:hueworks, :ha_event_stream_keepalive_ms, previous) end)
    end

    # The ping is Home Assistant's own websocket command, `{"id": n, "type": "ping"}`, which
    # it answers with `{"id": n, "type": "pong"}`. Message ids must increase over the life of
    # a connection, and the two subscriptions have used 1 and 2. This is from knowledge of the
    # Home Assistant websocket API, not from a capture.
    test "a quiet Home Assistant event stream is pinged, and stays connected while the bridge answers" do
      %{stream: stream, bridge: bridge, light: light} = open_home_assistant_stream!()
      monitor = Process.monitor(stream)

      # Control: the stream is authenticated, subscribed, and delivering reports.
      push(bridge, ha_light_report(light.source_id))
      assert_receive {:control_state, :light, light_id, %{power: :on, brightness: 100}}, 2_000
      assert light_id == light.id
      assert Process.alive?(stream)

      # The bridge goes quiet.
      assert_receive {:ha_frame, %{"type" => "ping"} = ping}, @bound_ms
      assert ping == %{"id" => 3, "type" => "ping"}

      # A bridge that answers is left connected. The pong counts, and so does anything else.
      push(bridge, %{"id" => 3, "type" => "pong"})
      assert_receive {:ha_frame, %{"type" => "ping"} = ping}, @bound_ms
      assert ping == %{"id" => 4, "type" => "ping"}

      push(bridge, ha_light_report(light.source_id))
      assert_receive {:ha_frame, %{"type" => "ping"} = ping}, @bound_ms
      assert ping == %{"id" => 5, "type" => "ping"}

      push(bridge, %{"id" => 5, "type" => "pong"})
      assert_receive {:ha_frame, %{"type" => "ping"} = ping}, @bound_ms
      assert ping == %{"id" => 6, "type" => "ping"}

      refute_received {:DOWN, ^monitor, :process, ^stream, _reason}
    end

    test "a Home Assistant event stream whose bridge has gone silent exits so it can be replaced" do
      %{stream: stream, bridge: bridge, light: light} = open_home_assistant_stream!()
      monitor = Process.monitor(stream)

      # Control: a bridge that keeps reporting is left connected, for longer than the two
      # intervals after which a silent one is dropped.
      for _ <- 1..8 do
        push(bridge, ha_light_report(light.source_id))
        assert_receive {:control_state, :light, _id, %{power: :on, brightness: 100}}, 2_000
        refute_receive {:DOWN, ^monitor, :process, ^stream, _reason}, div(@keepalive_ms, 3)
      end

      # Nothing more arrives, as on a half-open connection after the bridge loses power. The
      # bridge answers nothing from here on, not even a websocket close.
      assert_receive {:DOWN, ^monitor, :process, ^stream, _reason}, @bound_ms
    end
  end

  # -- BH-OBS-15: Lutron Caseta LEAP -------------------------------------------------------

  describe "Caseta event stream" do
    # The ping is a LEAP read of `/server/1/status/ping`, which the bridge answers with a
    # `PingResponse`. This is from knowledge of the LEAP protocol as pylutron-caseta uses it,
    # not from a bridge capture.
    test "a quiet Caseta event stream is pinged, and stays connected while the bridge answers" do
      %{stream: stream, bridge: bridge, light: light} = open_caseta_stream!()
      monitor = Process.monitor(stream)

      # Control: the stream has read the zones, subscribed, and is delivering reports.
      push(bridge, leap_zone_report(light.source_id, 40))
      assert_receive {:control_state, :light, light_id, %{power: :on, brightness: 40}}, 2_000
      assert light_id == light.id
      assert Process.alive?(stream)

      # The bridge goes quiet.
      assert_receive {:leap_request, %{"Header" => %{"Url" => "/server/1/status/ping"}} = ping},
                     @bound_ms

      assert ping["CommuniqueType"] == "ReadRequest"

      # A bridge that answers is left connected. The ping response counts, and so does any
      # other line.
      push(bridge, leap_ping_response())

      assert_receive {:leap_request, %{"Header" => %{"Url" => "/server/1/status/ping"}}},
                     @bound_ms

      push(bridge, leap_zone_report(light.source_id, 60))

      assert_receive {:leap_request, %{"Header" => %{"Url" => "/server/1/status/ping"}}},
                     @bound_ms

      push(bridge, leap_ping_response())

      assert_receive {:leap_request, %{"Header" => %{"Url" => "/server/1/status/ping"}}},
                     @bound_ms

      refute_received {:DOWN, ^monitor, :process, ^stream, _reason}
    end

    test "a Caseta event stream whose bridge has gone silent stops so it can be replaced" do
      %{stream: stream, bridge: bridge, light: light} = open_caseta_stream!()
      monitor = Process.monitor(stream)

      # Control: a bridge that keeps reporting is left connected, for longer than the two
      # intervals after which a silent one is dropped.
      for level <- 1..8 do
        push(bridge, leap_zone_report(light.source_id, level))
        assert_receive {:control_state, :light, _id, %{power: :on, brightness: ^level}}, 2_000
        refute_receive {:DOWN, ^monitor, :process, ^stream, _reason}, div(@keepalive_ms, 3)
      end

      # Nothing more arrives, as on a half-open connection after the bridge loses power.
      assert_receive {:DOWN, ^monitor, :process, ^stream, _reason}, @bound_ms
    end
  end

  # -- Fixtures ----------------------------------------------------------------------------

  defp push(fake_bridge, message), do: send(fake_bridge, {:push, message})

  # Starts the real connection against a loopback websocket server and walks it through the
  # exchange `handle_frame/2` expects: auth_required, auth, auth_ok, then one subscription per
  # event type, each acknowledged with a successful result.
  defp open_home_assistant_stream! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    test_pid = self()

    fake =
      start_supervised!(
        Supervisor.child_spec(
          {Task, fn -> __MODULE__.FakeHomeAssistant.serve(listener, test_pid) end},
          id: :fake_home_assistant
        )
      )

    bridge =
      insert_bridge!(%{
        type: :ha,
        name: "Home Assistant",
        host: "127.0.0.1:#{port}",
        credentials: %{"token" => "synthetic-token"}
      })

    light =
      Repo.insert!(%Light{
        name: "Reading Lamp",
        source: :ha,
        source_id: "light.reading_lamp",
        bridge_id: bridge.id
      })

    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")

    stream =
      start_supervised!(%{
        id: :ha_stream,
        start: {HAConnection, :start_link, [bridge]},
        restart: :temporary
      })

    push(fake, %{"type" => "auth_required", "ha_version" => "2026.11.0"})
    assert_receive {:ha_frame, %{"type" => "auth", "access_token" => "synthetic-token"}}, 2_000

    push(fake, %{"type" => "auth_ok", "ha_version" => "2026.11.0"})

    assert_receive {:ha_frame,
                    %{"id" => 1, "type" => "subscribe_events", "event_type" => "state_changed"}},
                   2_000

    push(fake, %{"id" => 1, "type" => "result", "success" => true, "result" => nil})

    assert_receive {:ha_frame,
                    %{"id" => 2, "type" => "subscribe_events", "event_type" => "call_service"}},
                   2_000

    push(fake, %{"id" => 2, "type" => "result", "success" => true, "result" => nil})

    %{stream: stream, bridge: fake, light: light}
  end

  defp ha_light_report(entity_id) do
    %{
      "id" => 1,
      "type" => "event",
      "event" => %{
        "event_type" => "state_changed",
        "data" => %{
          "entity_id" => entity_id,
          "new_state" => %{
            "state" => "on",
            "attributes" => %{"brightness" => 255, "color_mode" => "brightness"}
          }
        }
      }
    }
  end

  # Starts the real connection against a loopback TLS listener, handing it the client socket
  # through `connect_fun`, and answers what it does before going idle: the initial read of
  # `/zone/status` and the subscription to it.
  defp open_caseta_stream! do
    {:ok, listener} =
      :ssl.listen(
        0,
        [
          mode: :binary,
          packet: :line,
          active: false,
          ip: {127, 0, 0, 1},
          versions: [:"tlsv1.2"]
        ] ++ synthetic_tls_identity()
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)
    on_exit(fn -> :ssl.close(listener) end)
    test_pid = self()

    fake =
      start_supervised!(
        Supervisor.child_spec(
          {Task, fn -> __MODULE__.FakeLeapBridge.serve(listener, test_pid) end},
          id: :fake_leap_bridge
        )
      )

    # The paths only have to look configured; `connect_fun` never reads them.
    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "127.0.0.1",
        credentials: %{
          "cert_path" => "/synthetic/caseta.crt",
          "key_path" => "/synthetic/caseta.key",
          "cacert_path" => "/synthetic/caseta-ca.crt"
        }
      })

    light =
      Repo.insert!(%Light{name: "Dimmer", source: :caseta, source_id: "7", bridge_id: bridge.id})

    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")

    # The same client options `CasetaLeap.ssl_opts_for/1` builds, minus the certificate files.
    connect_fun = fn _bridge ->
      :ssl.connect(~c"127.0.0.1", port, [verify: :verify_none, versions: [:"tlsv1.2"]], 5_000)
    end

    opts = [connect_fun: connect_fun, keepalive_ms: @keepalive_ms]

    stream =
      start_supervised!(%{
        id: :caseta_stream,
        start: {CasetaConnection, :start_link, [bridge, opts]},
        restart: :temporary
      })

    assert_receive {:leap_request,
                    %{"CommuniqueType" => "ReadRequest", "Header" => %{"Url" => "/zone/status"}}},
                   2_000

    push(fake, %{
      "CommuniqueType" => "ReadResponse",
      "Header" => %{
        "MessageBodyType" => "MultipleZoneStatusDefinition",
        "StatusCode" => "200 OK",
        "Url" => "/zone/status"
      },
      "Body" => %{"ZoneStatuses" => []}
    })

    assert_receive {:leap_request,
                    %{
                      "CommuniqueType" => "SubscribeRequest",
                      "Header" => %{"Url" => "/zone/status"}
                    }},
                   2_000

    push(fake, %{
      "CommuniqueType" => "SubscribeResponse",
      "Header" => %{"StatusCode" => "200 OK", "Url" => "/zone/status"}
    })

    %{stream: stream, bridge: fake, light: light}
  end

  defp leap_zone_report(zone, level) do
    %{
      "CommuniqueType" => "ReadResponse",
      "Header" => %{
        "MessageBodyType" => "OneZoneStatus",
        "StatusCode" => "200 OK",
        "Url" => "/zone/#{zone}/status"
      },
      "Body" => %{
        "ZoneStatus" => %{
          "href" => "/zone/#{zone}/status",
          "Level" => level,
          "Zone" => %{"href" => "/zone/#{zone}"}
        }
      }
    }
  end

  defp leap_ping_response do
    %{
      "CommuniqueType" => "ReadResponse",
      "Header" => %{
        "MessageBodyType" => "OnePingResponseDefinition",
        "StatusCode" => "200 OK",
        "Url" => "/server/1/status/ping"
      },
      "Body" => %{"PingResponse" => %{"LEAPVersion" => 1.115}}
    }
  end

  # A throwaway server identity generated at run time; nothing is read from disk.
  defp synthetic_tls_identity do
    chain = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: chain, intermediates: [], peer: chain},
        client_chain: %{root: chain, intermediates: [], peer: chain}
      })

    [cert: server[:cert], key: server[:key], cacerts: server[:cacerts]]
  end

  # -- Stand-ins for the bridge side of each socket ----------------------------------------

  defmodule FakeHomeAssistant do
    @moduledoc false
    # One websocket connection over :gen_tcp. Every text frame the client sends is forwarded
    # to the test as `{:ha_frame, decoded_json}`, and any other frame as
    # `{:ha_control_frame, opcode}` so that it shows in a failure's mailbox dump. The only
    # frames written are the ones the test pushes: it never answers a websocket ping or close
    # on its own.

    @handshake_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def serve(listener, test_pid) do
      {:ok, socket} = :gen_tcp.accept(listener, 5_000)
      request = read_upgrade_request(socket, "")
      [_, key] = Regex.run(~r/sec-websocket-key:\s*(\S+)/i, request)
      accept = Base.encode64(:crypto.hash(:sha, key <> @handshake_guid))

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 101 Switching Protocols\r\n",
          "Upgrade: websocket\r\n",
          "Connection: Upgrade\r\n",
          "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
        ])

      :ok = :inet.setopts(socket, active: true)
      loop(socket, test_pid, "")
    end

    defp read_upgrade_request(socket, buffer) do
      if String.contains?(buffer, "\r\n\r\n") do
        buffer
      else
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_upgrade_request(socket, buffer <> data)
      end
    end

    defp loop(socket, test_pid, buffer) do
      receive do
        {:tcp, ^socket, data} ->
          loop(socket, test_pid, forward_frames(buffer <> data, test_pid))

        {:push, message} ->
          :ok = :gen_tcp.send(socket, text_frame(Jason.encode!(message)))
          loop(socket, test_pid, buffer)

        {:tcp_closed, ^socket} ->
          :ok
      end
    end

    defp forward_frames(buffer, test_pid) do
      case take_frame(buffer) do
        {1, payload, rest} ->
          send(test_pid, {:ha_frame, Jason.decode!(payload)})
          forward_frames(rest, test_pid)

        {opcode, _payload, rest} ->
          send(test_pid, {:ha_control_frame, opcode})
          forward_frames(rest, test_pid)

        :incomplete ->
          buffer
      end
    end

    # Client frames are always masked.
    defp take_frame(
           <<_fin::1, _rsv::3, opcode::4, 1::1, 126::7, size::16, mask::binary-4,
             payload::binary-size(size), rest::binary>>
         ),
         do: {opcode, unmask(payload, mask), rest}

    defp take_frame(
           <<_fin::1, _rsv::3, opcode::4, 1::1, size::7, mask::binary-4,
             payload::binary-size(size), rest::binary>>
         )
         when size < 126,
         do: {opcode, unmask(payload, mask), rest}

    defp take_frame(_buffer), do: :incomplete

    defp unmask("", _mask), do: ""

    defp unmask(payload, mask) do
      size = byte_size(payload)
      pad = mask |> :binary.copy(div(size, 4) + 1) |> binary_part(0, size)
      :crypto.exor(payload, pad)
    end

    defp text_frame(payload) when byte_size(payload) < 126,
      do: <<1::1, 0::3, 1::4, 0::1, byte_size(payload)::7, payload::binary>>

    defp text_frame(payload),
      do: <<1::1, 0::3, 1::4, 0::1, 126::7, byte_size(payload)::16, payload::binary>>
  end

  defmodule FakeLeapBridge do
    @moduledoc false
    # One LEAP connection over TLS. Every line the client writes is forwarded to the test as
    # `{:leap_request, decoded_json}`; the only lines written are the ones the test pushes.

    def serve(listener, test_pid) do
      {:ok, socket} = :ssl.transport_accept(listener, 5_000)
      {:ok, socket} = :ssl.handshake(socket, 5_000)
      :ok = :ssl.setopts(socket, active: true)
      loop(socket, test_pid)
    end

    defp loop(socket, test_pid) do
      receive do
        {:ssl, ^socket, line} ->
          send(test_pid, {:leap_request, Jason.decode!(line)})
          loop(socket, test_pid)

        {:push, message} ->
          :ok = :ssl.send(socket, Jason.encode!(message) <> "\r\n")
          loop(socket, test_pid)

        {:ssl_closed, ^socket} ->
          :ok
      end
    end
  end
end
