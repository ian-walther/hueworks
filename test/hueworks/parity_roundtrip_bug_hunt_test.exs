defmodule Hueworks.ParityRoundtripBugHuntTest do
  @moduledoc """
  Pre-release bug hunt, cross-cutting sweeps X-NUM (encode, echo, compare) and X-PARITY
  (one intent through every entry point). See `planning/bug-hunt/00-plan.md`.

  Every test is tagged `:bug_hunt` and excluded from the default run:

      mix test test/hueworks/parity_roundtrip_bug_hunt_test.exs --only bug_hunt

  Nothing here leaves the test process: the Home Assistant export publishes into the test
  mailbox through the same seams the existing export suites use, HomeKit writes go through
  `ValueStore.put_value/2` and `Writer.flush/0`, and the executor is disabled, so the tests
  compare committed desired state only.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.AppSettings
  alias Hueworks.Control.{DesiredState, LightStateSemantics, Operation, Planner, State}
  alias Hueworks.Control.{StateParser, TransitionPolicy, Z2MPayload}
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.HomeKit.{ValueStore, Writer}
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{AppSetting, Area, Light}
  alias HueworksWeb.LightsLive.Actions, as: LightsLiveActions

  @env_keys [
    :ha_export_tortoise_module,
    :ha_export_tortoise_supervisor_module,
    :ha_export_dynamic_supervisor_module,
    :ha_export_tortoise_supervisor_name,
    :ha_export_publish_sink,
    :control_executor_enabled
  ]

  setup do
    :ok = Writer.discard_pending()
    original_env = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})

    Application.put_env(:hueworks, :control_executor_enabled, false)
    Application.put_env(:hueworks, :ha_export_tortoise_module, __MODULE__.TortoiseStub)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_module, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, __MODULE__.IdleClients)
    Application.put_env(:hueworks, :ha_export_publish_sink, self())

    on_exit(fn ->
      Enum.each(original_env, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
      Writer.discard_pending()
    end)

    Repo.delete_all(AppSetting)

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.0.2.10",
        credentials: %{"api_key" => "test"}
      })

    area = Repo.insert!(%Area{name: "Den"})
    {:ok, bridge: bridge, area: area}
  end

  # -- X-NUM: Zigbee2MQTT encode, echo, decode, compare -------------------------------------

  describe "BH-PAR-1: a Zigbee2MQTT light in color_temp mode is observed at its color temperature" do
    # The loop the runtime runs for one light: `Z2MPayload` encodes the desired state, the
    # bulb echoes the native values it was sent, `StateParser.z2m_state/2` decodes the echo
    # (`lib/hueworks_app/subscription/z2m_event_stream/connection.ex:173`), and the planner
    # asks whether desired and observed still differ
    # (`lib/hueworks/control/planner.ex:204-213`).
    #
    # The light is the calibration the existing parser tests use
    # (`test/hueworks/control_state_parser_test.exs:185-262`): reported 2000-6329 K, actual
    # 2700-6500 K, extended range on.
    #
    # Zigbee2MQTT keeps `color` in step with `color_temp` for a bulb that supports both
    # (device option `color_sync`, on by default), so a `color_temp` echo also carries the
    # xy of that white.
    #
    # Both echo shapes below were checked on 2026-11-29 against real RGB+CCT LED
    # controllers under Zigbee2MQTT 2.8.0, read through Home Assistant:
    #
    #   * after a `color_temp` command the bulb reports `color_mode: "color_temp"` with the
    #     mired value it was sent, and HueWorks decoded targets of about 3442, 3375, and
    #     3304 K as 2681, 2654, and 2618 K. This model gives 2619 K for 3300 K.
    #   * after HueWorks' own xy command for a target below 2700 K the bulb reports
    #     `color_mode: "xy"` with the xy it was sent.
    #
    # So the reported mode separates the two cases, and the decoder does not need to guess.
    @z2m_light %{
      id: 1,
      bridge_id: 1,
      source: :z2m,
      source_id: "lamp",
      supports_color: true,
      supports_temp: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329,
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      extended_warm_profile: Hueworks.Kelvin.ExtendedWarm.defaults()
    }

    test "a color temperature above the extended boundary converges on its own echo" do
      # Control 1: without the synced `color`, every value from the boundary up converges.
      assert never_converging(@z2m_light, 2700..6500, sync_color: false) == []

      # Control 2: a white well above the boundary converges with the synced `color` too.
      assert converges?(@z2m_light, 4000, sync_color: true)

      # Control 3: below the boundary HueWorks sends its own xy, the bulb reports
      # `color_mode: "xy"` with that xy, and every value converges.
      assert never_converging(@z2m_light, 2000..2699, sync_color: true) == []

      # 3300 K is sent as a plain `color_temp`; the echo says `color_mode: "color_temp"`.
      payload = Z2MPayload.action_payload({:set_state, %{power: :on, kelvin: 3300}}, @z2m_light)
      assert %{"color_temp" => mired} = payload
      refute Map.has_key?(payload, "color")

      observed = StateParser.z2m_state(echo(payload, sync_color: true), @z2m_light)
      assert %{"color_mode" => "color_temp"} = echo(payload, sync_color: true)

      # The decoder reads the synced xy as an extended-band color instead.
      assert_in_delta observed.kelvin,
                      3300,
                      30,
                      "sent #{mired} mired in color_temp mode, observed #{inspect(observed)}"

      assert converges?(@z2m_light, 3300, sync_color: true)

      never = never_converging(@z2m_light, 2700..6500, sync_color: true)
      assert {List.first(never), List.last(never), length(never)} == {nil, nil, 0}
    end
  end

  # -- X-PARITY: one intent, several entry points -------------------------------------------

  describe "BH-PAR-2: a HomeKit level sent together with On changes only that level on a light that is on" do
    # The Home Assistant export gets the same intent as `{"state":"ON","brightness":60}`
    # and changes brightness only; so do the Lights page and the API for a bare brightness.
    test "On with Brightness leaves the color temperature of a lit light alone", ctx do
      start_export!()
      seeded = %{power: :on, brightness: 40, kelvin: 2200}

      # Control: the same intent through the Home Assistant export.
      ha_light = insert_light!(ctx, "HA Lamp")
      seed(ha_light, seeded)
      ha_command(ha_light, ~s({"state":"ON","brightness":60}))
      assert DesiredState.get(:light, ha_light.id) == %{power: :on, brightness: 60, kelvin: 2200}

      hk_light = insert_light!(ctx, "HomeKit Lamp")
      seed(hk_light, seeded)
      assert [:ok, :ok] = homekit_write(hk_light, on: true, brightness: 60)

      assert DesiredState.get(:light, hk_light.id) == %{power: :on, brightness: 60, kelvin: 2200}
    end

    test "On with Brightness leaves the color of a lit light alone", ctx do
      start_export!()
      seeded = %{power: :on, brightness: 40, x: 0.6, y: 0.3}

      ha_light = insert_light!(ctx, "HA Lamp")
      seed(ha_light, seeded)
      ha_command(ha_light, ~s({"state":"ON","brightness":60}))

      assert DesiredState.get(:light, ha_light.id) == %{
               power: :on,
               brightness: 60,
               x: 0.6,
               y: 0.3
             }

      hk_light = insert_light!(ctx, "HomeKit Lamp")
      seed(hk_light, seeded)
      assert [:ok, :ok] = homekit_write(hk_light, on: true, brightness: 60)

      assert DesiredState.get(:light, hk_light.id) == %{
               power: :on,
               brightness: 60,
               x: 0.6,
               y: 0.3
             }
    end

    test "On with ColorTemperature leaves the brightness of a lit light alone", ctx do
      start_export!()
      seeded = %{power: :on, brightness: 40, kelvin: 2200}

      ha_light = insert_light!(ctx, "HA Lamp")
      seed(ha_light, seeded)
      ha_command(ha_light, ~s({"state":"ON","color_temp":4000}))
      assert DesiredState.get(:light, ha_light.id) == %{power: :on, brightness: 40, kelvin: 4000}

      hk_light = insert_light!(ctx, "HomeKit Lamp")
      seed(hk_light, seeded)
      # 250 mired is 4000 K.
      assert [:ok, :ok] = homekit_write(hk_light, on: true, color_temperature: 250)

      assert DesiredState.get(:light, hk_light.id) == %{power: :on, brightness: 40, kelvin: 4000}
    end
  end

  describe "BH-PAR-3: an ON command that also carries a level switches the light on while a scene is active" do
    # `planned_architecture.md`: "While a scene is active, manual `power` changes are
    # allowed, but manual brightness and temperature changes are blocked."
    @tag capture_log: true
    test "Home Assistant's ON-with-brightness turns a sticky-off light back on", ctx do
      start_export!()

      # Control 1: a bare ON from Home Assistant restores the scene state.
      bare = insert_light!(ctx, "Bare Lamp")
      sticky_off_in_active_scene!(ctx.area, [bare])
      ha_command(bare, ~s({"state":"ON"}))
      assert DesiredState.get(:light, bare.id) == %{power: :on, brightness: 50}

      # Control 2: HomeKit's On with Brightness is split. The power-on is applied and the
      # level is dropped. How the Brightness write itself is answered is BH-HK-6's subject.
      area2 = Repo.insert!(%Area{name: "Study"})
      hk_light = insert_light!(%{ctx | area: area2}, "HomeKit Lamp")
      sticky_off_in_active_scene!(area2, [hk_light])
      assert [:ok, _brightness_status] = homekit_write(hk_light, on: true, brightness: 60)
      assert DesiredState.get(:light, hk_light.id) == %{power: :on, brightness: 50}

      # Control 3: a light the scene holds Force Off stays off whatever asks for it, a
      # bare ON, HomeKit's On with Brightness, or ON with a brightness (Ian, 2026-11-29).
      area4 = Repo.insert!(%Area{name: "Porch"})

      forced =
        for name <- ["Forced Bare", "Forced HomeKit", "Forced HA"] do
          insert_light!(%{ctx | area: area4}, name)
        end

      force_off_in_active_scene!(area4, forced)
      [forced_bare, forced_hk, forced_ha] = forced
      ha_command(forced_bare, ~s({"state":"ON"}))
      homekit_write(forced_hk, on: true, brightness: 60)
      ha_command(forced_ha, ~s({"state":"ON","brightness":60}))

      assert Map.new(forced, &{&1.name, DesiredState.get(:light, &1.id)}) ==
               Map.new(forced, &{&1.name, %{power: :off}})

      # The same intent from Home Assistant: `light.turn_on` with a brightness.
      area3 = Repo.insert!(%Area{name: "Hall"})
      ha_light = insert_light!(%{ctx | area: area3}, "HA Lamp")
      sticky_off_in_active_scene!(area3, [ha_light])
      ha_command(ha_light, ~s({"state":"ON","brightness":60}))

      assert DesiredState.get(:light, ha_light.id) == %{power: :on, brightness: 50}
    end
  end

  describe "BH-SCN-5: a color sent to a light that is off switches it on from every entry point" do
    # `lib/hueworks/api/control.ex:205-215` and `lights_live/actions.ex:107-111` send
    # `power: :on` with the coordinates, and the Home Assistant export adds it at
    # `home_assistant/export/commands.ex:32-34`.
    test "a HomeKit hue and saturation write turns an off light on in that color", ctx do
      off = fn light ->
        DesiredState.put(:light, light.id, %{power: :off})
        State.put(:light, light.id, %{power: :off, brightness: 40, kelvin: 2200})
      end

      # Control: the Lights page. Red is hue 0, saturation 100.
      ui_light = insert_light!(ctx, "UI Lamp")
      off.(ui_light)

      assert {:ok, _result} =
               LightsLiveActions.dispatch("light", ui_light.id, {:color, "0", "100"})

      assert %{power: :on, x: x, y: y} = DesiredState.get(:light, ui_light.id)

      hk_light = insert_light!(ctx, "HomeKit Lamp")
      off.(hk_light)

      # HomeKit is told both writes succeeded.
      assert [:ok, :ok] = homekit_write(hk_light, hue: 0, saturation: 100)

      assert %{power: :on, x: ^x, y: ^y} = DesiredState.get(:light, hk_light.id)
    end
  end

  describe "BH-SCN-6: a bare on leaves a light that is already on alone" do
    # No scene is active. "On" with no level is what Home Assistant publishes for
    # `light.turn_on`, what a Home scene's "on" writes, and what a second press of a
    # Pico's on button sends. The API and the Pico call the same shared function.
    test "a lit light keeps its brightness and temperature from every entry point", ctx do
      start_export!()
      lit = %{power: :on, brightness: 40, kelvin: 2200}

      entry_points = [
        shared: fn light -> ManualControl.apply_power_action(ctx.area.id, [light.id], :on) end,
        lights_page: fn light -> LightsLiveActions.dispatch("light", light.id, :on) end,
        home_assistant: fn light -> ha_command(light, ~s({"state":"ON"})) end,
        homekit: fn light -> homekit_write(light, on: true) end
      ]

      after_on =
        for {name, send_on} <- entry_points, into: %{} do
          light = insert_light!(ctx, "Lamp #{name}")
          seed(light, lit)
          send_on.(light)
          {name, DesiredState.get(:light, light.id)}
        end

      assert after_on == Map.new(entry_points, fn {name, _send_on} -> {name, lit} end)
    end

    test "a lit light keeps its color", ctx do
      colored = %{power: :on, brightness: 50, x: 0.6, y: 0.3}
      light = insert_light!(ctx, "Color Lamp")
      seed(light, colored)

      assert {:ok, _attrs} = ManualControl.apply_power_action(ctx.area.id, [light.id], :on)

      assert DesiredState.get(:light, light.id) == colored
    end

    test "on for a group brings its off members to the baseline and leaves lit members alone",
         ctx do
      lit = %{power: :on, brightness: 40, kelvin: 2200}
      lit_light = insert_light!(ctx, "Lit Lamp")
      seed(lit_light, lit)
      off_light = insert_light!(ctx, "Off Lamp")
      seed(off_light, %{power: :off})

      assert {:ok, _attrs} =
               ManualControl.apply_power_action(ctx.area.id, [lit_light.id, off_light.id], :on)

      # Control: the member that was off comes on at the baseline, as today.
      assert DesiredState.get(:light, off_light.id) ==
               Hueworks.Control.ManualBaseline.power_on_state()

      assert DesiredState.get(:light, lit_light.id) == lit
    end
  end

  describe "BH-SCN-7: a light switched on by a command takes what was not sent from the baseline" do
    # No scene is active and the light is off. The manual baseline is 100% at 3000 K.
    test "on with a brightness comes on at the baseline temperature from every entry point",
         ctx do
      start_export!()
      update = %{power: :on, brightness: 60}

      entry_points = [
        shared: fn light -> ManualControl.apply_updates(ctx.area.id, [light.id], update) end,
        home_assistant: fn light -> ha_command(light, ~s({"state":"ON","brightness":60})) end,
        # Control: HomeKit already fills in the baseline.
        homekit: fn light -> homekit_write(light, on: true, brightness: 60) end
      ]

      after_on =
        for {name, send_on} <- entry_points, into: %{} do
          light = insert_light!(ctx, "Lamp #{name}")
          switch_off(light)
          send_on.(light)
          {name, DesiredState.get(:light, light.id)}
        end

      expected = Map.merge(Hueworks.Control.ManualBaseline.on_state(), update)
      assert after_on == Map.new(entry_points, fn {name, _send_on} -> {name, expected} end)
    end

    test "on with a temperature comes on at the baseline brightness", ctx do
      update = %{power: :on, kelvin: 2700}

      # Control: a light that is already on takes the temperature and keeps its brightness.
      lit_light = insert_light!(ctx, "Lit Lamp")
      seed(lit_light, %{power: :on, brightness: 40, kelvin: 2200})
      assert {:ok, _diff} = ManualControl.apply_updates(ctx.area.id, [lit_light.id], update)
      assert DesiredState.get(:light, lit_light.id) == %{power: :on, brightness: 40, kelvin: 2700}

      off_light = insert_light!(ctx, "Off Lamp")
      switch_off(off_light)
      assert {:ok, _diff} = ManualControl.apply_updates(ctx.area.id, [off_light.id], update)

      %{brightness: baseline_brightness} = Hueworks.Control.ManualBaseline.on_state()

      assert DesiredState.get(:light, off_light.id) ==
               %{power: :on, brightness: baseline_brightness, kelvin: 2700}
    end

    test "on with a color comes on at the baseline brightness and without its temperature",
         ctx do
      light = insert_light!(ctx, "Color Lamp")
      switch_off(light)

      assert {:ok, _diff} =
               ManualControl.apply_updates(ctx.area.id, [light.id], %{power: :on, x: 0.6, y: 0.3})

      %{brightness: baseline_brightness} = Hueworks.Control.ManualBaseline.on_state()

      assert DesiredState.get(:light, light.id) ==
               %{power: :on, brightness: baseline_brightness, x: 0.6, y: 0.3}
    end
  end

  # -- X-NUM helpers --------------------------------------------------------------------------

  defp never_converging(light, kelvins, opts) do
    Enum.reject(kelvins, &converges?(light, &1, opts))
  end

  defp converges?(light, kelvin, opts) do
    desired = %{power: :on, brightness: 50, kelvin: kelvin}
    sent = LightStateSemantics.effective_desired_for_light(desired, light)

    observed =
      StateParser.z2m_state(
        echo(Z2MPayload.action_payload({:set_state, sent}, light), opts),
        light
      )

    snapshot = %{
      area_id: 1,
      area_lights: [light],
      desired_by_light: %{light.id => desired},
      desired_revisions_by_light: %{light.id => 1},
      physical_by_light: %{light.id => observed},
      group_memberships: []
    }

    operation = Operation.new(transition_policy: TransitionPolicy.new(0, :none))
    Planner.plan_snapshot(snapshot, %{{:light, light.id} => desired}, operation: operation) == []
  end

  # What the bulb reports after applying `payload`: the native values it was sent.
  defp echo(payload, opts) do
    base = Map.take(payload, ["state", "brightness"])

    case payload do
      %{"color" => color} ->
        Map.merge(base, %{"color" => color, "color_mode" => "xy"})

      %{"color_temp" => mired} ->
        report = Map.merge(base, %{"color_temp" => mired, "color_mode" => "color_temp"})

        if Keyword.fetch!(opts, :sync_color) do
          {x, y} = planckian_xy(1_000_000 / mired)
          Map.put(report, "color", %{"x" => x, "y" => y})
        else
          report
        end
    end
  end

  # Kim's approximation of the Planckian locus, rounded to four places: the conversion
  # Zigbee2MQTT applies when it derives `color` from `color_temp`.
  defp planckian_xy(kelvin) do
    t = kelvin * 1.0

    x =
      if t <= 4000 do
        -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
      else
        -3.0258469e9 / (t * t * t) + 2.1070379e6 / (t * t) + 0.2226347e3 / t + 0.240390
      end

    y =
      cond do
        t <= 2222 -> -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
        t <= 4000 -> -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
        true -> 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
      end

    {Float.round(x, 4), Float.round(y, 4)}
  end

  # -- X-PARITY helpers -----------------------------------------------------------------------

  defp insert_light!(ctx, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: "light-#{System.unique_integer([:positive])}",
      bridge_id: ctx.bridge.id,
      area_id: ctx.area.id,
      supports_temp: true,
      supports_color: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      ha_export_mode: :light,
      homekit_export_mode: :light,
      enabled: true
    })
  end

  defp seed(light, state) do
    DesiredState.put(:light, light.id, state)
    State.put(:light, light.id, state)
  end

  # Switched off through HueWorks, with the levels the bulb last had still observed.
  defp switch_off(light) do
    DesiredState.put(:light, light.id, %{power: :off})
    State.put(:light, light.id, %{power: :off, brightness: 40, kelvin: 2200})
  end

  # A manual scene at 50% covering `lights`, active, with each light then switched off by
  # hand, which the scene keeps off until something switches it back on.
  defp sticky_off_in_active_scene!(area, lights) do
    {:ok, state} =
      Scenes.create_light_state("State #{System.unique_integer([:positive])}", :manual, %{
        "brightness" => 50
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Scene #{area.name}", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{name: "All", light_ids: Enum.map(lights, & &1.id), light_state_id: state.id}
      ])

    {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
    light_ids = Enum.map(lights, & &1.id)
    assert {:ok, _attrs} = ManualControl.apply_power_action(area.id, light_ids, :off)

    for light <- lights do
      State.put(:light, light.id, %{power: :off, brightness: 50})
      assert DesiredState.get(:light, light.id) == %{power: :off}
    end

    assert %{scene_id: scene_id} = ActiveScenes.get_for_area(area.id)
    assert scene_id == scene.id
    scene
  end

  # A manual scene at 50%, active, that holds every one of `lights` Force Off.
  defp force_off_in_active_scene!(area, lights) do
    {:ok, state} =
      Scenes.create_light_state("State #{System.unique_integer([:positive])}", :manual, %{
        "brightness" => 50
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Scene #{area.name}", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "All",
          light_ids: Enum.map(lights, & &1.id),
          light_state_id: state.id,
          light_defaults: Map.new(lights, &{&1.id, :force_off})
        }
      ])

    {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)

    for light <- lights do
      State.put(:light, light.id, %{power: :off, brightness: 50})
      assert DesiredState.get(:light, light.id) == %{power: :off}
    end

    scene
  end

  defp start_export! do
    {:ok, _settings} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_mqtt_host: "mqtt.invalid",
        ha_export_discovery_prefix: "homeassistant",
        ha_export_lights_enabled: true
      })

    start_supervised!({Export, []})
    # What the MQTT handler sends the exporter when the broker accepts a connection.
    Hueworks.ExportHarness.report_connected()
    :sys.get_state(Export)
    :ok
  end

  # A message on the light's JSON command topic, as Home Assistant publishes it.
  defp ha_command(light, payload) do
    levels = ["hueworks", "ha_export", "lights", to_string(light.id), "light", "set"]
    Hueworks.ExportHarness.deliver_message(levels, payload)
    :sys.get_state(Export)
    :ok
  end

  # Characteristic writes arriving in one HAP request, then the writer's coalesced apply.
  defp homekit_write(light, writes) do
    results =
      for {characteristic, value} <- writes do
        ValueStore.put_value(value, kind: :light, id: light.id, characteristic: characteristic)
      end

    :ok = Writer.flush()
    results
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
