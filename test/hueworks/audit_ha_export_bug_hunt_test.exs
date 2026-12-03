defmodule Hueworks.AuditHaExportBugHuntTest do
  @moduledoc """
  Open findings from the audit of the Home Assistant MQTT export fixes. Every test here is
  expected to fail until its finding is fixed; see planning/bug-hunt/01-findings.md.

      mix test test/hueworks/audit_ha_export_bug_hunt_test.exs --include bug_hunt

  Most tests use the seams the existing export suites use: publishes land in the test
  mailbox and the MQTT client is an idle process. The reconnect test runs the real Tortoise
  client against a loopback broker in this file.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.AppSettings
  alias Hueworks.Control.State
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Lights
  alias Hueworks.Schemas.{AppSetting, Area, Light, Scene}
  alias Tortoise.Package

  @env_keys [
    :ha_export_tortoise_module,
    :ha_export_tortoise_supervisor_module,
    :ha_export_dynamic_supervisor_module,
    :ha_export_tortoise_supervisor_name,
    :ha_export_publish_sink
  ]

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

  # -- BH-HAX-17: a retained command is never applied, also after a reconnect --------------

  # Tortoise sends a client's first CONNECT with clean_session true and every later one with
  # false, remembers each subscription the export makes, and when a reconnect's CONNACK says
  # session_present false it resubscribes by itself straight after the CONNACK
  # (deps/tortoise/lib/tortoise/connection.ex). That SUBSCRIBE reaches the broker before the
  # deletes the export publishes on connect, so a command retained while HueWorks was
  # connected is replayed and applied on the first drop-and-reconnect of the client process.
  @tag capture_log: true
  @tag timeout: 30_000
  test "a retained command is not applied when the export reconnects after a dropped connection" do
    use_real_mqtt_client!()
    area = Repo.insert!(%Area{name: "Den"})
    scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    command_topic = "hueworks/ha_export/scenes/#{scene.id}/set"
    port = start_broker!(command_topic)

    start_real_export!(port)

    # Control, BH-HAX-15's own case: on the first connect a command already retained on the
    # broker is deleted before the export subscribes, so it is never applied.
    assert_receive {:broker, :connected, 1, %Package.Connect{}, session1}, 2_000
    first = packets_until_online(1)
    assert deleted_before_subscribe?(first, command_topic)
    :sys.get_state(Export)
    assert ActiveScenes.get_for_area(area.id) == nil

    # Control: a command another client publishes with the retain flag while the export is
    # connected arrives as a live message and is applied once.
    send(session1, {:publish_retained, command_topic, "ON"})
    assert wait_until(fn -> active_scene_id(area.id) == scene.id end)
    :ok = ActiveScenes.clear_for_area(area.id)
    :sys.get_state(Export)
    assert ActiveScenes.get_for_area(area.id) == nil

    # The broker or the network drops the connection, and the export connects again.
    send(session1, :drop)
    assert_receive {:broker, :connected, 2, %Package.Connect{}, _session2}, 5_000
    second = packets_until_online(2)
    Process.sleep(300)
    :sys.get_state(Export)

    assert ActiveScenes.get_for_area(area.id) == nil,
           "the command retained on #{command_topic} was applied again on the reconnect; " <>
             "packets from the export before its availability publish: " <>
             inspect(Enum.map(second, &packet_summary/1))
  end

  # -- BH-HAX-18: the connected state belongs to the current client --------------------------

  # Every export client shares one client ID, and the handler's connect report names only
  # that ID. A report from the client a reload has just replaced therefore marks the new,
  # still-connecting client connected. The test drives each client's handler with the
  # arguments that client was started with, so the report must be told apart by something
  # in those arguments, not by the process that sends it.
  test "a connect report from a client the export has replaced does not mark the export connected" do
    start_export_with_stub_client!(%{ha_export_scenes_enabled: true})
    old_handler = handler_started_for_client()

    # Control: the current client's report marks the export connected.
    report_connected(old_handler)
    assert Export.runtime_status() == :connected

    # The operator saves a different broker while the old client's connect report is still
    # on its way: the reload is handled first, then the report.
    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_mqtt_host: "other-broker.test"})
    :ok = :sys.suspend(Export)
    Export.reload()
    report_connected(old_handler)
    :ok = :sys.resume(Export)
    :sys.get_state(Export)

    # Control: the reload started a new client, which has not reported anything.
    _new_handler = handler_started_for_client()

    status = Export.runtime_status()

    assert status == :disconnected,
           "the export reads #{inspect(status)} from the replaced client's report while its " <>
             "new client is still connecting"
  end

  # -- BH-HAX-19: a light that is not exported is removed once ------------------------------

  # `Sync.Entities.publish_one/4` tombstones any row that is not exportable, and every state
  # report reaches it through `SyncDispatch.handle_control_state/4`. So a disabled, linked,
  # or `none` light, and a reported ID with no row, publish five retained tombstones on every
  # report. The `none` case predates the fixes; the others came with BH-HAX-3's fix.
  test "state reports from lights that are not exported publish nothing" do
    area = Repo.insert!(%Area{name: "Office"})
    exported = insert_light!(%{name: "Exported", area_id: area.id, ha_export_mode: :switch})
    to_disable = insert_light!(%{name: "Desk", area_id: area.id, ha_export_mode: :switch})
    none = insert_light!(%{name: "Not exported", area_id: area.id, ha_export_mode: :none})

    linked =
      insert_light!(%{
        name: "Linked",
        area_id: area.id,
        ha_export_mode: :switch,
        canonical_light_id: exported.id
      })

    missing_id = none.id + 10_000
    discovery_topic = "homeassistant/switch/hueworks_light_#{to_disable.id}/config"

    start_export_with_stub_client!(%{ha_export_lights_enabled: true})
    report_connected(handler_started_for_client())
    assert last_published(discovery_topic) != ""
    drain_published()

    # Control, BH-HAX-3's rule: disabling an exported light removes it from Home Assistant.
    assert {:ok, %Light{enabled: false}} =
             Lights.update_display_name(to_disable, %{enabled: false})

    :sys.get_state(Export)
    assert last_published(discovery_topic) == ""
    drain_published()

    # Control: a state report from an exported light still publishes its state.
    report_state(exported.id)
    assert all_published() != []

    counts =
      for {label, light_id} <- [
            disabled: to_disable.id,
            linked: linked.id,
            none: none.id,
            no_row: missing_id
          ] do
        report_state(light_id)
        report_state(light_id)
        report_state(light_id)
        {label, length(all_published())}
      end

    assert Enum.all?(counts, fn {_label, count} -> count == 0 end),
           "publishes for three state reports from each light that is not exported: " <>
             inspect(counts)
  end

  # -- BH-HAX-20: every advertised option is unique and selects its scene ------------------

  # `Messages.State.area_scene_options/1` suffixes a label with " (#id)" when it is reserved
  # or shared after trimming, but never checks the suffixed label against the other labels.
  # A scene named exactly like another scene's suffixed label is advertised twice, and the
  # option selects whichever of the two comes first.
  test "every option the Area selector advertises is unique and selects its own scene" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    plain = Repo.insert!(%Scene{name: "Reading", area_id: area.id})
    first = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    twin = Repo.insert!(%Scene{name: "Evening 2", display_name: "Evening", area_id: area.id})
    shadow = Repo.insert!(%Scene{name: "Evening (##{first.id})", area_id: area.id})
    reserved = Repo.insert!(%Scene{name: "Manual", area_id: area.id})
    reserved_shadow = Repo.insert!(%Scene{name: "Manual (##{reserved.id})", area_id: area.id})

    start_export_with_stub_client!(%{ha_export_area_selects_enabled: true})
    report_connected(handler_started_for_client())

    options =
      "homeassistant/select/#{Repo.get!(Area, area.id).ha_scene_select_identifier}/config"
      |> last_published()
      |> Jason.decode!()
      |> Map.fetch!("options")

    # Controls: a unique name keeps its plain label, and twins get the " (#id)" suffix.
    assert "Reading" in options
    assert "Evening (##{twin.id})" in options

    selected =
      for {option, scene} <- [
            {"Reading", plain},
            {"Evening (##{twin.id})", twin}
          ] do
        {option, pick_option(area.id, option) == scene.id}
      end

    assert Enum.all?(selected, fn {_option, ok?} -> ok? end), inspect(selected)

    # Every advertised option other than "Manual" names exactly one scene, and picking it
    # selects that scene.
    scenes = [plain, first, twin, shadow, reserved, reserved_shadow]
    scene_options = List.delete(options, "Manual")

    picks =
      for option <- scene_options, do: {option, pick_option(area.id, option)}

    unselected =
      for scene <- scenes,
          not Enum.any?(picks, fn {_option, id} -> id == scene.id end),
          do: scene.name

    duplicates = options -- Enum.uniq(options)

    assert duplicates == [] and unselected == [],
           "options advertised more than once: #{inspect(duplicates)}; scenes no option " <>
             "selects: #{inspect(unselected)}; options: #{inspect(options)}"
  end

  # -- Harness -----------------------------------------------------------------------------

  defp insert_light!(attrs) do
    bridge =
      insert_bridge!(%{
        name: "Hue #{System.unique_integer([:positive])}",
        type: :hue,
        host: "hue-#{System.unique_integer([:positive])}.test",
        credentials: %{}
      })

    %Light{source: :hue, source_id: "#{System.unique_integer([:positive])}", bridge_id: bridge.id}
    |> struct!(attrs)
    |> Light.changeset(%{})
    |> Repo.insert!()
  end

  defp export_settings(settings) do
    Map.merge(
      %{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_mqtt_host: "broker.test",
        ha_export_discovery_prefix: "homeassistant"
      },
      settings
    )
  end

  defp start_export_with_stub_client!(settings) do
    {:ok, _settings} = AppSettings.upsert_global(export_settings(settings))
    start_supervised!({Export, []})
  end

  # The `{module, args}` handler the export started its latest client with.
  defp handler_started_for_client do
    assert_receive {:client_started, opts}, 1_000
    Keyword.fetch!(opts, :handler)
  end

  # What that client's handler does when the broker accepts the connection.
  defp report_connected({module, args}) do
    {:ok, handler_state} = module.init(args)
    {:ok, _handler_state} = module.connection(:up, handler_state)
    # Waits for the exporter unless it is suspended; system messages are still answered.
    :sys.get_state(Export)
    :ok
  end

  defp report_state(light_id) do
    State.put(:light, light_id, %{power: :on})
    :sys.get_state(Export)
  end

  defp pick_option(area_id, option) do
    :ok = ActiveScenes.clear_for_area(area_id)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "areas", "#{area_id}", "scene", "set"],
      option
    )

    :sys.get_state(Export)
    active_scene_id(area_id)
  end

  defp active_scene_id(area_id) do
    case ActiveScenes.get_for_area(area_id) do
      %{scene_id: scene_id} -> scene_id
      _ -> nil
    end
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        wait_until(fun, attempts - 1)
    end
  end

  defp last_published(topic) do
    case published(topic, []) do
      [] -> flunk("nothing was published to #{topic}")
      payloads -> List.last(payloads)
    end
  end

  defp published(topic, acc) do
    receive do
      {:published, ^topic, payload, _opts} -> published(topic, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp all_published(acc \\ []) do
    receive do
      {:published, topic, payload, _opts} -> all_published([{topic, payload} | acc])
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

  # -- Real client and loopback broker (BH-HAX-17) -------------------------------------------

  # Runs the real Tortoise client under a DynamicSupervisor of the test's own.
  defp use_real_mqtt_client! do
    name = __MODULE__.Clients

    start_supervised!(%{
      id: name,
      start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: name]]},
      restart: :temporary
    })

    Application.put_env(:hueworks, :ha_export_tortoise_module, Tortoise)

    Application.put_env(
      :hueworks,
      :ha_export_tortoise_supervisor_module,
      __MODULE__.PrivateClients
    )

    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, DynamicSupervisor)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, name)
  end

  defp start_real_export!(port) do
    {:ok, _settings} =
      AppSettings.upsert_global(
        export_settings(%{
          ha_export_mqtt_host: "127.0.0.1",
          ha_export_mqtt_port: port,
          ha_export_scenes_enabled: true
        })
      )

    start_supervised!({Export, []})
  end

  # The export's packets on connection `attempt`, up to its "online" availability publish,
  # which it sends after its deletes and its own SUBSCRIBE.
  defp packets_until_online(attempt, acc \\ []) do
    receive do
      {:broker, :packet, ^attempt, %Package.Publish{topic: "hueworks/ha_export/status"} = p} ->
        Enum.reverse([p | acc])

      {:broker, :packet, ^attempt, packet} ->
        packets_until_online(attempt, [packet | acc])
    after
      5_000 ->
        flunk("no availability publish on connection #{attempt} after #{length(acc)} packets")
    end
  end

  defp deleted_before_subscribe?(packets, topic) do
    {before_subscribe, _rest} = Enum.split_while(packets, &(not match?(%Package.Subscribe{}, &1)))

    Enum.any?(before_subscribe, fn packet ->
      match?(%Package.Publish{topic: ^topic, payload: nil, retain: true}, packet)
    end)
  end

  defp packet_summary(%Package.Subscribe{}), do: :subscribe
  defp packet_summary(%Package.Publish{topic: topic, payload: nil}), do: {:delete, topic}
  defp packet_summary(%Package.Publish{topic: topic}), do: {:publish, topic}
  defp packet_summary(%module{}), do: module

  # A loopback MQTT broker with one retained message, "ON" on `retained_topic`, present from
  # the start. Like a real broker it replays that message after a SUBSCRIBE while it exists,
  # removes it on an empty retained publish, and keeps no session for a clean-session client,
  # so every CONNACK says session_present false. The test drives a connection by sending its
  # session process `:drop` or `{:publish_retained, topic, payload}`; the second stands for
  # another client publishing with the retain flag.
  defp start_broker!(retained_topic) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {:ok, retained} = Agent.start_link(fn -> "ON" end)
    ctx = %{test: self(), retained: retained, topic: retained_topic}

    start_supervised!(%{
      id: :loopback_broker,
      start: {Task, :start_link, [fn -> accept(listener, ctx, 1) end]},
      restart: :temporary
    })

    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  defp accept(listener, ctx, attempt) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        session =
          spawn(fn -> receive(do: (:serve -> serve(socket, ctx, attempt, <<>>, false))) end)

        :ok = :gen_tcp.controlling_process(socket, session)
        send(session, :serve)
        accept(listener, ctx, attempt + 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, ctx, attempt, buffer, subscribed?) do
    receive do
      :drop ->
        :gen_tcp.close(socket)

      {:publish_retained, topic, payload} ->
        Agent.update(ctx.retained, fn _ -> payload end)

        if subscribed?,
          do: send_packet(socket, %Package.Publish{topic: topic, payload: payload, retain: false})

        serve(socket, ctx, attempt, buffer, subscribed?)
    after
      0 ->
        case :gen_tcp.recv(socket, 0, 20) do
          {:ok, data} ->
            {packets, rest} = split_packets(buffer <> data, [])

            subscribed? =
              packets
              |> Enum.map(&Package.decode/1)
              |> Enum.reduce(subscribed?, &(answer(socket, ctx, attempt, &1) or &2))

            serve(socket, ctx, attempt, rest, subscribed?)

          {:error, :timeout} ->
            serve(socket, ctx, attempt, buffer, subscribed?)

          {:error, _reason} ->
            :ok
        end
    end
  end

  # Returns whether the connection is now subscribed.
  defp answer(socket, ctx, attempt, %Package.Connect{} = connect) do
    send_packet(socket, %Package.Connack{status: :accepted, session_present: false})
    send(ctx.test, {:broker, :connected, attempt, connect, self()})
    false
  end

  defp answer(socket, ctx, attempt, %Package.Subscribe{identifier: id, topics: topics} = sub) do
    send(ctx.test, {:broker, :packet, attempt, sub})

    send_packet(socket, %Package.Suback{
      identifier: id,
      acks: Enum.map(topics, fn {_f, q} -> {:ok, q} end)
    })

    case Agent.get(ctx.retained, & &1) do
      nil ->
        :ok

      payload ->
        send_packet(socket, %Package.Publish{topic: ctx.topic, payload: payload, retain: true})
    end

    true
  end

  defp answer(_socket, ctx, attempt, %Package.Publish{} = publish) do
    send(ctx.test, {:broker, :packet, attempt, publish})

    if publish.topic == ctx.topic and publish.retain and publish.payload in [nil, ""],
      do: Agent.update(ctx.retained, fn _ -> nil end)

    false
  end

  defp answer(_socket, ctx, attempt, packet) do
    send(ctx.test, {:broker, :packet, attempt, packet})
    false
  end

  defp send_packet(socket, packet), do: :ok = :gen_tcp.send(socket, Package.encode(packet))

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
      Tortoise.Supervisor.start_child(Hueworks.AuditHaExportBugHuntTest.Clients, opts)
    end
  end

  # Stands in for Tortoise.Supervisor and for DynamicSupervisor.terminate_child/2, and tells
  # the test the options each client was started with.
  defmodule IdleClients do
    def start_child(opts) do
      send(Application.fetch_env!(:hueworks, :ha_export_publish_sink), {:client_started, opts})
      {:ok, spawn(fn -> Process.sleep(:infinity) end)}
    end

    def terminate_child(_supervisor, pid) when is_pid(pid) do
      Process.exit(pid, :kill)
      :ok
    end
  end
end
