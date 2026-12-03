defmodule Hueworks.AuditStreamsBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the event-stream and MQTT fixes. Excluded from the default run; use
  `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.AppSettings
  alias Hueworks.Bridges
  alias Hueworks.Control.{LightStateSemantics, StateParser, Z2MPayload}
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Kelvin
  alias Hueworks.Mqtt.ConnectionSupervisor
  alias Hueworks.Schemas.AppSetting
  alias Hueworks.Subscription.GenericEventStream
  alias Hueworks.Subscription.HueEventStream.Connection, as: HueConnection
  alias Hueworks.Subscription.Z2MEventStream.Connection, as: Z2MConnection
  alias Tortoise.Package

  @export_env [
    :ha_export_tortoise_module,
    :ha_export_tortoise_supervisor_module,
    :ha_export_dynamic_supervisor_module,
    :ha_export_tortoise_supervisor_name,
    :ha_export_publish_sink
  ]

  # -- BH-OBS-18: one retry timer per bridge whose start fails ---------------------------

  # Stands in for a connection module whose start fails (a Home Assistant bridge waiting
  # for reauthorization, a Caseta bridge with missing certificate files) until the test
  # lets it succeed. Every attempt is reported to the test.
  defmodule FlakyStartConnection do
    def start_link(bridge) do
      if listener = Application.get_env(:hueworks, :audit_streams_listener) do
        send(listener, {:start_attempt, bridge.id})
      end

      if Application.get_env(:hueworks, :audit_streams_start_ok, false) do
        Task.start_link(fn -> Process.sleep(:infinity) end)
      else
        {:error, :reauthorization_required}
      end
    end

    def refresh(pid, _bridge), do: {:ok, pid}
  end

  # Today every GenericEventStream.refresh/2 of a bridge whose start fails runs
  # start_connection/2, and the failed start arms one more {:restart, bridge} timer through
  # retry_failed_start/2, next to the chain already running. Control.ImportRefresh calls
  # refresh after every import and retries it every 30 s (at most) while it fails, so the
  # chains grow for as long as the bridge stays broken. A refresh should still try a start
  # at once (the last control: once the bridge can connect, a refresh starts it).
  @tag capture_log: true
  test "a bridge whose connection cannot start is retried by one timer however often it is refreshed" do
    Application.put_env(:hueworks, :audit_streams_listener, self())

    on_exit(fn ->
      Application.delete_env(:hueworks, :audit_streams_listener)
      Application.delete_env(:hueworks, :audit_streams_start_ok)
    end)

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Bridge awaiting reauthorization",
        host: "192.0.2.18",
        credentials: %{"api_key" => "audit-key"}
      })

    id = bridge.id

    manager =
      start_supervised!(
        {GenericEventStream,
         name: :audit_streams_failing_start,
         bridge_type: :hue,
         connection_module: FlakyStartConnection,
         restart_delay_ms: 20,
         max_restart_delay_ms: 200}
      )

    # The manager's own chain doubles 20, 40, 80, 160 and reaches its 200 ms ceiling.
    Process.sleep(600)
    drain_attempts()
    alone = count_attempts(id, 1_000)
    assert alone in 3..7, "expected one chain at 200 ms (about 5 attempts a second), saw #{alone}"

    for _ <- 1..10 do
      assert {:error, :connection_unavailable} = GenericEventStream.refresh(manager, id)
    end

    drain_attempts()
    after_refreshes = count_attempts(id, 1_000)

    Application.put_env(:hueworks, :audit_streams_start_ok, true)
    assert :ok = GenericEventStream.refresh(manager, id)

    assert after_refreshes <= alone + 2,
           "one bridge was tried #{alone} times a second before 10 refresh calls and " <>
             "#{after_refreshes} times a second after them"
  end

  # -- BH-OBS-19: a broker that keeps turning the client away ----------------------------

  # Today a Zigbee2MQTT stream client the broker refuses stops, and the manager's DOWN
  # clause in GenericEventStream.handle_info/2 restarts it after the flat restart_delay_ms
  # (1 s in production, 100 ms here), for ever, with an error-level crash report each time.
  # Failed starts already back off (retry_failed_start/2); a client that starts and is then
  # refused takes the DOWN path instead.
  @tag capture_log: true
  test "a Zigbee2MQTT broker that refuses the login is retried with growing delays" do
    :sys.suspend(Hueworks.Subscription.Z2MEventStream)
    on_exit(fn -> :sys.resume(Hueworks.Subscription.Z2MEventStream) end)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()
    refuser = spawn_link(fn -> refuse_connects(listener, test) end)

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
      Process.exit(refuser, :kill)
      :gen_tcp.close(listener)

      if pid = GenServer.whereis(Tortoise.Connection.via_name(client_id)),
        do: ConnectionSupervisor.terminate_child(pid)
    end)

    start_supervised!(
      {GenericEventStream,
       name: :audit_streams_refused_z2m,
       bridge_type: :z2m,
       connection_module: Z2MConnection,
       restart_delay_ms: 100,
       max_restart_delay_ms: 5_000}
    )

    times = collect_times(:refused, 4, 3_000)
    stop_supervised!(GenericEventStream)

    assert length(times) == 4, "expected 4 refused logins within 3 s, saw #{length(times)}"
    [first_gap, _second_gap, last_gap] = gaps(times)

    assert last_gap >= 2 * first_gap,
           "the refused client was retried after #{inspect(gaps(times), charlists: :as_lists)} ms"
  end

  # Today Export.handle_info({:mqtt_connected, _}, state) sets retry_attempt to 0, so a
  # broker that accepts the login and then drops the client (here it denies every
  # subscription, and Tortoise stops the client with {:unable_to_subscribe, _}) is retried
  # after the 1 s base delay every time, with a full discovery and state sync each round.
  # The delays are module attributes (@retry_base_ms 1_000, @retry_max_ms 30_000) with no
  # option, so this test takes about 3 s.
  @tag capture_log: true
  @tag timeout: 30_000
  test "the Home Assistant export retries a broker that drops it after login with growing delays" do
    original = Map.new(@export_env, &{&1, Application.get_env(:hueworks, &1)})
    on_exit(fn -> Enum.each(original, fn {k, v} -> restore_app_env(:hueworks, k, v) end) end)

    name = __MODULE__.ExportClients

    start_supervised!(%{
      id: name,
      start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: name]]},
      restart: :temporary
    })

    Application.put_env(:hueworks, :ha_export_tortoise_module, __MODULE__.ExportPublishStub)

    Application.put_env(
      :hueworks,
      :ha_export_tortoise_supervisor_module,
      __MODULE__.ExportClientSupervisor
    )

    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, DynamicSupervisor)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, name)
    Application.put_env(:hueworks, :ha_export_publish_sink, self())

    Repo.delete_all(AppSetting)
    port = start_broker!(:deny_subscriptions)

    {:ok, _settings} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_mqtt_host: "127.0.0.1",
        ha_export_mqtt_port: port,
        ha_export_discovery_prefix: "homeassistant",
        ha_export_scenes_enabled: true
      })

    start_supervised!({Export, []})

    times = collect_times(:connected, 3, 5_000)
    stop_supervised!(Export)
    syncs = count_published("hueworks/ha_export/status", "online", 0)

    assert length(times) == 3, "expected 3 accepted logins within 5 s, saw #{length(times)}"
    assert syncs >= 2, "expected a full sync after each accepted login, saw #{syncs}"
    [first_gap, second_gap] = gaps(times)

    assert second_gap >= 1.5 * first_gap,
           "the export reconnected after #{inspect(gaps(times), charlists: :as_lists)} ms, " <>
             "with #{syncs} full syncs"
  end

  # -- BH-OBS-20: a dropped Hue response leaves no process behind ------------------------

  # HueEventStream.Connection.close_response/1 sends {ref, :close} to hackney's stream
  # process. That closes the socket, but the HTTPoison transformer process that
  # HTTPoison.get/3 with stream_to: and async: :once links to the caller (it runs
  # HTTPoison.Base.transformer/5) never learns of it and stays linked, one per dropped
  # response. :hackney.stop_async/1 or ending the transformer would release it.
  @tag capture_log: true
  test "a Hue event stream dropped for idleness leaves no process behind" do
    port = start_http_server!(:silent_200)
    conn = start_hue_connection!(port, idle_timeout_ms: 150)

    for n <- 1..3 do
      assert_receive {:http, :closed, ^n}, 2_000
    end

    assert_receive {:http, :accepted, 4}, 2_000
    Process.sleep(50)
    assert Process.alive?(conn)

    # One live response has one transformer; anything more is left over from a drop.
    transformers = linked_transformers(conn)

    assert length(transformers) <= 1,
           "after 3 dropped responses, #{length(transformers)} HTTPoison transformer " <>
             "processes are linked to the connection"
  end

  # Same leak on the refusal path: a 403 is dropped and retried 2 s later (hard-coded
  # @reconnect_delay_ms). Between the drop and the retry no response is open, so nothing
  # should be linked to the connection but the process that started it.
  @tag capture_log: true
  test "a refused Hue event stream response leaves no process behind" do
    port = start_http_server!(:refuse_403)
    conn = start_hue_connection!(port, [])

    assert_receive {:http, :accepted, 1}, 2_000
    assert_receive {:http, :closed, 1}, 2_000
    Process.sleep(100)
    assert Process.alive?(conn)

    transformers = linked_transformers(conn)

    assert transformers == [],
           "after the refused response was dropped, #{length(transformers)} HTTPoison " <>
             "transformer process is still linked to the connection"
  end

  # -- BH-OBS-21: bridge deletion against a connection that has just died ----------------

  defmodule LinkedConnection do
    def start_link(bridge) do
      {:ok, pid} = Task.start_link(fn -> Process.sleep(:infinity) end)

      if listener = Application.get_env(:hueworks, :audit_streams_listener) do
        send(listener, {:started, bridge.id, pid})
      end

      {:ok, pid}
    end
  end

  # The manager traps exits and links to each connection. On {:bridge_deleted, id} it
  # demonitors with :flush and unlinks (stop_bridge_connections/2), but an {:EXIT, pid, _}
  # already in its mailbox is not flushed; it then arrives from a pid the manager no longer
  # tracks, and the untracked-EXIT clause stops the manager, which takes every other
  # bridge's connection with it. Suspending the manager stands in for it being busy when
  # the connection dies (a refresh call, a start waiting on the token provider).
  @tag capture_log: true
  test "deleting a bridge whose connection has just died leaves the stream manager running" do
    Application.put_env(:hueworks, :audit_streams_listener, self())
    on_exit(fn -> Application.delete_env(:hueworks, :audit_streams_listener) end)

    doomed =
      insert_bridge!(%{
        type: :hue,
        name: "Bridge being deleted",
        host: "192.0.2.21",
        credentials: %{"api_key" => "audit-key"}
      })

    other =
      insert_bridge!(%{
        type: :hue,
        name: "Bridge that stays",
        host: "192.0.2.22",
        credentials: %{"api_key" => "audit-key"}
      })

    doomed_id = doomed.id
    other_id = other.id

    manager =
      start_supervised!(
        {GenericEventStream,
         name: :audit_streams_delete_race,
         bridge_type: :hue,
         connection_module: LinkedConnection,
         restart_delay_ms: 10}
      )

    assert_receive {:started, ^doomed_id, doomed_conn}, 1_000
    assert_receive {:started, ^other_id, other_conn}, 1_000
    manager_ref = Process.monitor(manager)
    other_ref = Process.monitor(other_conn)
    doomed_ref = Process.monitor(doomed_conn)

    :ok = :sys.suspend(manager)
    assert {:ok, _deleted} = Bridges.delete_bridge(doomed)
    Process.exit(doomed_conn, :connection_lost)
    assert_receive {:DOWN, ^doomed_ref, :process, ^doomed_conn, :connection_lost}, 1_000
    :ok = :sys.resume(manager)

    refute_receive {:started, ^doomed_id, _pid}, 300

    outcome =
      receive do
        {:DOWN, ^manager_ref, :process, ^manager, reason} -> {:manager_stopped, reason}
      after
        200 -> :manager_running
      end

    other_outcome =
      receive do
        {:DOWN, ^other_ref, :process, ^other_conn, reason} -> {:stopped, reason}
      after
        0 -> :running
      end

    assert {outcome, other_outcome} == {:manager_running, :running},
           "after the delete: #{inspect(outcome)}; the other bridge's connection: " <>
             inspect(other_outcome)
  end

  # -- BH-OBS-22 / BH-OBS-23: Zigbee2MQTT decoding ---------------------------------------

  @extended %{
    extended_kelvin_range: true,
    supports_temp: true,
    supports_color: true,
    actual_min_kelvin: 2700,
    actual_max_kelvin: 6500,
    reported_min_kelvin: 2000,
    reported_max_kelvin: 6329
  }

  # Below its boundary an extended-range light is sent an xy on the black-body locus, not a
  # color_temp. StateParser.z2m_color_report?/2 reads an `xy` report from such a light as
  # that Kelvin, but treats every `hs` report as a color, so a device that echoes the xy
  # command in hs mode is observed as a color and never converges on the Kelvin that was
  # sent. The rule must still let a real color shown in hs mode read as a color (the third
  # control). Whether any real device reports hs here is not known.
  test "an extended-range light that reports hs after a low-Kelvin command is observed as that Kelvin" do
    desired = %{power: :on, kelvin: 2300}
    sent = Z2MPayload.action_payload({:set_state, desired}, @extended)
    assert %{"color" => %{"x" => x, "y" => y}} = sent
    refute Map.has_key?(sent, "color_temp")

    echo = fn mode ->
      %{
        "state" => "ON",
        "color_mode" => mode,
        "color" => %{"hue" => 30, "saturation" => 70, "x" => x, "y" => y},
        "color_temp" => 435
      }
    end

    assert LightStateSemantics.diff_state(StateParser.z2m_state(echo.("xy"), @extended), desired) ==
             %{}

    ordinary = Map.delete(@extended, :extended_kelvin_range)
    assert %{x: _, y: _} = StateParser.z2m_state(echo.("hs"), ordinary)

    red = %{
      "state" => "ON",
      "color_mode" => "hs",
      "color" => %{"hue" => 0, "saturation" => 100, "x" => 0.6942, "y" => 0.2963},
      "color_temp" => 500
    }

    assert %{x: 0.6942, y: 0.2963} = StateParser.z2m_state(red, @extended)

    observed = StateParser.z2m_state(echo.("hs"), @extended)

    assert LightStateSemantics.diff_state(observed, desired) == %{},
           "sent #{inspect(desired)} as xy, observed the hs echo as #{inspect(observed)}"
  end

  # -- BH-OBS-24: an extended-range light showing a color --------------------------------

  @colors [{0.6942, 0.2963}, {0.1355, 0.0399}]

  # For a light with extended_kelvin_range: true, StateParser reads any `xy` report as a
  # Kelvin: raw_extended_xy_kelvin/2 calls Kelvin.inverse_extended_xy/3, which returns the
  # nearest point of the extended-white curve however far away the xy is. Zigbee2MQTT's
  # default color_sync publishes a color_temp next to every color, so a red light is stored
  # as %{kelvin: 2000} and no color. The controls are the whites HueWorks itself sends
  # below the boundary (Kelvin.extended_xy/2), which must keep reading as their Kelvin.
  test "an extended-range Zigbee2MQTT light showing a color is observed as that color" do
    for kelvin <- [2000, 2200, 2400, 2600, 2690] do
      {x, y} = Kelvin.extended_xy(@extended, kelvin)

      echo = %{
        "state" => "ON",
        "color_mode" => "xy",
        "color" => %{"x" => x, "y" => y},
        "color_temp" => round(1_000_000 / kelvin)
      }

      observed = StateParser.z2m_state(echo, @extended)

      assert LightStateSemantics.diff_state(observed, %{power: :on, kelvin: kelvin}) == %{},
             "the extended white for #{kelvin} K was observed as #{inspect(observed)}"
    end

    ordinary = Map.delete(@extended, :extended_kelvin_range)

    assert StateParser.z2m_state(color_report(0.6942, 0.2963, 500), ordinary) ==
             %{power: :on, x: 0.6942, y: 0.2963}

    observed =
      Enum.map(@colors, fn {x, y} ->
        {{x, y}, StateParser.z2m_state(color_report(x, y, 500), @extended)}
      end)

    expected = Enum.map(@colors, fn {x, y} -> {{x, y}, %{power: :on, x: x, y: y}} end)

    assert observed == expected,
           "colors reported in xy mode with a synced color_temp were observed as " <>
             inspect(observed)
  end

  # Without a synced color_temp the color survives, but the same Kelvin is stored next to
  # it, so the state carries both a color and a 2000 K white.
  test "an extended-range light showing a color without a synced color_temp stores no Kelvin" do
    {x, y} = Kelvin.extended_xy(@extended, 2300)
    white = %{"state" => "ON", "color_mode" => "xy", "color" => %{"x" => x, "y" => y}}
    assert %{kelvin: 2300} = StateParser.z2m_state(white, @extended)

    observed =
      Enum.map(@colors, fn {x, y} ->
        report = color_report(x, y, nil)
        {{x, y}, StateParser.z2m_state(report, @extended)}
      end)

    expected = Enum.map(@colors, fn {x, y} -> {{x, y}, %{power: :on, x: x, y: y}} end)

    assert observed == expected,
           "colors reported in xy mode without a color_temp were observed as " <>
             inspect(observed)
  end

  defp color_report(x, y, color_temp) do
    %{"state" => "ON", "color_mode" => "xy", "color" => %{"x" => x, "y" => y}}
    |> then(fn report ->
      if color_temp, do: Map.put(report, "color_temp", color_temp), else: report
    end)
  end

  # brightness_from_z2m/1 maps raw 0..254 to a percent with rounding, so raw 1 becomes 0%
  # next to state ON. 1% is sent as raw 3 and reads back as 1, so only raw 1 is affected
  # (raw 2 already reads 1).
  test "a Zigbee2MQTT bulb that is on never reads 0%" do
    assert Z2MPayload.percent_to_brightness(1) == 3

    assert StateParser.z2m_state(%{"state" => "ON", "brightness" => 3}, %{}) ==
             %{power: :on, brightness: 1}

    assert %{power: :off} = StateParser.z2m_state(%{"state" => "OFF", "brightness" => 0}, %{})

    observed = StateParser.z2m_state(%{"state" => "ON", "brightness" => 1}, %{})

    assert observed == %{power: :on, brightness: 1},
           "raw brightness 1 with state ON was observed as #{inspect(observed)}"
  end

  # -- helpers: attempt counting ----------------------------------------------------------

  defp count_attempts(id, window_ms) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    count_until(id, deadline, 0)
  end

  defp count_until(id, deadline, count) do
    remaining = deadline - System.monotonic_time(:millisecond)

    receive do
      {:start_attempt, ^id} -> count_until(id, deadline, count + 1)
    after
      max(remaining, 0) -> count
    end
  end

  defp drain_attempts do
    receive do
      {:start_attempt, _id} -> drain_attempts()
    after
      0 -> :ok
    end
  end

  defp collect_times(tag, wanted, window_ms) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    collect_times(tag, wanted, deadline, [])
  end

  defp collect_times(_tag, wanted, _deadline, acc) when length(acc) == wanted,
    do: Enum.reverse(acc)

  defp collect_times(tag, wanted, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    receive do
      {^tag, at} -> collect_times(tag, wanted, deadline, [at | acc])
    after
      max(remaining, 0) -> Enum.reverse(acc)
    end
  end

  defp gaps(times),
    do: times |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

  defp count_published(topic, payload, count) do
    receive do
      {:published, ^topic, ^payload, _opts} -> count_published(topic, payload, count + 1)
    after
      0 -> count
    end
  end

  # -- helpers: a broker that refuses every login -----------------------------------------

  defp refuse_connects(listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        _connect = :gen_tcp.recv(socket, 0, 1_000)
        refusal = Package.encode(%Package.Connack{status: {:refused, :not_authorized}})
        _ = :gen_tcp.send(socket, refusal)
        send(test, {:refused, System.monotonic_time(:millisecond)})
        refuse_connects(listener, test)

      {:error, _closed} ->
        :ok
    end
  end

  # -- helpers: a broker that accepts the login and denies subscriptions ------------------

  defp start_broker!(mode) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()

    start_supervised!(%{
      id: :audit_streams_loopback_broker,
      start: {Task, :start_link, [fn -> accept_mqtt(listener, {test, mode}) end]},
      restart: :temporary
    })

    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  defp accept_mqtt(listener, peer) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        session =
          spawn(fn ->
            receive do
              :serve -> serve_mqtt(socket, peer, <<>>)
            end
          end)

        :ok = :gen_tcp.controlling_process(socket, session)
        send(session, :serve)
        accept_mqtt(listener, peer)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_mqtt(socket, peer, buffer) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        {packets, rest} = split_packets(buffer <> data, [])

        packets
        |> Enum.map(&Package.decode/1)
        |> Enum.each(&answer(socket, peer, &1))

        serve_mqtt(socket, peer, rest)

      {:error, _reason} ->
        :ok
    end
  end

  defp answer(socket, {test, _mode}, %Package.Connect{}) do
    :ok = :gen_tcp.send(socket, Package.encode(%Package.Connack{status: :accepted}))
    send(test, {:connected, System.monotonic_time(:millisecond)})
  end

  defp answer(socket, {_test, mode}, %Package.Subscribe{identifier: id, topics: topics}) do
    acks =
      Enum.map(topics, fn {_filter, qos} ->
        if mode == :deny_subscriptions, do: {:error, :access_denied}, else: {:ok, qos}
      end)

    :ok = :gen_tcp.send(socket, Package.encode(%Package.Suback{identifier: id, acks: acks}))
  end

  defp answer(_socket, _peer, _packet), do: :ok

  defp split_packets(buffer, acc) do
    case packet_size(buffer) do
      {:ok, size} when byte_size(buffer) >= size ->
        <<packet::binary-size(^size), rest::binary>> = buffer
        split_packets(rest, [packet | acc])

      _ ->
        {Enum.reverse(acc), buffer}
    end
  end

  defp packet_size(<<_header, rest::binary>>), do: remaining_length(rest, 0, 1, 1)
  defp packet_size(_buffer), do: :incomplete

  defp remaining_length(<<0::1, n::7, _rest::binary>>, total, multiplier, header),
    do: {:ok, header + 1 + total + n * multiplier}

  defp remaining_length(<<1::1, n::7, rest::binary>>, total, multiplier, header),
    do: remaining_length(rest, total + n * multiplier, multiplier * 128, header + 1)

  defp remaining_length(_buffer, _total, _multiplier, _header), do: :incomplete

  defmodule ExportPublishStub do
    def publish(_client_id, topic, payload, opts) do
      send(
        Application.fetch_env!(:hueworks, :ha_export_publish_sink),
        {:published, topic, payload, opts}
      )

      :ok
    end
  end

  defmodule ExportClientSupervisor do
    def start_child(opts) do
      Tortoise.Supervisor.start_child(Hueworks.AuditStreamsBugHuntTest.ExportClients, opts)
    end
  end

  # -- helpers: a loopback HTTP server for the Hue event stream ---------------------------

  defp start_hue_connection!(port, opts) do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue event stream",
        host: "192.0.2.20",
        credentials: %{"api_key" => "audit-key"}
      })

    http_get = fn _url, headers, options ->
      HTTPoison.get("http://127.0.0.1:#{port}/eventstream/clip/v2", headers, options)
    end

    {:ok, conn} = HueConnection.start_link(bridge, Keyword.put(opts, :http_get, http_get))

    on_exit(fn ->
      Process.unlink(conn)
      Process.exit(conn, :kill)
    end)

    conn
  end

  # HTTPoison 2.x streams each async response through a process running
  # HTTPoison.Base.transformer/5, linked to the caller.
  defp linked_transformers(conn) do
    {:links, links} = Process.info(conn, :links)

    Enum.filter(links, fn
      pid when is_pid(pid) ->
        match?(
          {:current_function, {HTTPoison.Base, :transformer, 5}},
          Process.info(pid, :current_function)
        )

      _port ->
        false
    end)
  end

  defp start_http_server!(mode) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()
    acceptor = spawn_link(fn -> accept_http(listener, test, mode, 1) end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
    end)

    port
  end

  defp accept_http(listener, test, mode, n) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        session =
          spawn(fn ->
            receive do
              :serve -> serve_http(socket, test, mode, n)
            end
          end)

        :ok = :gen_tcp.controlling_process(socket, session)
        send(session, :serve)
        accept_http(listener, test, mode, n + 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_http(socket, test, mode, n) do
    {:ok, _request} = :gen_tcp.recv(socket, 0, 2_000)
    :ok = :gen_tcp.send(socket, http_response(mode))
    send(test, {:http, :accepted, n})

    case :gen_tcp.recv(socket, 0, 30_000) do
      {:error, :closed} -> send(test, {:http, :closed, n})
      other -> send(test, {:http, :other, n, other})
    end
  end

  defp http_response(:silent_200) do
    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n" <>
      "transfer-encoding: chunked\r\n\r\n5\r\n: hi\n\r\n"
  end

  defp http_response(:refuse_403) do
    "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n" <>
      "content-length: 2\r\n\r\n{}"
  end
end
