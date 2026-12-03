defmodule Hueworks.HomeAssistant.ExportBugHuntTest do
  @moduledoc """
  Open findings for the HAX chunk of planning/bug-hunt/00-plan.md (Home Assistant MQTT
  export). Every test here is expected to fail until its finding is fixed.

      mix test test/hueworks/ha_export_bug_hunt_test.exs --include bug_hunt
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.AppSettings
  alias Hueworks.Areas
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.State
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Lights
  alias Hueworks.Schemas.{AppSetting, Area, Light, PresenceInput, Scene}
  alias Tortoise.Package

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

  # -- Presence Inputs -------------------------------------------------------------------

  # Home Assistant writes a Presence Input on every occupancy change. The command path
  # republishes the input from the row `PresenceInputs.set_occupied/3` returns, which has
  # no Area loaded, so the discovery and attribute payloads fall back to "no Area".
  test "a Presence Input written by Home Assistant stays on its Area's device" do
    area = Repo.insert!(%Area{name: "Office"})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Desk Presence"})
    discovery_topic = "homeassistant/switch/hueworks_presence_input_#{input.id}/config"
    attributes_topic = "hueworks/ha_export/presence_inputs/#{input.id}/attributes"

    start_export!(%{ha_export_scenes_enabled: true})

    synced = Jason.decode!(last_published(discovery_topic))
    assert synced["device"]["identifiers"] == [area.ha_device_identifier]
    assert synced["device"]["name"] == "HueWorks Office"

    command(["presence_inputs", input.id, "switch", "set"], "ON")
    assert Repo.get!(PresenceInput, input.id).occupied == true

    assert last_published("hueworks/ha_export/presence_inputs/#{input.id}/switch/state") == "ON"

    republished = Jason.decode!(last_published(discovery_topic))
    assert republished["device"]["identifiers"] == [area.ha_device_identifier]
    assert republished["device"]["name"] == "HueWorks Office"
    assert Jason.decode!(last_published(attributes_topic))["area_name"] == "Office"
  end

  # -- Area deletion ---------------------------------------------------------------------

  # `presence_inputs.area_id` is ON DELETE CASCADE, so the rows vanish with the Area and no
  # `presence_input_deleted` event is ever broadcast for them.
  test "deleting an Area removes its Presence Inputs from Home Assistant" do
    area = Repo.insert!(%Area{name: "Office"})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Desk Presence"})
    _scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    discovery_topic = "homeassistant/switch/hueworks_presence_input_#{input.id}/config"
    select_topic = "homeassistant/select/#{area.ha_scene_select_identifier}/config"

    start_export!(%{ha_export_scenes_enabled: true, ha_export_area_selects_enabled: true})
    assert last_published(discovery_topic) != ""
    drain_published()

    assert {:ok, _deleted} = Areas.delete_area(area)
    :sys.get_state(Export)

    assert Repo.get(PresenceInput, input.id) == nil
    assert published(select_topic) == [""]
    assert published(discovery_topic) == [""]
  end

  # `lights.area_id` is ON DELETE SET NULL. A full sync publishes such a light under the
  # shared "no Area" device, so the retained discovery has to change when the Area goes.
  test "deleting an Area republishes the exported lights it leaves unassigned" do
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    discovery_topic = "homeassistant/switch/hueworks_light_#{light.id}/config"

    start_export!(%{ha_export_lights_enabled: true})
    synced = Jason.decode!(last_published(discovery_topic))
    assert synced["device"]["identifiers"] == [area.ha_device_identifier]
    drain_published()

    assert {:ok, _deleted} = Areas.delete_area(area)
    :sys.get_state(Export)
    assert Repo.get!(Light, light.id).area_id == nil

    # A tombstone or the "no Area" device would both do. The deleted Area's device does not.
    assert [replacement] = published(discovery_topic)

    assert replacement == "" or
             Jason.decode!(replacement)["device"]["identifiers"] != [area.ha_device_identifier]
  end

  # -- Disabled entities -----------------------------------------------------------------

  # A full sync skips a disabled light (`Entities.list_exportable_lights/0`), but the
  # single-entity refresh the Lights editor triggers does not check `enabled`.
  test "disabling an exported light removes it from Home Assistant" do
    area = Repo.insert!(%Area{name: "Office"})
    light = insert_light!(%{name: "Desk Lamp", area_id: area.id, ha_export_mode: :switch})
    discovery_topic = "homeassistant/switch/hueworks_light_#{light.id}/config"

    start_export!(%{ha_export_lights_enabled: true})
    assert last_published(discovery_topic) != ""
    drain_published()

    assert {:ok, %Light{enabled: false}} = Lights.update_display_name(light, %{enabled: false})
    :sys.get_state(Export)
    assert last_published(discovery_topic) == ""

    # A bridge keeps reporting a disabled light. That must not bring the entity back.
    State.put(:light, light.id, %{power: :on})
    :sys.get_state(Export)
    assert Enum.reject(published(discovery_topic), &(&1 == "")) == []

    # Control: the next connection does not publish it either.
    connect()
    assert published(discovery_topic) == []
  end

  # -- Disabling the export --------------------------------------------------------------

  # Presence Inputs are published whenever any export toggle is on, and nothing removes
  # them when the last toggle goes off.
  test "turning the export off removes Presence Inputs from Home Assistant" do
    area = Repo.insert!(%Area{name: "Office"})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Desk Presence"})
    scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    discovery_topic = "homeassistant/switch/hueworks_presence_input_#{input.id}/config"
    scene_topic = "homeassistant/scene/hueworks_scene_#{scene.id}/config"
    setting_topic = "homeassistant/text/hueworks_setting_min_sunset_time/config"

    start_export!(%{ha_export_scenes_enabled: true})
    assert last_published(discovery_topic) != ""
    drain_published()

    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_scenes_enabled: false})
    Export.reload()
    :sys.get_state(Export)

    assert published(scene_topic) == [""]
    assert published(setting_topic) == [""]
    assert published(discovery_topic) == [""]
  end

  # -- Retained commands -------------------------------------------------------------------

  # Ian, 2026-11-29: a command the broker replays from a retained message is not a command.
  # Tortoise does not hand the retain flag to the message handler, so the export cannot tell
  # a replay from a live command when it arrives. It deletes any retained message on every
  # command topic when it connects, before it subscribes, so the broker has nothing to replay.
  test "connecting deletes any retained message from every command topic" do
    area = Repo.insert!(%Area{name: "Den"})
    scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Motion"})
    lamp = insert_light!(%{name: "Lamp", area_id: area.id, ha_export_mode: :light})
    plug = insert_light!(%{name: "Plug", area_id: area.id, ha_export_mode: :switch})

    start_export!(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: true,
      ha_export_lights_enabled: true
    })

    # Control: the export is live and announced the scene.
    assert last_published("homeassistant/scene/hueworks_scene_#{scene.id}/config") != ""

    command_topics = [
      "hueworks/ha_export/scenes/#{scene.id}/set",
      "hueworks/ha_export/areas/#{area.id}/scene/set",
      "hueworks/ha_export/presence_inputs/#{input.id}/switch/set",
      "hueworks/ha_export/lights/#{lamp.id}/light/set",
      "hueworks/ha_export/lights/#{plug.id}/switch/set"
    ]

    not_cleared =
      Enum.reject(command_topics, fn topic ->
        Enum.any?(publishes(topic), fn {payload, opts} ->
          payload == "" and Keyword.get(opts, :retain) == true
        end)
      end)

    assert not_cleared == []
  end

  # -- Area scene selector ---------------------------------------------------------------

  # The router trims a plain payload before matching it against option labels, and the
  # labels are scene names exactly as typed.
  test "a scene whose name ends in a space can be picked from the Area selector" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, plain} = Hueworks.Scenes.create_scene(%{name: "Morning", area_id: area.id})
    {:ok, spaced} = Hueworks.Scenes.create_scene(%{name: "Evening ", area_id: area.id})
    select_topic = "homeassistant/select/#{area.ha_scene_select_identifier}/config"

    start_export!(%{ha_export_area_selects_enabled: true})

    [_manual, spaced_option, plain_option] =
      Jason.decode!(last_published(select_topic))["options"]

    command(["areas", area.id, "scene", "set"], plain_option)
    assert ActiveScenes.get_for_area(area.id).scene_id == plain.id

    command(["areas", area.id, "scene", "set"], spaced_option)
    assert ActiveScenes.get_for_area(area.id).scene_id == spaced.id
  end

  # "Manual" and "None" are the selector's own "no scene" payloads.
  test "a scene named like the no-scene option gets its own selectable option" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, current} = Hueworks.Scenes.create_scene(%{name: "Evening", area_id: area.id})
    {:ok, manual} = Hueworks.Scenes.create_scene(%{name: "Manual", area_id: area.id})
    select_topic = "homeassistant/select/#{area.ha_scene_select_identifier}/config"
    state_topic = "hueworks/ha_export/areas/#{area.id}/scene/state"

    start_export!(%{ha_export_area_selects_enabled: true})
    options = Jason.decode!(last_published(select_topic))["options"]
    assert length(options) == 3
    assert "Evening" in options
    assert Enum.uniq(options) == options

    [manual_option] = options -- ["Manual", "Evening"]
    {:ok, _active} = ActiveScenes.set_active(current)
    command(["areas", area.id, "scene", "set"], manual_option)
    assert ActiveScenes.get_for_area(area.id).scene_id == manual.id
    # The state is republished from the activation's broadcast, which the exporter receives
    # after the command.
    :sys.get_state(Export)
    assert last_published(state_topic) == manual_option
  end

  # -- Light commands --------------------------------------------------------------------

  # JSON has one number type. `{"x":1,"y":0}` is a valid xy pair, and Jason decodes it to
  # integers, which `Float.round/2` refuses.
  @tag capture_log: true
  test "a color command with whole-number coordinates is applied" do
    area = Repo.insert!(%Area{name: "Office"})

    light =
      insert_light!(%{
        name: "Desk Lamp",
        area_id: area.id,
        ha_export_mode: :light,
        supports_color: true
      })

    exporter = start_export!(%{ha_export_lights_enabled: true})
    monitor = Process.monitor(exporter)

    command(["lights", light.id, "light", "set"], ~s({"state":"ON","color":{"x":0.25,"y":0.5}}))
    assert %{power: :on, x: 0.25, y: 0.5} = DesiredState.get(:light, light.id)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "lights", Integer.to_string(light.id), "light", "set"],
      ~s({"state":"ON","color":{"x":1,"y":0}})
    )

    refute_receive {:DOWN, ^monitor, :process, ^exporter, _reason}, 200
    assert %{power: :on, x: 1.0, y: +0.0} = DesiredState.get(:light, light.id)
  end

  # -- MQTT client lifecycle -------------------------------------------------------------

  # `Tortoise.publish/4` waits without a timeout while its connection is still trying to
  # reach the broker. Reconfiguring publishes "offline" through the old client first.
  @tag capture_log: true
  test "a corrected broker address is adopted while the old one is still unreachable" do
    use_real_mqtt_client!()
    [wrong_port, corrected_port] = unused_ports(2)

    {:ok, _settings} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_scenes_enabled: true,
        ha_export_mqtt_host: "127.0.0.1",
        ha_export_mqtt_port: wrong_port
      })

    exporter = start_supervised!({Export, []})
    assert %{config: %{port: ^wrong_port}, connection_pid: client} = :sys.get_state(Export)
    assert Process.alive?(client)

    {:ok, _settings} = AppSettings.upsert_global(%{ha_export_mqtt_port: corrected_port})
    Export.reload()

    state =
      try do
        :sys.get_state(Export, 2_000)
      catch
        :exit, _reason ->
          {:current_stacktrace, stack} = Process.info(exporter, :current_stacktrace)

          flunk(
            "the exporter is still blocked after 2 s in:\n#{Exception.format_stacktrace(stack)}"
          )
      end

    assert state.config.port == corrected_port
  end

  # Tortoise stops a connection whose CONNECT is refused, and the DynamicSupervisor that
  # holds it restarts it at once as a :transient child. Four refusals fit well inside the
  # default three-restarts-in-five-seconds window. In production that supervisor is the
  # global Tortoise.Supervisor, which also holds every Zigbee2MQTT client.
  @tag capture_log: true
  test "a broker that refuses the export's login leaves the MQTT client supervisor running" do
    clients = use_real_mqtt_client!()
    port = start_broker!({:refused, :bad_user_name_or_password})

    {:ok, sibling} =
      DynamicSupervisor.start_child(clients, %{
        id: :another_mqtt_client,
        start: {Agent, :start_link, [fn -> :connected end]}
      })

    monitor = Process.monitor(clients)

    {:ok, _settings} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_scenes_enabled: true,
        ha_export_mqtt_host: "127.0.0.1",
        ha_export_mqtt_port: port,
        ha_export_mqtt_username: "hueworks",
        ha_export_mqtt_password: "rotated-at-the-broker"
      })

    start_supervised!({Export, []})

    assert_receive {:broker, :connect, 1, %Package.Connect{user_name: "hueworks"}}, 1_000
    refute_receive {:DOWN, ^monitor, :process, ^clients, _reason}, 1_000
    assert Process.alive?(sibling)
  end

  # -- Harness ---------------------------------------------------------------------------

  # Runs the real Tortoise client under a DynamicSupervisor started exactly as Tortoise.App
  # starts the global one, so a test can lose it without touching other suites.
  defp use_real_mqtt_client! do
    name = __MODULE__.Clients

    clients =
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

    clients
  end

  defp unused_ports(count) do
    listeners =
      for _ <- 1..count do
        {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        listener
      end

    ports = Enum.map(listeners, fn listener -> :inet.port(listener) |> elem(1) end)
    Enum.each(listeners, &:gen_tcp.close/1)
    ports
  end

  # A loopback MQTT broker that answers every CONNECT with `connack_status` and reports
  # each attempt to the test as `{:broker, :connect, attempt, connect_packet}`.
  defp start_broker!(connack_status) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()

    start_supervised!(%{
      id: :loopback_broker,
      start: {Task, :start_link, [fn -> accept(listener, connack_status, test, 1) end]},
      restart: :temporary
    })

    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  defp accept(listener, connack_status, test, attempt) do
    with {:ok, socket} <- :gen_tcp.accept(listener),
         {:ok, packet} <- :gen_tcp.recv(socket, 0, 1_000) do
      send(test, {:broker, :connect, attempt, Package.decode(packet)})
      connack = Package.encode(%Package.Connack{status: connack_status})
      :ok = :gen_tcp.send(socket, connack)
      :gen_tcp.close(socket)
      accept(listener, connack_status, test, attempt + 1)
    end
  end

  defp insert_light!(attrs) do
    bridge =
      insert_bridge!(%{
        name: "Hue #{System.unique_integer([:positive])}",
        type: :hue,
        host: "hue-#{System.unique_integer([:positive])}.invalid",
        credentials: %{}
      })

    %Light{source: :hue, source_id: "1", bridge_id: bridge.id}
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

  # Everything published to `topic` so far, oldest first. Leaves other topics queued.
  defp published(topic, acc \\ []) do
    receive do
      {:published, ^topic, payload, _opts} -> published(topic, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Every publish to `topic` so far with its options, oldest first.
  defp publishes(topic, acc \\ []) do
    receive do
      {:published, ^topic, payload, opts} -> publishes(topic, [{payload, opts} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp last_published(topic) do
    case published(topic) do
      [] -> flunk("nothing was published to #{topic}")
      payloads -> List.last(payloads)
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
      Tortoise.Supervisor.start_child(Hueworks.HomeAssistant.ExportBugHuntTest.Clients, opts)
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
