defmodule Hueworks.ObservationBugHuntTest do
  @moduledoc """
  Open findings for the OBS chunk of planning/bug-hunt/00-plan.md (event streams and
  bootstrap). Every test here is expected to fail until its finding is fixed.

      mix test test/hueworks/observation_bug_hunt_test.exs --include bug_hunt
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Control.Bootstrap
  alias Hueworks.Control.{LightStateSemantics, State, Z2MPayload}
  alias Hueworks.HomeAssistant.TokenProvider
  alias Hueworks.Schemas.{Bridge, Group, Light}
  alias Hueworks.Subscription.CasetaEventStream.Connection, as: CasetaConnection
  alias Hueworks.Subscription.GenericEventStream
  alias Hueworks.Subscription.HomeAssistantEventStream.Connection, as: HAConnection
  alias Hueworks.Subscription.HueEventStream.Connection, as: HueConnection
  alias Hueworks.Subscription.Z2MEventStream.Connection, as: Z2MConnection
  alias Hueworks.Subscription.Z2MEventStream.Connection.Handler, as: Z2MHandler
  alias Tortoise.Package

  # -- Z2M: connection lifecycle ---------------------------------------------------------

  # Tortoise stops a connection whose CONNECT is refused ({:connection_failed, reason}). The
  # client lives under Hueworks.Mqtt.ConnectionSupervisor, which also holds the HA export
  # client, the Z2M control client, and import snapshots. If that supervisor restarted the
  # client at once, four refusals would land inside the default 3-restarts-in-5-seconds
  # window and shut it down, and the :tortoise application (Tortoise.Supervisor) with it.
  @tag capture_log: true
  test "a broker that refuses the MQTT CONNECT does not take down the shared MQTT supervisor" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    tasks = start_supervised!({Task.Supervisor, []})
    {:ok, _} = Task.Supervisor.start_child(tasks, fn -> refuse_every_connect(listener) end)

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Broker with a rotated password",
        host: "127.0.0.1",
        credentials: %{
          "broker_port" => port,
          "base_topic" => "zigbee2mqtt",
          "username" => "hueworks",
          "password" => "no-longer-valid"
        }
      })

    client_id = Z2MConnection.subscription_client_id(bridge.id)

    on_exit(fn ->
      with pid when is_pid(pid) <- tortoise_registered(Tortoise.Connection, client_id),
           supervisor when is_pid(supervisor) <-
             Process.whereis(Hueworks.Mqtt.ConnectionSupervisor) do
        Hueworks.Mqtt.ConnectionSupervisor.terminate_child(supervisor, pid)
      end
    end)

    shared_supervisor = Process.whereis(Hueworks.Mqtt.ConnectionSupervisor)
    tortoise_supervisor = Process.whereis(Tortoise.Supervisor)
    assert is_pid(shared_supervisor)
    assert is_pid(tortoise_supervisor)
    shared_monitor = Process.monitor(shared_supervisor)
    tortoise_monitor = Process.monitor(tortoise_supervisor)

    assert {:ok, connection} = Z2MConnection.start_link(bridge)
    connection_monitor = Process.monitor(connection)

    # The broker refused the client and it stopped.
    assert_receive {:DOWN, ^connection_monitor, :process, ^connection, _reason}, 1_000

    refute_receive {:DOWN, ^shared_monitor, :process, ^shared_supervisor, _reason}, 1_000
    refute_received {:DOWN, ^tortoise_monitor, :process, ^tortoise_supervisor, _reason}
    assert Process.whereis(Hueworks.Mqtt.ConnectionSupervisor) == shared_supervisor
    assert Process.whereis(Tortoise.Supervisor) == tortoise_supervisor
    assert :tortoise in Enum.map(Application.started_applications(), &elem(&1, 0))
  end

  # -- Z2M: live handler -----------------------------------------------------------------

  # Zigbee2MQTT clears a device's or group's retained state with a zero-length publish on
  # `<base>/<friendly_name>` when the entity is renamed or removed. Tortoise hands a
  # zero-length payload to the handler as nil.
  test "a zero-length Z2M publish on a device topic is ignored" do
    bridge = z2m_bridge!()
    light = z2m_light!(bridge, "hallway_lamp")
    {:ok, state} = Z2MHandler.init([bridge.id, "zigbee2mqtt"])

    {:ok, state} =
      Z2MHandler.handle_message(["zigbee2mqtt", "hallway_lamp"], ~s({"state":"ON"}), state)

    assert State.get(:light, light.id) == %{power: :on}

    cleared =
      %Package.Publish{topic: "zigbee2mqtt/hallway_lamp", payload: "", qos: 0, retain: true}
      |> Package.encode()
      |> IO.iodata_to_binary()
      |> Package.decode()

    assert %Package.Publish{payload: nil} = cleared

    assert {:ok, ^state} =
             Z2MHandler.handle_message(String.split(cleared.topic, "/"), cleared.payload, state)

    assert State.get(:light, light.id) == %{power: :on}
  end

  # Zigbee2MQTT reports brightness as an integer 0..254. The lowest lit level is 1.
  test "Z2M brightness 1 of 254 is observed as the dimmest level" do
    bridge = z2m_bridge!()
    light = z2m_light!(bridge, "bedside_lamp")
    {:ok, state} = Z2MHandler.init([bridge.id, "zigbee2mqtt"])
    topic = ["zigbee2mqtt", "bedside_lamp"]

    {:ok, state} = Z2MHandler.handle_message(topic, ~s({"state":"ON","brightness":3}), state)
    assert State.get(:light, light.id) == %{power: :on, brightness: 1}

    {:ok, _state} = Z2MHandler.handle_message(topic, ~s({"state":"ON","brightness":1}), state)

    assert %{power: :on, brightness: brightness} = State.get(:light, light.id)
    assert brightness <= 1
  end

  # With its default color_sync, Zigbee2MQTT publishes a derived `color_temp` next to
  # `color` for every bulb that supports both, and names the active mode in `color_mode`.
  test "a Z2M bulb showing an xy color is observed as that color when Z2M also publishes its synced color_temp" do
    bridge = z2m_bridge!()

    light =
      z2m_light!(bridge, "accent_bulb", %{
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6536
      })

    {:ok, state} = Z2MHandler.init([bridge.id, "zigbee2mqtt"])
    topic = ["zigbee2mqtt", "accent_bulb"]
    desired = %{power: :on, x: 0.6942, y: 0.2963}

    assert %{"state" => "ON", "color" => %{"x" => 0.6942, "y" => 0.2963}} =
             Z2MPayload.action_payload({:set_state, desired}, light)

    without_synced_temp = %{
      "state" => "ON",
      "color_mode" => "xy",
      "color" => %{"x" => 0.6942, "y" => 0.2963}
    }

    {:ok, state} = Z2MHandler.handle_message(topic, Jason.encode!(without_synced_temp), state)
    assert LightStateSemantics.diff_state(State.get(:light, light.id), desired) == %{}

    echo = %{
      "state" => "ON",
      "brightness" => 254,
      "color_mode" => "xy",
      "color" => %{"hue" => 0, "saturation" => 100, "x" => 0.6942, "y" => 0.2963},
      "color_temp" => 500,
      "linkquality" => 120
    }

    {:ok, _state} = Z2MHandler.handle_message(topic, Jason.encode!(echo), state)

    assert LightStateSemantics.diff_state(State.get(:light, light.id), desired) == %{}
  end

  # The subscription and every command topic are built from the base topic exactly as
  # configured, so a leading separator is part of the topic the broker delivers.
  test "Z2M state arriving under a base topic that starts with a separator is observed" do
    bridge = z2m_bridge!(%{"base_topic" => "/zigbee2mqtt"})
    light = z2m_light!(bridge, "porch_lamp")
    {:ok, state} = Z2MHandler.init([bridge.id, "/zigbee2mqtt"])

    assert state.subscriptions == [{"/zigbee2mqtt/#", 0}]

    {:ok, _state} =
      Z2MHandler.handle_message(
        String.split("/zigbee2mqtt/porch_lamp", "/"),
        ~s({"state":"ON"}),
        state
      )

    assert State.get(:light, light.id) == %{power: :on}
  end

  # -- Z2M: refresh snapshot -------------------------------------------------------------

  # docs/post-import-runtime-refresh.md: ":ready means the transport refresh completed, not
  # that ... unreachable devices supplied readings." BridgeRefresh turns any non-:ok result
  # into {:error, :observations}, which ImportRefresh retries without an attempt limit.
  test "a Z2M refresh completes when an unreachable device never answers its state request" do
    for {key, value} <- [
          z2m_bootstrap_tortoise_module: __MODULE__.SilentPublisher,
          z2m_bootstrap_tortoise_supervisor_module: __MODULE__.OneDeviceAnswers,
          z2m_bootstrap_tortoise_connection_module: __MODULE__.ConnectedBroker
        ] do
      previous = Application.get_env(:hueworks, key)
      Application.put_env(:hueworks, key, value)
      on_exit(fn -> restore_app_env(:hueworks, key, previous) end)
    end

    bridge = z2m_bridge!()
    reachable = z2m_light!(bridge, "reachable_lamp")
    unreachable = z2m_light!(bridge, "lamp_behind_wall_switch")

    result = Bootstrap.Z2M.run(bridge)

    assert State.get(:light, reachable.id) == %{power: :on, brightness: 100}
    assert State.get(:light, unreachable.id) == nil
    assert result == :ok
  end

  # -- Home Assistant websocket ----------------------------------------------------------

  # GenericEventStream restarts a closed connection one second later with a freshly loaded
  # bridge row, and repeats that for as long as the connection keeps closing.
  test "a long-lived token that Home Assistant rejected is not presented again on reconnect" do
    bridge =
      insert_bridge!(%{
        type: :ha,
        name: "HA",
        host: "ha.invalid:8123",
        credentials: %{"token" => "revoked-token"}
      })

    rejection = %{"type" => "auth_invalid", "message" => "Invalid access token or password"}

    assert {:close, _state} =
             HAConnection.handle_frame(
               {:text, Jason.encode!(rejection)},
               ha_state(bridge, %{token: "revoked-token"})
             )

    reloaded = Repo.get!(Bridge, bridge.id)
    assert Bridge.credentials_struct(reloaded).auth_status == "reauthorization_required"

    result = HAConnection.start_link(reloaded, __MODULE__.RecordingWebSockex)

    refute_received {:websocket_opened, _url, %{token: "revoked-token"}}
    assert {:error, _reason} = result
  end

  # docs/post-import-runtime-refresh.md: "Empty/unrecognized payloads do not count as
  # physical observations." Home Assistant reports a bulb whose power was cut as
  # `unavailable`, which carries no power, level, or color reading.
  test "a Home Assistant 'unavailable' report does not count as a physical observation" do
    bridge = ha_bridge!()
    light = ha_light!(bridge, "light.reading_lamp")
    state = ha_state(bridge, %{lights: %{light.source_id => light}})

    on = %{"state" => "on", "attributes" => %{"brightness" => 255, "color_mode" => "brightness"}}
    assert {:ok, state} = HAConnection.handle_frame(state_changed(light.source_id, on), state)
    assert State.get(:light, light.id) == %{power: :on, brightness: 100}

    observed_at = State.observed_at(:light, light.id)
    version = State.observation_version(:light, light.id)
    assert is_reference(version)

    unavailable = %{"state" => "unavailable", "attributes" => %{"supported_color_modes" => []}}

    assert {:ok, _state} =
             HAConnection.handle_frame(state_changed(light.source_id, unavailable), state)

    assert State.get(:light, light.id) == %{power: :on, brightness: 100}
    assert State.observation_version(:light, light.id) == version
    assert State.observed_at(:light, light.id) == observed_at
  end

  # Ian, 2026-11-29: a Caseta light that reports off keeps the level it had. Caseta reports
  # off as level 0, and the brightness scale starts at 1, so today the 0 is stored as 1%.
  test "a Caseta zone reporting level 0 is stored as off without overwriting its last level" do
    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "unused.invalid",
        credentials: %{
          "cert_path" => "test-cert",
          "key_path" => "test-key",
          "cacert_path" => "test-ca"
        }
      })

    live =
      Repo.insert!(%Light{name: "Live", source: :caseta, source_id: "42", bridge_id: bridge.id})

    report = fn level ->
      Jason.encode!(%{
        "Body" => %{"ZoneStatus" => %{"Zone" => %{"href" => "/zone/42"}, "Level" => level}}
      })
    end

    state =
      bridge.id
      |> Hueworks.Control.Indexes.observation_indexes(:caseta)
      |> Map.put(:bridge, bridge)

    # Control: a lit zone is stored at its level.
    assert {:noreply, ^state} = CasetaConnection.handle_frame(report.(75), state)
    assert State.get(:light, live.id) == %{power: :on, brightness: 75}

    assert {:noreply, ^state} = CasetaConnection.handle_frame(report.(0), state)
    assert State.get(:light, live.id) == %{power: :off, brightness: 75}
  end

  test "a Caseta zone that is off when HueWorks starts is stored as off with no invented level" do
    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "unused.invalid",
        credentials: %{
          "cert_path" => "test-cert",
          "key_path" => "test-key",
          "cacert_path" => "test-ca"
        }
      })

    lit = Repo.insert!(%Light{name: "Lit", source: :caseta, source_id: "1", bridge_id: bridge.id})
    off = Repo.insert!(%Light{name: "Off", source: :caseta, source_id: "2", bridge_id: bridge.id})

    Process.put(:caseta_bootstrap_response, fn ->
      {:ok,
       Jason.encode!(%{
         "Header" => %{"Url" => "/zone/status"},
         "Body" => %{
           "ZoneStatuses" => [
             %{"Zone" => %{"href" => "/zone/1"}, "Level" => 45},
             %{"Zone" => %{"href" => "/zone/2"}, "Level" => 0}
           ]
         }
       }) <> "\r\n"}
    end)

    assert :ok = Bootstrap.Caseta.run(bridge, ssl_module: __MODULE__.CasetaBootstrapSSL)

    # Control: the lit zone is read at its level.
    assert State.get(:light, lit.id) == %{power: :on, brightness: 45}

    assert State.get(:light, off.id) == %{power: :off}
  end

  # Stands in for :ssl in `Bootstrap.Caseta.run/2`, as control_bootstrap_scoped_test.exs does.
  defmodule CasetaBootstrapSSL do
    def connect(~c"unused.invalid", 8081, _opts, _timeout), do: {:ok, :test_socket}
    def setopts(:test_socket, active: false, packet: :line), do: :ok
    def send(:test_socket, _bytes), do: :ok
    def recv(:test_socket, 0, _timeout), do: Process.get(:caseta_bootstrap_response).()
    def close(:test_socket), do: :ok
  end

  # Ian, 2026-11-29: an event stream notices a bridge that refuses it or goes silent, and
  # reconnects. These two drive the real process through its `http_get` option.
  test "a Hue event stream the bridge refuses is reported with its status" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "hue.invalid",
        credentials: %{"api_key" => "key"}
      })

    test_pid = self()

    http_get = fn _url, _headers, _opts ->
      ref = make_ref()
      send(test_pid, {:requested, ref})
      {:ok, %HTTPoison.AsyncResponse{id: ref}}
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid =
          start_supervised!(%{
            id: :hue_stream,
            start: {HueConnection, :start_link, [bridge, [http_get: http_get]]}
          })

        assert_receive {:requested, ref}, 1_000

        # What the bridge answers once the application key has been removed.
        send(pid, %HTTPoison.AsyncStatus{id: ref, code: 403})
        send(pid, %HTTPoison.AsyncEnd{id: ref})
        :sys.get_state(pid)
      end)

    assert log =~ "403"
  end

  test "a Hue event stream that has gone silent is replaced" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "hue.invalid",
        credentials: %{"api_key" => "key"}
      })

    test_pid = self()

    http_get = fn _url, _headers, _opts ->
      ref = make_ref()
      send(test_pid, {:requested, ref})
      {:ok, %HTTPoison.AsyncResponse{id: ref}}
    end

    opts = [http_get: http_get, idle_timeout_ms: 150]

    pid =
      start_supervised!(%{id: :hue_stream, start: {HueConnection, :start_link, [bridge, opts]}})

    assert_receive {:requested, ref}, 1_000

    # Control: a stream that keeps delivering is left alone.
    for _ <- 1..8 do
      send(pid, %HTTPoison.AsyncChunk{id: ref, chunk: ": hi\n\n"})
      refute_receive {:requested, _other}, 50
    end

    # Nothing more arrives, as on a half-open connection after the bridge loses power.
    assert_receive {:requested, replacement}, 1_500
    assert replacement != ref
  end

  # planned_architecture.md, "Treat Groups As Optimization Projections": "Member lights are
  # the source of truth for observation." A Home Assistant light group reports the mean
  # brightness of its lit members and re-reports it whenever any member changes.
  test "a Home Assistant light-group report does not overwrite its members' own observations" do
    bridge = ha_bridge!()
    bright = ha_light!(bridge, "light.sofa_lamp")
    dim = ha_light!(bridge, "light.corner_lamp")

    group =
      Repo.insert!(%Group{
        name: "Living Room",
        source: :ha,
        source_id: "light.living_room",
        bridge_id: bridge.id,
        metadata: %{"members" => [bright.source_id, dim.source_id]}
      })

    state =
      ha_state(bridge, %{
        lights: %{bright.source_id => bright, dim.source_id => dim},
        groups: %{group.source_id => group},
        groups_by_light: %{bright.id => [group.source_id], dim.id => [group.source_id]},
        group_members: %{group.source_id => [bright.id, dim.id]}
      })

    member = fn brightness ->
      %{"state" => "on", "attributes" => %{"brightness" => brightness}}
    end

    assert {:ok, state} =
             HAConnection.handle_frame(state_changed(bright.source_id, member.(255)), state)

    assert {:ok, state} =
             HAConnection.handle_frame(state_changed(dim.source_id, member.(26)), state)

    assert State.get(:light, bright.id) == %{power: :on, brightness: 100}
    assert State.get(:light, dim.id) == %{power: :on, brightness: 10}

    mean = %{"state" => "on", "attributes" => %{"brightness" => 140}}
    assert {:ok, _state} = HAConnection.handle_frame(state_changed(group.source_id, mean), state)

    assert State.get(:light, bright.id) == %{power: :on, brightness: 100}
    assert State.get(:light, dim.id) == %{power: :on, brightness: 10}
  end

  # At cold start Control.State's bootstrap and the Home Assistant stream manager both ask
  # the single TokenProvider for a token. Each OAuth refresh against a host that drops
  # packets takes HTTPoison's 8-second connect timeout, so the second caller waits 16
  # seconds against TokenProvider.token_for/2's 15-second call timeout. This test holds the
  # first refresh open instead of sleeping through two of them; it still takes 15 seconds.
  @tag timeout: 60_000
  test "the Home Assistant stream manager starts while a token refresh is still in flight" do
    previous = Application.get_env(:hueworks, :home_assistant_authorization_module)
    Application.put_env(:hueworks, :home_assistant_authorization_module, __MODULE__.HeldRefresh)
    Application.put_env(:hueworks, :obs_bug_hunt_refresh_gate, self())

    on_exit(fn ->
      Application.delete_env(:hueworks, :obs_bug_hunt_refresh_gate)
      restore_app_env(:hueworks, :home_assistant_authorization_module, previous)
    end)

    bridge =
      insert_bridge!(%{
        type: :ha,
        name: "HA",
        host: "ha.invalid:8123",
        credentials: %{
          "auth_type" => "oauth",
          "access_token" => "expired-access-token",
          "refresh_token" => "refresh-token",
          "expires_at" => System.system_time(:second) - 3_600,
          "client_id" => "http://hueworks.invalid:4000",
          "auth_status" => "ready"
        }
      })

    spawn(fn ->
      try do
        TokenProvider.token_for(bridge.id)
      catch
        :exit, _reason -> :ok
      end
    end)

    assert_receive {:refresh_in_flight, provider}, 1_000

    try do
      assert {:ok, manager} =
               start_supervised(
                 {GenericEventStream,
                  [
                    name: :obs_bug_hunt_ha_stream,
                    bridge_type: :ha,
                    connection_module: HAConnection
                  ]}
               )

      assert Process.alive?(manager)
    after
      Application.delete_env(:hueworks, :obs_bug_hunt_refresh_gate)
      send(provider, :refresh_timed_out)
      _ = :sys.get_state(TokenProvider)
    end
  end

  # -- Hue SSE ---------------------------------------------------------------------------

  # The Home Assistant and Caseta connections treat a `last_refresh_at` of 0 as "never
  # refreshed, so a refresh is due". The Hue connection starts at 0 too, but compares it
  # with System.monotonic_time/1, which is a large negative number on the BEAM.
  test "a freshly started Hue SSE connection reloads its index for a light it has not seen" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "hue.invalid",
        credentials: %{"api_key" => "key"}
      })

    {:ok, started} = HueConnection.init({bridge, [http_get: fn _, _, _ -> {:error, :unused} end]})
    assert_received :connect
    assert started.lights == %{}

    ref = make_ref()
    started = %{started | ref: ref, async_response: %HTTPoison.AsyncResponse{id: ref}}

    chunk = fn light ->
      resource = %{
        "type" => "light",
        "id_v1" => "/lights/#{light.source_id}",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 72.0}
      }

      envelope = [%{"type" => "update", "data" => [resource]}]
      %HTTPoison.AsyncChunk{id: ref, chunk: "id: 1:0\ndata: #{Jason.encode!(envelope)}\n\n"}
    end

    first = hue_light!(bridge, "11")
    refreshed_before = %{started | last_refresh_at: System.monotonic_time(:millisecond) - 3_000}
    assert {:noreply, _state} = HueConnection.handle_info(chunk.(first), refreshed_before)
    assert State.get(:light, first.id) == %{power: :on, brightness: 72}

    second = hue_light!(bridge, "12")
    assert {:noreply, _state} = HueConnection.handle_info(chunk.(second), started)
    assert State.get(:light, second.id) == %{power: :on, brightness: 72}
  end

  # -- Fixtures --------------------------------------------------------------------------

  defp hue_light!(bridge, source_id) do
    Repo.insert!(%Light{
      name: source_id,
      source: :hue,
      source_id: source_id,
      bridge_id: bridge.id
    })
  end

  defp z2m_bridge!(credentials \\ %{}) do
    insert_bridge!(%{
      type: :z2m,
      name: "Z2M",
      host: "z2m.invalid",
      credentials: Map.merge(%{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}, credentials)
    })
  end

  defp z2m_light!(bridge, source_id, attrs \\ %{}) do
    %Light{name: source_id, source: :z2m, source_id: source_id, bridge_id: bridge.id}
    |> struct!(attrs)
    |> Repo.insert!()
  end

  defp ha_bridge! do
    insert_bridge!(%{
      type: :ha,
      name: "HA",
      host: "ha.invalid:8123",
      credentials: %{"token" => "token"}
    })
  end

  defp ha_light!(bridge, source_id) do
    Repo.insert!(%Light{name: source_id, source: :ha, source_id: source_id, bridge_id: bridge.id})
  end

  defp ha_state(bridge, attrs) do
    Map.merge(
      %{
        bridge: bridge,
        token: "token",
        next_id: 1,
        pending_subscriptions: [],
        lights: %{},
        groups: %{},
        group_members: %{},
        groups_by_light: %{},
        last_refresh_at: System.monotonic_time(:millisecond)
      },
      attrs
    )
  end

  defp state_changed(entity_id, new_state) do
    {:text,
     Jason.encode!(%{
       "id" => 1,
       "type" => "event",
       "event" => %{
         "event_type" => "state_changed",
         "data" => %{"entity_id" => entity_id, "new_state" => new_state}
       }
     })}
  end

  defp tortoise_registered(module, client_id),
    do: GenServer.whereis(Tortoise.Registry.via_name(module, client_id))

  defp refuse_every_connect(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        _connect = :gen_tcp.recv(socket, 0, 2_000)
        refusal = Package.encode(%Package.Connack{status: {:refused, :not_authorized}})
        _ = :gen_tcp.send(socket, refusal)
        :gen_tcp.close(socket)
        refuse_every_connect(listener)

      {:error, _closed} ->
        :ok
    end
  end

  # -- Stand-ins for the external side of each seam --------------------------------------

  defmodule RecordingWebSockex do
    def start_link(url, _module, state, _opts) do
      send(self(), {:websocket_opened, url, state})
      {:ok, self()}
    end
  end

  defmodule HeldRefresh do
    def refresh(_host, _credentials) do
      case Application.get_env(:hueworks, :obs_bug_hunt_refresh_gate) do
        gate when is_pid(gate) ->
          send(gate, {:refresh_in_flight, self()})

          receive do
            :refresh_timed_out -> {:error, :temporarily_unavailable}
          end

        _ ->
          {:error, :temporarily_unavailable}
      end
    end
  end

  defmodule SilentPublisher do
    def publish(_client_id, _topic, _payload, _opts), do: :ok
  end

  # -- Hue: startup snapshot --------------------------------------------------------------

  # A v1 group carries two things: "action", the last command sent to the group as a
  # whole, and "state", whether any or all of its lamps are on now. They disagree as soon
  # as a lamp is switched by itself.
  test "a Hue group with a lamp on is stored as on at startup, whatever its last group action was" do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "unused.invalid",
        credentials: %{"api_key" => "key"}
      })

    group = fn source_id ->
      Repo.insert!(%Group{name: "Room", source: :hue, source_id: source_id, bridge_id: bridge.id})
    end

    agreeing = group.("5")
    no_state = group.("6")
    lamp_on_since = group.("7")
    all_off = group.("8")

    get = fn url, _headers, _opts ->
      body =
        if String.ends_with?(url, "/lights") do
          %{}
        else
          %{
            "5" => %{
              "action" => %{"on" => true, "bri" => 254},
              "state" => %{"any_on" => true, "all_on" => true}
            },
            "6" => %{"action" => %{"on" => true, "bri" => 254}},
            "7" => %{
              "action" => %{"on" => false, "bri" => 127},
              "state" => %{"any_on" => true, "all_on" => false}
            },
            "8" => %{
              "action" => %{"on" => true, "bri" => 254},
              "state" => %{"any_on" => false, "all_on" => false}
            }
          }
        end

      {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(body)}}
    end

    assert :ok = Bootstrap.Hue.run(bridge, http_get: get)

    assert State.get(:group, agreeing.id) == %{power: :on}
    # No "state" and no member reports: the last command is not a reading.
    assert is_nil(State.get(:group, no_state.id))
    assert is_nil(State.group_report(no_state.id))

    # The room was switched off as a group and one lamp was switched on afterwards.
    stored = State.get(:group, lamp_on_since.id)
    assert stored[:power] == :on, "stored as #{inspect(stored)} although any_on is true"

    # The room was switched on as a group and every lamp was switched off afterwards.
    stored = State.get(:group, all_off.id)
    assert stored[:power] == :off, "stored as #{inspect(stored)} although any_on is false"
  end

  defmodule ConnectedBroker do
    def connection(_client_id, _opts), do: {:ok, {:tcp, :socket}}
  end

  defmodule OneDeviceAnswers do
    def start_child(supervisor, opts) when is_pid(supervisor) and is_list(opts) do
      {handler, [owner]} = Keyword.fetch!(opts, :handler)
      [{topic_filter, _qos}] = Keyword.fetch!(opts, :subscriptions)

      DynamicSupervisor.start_child(
        supervisor,
        {Task,
         fn ->
           {:ok, handler_state} = handler.init([owner])
           {:ok, handler_state} = handler.subscription(:up, topic_filter, handler_state)

           {:ok, _handler_state} =
             handler.handle_message(
               ["zigbee2mqtt", "reachable_lamp"],
               ~s({"state":"ON","brightness":254}),
               handler_state
             )

           Process.sleep(:infinity)
         end}
      )
    end
  end
end
