defmodule Hueworks.HomeAssistant.ExportTest do
  use Hueworks.DataCase, async: false

  import ExUnit.CaptureLog

  alias Hueworks.ActiveScenes
  alias Hueworks.AppSettings
  alias Hueworks.Areas
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.State
  alias Hueworks.ExportHarness
  alias Hueworks.Groups
  alias Hueworks.HomeAssistant.Export.Config
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.HomeAssistant.Export.ServerState
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Messages.{CommandTarget, AreaSceneOption}
  alias Hueworks.MetaScenes
  alias Hueworks.PresenceInputs
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{AppSetting, Group, GroupLight, Light, PresenceInput, Area, Scene}

  setup do
    original_tortoise = Application.get_env(:hueworks, :ha_export_tortoise_module)
    original_supervisor = Application.get_env(:hueworks, :ha_export_tortoise_supervisor_module)

    original_dynamic_supervisor =
      Application.get_env(:hueworks, :ha_export_dynamic_supervisor_module)

    original_supervisor_name = Application.get_env(:hueworks, :ha_export_tortoise_supervisor_name)
    original_sink = Application.get_env(:hueworks, :ha_export_publish_sink)

    Application.put_env(:hueworks, :ha_export_tortoise_module, __MODULE__.TortoiseStub)

    Application.put_env(
      :hueworks,
      :ha_export_tortoise_supervisor_module,
      __MODULE__.SupervisorStub
    )

    Application.put_env(
      :hueworks,
      :ha_export_dynamic_supervisor_module,
      __MODULE__.DynamicSupervisorStub
    )

    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, __MODULE__.SupervisorStub)
    Application.put_env(:hueworks, :ha_export_publish_sink, self())

    Repo.delete_all(AppSetting)
    start_supervised!({Export, []})
    Export.reload()
    _ = :sys.get_state(Export)

    on_exit(fn ->
      restore_app_env(:hueworks, :ha_export_tortoise_module, original_tortoise)
      restore_app_env(:hueworks, :ha_export_tortoise_supervisor_module, original_supervisor)

      restore_app_env(
        :hueworks,
        :ha_export_dynamic_supervisor_module,
        original_dynamic_supervisor
      )

      restore_app_env(
        :hueworks,
        :ha_export_tortoise_supervisor_name,
        original_supervisor_name
      )

      restore_app_env(:hueworks, :ha_export_publish_sink, original_sink)
    end)

    :ok
  end

  test "discovery payload uses stable IDs and scene-only entity names" do
    area =
      Repo.insert!(%Area{
        name: "Main Floor",
        ha_device_identifier: "persisted-main-floor-device",
        ha_scene_select_identifier: "persisted-main-floor-select"
      })

    scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id}) |> Repo.preload(:area)

    payload = Messages.discovery_payload(scene, Export.export_config())

    assert payload["name"] == "All Auto"
    assert payload["unique_id"] == "hueworks_scene_#{scene.id}"
    assert payload["command_topic"] == "hueworks/ha_export/scenes/#{scene.id}/set"
    assert payload["json_attributes_topic"] == "hueworks/ha_export/scenes/#{scene.id}/attributes"
    assert payload["device"]["identifiers"] == ["persisted-main-floor-device"]
    assert payload["device"]["name"] == "HueWorks Main Floor"
  end

  test "export_config returns a typed runtime config" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: false,
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_mqtt_port: 2883,
      ha_export_mqtt_username: "ha_user",
      ha_export_mqtt_password: "secret",
      ha_export_discovery_prefix: "custom_discovery"
    })

    assert %Config{
             enabled: true,
             scenes_enabled: true,
             area_selects_enabled: false,
             lights_enabled: true,
             host: "mqtt.local",
             port: 2883,
             username: "ha_user",
             password: "secret",
             discovery_prefix: "custom_discovery",
             configuration_url: nil
           } = Export.export_config()
  end

  test "export server keeps a typed internal state" do
    assert %ServerState{config: %Config{}, connection_pid: nil} = :sys.get_state(Export)
  end

  test "area select discovery payload uses stable IDs and disambiguated options" do
    area =
      Repo.insert!(%Area{
        name: "Main Floor",
        ha_device_identifier: "persisted-main-floor-device",
        ha_scene_select_identifier: "persisted-main-floor-select"
      })

    scene_a = Repo.insert!(%Scene{name: "All Auto", area_id: area.id}) |> Repo.preload(:area)
    scene_b = Repo.insert!(%Scene{name: "All Auto", area_id: area.id}) |> Repo.preload(:area)

    payload =
      Messages.area_select_discovery_payload(area, [scene_a, scene_b], Export.export_config())

    assert payload["name"] == "Scene"
    assert payload["unique_id"] == "persisted-main-floor-select"
    assert payload["device"]["identifiers"] == ["persisted-main-floor-device"]
    assert payload["command_topic"] == "hueworks/ha_export/areas/#{area.id}/scene/set"
    assert payload["state_topic"] == "hueworks/ha_export/areas/#{area.id}/scene/state"
    assert payload["device"]["name"] == "HueWorks Main Floor"

    assert payload["options"] == [
             "Manual",
             "All Auto (##{scene_a.id})",
             "All Auto (##{scene_b.id})"
           ]
  end

  test "command export target returns a typed runtime struct" do
    assert %CommandTarget{kind: :light, mode: :switch, id: 17} =
             Messages.command_export_target("hueworks/ha_export/lights/17/switch/set")

    assert %CommandTarget{kind: :group, mode: :light, id: 42} =
             Messages.command_export_target([
               "hueworks",
               "ha_export",
               "groups",
               "42",
               "light",
               "set"
             ])

    assert %CommandTarget{kind: :presence_input, mode: :switch, id: 9} =
             Messages.command_export_target("hueworks/ha_export/presence_inputs/9/switch/set")
  end

  test "area scene options return typed runtime structs" do
    area = Repo.insert!(%Area{name: "Main Floor"})
    scene_a = Repo.insert!(%Scene{name: "All Auto", area_id: area.id}) |> Repo.preload(:area)
    scene_b = Repo.insert!(%Scene{name: "All Auto", area_id: area.id}) |> Repo.preload(:area)

    assert [
             %AreaSceneOption{label: label_a, scene: %Scene{id: scene_id_a}},
             %AreaSceneOption{label: label_b, scene: %Scene{id: scene_id_b}}
           ] = Messages.area_scene_options([scene_a, scene_b])

    assert label_a == "All Auto (##{scene_a.id})"
    assert label_b == "All Auto (##{scene_b.id})"
    assert scene_id_a == scene_a.id
    assert scene_id_b == scene_b.id
  end

  test "switch discovery payload uses stable IDs and switch topics" do
    area = Repo.insert!(%Area{name: "Kitchen"})

    light =
      Repo.insert!(%Light{
        name: "Kitchen Task",
        display_name: "Kitchen Task",
        source: :hue,
        source_id: "17",
        bridge_id:
          insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}}).id,
        area_id: area.id,
        ha_export_mode: :switch
      })
      |> Repo.preload(:area)

    payload = Messages.switch_discovery_payload(:light, light, Export.export_config())

    assert payload["name"] == "Kitchen Task"
    assert payload["unique_id"] == "hueworks_light_#{light.id}_switch"
    assert payload["command_topic"] == "hueworks/ha_export/lights/#{light.id}/switch/set"
    assert payload["state_topic"] == "hueworks/ha_export/lights/#{light.id}/switch/state"
    assert payload["device"]["name"] == "HueWorks Kitchen"
  end

  test "json light discovery payload includes brightness and temp/color capabilities" do
    area = Repo.insert!(%Area{name: "Kitchen"})

    group =
      Repo.insert!(%Group{
        name: "Kitchen Pendants",
        display_name: "Kitchen Pendants",
        source: :ha,
        source_id: "light.kitchen_pendants",
        bridge_id:
          insert_bridge!(%{name: "HA", type: :ha, host: "ha.local", credentials: %{}}).id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true,
        supports_color: true,
        actual_min_kelvin: 2000,
        actual_max_kelvin: 6500
      })
      |> Repo.preload(:area)

    payload = Messages.light_discovery_payload(:group, group, Export.export_config())

    assert payload["schema"] == "json"
    assert payload["unique_id"] == "hueworks_group_#{group.id}_light"
    assert payload["supported_color_modes"] == ["xy", "color_temp"]
    assert payload["brightness_scale"] == 100
    assert payload["color_temp_kelvin"] == true
    assert payload["min_kelvin"] == 2000
    assert payload["max_kelvin"] == 6500
    assert payload["transition"] == false
  end

  test "exported light discovery advertises the extended-warm profile range" do
    area = Repo.insert!(%Area{name: "Kitchen"})
    profile = Hueworks.ExtendedWarmFixtures.insert_warm_profile!(1800, 2700)

    light =
      Repo.insert!(%Light{
        name: "Counter strip",
        display_name: "Counter strip",
        source: :z2m,
        source_id: "counter_strip",
        bridge_id:
          insert_bridge!(%{name: "Z2M", type: :z2m, host: "z2m.local", credentials: %{}}).id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2700,
        reported_max_kelvin: 6500,
        extended_warm_profile_id: profile.id
      })

    [exported] = Hueworks.HomeAssistant.Export.Entities.list_exportable_lights()
    assert exported.id == light.id

    payload = Messages.light_discovery_payload(:light, exported, Export.export_config())

    assert payload["min_kelvin"] == 1800
    assert payload["max_kelvin"] == 6500
  end

  test "presence input discovery payload exposes a writable area switch" do
    area = Repo.insert!(%Area{name: "Office"})

    input =
      Repo.insert!(%PresenceInput{
        area_id: area.id,
        name: "Desk Presence",
        occupied: true
      })
      |> Repo.preload(:area)

    payload = Messages.presence_input_discovery_payload(input, Export.export_config())

    assert payload["platform"] == "switch"
    assert payload["name"] == "Desk Presence"
    assert payload["unique_id"] == "hueworks_presence_input_#{input.id}_switch"
    assert payload["command_topic"] == "hueworks/ha_export/presence_inputs/#{input.id}/switch/set"
    assert payload["state_topic"] == "hueworks/ha_export/presence_inputs/#{input.id}/switch/state"

    assert payload["json_attributes_topic"] ==
             "hueworks/ha_export/presence_inputs/#{input.id}/attributes"

    assert payload["device"]["identifiers"] == [area.ha_device_identifier]
    assert payload["device"]["name"] == "HueWorks Office"
    assert payload["device"]["model"] == "Presence Inputs"
  end

  test "publishes retained discovery and attributes payloads when connected" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_mqtt_port: 1883,
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    {client_id, _topic, _payload} =
      assert_publish("hueworks/ha_export/status", fn payload -> payload == "online" end)

    assert client_id == Export.client_id()

    {_client_id, _topic, payload} =
      assert_publish("homeassistant/scene/hueworks_scene_#{scene.id}/config")

    decoded = Jason.decode!(payload)
    assert decoded["name"] == "All Auto"
    assert decoded["command_topic"] == "hueworks/ha_export/scenes/#{scene.id}/set"

    {_client_id, _attrs_topic, attrs_payload} =
      assert_publish("hueworks/ha_export/scenes/#{scene.id}/attributes")

    attrs = Jason.decode!(attrs_payload)
    assert attrs["hueworks_managed"] == true
    assert attrs["hueworks_scene_id"] == scene.id

    {_client_id, _topic, select_payload} =
      assert_publish("homeassistant/select/#{area.ha_scene_select_identifier}/config")

    select = Jason.decode!(select_payload)
    assert select["name"] == "Scene"
    assert select["options"] == ["Manual", "All Auto"]

    {_client_id, _topic, _attrs_payload} =
      assert_publish("hueworks/ha_export/areas/#{area.id}/scene/attributes")

    {_client_id, _topic, select_state} =
      assert_publish("hueworks/ha_export/areas/#{area.id}/scene/state")

    assert select_state == "Manual"
  end

  test "publishes presence inputs when connected" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_mqtt_port: 1883,
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Office"})

    input =
      Repo.insert!(%PresenceInput{
        area_id: area.id,
        name: "Desk Presence",
        occupied: false
      })

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    {_client_id, _topic, discovery_payload} =
      assert_publish("homeassistant/switch/hueworks_presence_input_#{input.id}/config")

    discovery = Jason.decode!(discovery_payload)
    assert discovery["name"] == "Desk Presence"

    assert discovery["command_topic"] ==
             "hueworks/ha_export/presence_inputs/#{input.id}/switch/set"

    {_client_id, _attrs_topic, attrs_payload} =
      assert_publish("hueworks/ha_export/presence_inputs/#{input.id}/attributes")

    attrs = Jason.decode!(attrs_payload)
    assert attrs["hueworks_managed"] == true
    assert attrs["hueworks_entity_kind"] == "presence_input"
    assert attrs["hueworks_presence_input_id"] == input.id
    assert attrs["hueworks_area_id"] == area.id

    {_client_id, _state_topic, state_payload} =
      assert_publish("hueworks/ha_export/presence_inputs/#{input.id}/switch/state")

    assert state_payload == "OFF"
  end

  test "command topic ON activates the matching HueWorks scene" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    scene = Repo.insert!(%Scene{name: "Cooking", area_id: area.id, metadata: %{}})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "scenes", Integer.to_string(scene.id), "set"],
      "ON"
    )

    _ = :sys.get_state(Export)

    assert %Hueworks.Schemas.ActiveScene{scene_id: scene_id} = ActiveScenes.get_for_area(area.id)
    assert scene_id == scene.id
  end

  test "JSON scene command applies a one-shot activation transition" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    scene = Repo.insert!(%Scene{name: "Cooking", area_id: area.id, metadata: %{}})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "scenes", Integer.to_string(scene.id), "set"],
      ~s({"transition_ms":30000})
    )

    _ = :sys.get_state(Export)

    assert %Hueworks.Schemas.ActiveScene{scene_id: scene_id} =
             active =
             ActiveScenes.get_for_area(area.id)

    assert scene_id == scene.id

    assert DateTime.diff(active.circadian_resume_at, active.last_applied_at, :millisecond) ==
             30_000
  end

  test "invalid JSON scene command does not change the active scene" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    current = Repo.insert!(%Scene{name: "Current", area_id: area.id, metadata: %{}})
    requested = Repo.insert!(%Scene{name: "Requested", area_id: area.id, metadata: %{}})
    {:ok, _} = ActiveScenes.set_active(current)

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "scenes", Integer.to_string(requested.id), "set"],
      ~s({"transition_ms":0})
    )

    _ = :sys.get_state(Export)

    assert ActiveScenes.get_for_area(area.id).scene_id == current.id
  end

  @meta_command "hueworks/ha_export/meta_scene/set"
  @meta_state "hueworks/ha_export/meta_scene/state"
  @meta_discovery "homeassistant/select/hueworks_meta_scene/config"

  test "the global selector follows meta scene CRUD and disappears with the last shortcut" do
    connect_export(%{ha_export_area_selects_enabled: true})
    {:ok, night} = MetaScenes.create("Night", %{})
    assert_meta_options(["Ready", "Night"])
    {:ok, _} = MetaScenes.create("Evening", %{})
    assert_meta_options(["Ready", "Evening", "Night"])

    {:ok, renamed} = MetaScenes.update(night, "Bedtime", %{})
    assert_meta_options(["Ready", "Bedtime", "Evening"])
    {:ok, _} = MetaScenes.delete(renamed)
    assert_meta_options(["Ready", "Evening"])
    [last] = MetaScenes.list()
    {:ok, _} = MetaScenes.delete(last)
    assert {_, _, ""} = assert_publish(@meta_discovery)
    assert {_, _, ""} = assert_publish(@meta_state)
  end

  test "selecting a shortcut switches Areas once, resets to Ready and can be repeated" do
    area = Repo.insert!(%Area{name: "Office"})
    scene = Repo.insert!(%Scene{name: "Dim", area_id: area.id})
    {:ok, _} = MetaScenes.create("Evening", %{area.id => scene.id})

    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.invalid"
    })

    Export.reload()
    ExportHarness.report_connected()
    assert @meta_command in Config.command_topic_filters()
    assert {_, _, ""} = assert_publish(@meta_command)
    assert_meta_options(["Ready", "Evening"])
    levels = String.split(@meta_command, "/")

    for payload <- ["Ready", "Nonexistent"] do
      ExportHarness.deliver_message(levels, payload)
      :sys.get_state(Export)
      assert ActiveScenes.get_for_area(area.id) == nil
    end

    for _ <- 1..2 do
      drain_published_messages()
      ExportHarness.deliver_message(levels, "Evening")
      assert {_, _, "Ready"} = assert_publish(@meta_state)
      assert ActiveScenes.get_for_area(area.id).scene_id == scene.id
      assert {_, _, "Dim"} = assert_publish("hueworks/ha_export/areas/#{area.id}/scene/state")
      ActiveScenes.clear_for_area(area.id)
    end

    ExportHarness.report_disconnected()
    ExportHarness.report_connected()
    assert_meta_options(["Ready", "Evening"])
    ExportHarness.deliver_message(levels, "Evening")
    %{subscription_ref: ref} = :sys.get_state(Export)
    assert ActiveScenes.get_for_area(area.id) == nil
    send(Export, {{Tortoise, Export.client_id()}, ref, :ok})
    ExportHarness.deliver_message(levels, "Evening")
    assert {_, _, "Ready"} = assert_publish(@meta_state)
    assert ActiveScenes.get_for_area(area.id).scene_id == scene.id
  end

  test "discovery prefix changes and disabling selectors clean up the global selector" do
    area = Repo.insert!(%Area{name: "Office"})
    scene = Repo.insert!(%Scene{name: "Dim", area_id: area.id})
    {:ok, _} = MetaScenes.create("Evening", %{area.id => scene.id})
    connect_export(%{ha_export_area_selects_enabled: true})

    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.invalid",
      ha_export_discovery_prefix: "new"
    })

    Export.reload()
    assert {_, _, ""} = assert_publish(@meta_discovery)
    ExportHarness.report_connected()
    assert {_, _, config} = assert_publish("new/select/hueworks_meta_scene/config")
    assert Jason.decode!(config)["options"] == ["Ready", "Evening"]

    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.invalid",
      ha_export_discovery_prefix: "new"
    })

    Export.reload()
    assert {_, _, ""} = assert_publish("new/select/hueworks_meta_scene/config")
    assert {_, _, ""} = assert_publish(@meta_state)
    ExportHarness.report_connected()
    ExportHarness.deliver_message(String.split(@meta_command, "/"), "Evening")
    refute @meta_state in published_topics()
    assert ActiveScenes.get_for_area(area.id) == nil
  end

  defp assert_meta_options(expected) do
    {_, _, json} =
      assert_publish(@meta_discovery, fn json ->
        json != "" and Jason.decode!(json)["options"] == expected
      end)

    assert %{
             "command_topic" => @meta_command,
             "state_topic" => @meta_state,
             "unique_id" => "hueworks_meta_scene",
             "default_entity_id" => "select.hueworks_meta_scene",
             "retain" => false
           } = Jason.decode!(json)

    assert {_, _, "Ready"} = assert_publish(@meta_state)
  end

  test "area select command activates the matching HueWorks scene" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    morning = Repo.insert!(%Scene{name: "Morning", area_id: area.id})
    evening = Repo.insert!(%Scene{name: "Evening", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "areas", Integer.to_string(area.id), "scene", "set"],
      "Evening"
    )

    _ = :sys.get_state(Export)

    assert %Hueworks.Schemas.ActiveScene{scene_id: scene_id} = ActiveScenes.get_for_area(area.id)
    assert scene_id == evening.id
    refute scene_id == morning.id
  end

  test "JSON area select command applies a one-shot activation transition" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    evening = Repo.insert!(%Scene{name: "Evening", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "areas", Integer.to_string(area.id), "scene", "set"],
      ~s({"option":"Evening","transition_ms":45000})
    )

    _ = :sys.get_state(Export)

    assert %Hueworks.Schemas.ActiveScene{scene_id: scene_id} =
             active =
             ActiveScenes.get_for_area(area.id)

    assert scene_id == evening.id

    assert DateTime.diff(active.circadian_resume_at, active.last_applied_at, :millisecond) ==
             45_000
  end

  test "plain area select labels that resemble JSON remain backward-compatible" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    scene = Repo.insert!(%Scene{name: "2026", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "areas", Integer.to_string(area.id), "scene", "set"],
      "2026"
    )

    _ = :sys.get_state(Export)

    assert ActiveScenes.get_for_area(area.id).scene_id == scene.id
  end

  test "unknown JSON area select options are logged without changing the active scene" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    current = Repo.insert!(%Scene{name: "Current", area_id: area.id})
    {:ok, _} = ActiveScenes.set_active(current)

    Export.reload()
    _ = :sys.get_state(Export)

    log =
      capture_log(fn ->
        Hueworks.ExportHarness.deliver_message(
          ["hueworks", "ha_export", "areas", Integer.to_string(area.id), "scene", "set"],
          ~s({"option":"Missing","transition_ms":30000})
        )

        _ = :sys.get_state(Export)
      end)

    assert log =~ "HA export area select command ignored"
    assert log =~ "unknown option"
    assert ActiveScenes.get_for_area(area.id).scene_id == current.id
  end

  test "area select command can clear the active scene with Manual" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    scene = Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    {:ok, _} = ActiveScenes.set_active(scene)

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "areas", Integer.to_string(area.id), "scene", "set"],
      "Manual"
    )

    _ = :sys.get_state(Export)

    assert ActiveScenes.get_for_area(area.id) == nil
  end

  test "active scene updates republish the area select state" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_mqtt_port: 1883,
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    drain_published_messages()

    _ = ActiveScenes.set_active(scene)

    {_client_id, _topic, state_payload} =
      assert_publish("hueworks/ha_export/areas/#{area.id}/scene/state")

    assert state_payload == "All Auto"
  end

  test "scene CRUD domain events refresh exported scene and area topics" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_mqtt_port: 1883,
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    assert {:ok, scene} = Scenes.create_scene(%{name: "Dinner", area_id: area.id})
    _ = :sys.get_state(Export)

    {_client_id, _topic, scene_payload} =
      assert_publish("homeassistant/scene/hueworks_scene_#{scene.id}/config")

    assert Jason.decode!(scene_payload)["name"] == "Dinner"

    {_client_id, _topic, select_payload} =
      assert_publish("homeassistant/select/#{area.ha_scene_select_identifier}/config")

    assert Jason.decode!(select_payload)["options"] == ["Manual", "Dinner"]

    drain_published_messages()

    assert {:ok, _deleted} = Scenes.delete_scene(scene)
    _ = :sys.get_state(Export)

    {_client_id, _topic, tombstone_payload} =
      assert_publish("homeassistant/scene/hueworks_scene_#{scene.id}/config")

    assert tombstone_payload == ""

    {_client_id, _topic, refreshed_select_payload} =
      assert_publish("homeassistant/select/#{area.ha_scene_select_identifier}/config")

    assert refreshed_select_payload == ""
  end

  test "deleting an area tombstones its persisted discovery topic" do
    put_export_settings(%{
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area =
      Repo.insert!(%Area{
        name: "Legacy Identity",
        ha_device_identifier: "hueworks_room_44",
        ha_scene_select_identifier: "hueworks_room_scene_select_44"
      })

    _scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    assert {:ok, _deleted} = Areas.delete_area(area)
    _ = :sys.get_state(Export)

    {_client_id, _topic, payload} =
      assert_publish("homeassistant/select/hueworks_room_scene_select_44/config")

    assert payload == ""
  end

  test "publishes exported lights and groups when connected" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :switch
      })

    group =
      Repo.insert!(%Group{
        name: "Pendants",
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true,
        actual_min_kelvin: 2200,
        actual_max_kelvin: 4500
      })

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    {_client_id, _topic, _payload} =
      assert_publish("homeassistant/switch/hueworks_light_#{light.id}/config")

    {_client_id, _topic, _payload} =
      assert_publish("homeassistant/light/hueworks_group_#{group.id}/config")
  end

  test "switch command turns an exported light off through manual control" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :switch
      })

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "lights", Integer.to_string(light.id), "switch", "set"],
      "OFF"
    )

    _ = :sys.get_state(Export)

    assert DesiredState.get(:light, light.id) == %{power: :off}
  end

  test "presence input switch command updates stored occupancy without applying controls" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Office"})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Desk Presence", occupied: false})

    Export.reload()
    _ = :sys.get_state(Export)
    drain_published_messages()

    Hueworks.ExportHarness.deliver_message(
      [
        "hueworks",
        "ha_export",
        "presence_inputs",
        Integer.to_string(input.id),
        "switch",
        "set"
      ],
      "ON"
    )

    _ = :sys.get_state(Export)

    assert Repo.get!(PresenceInput, input.id).occupied == true
    assert DesiredState.get(:light, input.id) == nil

    {_client_id, _state_topic, state_payload} =
      assert_publish("hueworks/ha_export/presence_inputs/#{input.id}/switch/state")

    assert state_payload == "ON"
  end

  test "json light command applies brightness and kelvin updates to an exported group" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "HA", type: :ha, host: "ha.local", credentials: %{}})

    light_a =
      Repo.insert!(%Light{
        name: "Pendant A",
        source: :ha,
        source_id: "light.pendant_a",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light_b =
      Repo.insert!(%Light{
        name: "Pendant B",
        source: :ha,
        source_id: "light.pendant_b",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "Pendants",
        source: :ha,
        source_id: "light.pendants",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    Export.reload()
    _ = :sys.get_state(Export)

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "groups", Integer.to_string(group.id), "light", "set"],
      ~s({"state":"ON","brightness":42,"color_temp":3100})
    )

    _ = :sys.get_state(Export)

    assert DesiredState.get(:light, light_a.id) == %{power: :on, brightness: 42, kelvin: 3100}
    assert DesiredState.get(:light, light_b.id) == %{power: :on, brightness: 42, kelvin: 3100}
  end

  test "control state updates republish exported light state" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true
      })

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    State.put(:light, light.id, %{"power" => "ON", "brightness" => 55, "temperature" => 3200})

    {_client_id, _topic, payload} =
      assert_publish("hueworks/ha_export/lights/#{light.id}/light/state")

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 55
    assert decoded["color_mode"] == "color_temp"
    assert decoded["color_temp"] == 3200
  end

  test "control state updates publish xy color state for exported color lights" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Color Task",
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_color: true,
        supports_temp: true
      })

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    State.put(:light, light.id, %{power: :on, brightness: 55, x: 0.2211, y: 0.3322})

    {_client_id, _topic, payload} =
      assert_publish("hueworks/ha_export/lights/#{light.id}/light/state")

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 55
    assert decoded["color_mode"] == "xy"
    assert decoded["color"] == %{"x" => 0.2211, "y" => 0.3322}
    refute Map.has_key?(decoded, "color_temp")
  end

  test "exported group light state uses the group's own reading rather than recalculating it" do
    area = Repo.insert!(%Area{name: "Office"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light_a =
      Repo.insert!(%Light{
        name: "Desk Lamp",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light_b =
      Repo.insert!(%Light{
        name: "Corner Lamp",
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "Office Lamps",
        source: :hue,
        source_id: "3",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    _ = State.put(:group, group.id, %{power: :on, brightness: 1, kelvin: 4000})
    _ = State.put(:light, light_a.id, %{power: :on, brightness: 100, kelvin: 4000})
    _ = State.put(:light, light_b.id, %{power: :on, brightness: 100, kelvin: 4000})

    payload =
      :group
      |> Messages.light_state_payload(Repo.preload(group, [:area, :lights]))

    assert payload["state"] == "ON"
    assert payload["brightness"] == 1
    assert payload["color_temp"] == 4000
  end

  test "member light control state updates republish exported group state" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Office"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Desk Lamp",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "Office Lamps",
        source: :hue,
        source_id: "3",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_temp: true
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
    _ = State.put(:group, group.id, %{power: :on, brightness: 100, kelvin: 4000})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    indexes = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Hueworks.Subscription.HueEventStream.Mapper.handle_resource(
      %{
        "type" => "light",
        "id_v1" => "/lights/1",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 100},
        "color_temperature" => %{"mirek" => 250, "mirek_valid" => true}
      },
      indexes
    )

    {_client_id, _topic, payload} =
      assert_publish("hueworks/ha_export/groups/#{group.id}/light/state")

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 100
    assert decoded["color_temp"] == 4000
  end

  test "a member report publishes one retained state per exposed entity and no discovery" do
    area = Repo.insert!(%Area{name: "Study"})
    bridge = insert_bridge!(%{type: :hue, name: "Hub", host: "invalid", credentials: %{}})

    lamp =
      Repo.insert!(%Light{
        name: "Lamp",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light
      })

    groups =
      for n <- 1..2 do
        g =
          Repo.insert!(%Group{
            name: "Pair #{n}",
            source: :hue,
            source_id: to_string(n),
            bridge_id: bridge.id,
            area_id: area.id,
            ha_export_mode: :light
          })

        Repo.insert!(%GroupLight{group_id: g.id, light_id: lamp.id})
        g
      end

    connect_export(%{ha_export_lights_enabled: true})
    stream = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Hueworks.Subscription.HueEventStream.Mapper.handle_resource(
      %{
        "type" => "light",
        "id_v1" => "/lights/1",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 30}
      },
      stream
    )

    expected = [
      Messages.light_state_topic(:light, lamp.id)
      | Enum.map(groups, &Messages.light_state_topic(:group, &1.id))
    ]

    assert Enum.sort(published_topics()) == Enum.sort(expected)
  end

  test "saving and removing a scene updates only its topics and its Area select once" do
    area = Repo.insert!(%Area{name: "Office"})
    scene = Repo.insert!(%Scene{name: "Morning", area_id: area.id})
    Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    connect_export(%{ha_export_scenes_enabled: true, ha_export_area_selects_enabled: true})

    expected =
      Enum.sort([
        "homeassistant/scene/hueworks_scene_#{scene.id}/config",
        "hueworks/ha_export/scenes/#{scene.id}/attributes",
        "homeassistant/select/#{area.ha_scene_select_identifier}/config",
        "hueworks/ha_export/areas/#{area.id}/scene/state",
        Messages.area_select_attributes_topic(area.id)
      ])

    {:ok, renamed} = Scenes.update_scene(scene, %{display_name: "Dawn"})
    assert Enum.sort(published_topics()) == expected
    {:ok, _} = Scenes.delete_scene(renamed)
    assert Enum.sort(published_topics()) == expected
  end

  test "select-only exports follow a rename and deletion without republishing scenes" do
    area = Repo.insert!(%Area{name: "Office"})
    scene = Repo.insert!(%Scene{name: "Morning", area_id: area.id})
    Repo.insert!(%Scene{name: "Evening", area_id: area.id})
    connect_export(%{ha_export_area_selects_enabled: true})

    expected =
      Enum.sort([
        "homeassistant/select/#{area.ha_scene_select_identifier}/config",
        "hueworks/ha_export/areas/#{area.id}/scene/state",
        Messages.area_select_attributes_topic(area.id)
      ])

    {:ok, renamed} = Scenes.update_scene(scene, %{display_name: "Dawn"})
    assert Enum.sort(published_topics()) == expected
    {:ok, _} = Scenes.delete_scene(renamed)
    assert Enum.sort(published_topics()) == expected
  end

  test "committed imports refresh discovery only for the changed bridge" do
    [first, other] =
      for name <- ["Downstairs", "Upstairs"] do
        bridge = insert_bridge!(%{type: :hue, name: name, host: name, credentials: %{}})

        Repo.insert!(%Group{
          name: name,
          source: :hue,
          source_id: "7",
          bridge_id: bridge.id,
          ha_export_mode: :light,
          supports_color: false
        })
      end

    connect_export(%{ha_export_lights_enabled: true})
    first |> Ecto.Changeset.change(supports_color: true) |> Repo.update!()
    Hueworks.DomainEvents.bridge_import_applied(first.bridge_id)
    :sys.get_state(Export)

    topic = Messages.light_discovery_topic(:group, first.id)
    other_topic = Messages.light_discovery_topic(:group, other.id)
    assert_received {:published, _, ^topic, payload, [qos: 0, retain: true]}
    assert "xy" in Jason.decode!(payload)["supported_color_modes"]
    refute_received {:published, _, ^topic, _, _}
    refute_received {:published, _, ^other_topic, _, _}
  end

  defp connect_export(settings) do
    put_export_settings(Map.put(settings, :ha_export_mqtt_host, "mqtt.invalid"))
    Export.reload()
    :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    :sys.get_state(Export)
    drain_published_messages()
  end

  defp published_topics do
    :sys.get_state(Export)
    {:messages, messages} = Process.info(self(), :messages)

    topics =
      for {:published, _, topic, _, opts} <- messages do
        assert opts[:retain]
        topic
      end

    drain_published_messages()
    topics
  end

  test "moving a group area republishes moved exported subgroups and lights" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    old_area = Repo.insert!(%Area{name: "Old Area"})
    new_area = Repo.insert!(%Area{name: "New Area"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light_a =
      Repo.insert!(%Light{
        name: "Desk Lamp",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: old_area.id,
        ha_export_mode: :switch
      })

    light_b =
      Repo.insert!(%Light{
        name: "Corner Lamp",
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        area_id: old_area.id,
        ha_export_mode: :switch
      })

    parent_group =
      Repo.insert!(%Group{
        name: "Office Lights",
        source: :hue,
        source_id: "parent",
        bridge_id: bridge.id,
        area_id: old_area.id,
        ha_export_mode: :switch
      })

    child_group =
      Repo.insert!(%Group{
        name: "Desk Lights",
        source: :hue,
        source_id: "child",
        bridge_id: bridge.id,
        area_id: old_area.id,
        ha_export_mode: :switch
      })

    Repo.insert!(%GroupLight{group_id: parent_group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: parent_group.id, light_id: light_b.id})
    Repo.insert!(%GroupLight{group_id: child_group.id, light_id: light_a.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    assert {:ok, _updated} = Groups.update_settings(parent_group, %{area_id: new_area.id})

    assert_entity_area(:group, parent_group.id, new_area)
    assert_entity_area(:group, child_group.id, new_area)
    assert_entity_area(:light, light_a.id, new_area)
    assert_entity_area(:light, light_b.id, new_area)
  end

  test "json light color command republishes optimistic xy state immediately" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Color Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light,
        supports_color: true,
        supports_temp: true
      })

    _ = State.put(:light, light.id, %{power: :on, brightness: 40, kelvin: 3200})

    Export.reload()
    _ = :sys.get_state(Export)
    drain_published_messages()

    Hueworks.ExportHarness.deliver_message(
      ["hueworks", "ha_export", "lights", Integer.to_string(light.id), "light", "set"],
      ~s({"state":"ON","brightness":55,"color":{"x":0.2211,"y":0.3322}})
    )

    _ = :sys.get_state(Export)

    {_client_id, _topic, payload} =
      assert_publish("hueworks/ha_export/lights/#{light.id}/light/state")

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 55
    assert decoded["color_mode"] == "xy"
    assert decoded["color"] == %{"x" => 0.2211, "y" => 0.3322}
    refute Map.has_key?(decoded, "color_temp")
  end

  test "disabling scene export unpublishes only scene entities" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    drain_published_messages()

    put_export_settings(%{
      ha_export_scenes_enabled: false,
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    Export.reload()
    _ = :sys.get_state(Export)

    {_client_id, _topic, discovery_payload} =
      assert_publish("homeassistant/scene/hueworks_scene_#{scene.id}/config")

    assert discovery_payload == ""

    {_client_id, _topic, attributes_payload} =
      assert_publish("hueworks/ha_export/scenes/#{scene.id}/attributes")

    assert attributes_payload == ""

    area_select_topic = "homeassistant/select/#{area.ha_scene_select_identifier}/config"

    refute_received {:published, _, ^area_select_topic, "", _}
  end

  test "disabling area select export unpublishes only area select entities" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Main Floor"})
    _scene = Repo.insert!(%Scene{name: "All Auto", area_id: area.id})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)

    drain_published_messages()

    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_area_selects_enabled: false,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    Export.reload()
    _ = :sys.get_state(Export)

    {_client_id, _topic, discovery_payload} =
      assert_publish("homeassistant/select/#{area.ha_scene_select_identifier}/config")

    assert discovery_payload == ""

    {_client_id, _topic, attributes_payload} =
      assert_publish("hueworks/ha_export/areas/#{area.id}/scene/attributes")

    assert attributes_payload == ""

    {_client_id, _topic, state_payload} =
      assert_publish("hueworks/ha_export/areas/#{area.id}/scene/state")

    assert state_payload == "Manual"
  end

  test "disabling light export unpublishes light and group entities" do
    put_export_settings(%{
      ha_export_lights_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Kitchen"})
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "hue.local", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :switch
      })

    group =
      Repo.insert!(%Group{
        name: "Pendants",
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :light
      })

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    put_export_settings(%{
      ha_export_lights_enabled: false,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    Export.reload()
    _ = :sys.get_state(Export)

    {_client_id, _topic, switch_discovery_payload} =
      assert_publish("homeassistant/switch/hueworks_light_#{light.id}/config")

    assert switch_discovery_payload == ""

    {_client_id, _topic, light_discovery_payload} =
      assert_publish("homeassistant/light/hueworks_group_#{group.id}/config")

    assert light_discovery_payload == ""
  end

  test "deleting a presence input tombstones its retained MQTT topics" do
    put_export_settings(%{
      ha_export_scenes_enabled: true,
      ha_export_mqtt_host: "mqtt.local",
      ha_export_discovery_prefix: "homeassistant"
    })

    area = Repo.insert!(%Area{name: "Office"})
    input = Repo.insert!(%PresenceInput{area_id: area.id, name: "Desk Presence", occupied: true})

    Export.reload()
    _ = :sys.get_state(Export)
    Hueworks.ExportHarness.report_connected()
    _ = :sys.get_state(Export)
    drain_published_messages()

    assert {:ok, _deleted} = PresenceInputs.delete_input(input)
    _ = :sys.get_state(Export)

    {_client_id, _topic, discovery_payload} =
      assert_publish("homeassistant/switch/hueworks_presence_input_#{input.id}/config")

    assert discovery_payload == ""

    {_client_id, _topic, attributes_payload} =
      assert_publish("hueworks/ha_export/presence_inputs/#{input.id}/attributes")

    assert attributes_payload == ""

    {_client_id, _topic, state_payload} =
      assert_publish("hueworks/ha_export/presence_inputs/#{input.id}/switch/state")

    assert state_payload == "None"
  end

  test "command_scene_id parses scene ids from export topics" do
    assert Messages.command_scene_id("hueworks/ha_export/scenes/42/set") == 42
    assert Messages.command_scene_id(["hueworks", "ha_export", "scenes", "42", "set"]) == 42
    assert Messages.command_scene_id("hueworks/ha_export/scenes/not-a-number/set") == nil
    assert Messages.command_scene_id("hueworks/ha_export/other/42/set") == nil
  end

  test "command_area_id parses area ids from area select topics" do
    assert Messages.command_area_id("hueworks/ha_export/areas/42/scene/set") == 42

    assert Messages.command_area_id([
             "hueworks",
             "ha_export",
             "areas",
             "42",
             "scene",
             "set"
           ]) == 42

    assert Messages.command_area_id("hueworks/ha_export/areas/not-a-number/scene/set") == nil
    assert Messages.command_area_id("hueworks/ha_export/scenes/42/set") == nil
  end

  defp put_export_settings(attrs) do
    {:ok, _settings} =
      AppSettings.upsert_global(
        Map.merge(
          %{
            latitude: 40.7128,
            longitude: -74.006,
            timezone: "America/New_York",
            ha_export_scenes_enabled: false,
            ha_export_area_selects_enabled: false,
            ha_export_lights_enabled: false,
            ha_export_discovery_prefix: "homeassistant"
          },
          attrs
        )
      )
  end

  defp assert_publish(topic, payload_matcher \\ fn _payload -> true end) do
    receive do
      {:published, client_id, ^topic, payload, [qos: 0, retain: true]}
      when is_function(payload_matcher, 1) ->
        if payload_matcher.(payload) do
          {client_id, topic, payload}
        else
          assert_publish(topic, payload_matcher)
        end

      {:published, _client_id, _other_topic, _payload, _opts} ->
        assert_publish(topic, payload_matcher)
    after
      1_000 ->
        flunk("expected retained publish for #{topic}")
    end
  end

  defp drain_published_messages do
    receive do
      {:published, _client_id, _topic, _payload, _opts} ->
        drain_published_messages()
    after
      0 ->
        :ok
    end
  end

  defp assert_entity_area(kind, id, %Area{} = area) when kind in [:light, :group] do
    topic = "hueworks/ha_export/#{kind}s/#{id}/attributes"

    {_client_id, _topic, payload} =
      assert_publish(topic, fn payload ->
        attributes = Jason.decode!(payload)
        attributes["hueworks_area_id"] == area.id and attributes["area_name"] == area.name
      end)

    attributes = Jason.decode!(payload)
    assert attributes["hueworks_area_id"] == area.id
    assert attributes["area_name"] == area.name
  end

  defmodule TortoiseStub do
    def publish(client_id, topic, payload, opts) do
      send(
        Application.fetch_env!(:hueworks, :ha_export_publish_sink),
        {:published, client_id, topic, payload, opts}
      )

      :ok
    end
  end

  defmodule SupervisorStub do
    def start_child(_opts) do
      {:ok,
       spawn(fn ->
         receive do
         after
           :infinity -> :ok
         end
       end)}
    end
  end

  defmodule DynamicSupervisorStub do
    def terminate_child(_name, pid) when is_pid(pid) do
      Process.exit(pid, :kill)
      :ok
    end
  end
end
