defmodule Hueworks.HomeAssistant.ExportLifecycleBugHuntTest do
  @moduledoc """
  Open candidates for the second pass over the HAX chunk of planning/bug-hunt/00-plan.md
  (Home Assistant MQTT export: client lifecycle, commands, tombstones). Every test here is
  expected to fail until its finding is fixed.

      mix test test/hueworks/ha_export_lifecycle_bug_hunt_test.exs --only bug_hunt
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.AppSettings
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.State
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{AppSetting, Area, Light}
  alias Tortoise.Package

  @availability "hueworks/ha_export/status"

  @env_keys [
    :ha_export_tortoise_module,
    :ha_export_tortoise_supervisor_module,
    :ha_export_dynamic_supervisor_module,
    :ha_export_tortoise_supervisor_name,
    :ha_export_publish_sink
  ]

  # The same seams the existing export suites use: publishes land in the test mailbox and
  # the MQTT client is an idle process. Tests that need the real client override them.
  setup do
    original_env = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})

    Application.put_env(:hueworks, :ha_export_tortoise_module, __MODULE__.TortoiseStub)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_module, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_publish_sink, self())

    on_exit(fn ->
      Enum.each(original_env, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
    end)

    Repo.delete_all(AppSetting)
    :ok
  end

  # -- MQTT client process replaced by its supervisor --------------------------------------

  # Tortoise runs each client as a :transient child of a DynamicSupervisor. When the client
  # process stops abnormally (here: the broker goes silent and the keep-alive ping times
  # out, `deps/tortoise/lib/tortoise/connection.ex:466-475`), the supervisor starts a new
  # process under the same client id. The new process connects and resyncs, but the
  # exporter still holds the pid of the dead one and gates state reports on that pid.
  @tag capture_log: true
  @tag timeout: 30_000
  test "a light's state still reaches Home Assistant after the MQTT client process is replaced" do
    _clients = use_real_mqtt_connection!()
    port = start_broker!()
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    state_topic = "hueworks/ha_export/lights/#{light.id}/switch/state"

    start_real_export!(port, %{ha_export_lights_enabled: true})
    assert_receive {:broker, :connected, 1}, 2_000
    await_online!()
    %{connection_pid: first_client} = :sys.get_state(Export)
    assert Process.alive?(first_client)

    # Control: a state report is forwarded while the first client process is alive.
    drain_published()
    State.put(:light, light.id, %{power: :on})
    :sys.get_state(Export)
    assert "ON" in published(state_topic)

    replace_client_by_missed_keepalive!(first_client)
    assert_receive {:broker, :connected, 2}, 2_000
    await_online!()

    # Control: the replacement connected and the exporter resynced through it.
    assert [{_, second_client, _, _}] = DynamicSupervisor.which_children(__MODULE__.Clients)
    assert is_pid(second_client) and second_client != first_client

    drain_published()
    State.put(:light, light.id, %{power: :off})
    :sys.get_state(Export)
    assert "OFF" in published(state_topic)
  end

  # Turning the export off is supposed to tombstone what was published, report "offline",
  # and stop the client. All three are keyed on the stale pid.
  @tag capture_log: true
  @tag timeout: 30_000
  test "turning the export off stops the MQTT client that replaced the first one" do
    clients = use_real_mqtt_connection!()
    port = start_broker!()
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    discovery_topic = "homeassistant/switch/hueworks_light_#{light.id}/config"

    start_real_export!(port, %{ha_export_lights_enabled: true})
    assert_receive {:broker, :connected, 1}, 2_000
    await_online!()

    # Control: with the client the exporter started, turning the export off does all three.
    drain_published()
    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_lights_enabled: false})
    Export.reload()
    :sys.get_state(Export)
    assert published(discovery_topic) == [""]
    assert published(@availability) == ["offline"]
    assert DynamicSupervisor.which_children(clients) == []
    assert_receive {:broker, :closed, 1}, 2_000

    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_lights_enabled: true})
    Export.reload()
    assert_receive {:broker, :connected, 2}, 2_000
    await_online!()
    %{connection_pid: second_client} = :sys.get_state(Export)

    replace_client_by_missed_keepalive!(second_client)
    assert_receive {:broker, :connected, 3}, 2_000
    await_online!()
    assert_receive {:broker, :closed, 2}, 2_000

    drain_published()
    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_lights_enabled: false})
    Export.reload()
    :sys.get_state(Export)

    assert %{
             client_stopped: DynamicSupervisor.which_children(clients) == [],
             light_tombstoned: published(discovery_topic) == [""],
             reported_offline: published(@availability) == ["offline"]
           } == %{client_stopped: true, light_tombstoned: true, reported_offline: true}
  end

  # -- Scene transitions ------------------------------------------------------------------

  # README: "For an automation that needs a one-shot scene fade, publish JSON directly to
  # the discovered command topic." The duration only has to be a positive integer, and
  # `Scenes.Apply` adds it to the clock to get `circadian_resume_at`. Past year 9999 the
  # stored timestamp can no longer be loaded, so every later read of the row raises.
  @tag capture_log: true
  test "a scene command with an absurd transition leaves the Area's active scene readable" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    start_export!(%{ha_export_scenes_enabled: true})

    # Control: the documented one-shot fade activates the scene and the row reads back.
    command(["scenes", scene.id, "set"], ~s({"transition_ms":30000}))
    assert %{scene_id: scene_id} = ActiveScenes.get_for_area(area.id)
    assert scene_id == scene.id

    # 10^15 ms is about 31,700 years.
    command(["scenes", scene.id, "set"], ~s({"transition_ms":1000000000000000}))

    read_back =
      try do
        {:ok, ActiveScenes.get_for_area(area.id)}
      rescue
        error in ArgumentError -> {:raised, Exception.message(error)}
      end

    assert {:ok, _active_scene} = read_back
    assert ActiveScenes.list_active_scenes() != []

    # The exporter reads the same row when the activation is broadcast back to it.
    assert exporter_alive?()
  end

  # -- Area scene selector ---------------------------------------------------------------

  # README: "plain area-select options remain supported". A plain payload is treated as
  # JSON whenever it starts with "[" or "{" (`scene_commands.ex:79-96,108-116`), and a
  # scene name is free text.
  @tag capture_log: true
  test "a scene whose name starts with a bracket can be picked from the Area selector" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, plain} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    {:ok, bracketed} = Scenes.create_scene(%{name: "[Guests] Evening", area_id: area.id})
    select_topic = "homeassistant/select/#{area.ha_scene_select_identifier}/config"

    start_export!(%{ha_export_area_selects_enabled: true})
    options = Jason.decode!(last_published(select_topic))["options"]
    assert "Evening" in options
    assert "[Guests] Evening" in options

    command(["areas", area.id, "scene", "set"], "Evening")
    assert ActiveScenes.get_for_area(area.id).scene_id == plain.id

    command(["areas", area.id, "scene", "set"], "[Guests] Evening")
    assert ActiveScenes.get_for_area(area.id).scene_id == bracketed.id
  end

  # -- Light command values --------------------------------------------------------------

  # The JSON API accepts brightness 1..100 only (`lib/hueworks/api/control.ex:174-183`).
  # Here 0 is stored next to power on, and the bridge encoders read that differently:
  # Caseta sends level 0 (off), Hue sends its minimum, Zigbee2MQTT sends ON at 0.
  test "a light command cannot leave a light on at brightness 0" do
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :light})
    start_export!(%{ha_export_lights_enabled: true})

    command(["lights", light.id, "light", "set"], ~s({"state":"ON","brightness":40}))
    assert %{power: :on, brightness: 40} = DesiredState.get(:light, light.id)

    command(["lights", light.id, "light", "set"], ~s({"state":"ON","brightness":0}))
    refute match?(%{power: :on, brightness: 0}, DesiredState.get(:light, light.id))
  end

  # The JSON API accepts a color temperature only inside the light's own range
  # (`lib/hueworks/api/control.ex:185-201`), which is also what discovery advertises.
  test "a light command's color temperature stays inside the range the light advertises" do
    area = Repo.insert!(%Area{name: "Office"})

    light =
      insert_light!(%{
        name: "Desk Lamp",
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true
      })

    discovery_topic = "homeassistant/light/hueworks_light_#{light.id}/config"
    start_export!(%{ha_export_lights_enabled: true})

    %{"min_kelvin" => min_kelvin, "max_kelvin" => max_kelvin} =
      Jason.decode!(last_published(discovery_topic))

    command(["lights", light.id, "light", "set"], ~s({"state":"ON","color_temp":3000}))
    assert %{power: :on, kelvin: 3000} = DesiredState.get(:light, light.id)

    stored =
      for requested <- [0, -40, 99_999_999] do
        command(
          ["lights", light.id, "light", "set"],
          ~s({"state":"ON","color_temp":#{requested}})
        )

        {requested, DesiredState.get(:light, light.id).kelvin}
      end

    assert Enum.reject(stored, fn {_requested, kelvin} -> kelvin in min_kelvin..max_kelvin end) ==
             []
  end

  # -- Discovery prefix ------------------------------------------------------------------

  # The prefix is trimmed and length-checked, nothing else. A trailing slash publishes to
  # "homeassistant//scene/..." and a wildcard is not a legal publish topic at all.
  test "a saved discovery prefix is always a usable MQTT topic prefix" do
    base = %{
      latitude: 40.7128,
      longitude: -74.006,
      timezone: "America/New_York",
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.invalid"
    }

    # Control: a plain and a multi-level prefix are saved as typed.
    for typed <- ["homeassistant", "ha/discovery"] do
      assert {:ok, _settings} =
               AppSettings.upsert_global(Map.put(base, :ha_export_discovery_prefix, typed))

      assert Export.export_config().discovery_prefix == typed
    end

    saved_unusable =
      for typed <- ["homeassistant/", "/homeassistant", "homeassistant/#", "home+assistant"],
          match?(
            {:ok, _settings},
            AppSettings.upsert_global(Map.put(base, :ha_export_discovery_prefix, typed))
          ),
          saved = Export.export_config().discovery_prefix,
          not usable_topic_prefix?(saved) do
        {typed, saved}
      end

    assert saved_unusable == []
  end

  # Turning a toggle off tombstones under the previous config
  # (`config_transition.ex:44-54`). A prefix change publishes under the new prefix and
  # leaves every retained discovery message under the old one.
  test "changing the discovery prefix removes what was published under the old one" do
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    old_light_topic = "homeassistant/switch/hueworks_light_#{light.id}/config"
    old_scene_topic = "homeassistant/scene/hueworks_scene_#{scene.id}/config"

    start_export!(%{ha_export_lights_enabled: true, ha_export_scenes_enabled: true})
    assert last_published(old_light_topic) != ""
    assert last_published(old_scene_topic) != ""
    drain_published()

    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_discovery_prefix: "ha2"})
    Export.reload()
    :sys.get_state(Export)
    connect()

    # Control: the entities moved to the new prefix.
    assert last_published("ha2/switch/hueworks_light_#{light.id}/config") != ""
    assert last_published("ha2/scene/hueworks_scene_#{scene.id}/config") != ""

    assert published(old_light_topic) == [""]
    assert published(old_scene_topic) == [""]
  end

  # BH-HAX-14: a client that is reconnecting cannot deliver the old prefix's tombstones, so
  # none are sent through it; a live client pid alone is not a connection.
  test "a prefix change while the client is reconnecting sends no tombstones through it" do
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    old_light_topic = "homeassistant/switch/hueworks_light_#{light.id}/config"

    start_export!(%{ha_export_lights_enabled: true})
    assert last_published(old_light_topic) != ""
    Hueworks.ExportHarness.report_disconnected()
    drain_published()

    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_discovery_prefix: "ha2"})
    Export.reload()
    :sys.get_state(Export)

    assert published(old_light_topic) == []
  end

  # -- Commands for things that are not exported -----------------------------------------

  # The client subscribes with wildcards, so a command can name any light. Ian, 2026-11-29:
  # a command is applied only for something that is exported in that form.
  test "a command for a light that is not exported is ignored" do
    area = Repo.insert!(%Area{name: "Office"})
    exported = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    unexported = insert_light!(%{name: "Shelf", area_id: area.id, ha_export_mode: :none})
    start_export!(%{ha_export_lights_enabled: true})

    command(["lights", exported.id, "switch", "set"], "ON")
    assert %{power: :on} = DesiredState.get(:light, exported.id)

    command(["lights", unexported.id, "switch", "set"], "ON")
    assert DesiredState.get(:light, unexported.id) == nil
  end

  test "a scene command is ignored while scene export is off" do
    area = Repo.insert!(%Area{name: "Office"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    start_export!(%{ha_export_lights_enabled: true})

    command(["scenes", scene.id, "set"], "ON")
    assert ActiveScenes.get_for_area(area.id) == nil
  end

  test "an Area selector command is ignored while selector export is off" do
    area = Repo.insert!(%Area{name: "Office"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    start_export!(%{ha_export_lights_enabled: true})

    command(["areas", area.id, "scene", "set"], scene.name)
    assert ActiveScenes.get_for_area(area.id) == nil
  end

  test "a light answers only the command form it is exported in, and only while enabled" do
    area = Repo.insert!(%Area{name: "Office"})
    as_switch = insert_light!(%{name: "Plug", area_id: area.id, ha_export_mode: :switch})
    as_light = insert_light!(%{name: "Lamp", area_id: area.id, ha_export_mode: :light})

    disabled =
      insert_light!(%{name: "Old", area_id: area.id, ha_export_mode: :switch, enabled: false})

    start_export!(%{ha_export_lights_enabled: true})

    # Controls: each exported light answers its own form.
    command(["lights", as_light.id, "light", "set"], ~s({"state":"ON"}))
    assert %{power: :on} = DesiredState.get(:light, as_light.id)

    # The other form, and a light that is disabled, are ignored.
    command(["lights", as_switch.id, "light", "set"], ~s({"state":"ON"}))
    command(["lights", disabled.id, "switch", "set"], "ON")

    assert {DesiredState.get(:light, as_switch.id), DesiredState.get(:light, disabled.id)} ==
             {nil, nil}
  end

  # -- Another way into BH-OBS-1 ---------------------------------------------------------

  # Not a new candidate. A broker that accepts the login but denies the subscriptions
  # (an ACL that lets the HueWorks user publish only) answers SUBACK with failure codes.
  # Tortoise stops the connection with `{:unable_to_subscribe, _}`, the supervisor restarts
  # it at once, and four rounds exceed the restart intensity exactly as a refused login does.
  @tag capture_log: true
  test "a broker that denies the export's subscriptions leaves the MQTT client supervisor running" do
    clients = use_real_mqtt_connection!()
    port = start_broker!(:deny_subscriptions)

    {:ok, sibling} =
      DynamicSupervisor.start_child(clients, %{
        id: :another_mqtt_client,
        start: {Agent, :start_link, [fn -> :connected end]}
      })

    monitor = Process.monitor(clients)
    start_real_export!(port, %{ha_export_scenes_enabled: true})

    assert_receive {:broker, :connected, 1}, 2_000
    refute_receive {:DOWN, ^monitor, :process, ^clients, _reason}, 1_000
    assert Process.alive?(sibling)
  end

  # BH-HAX-15: the deletes are the fix only if the broker receives them before the
  # subscription that would replay a retained command.
  @tag capture_log: true
  @tag timeout: 30_000
  test "on connect the export deletes retained commands before it subscribes" do
    _clients = use_real_mqtt_connection!()
    Application.put_env(:hueworks, :ha_export_tortoise_module, Tortoise)
    port = start_broker!(:record_packets)
    area = Repo.insert!(%Area{name: "Den"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    command_topic = "hueworks/ha_export/scenes/#{scene.id}/set"

    start_real_export!(port, %{ha_export_scenes_enabled: true})
    assert_receive {:broker, :connected, 1}, 2_000

    before_subscribe = packets_until_subscribe([])

    for topic <- [command_topic, "hueworks/ha_export/meta_scene/set"] do
      assert Enum.any?(before_subscribe, fn packet ->
               match?(%Package.Publish{topic: ^topic, payload: nil, retain: true}, packet)
             end)
    end
  end

  defp packets_until_subscribe(acc) do
    receive do
      {:broker, :packet, %Package.Subscribe{}} -> Enum.reverse(acc)
      {:broker, :packet, packet} -> packets_until_subscribe([packet | acc])
    after
      2_000 -> flunk("no SUBSCRIBE after #{length(acc)} packets")
    end
  end

  # -- Harness ---------------------------------------------------------------------------

  # Runs the real Tortoise connection process under a DynamicSupervisor started exactly as
  # Tortoise.App starts the global one. Publishes stay on the stub, which is addressed by
  # client id like the real `Tortoise.publish/4`, so they arrive in the test mailbox in
  # order and a test can assert that something was not published without waiting.
  defp use_real_mqtt_connection! do
    name = __MODULE__.Clients

    clients =
      start_supervised!(%{
        id: name,
        start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: name]]},
        restart: :temporary
      })

    Application.put_env(
      :hueworks,
      :ha_export_tortoise_supervisor_module,
      __MODULE__.PrivateClients
    )

    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, DynamicSupervisor)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, name)

    clients
  end

  defp start_real_export!(port, settings) do
    {:ok, _settings} =
      AppSettings.upsert_global(
        Map.merge(
          %{
            latitude: 40.7128,
            longitude: -74.006,
            timezone: "America/New_York",
            ha_export_mqtt_host: "127.0.0.1",
            ha_export_mqtt_port: port,
            ha_export_discovery_prefix: "homeassistant"
          },
          settings
        )
      )

    start_supervised!({Export, []})
  end

  # The exporter publishes "online" first on every connection and the settings last, all
  # from one callback, so once "online" is here a `:sys.get_state/1` waits out the sync.
  defp await_online! do
    assert_receive {:published, @availability, "online", _opts}, 2_000
    :sys.get_state(Export)
  end

  # The loopback broker never answers PINGREQ, which is what a broker host that lost power
  # or network looks like to the client. Tortoise sends the ping when its keep-alive timer
  # fires (60 s by default); the timer message is sent here instead of waited for.
  defp replace_client_by_missed_keepalive!(client) do
    monitor = Process.monitor(client)
    send(client, :ping)
    assert_receive {:DOWN, ^monitor, :process, ^client, :ping_timeout}, 7_000
  end

  # A loopback MQTT broker that accepts every connection, acknowledges subscriptions, and
  # stays silent otherwise. Reports `{:broker, :connected | :closed, attempt}`.
  defp start_broker!(mode \\ :accept_subscriptions) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()

    start_supervised!(%{
      id: :loopback_broker,
      start: {Task, :start_link, [fn -> accept(listener, {test, mode}, 1) end]},
      restart: :temporary
    })

    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  defp accept(listener, test, attempt) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        session =
          spawn(fn ->
            receive do
              :serve -> serve(socket, test, attempt, <<>>)
            end
          end)

        :ok = :gen_tcp.controlling_process(socket, session)
        send(session, :serve)
        accept(listener, test, attempt + 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, test, attempt, buffer) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        {packets, rest} = split_packets(buffer <> data, [])

        packets
        |> Enum.map(&Package.decode/1)
        |> Enum.each(fn packet ->
          report_packet(test, packet)
          answer(socket, test, attempt, packet)
        end)

        serve(socket, test, attempt, rest)

      {:error, _reason} ->
        send(elem(test, 0), {:broker, :closed, attempt})
    end
  end

  defp report_packet({test, :record_packets}, packet), do: send(test, {:broker, :packet, packet})
  defp report_packet(_test, _packet), do: :ok

  defp answer(socket, {test, _mode}, attempt, %Package.Connect{}) do
    :ok = :gen_tcp.send(socket, Package.encode(%Package.Connack{status: :accepted}))
    send(test, {:broker, :connected, attempt})
  end

  defp answer(socket, {_test, mode}, _attempt, %Package.Subscribe{identifier: id, topics: topics}) do
    acks =
      Enum.map(topics, fn {_filter, qos} ->
        if mode == :deny_subscriptions, do: {:error, :access_denied}, else: {:ok, qos}
      end)

    :ok = :gen_tcp.send(socket, Package.encode(%Package.Suback{identifier: id, acks: acks}))
  end

  defp answer(_socket, _test, _attempt, _packet), do: :ok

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

  defp usable_topic_prefix?(prefix) do
    not String.contains?(prefix, ["+", "#"]) and "" not in String.split(prefix, "/")
  end

  # True once the exporter has handled everything already in its mailbox, false if
  # handling it stopped the process.
  defp exporter_alive? do
    :sys.get_state(Export)
    true
  catch
    :exit, _reason -> false
  end

  defp insert_light!(attrs) do
    bridge =
      insert_bridge!(%{
        name: "Hue #{System.unique_integer([:positive])}",
        type: :hue,
        host: "hue-#{System.unique_integer([:positive])}.invalid",
        credentials: %{}
      })

    %Light{source: :hue, source_id: "#{System.unique_integer([:positive])}", bridge_id: bridge.id}
    |> struct!(attrs)
    |> Light.changeset(%{})
    |> Repo.insert!()
  end

  defp start_export!(settings) do
    {:ok, _settings} =
      AppSettings.upsert_global(
        Map.merge(
          %{
            latitude: 40.7128,
            longitude: -74.006,
            timezone: "America/New_York",
            ha_export_mqtt_host: "mqtt.invalid",
            ha_export_discovery_prefix: "homeassistant"
          },
          settings
        )
      )

    exporter = start_supervised!({Export, []})
    connect()
    exporter
  end

  # What the MQTT handler sends the exporter when the broker accepts a connection.
  defp connect do
    Hueworks.ExportHarness.report_connected()
    :sys.get_state(Export)
  end

  defp command(topic_suffix, payload) do
    levels = ["hueworks", "ha_export" | Enum.map(topic_suffix, &to_string/1)]
    Hueworks.ExportHarness.deliver_message(levels, payload)
    :sys.get_state(Export)
  end

  defp last_published(topic) do
    case published(topic) do
      [] -> flunk("nothing was published to #{topic}")
      payloads -> List.last(payloads)
    end
  end

  # Everything published to `topic` so far, oldest first. Leaves other topics queued.
  defp published(topic, acc \\ []) do
    receive do
      {:published, ^topic, payload, _opts} -> published(topic, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp drain_published do
    receive do
      {:published, _topic, _payload, _opts} -> drain_published()
    after
      0 -> :ok
    end
  end

  defmodule TortoiseStub do
    def publish(_client_id, topic, payload, opts) do
      send(
        Application.fetch_env!(:hueworks, :ha_export_publish_sink),
        {:published, topic, payload, opts}
      )

      :ok
    end
  end

  # `Tortoise.Supervisor.start_child/1` aimed at the test's own supervisor.
  defmodule PrivateClients do
    def start_child(opts) do
      Tortoise.Supervisor.start_child(
        Hueworks.HomeAssistant.ExportLifecycleBugHuntTest.Clients,
        opts
      )
    end
  end

  # Stands in for Tortoise.Supervisor and for DynamicSupervisor.terminate_child/2.
  defmodule IdleClients do
    def start_child(_opts) do
      {:ok, spawn(fn -> Process.sleep(:infinity) end)}
    end

    def terminate_child(_supervisor, pid) when is_pid(pid) do
      Process.exit(pid, :kill)
      :ok
    end
  end
end
