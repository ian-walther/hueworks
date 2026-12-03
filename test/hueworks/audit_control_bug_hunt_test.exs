defmodule Hueworks.AuditControlBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the control-core fixes. Excluded from the default run; use
  `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.AppSettings
  alias Hueworks.Bridges
  alias Hueworks.Control.Apply, as: ControlApply

  alias Hueworks.Control.{
    CasetaPayload,
    DesiredState,
    Executor,
    Operation,
    Planner,
    State,
    TransitionPolicy
  }

  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Import.{GroupCompleteness, Materialize, Normalize, Plan, ReimportApply}
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{AppSetting, Area, Bridge, Group, GroupLight, Light}

  # A separate repo over a private file, so the migration test touches no shared database.
  defmodule UpgradeRepo do
    use Ecto.Repo, otp_app: :hueworks, adapter: Ecto.Adapters.SQLite3
  end

  # Kelvin profiles for the BH-BRG-10 planner cases.
  @calibrated_profile %{
    reported_min_kelvin: 2000,
    reported_max_kelvin: 6329,
    actual_min_kelvin: 2700,
    actual_max_kelvin: 6500,
    extended_min_kelvin: nil,
    extended_kelvin_range: true
  }

  @plain_profile %{
    reported_min_kelvin: nil,
    reported_max_kelvin: nil,
    actual_min_kelvin: nil,
    actual_max_kelvin: nil,
    extended_min_kelvin: nil,
    extended_kelvin_range: false
  }

  @temp %{supports_temp: true, supports_color: true}
  @no_temp %{supports_temp: false, supports_color: false}

  describe "BH-EXE-4: a stale queued action never changes a newer command's transition or trace" do
    setup do
      {:ok, actions} = start_supervised({Agent, fn -> [] end}, id: {:audit_actions, self()})

      dispatch_fun = fn action ->
        Agent.update(actions, &(&1 ++ [action]))
        :ok
      end

      server = {:global, {:audit_control_executor, self()}}

      # One command per second, so after the first send the rest wait for a forced tick.
      # The long settlement floor keeps convergence retries out of the dispatched list.
      {:ok, _pid} =
        start_supervised(
          {Executor,
           name: server,
           dispatch_fun: dispatch_fun,
           bridge_rate_fun: fn _ -> 1 end,
           settlement_floor_ms: 60_000}
        )

      original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
      original_server = Application.get_env(:hueworks, :control_executor_server)
      Application.put_env(:hueworks, :control_executor_enabled, true)
      Application.put_env(:hueworks, :control_executor_server, server)

      on_exit(fn ->
        restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
        restore_app_env(:hueworks, :control_executor_server, original_server)
      end)

      bridge =
        insert_bridge!(%{
          name: "Hue Bridge",
          type: :hue,
          host: "192.0.2.40",
          credentials: %{"api_key" => "test"}
        })

      {:ok, actions: actions, server: server, bridge: bridge}
    end

    # Today the older command's queued light actions fail the revision check at dispatch.
    # Stale recovery replans them from the current desired state (the newer Off) but with
    # the older action's operation and trace, and `replace_queued_targets/2` puts that
    # replan in place of the newer command's own group action. The Off goes out with the
    # scene's ten-minute fade and the scene's trace id.
    test "an Off sent while a long-fade scene is still queued goes out with the Off's own fade",
         ctx do
      area = Repo.insert!(%Area{name: "Studio"})
      l1 = insert_hue_light!(ctx.bridge, area, "Lamp A")
      l2 = insert_hue_light!(ctx.bridge, area, "Lamp B")
      l3 = insert_hue_light!(ctx.bridge, area, "Lamp C")
      group = insert_hue_group!(ctx.bridge, area, "Studio Room", [l1, l2, l3])

      for light <- [l1, l2, l3], do: State.put(:light, light.id, %{power: :on, brightness: 100})

      # Command 1: three lights to three levels with a ten-minute fade, as a scene
      # activation with a custom transition plans it. Three light actions.
      txn =
        DesiredState.begin(:audit)
        |> DesiredState.apply(:light, l1.id, %{power: :on, brightness: 30})
        |> DesiredState.apply(:light, l2.id, %{power: :on, brightness: 40})
        |> DesiredState.apply(:light, l3.id, %{power: :on, brightness: 50})

      {:ok, %{plan: plan1}} =
        ControlApply.commit_and_enqueue(txn, area.id,
          origin: :scene_activation,
          transition_policy: TransitionPolicy.new(600_000, :none),
          trace: %{trace_id: "old-command", source: "audit.old", area_id: area.id}
        )

      assert Enum.map(plan1, & &1.type) == [:light, :light, :light]

      # The enqueue's own tick sends the first; two stay queued behind bridge pacing.
      wait_until(fn -> length(queued_actions(ctx)) == 2 end)

      # Command 2, newer: switch the whole Area off by hand. One group action.
      assert {:ok, _} =
               ManualControl.apply_power_action(area.id, [l1.id, l2.id, l3.id], :off,
                 trace: %{trace_id: "new-command", source: "audit.new", area_id: area.id}
               )

      queued_off = Enum.find(queued_actions(ctx), &(&1.type == :group and &1.id == group.id))

      # Control: the newer command was planned as one group Off with a short fade.
      assert queued_off, "expected the Off to be queued as one group action"
      assert queued_off.trace_id == "new-command"
      planned_opts = Map.get(queued_off, :apply_opts, %{})
      assert planned_opts.transition_ms < 600_000

      before = length(Agent.get(ctx.actions, & &1))
      force_drain(ctx)
      dispatched = ctx.actions |> Agent.get(& &1) |> Enum.drop(before)

      # Control: the lights end up off; only the fade and the trace are wrong.
      off = Enum.find(dispatched, &(&1.desired[:power] == :off))
      assert off, "expected an Off to be dispatched, got #{inspect(dispatched)}"
      assert Enum.sort(off.light_ids) == Enum.sort([l1.id, l2.id, l3.id])

      assert {Map.get(off, :apply_opts, %{}), off.trace_id} == {planned_opts, "new-command"},
             "the Off went out with the stale scene action's fade and trace"
    end
  end

  describe "BH-BRG-8: a light is treated as on/off only when its bridge says it cannot dim" do
    # Today `normalize_caseta_capabilities/1` gives brightness only to a LEAP DeviceType
    # that contains "Dimmer", and since BH-BRG-2 that capability decides control. The
    # encoder's own rule (`CasetaPayload.supports_level?/1`) is "not a switch". RA3 and
    # HomeWorks zones report DeviceType values such as "Dimmed", "PowPak0-10V",
    # "WhiteTune" and "SpectrumTune" (from knowledge, not a capture); those are now planned
    # with the brightness dropped and sent level 100 for "on at 30%".
    test "an imported Lutron zone that can dim is sent the level it was asked for" do
      bridge = caseta_bridge!()
      area = Repo.insert!(%Area{name: "Den"})

      types = ["WallDimmer", "WallSwitch", "Dimmed", "PowPak0-10V", "WhiteTune", "SpectrumTune"]

      raw = %{
        lights:
          types
          |> Enum.with_index(21)
          |> Enum.map(fn {type, zone} ->
            %{
              device_id: "#{zone + 100}",
              zone_id: "#{zone}",
              name: "Den_#{type}",
              area_id: "3",
              type: type,
              model: "X",
              serial: "#{zone}000"
            }
          end)
      }

      normalized = Normalize.normalize(bridge, raw)
      assert :ok = Materialize.materialize(bridge, normalized, Plan.build_default(normalized))

      results =
        types
        |> Enum.with_index(21)
        |> Map.new(fn {type, zone} ->
          # The row is what import wrote; only its Area is set here so it can be planned.
          light =
            Light
            |> Repo.get_by!(bridge_id: bridge.id, source_id: "#{zone}")
            |> Ecto.Changeset.change(area_id: area.id)
            |> Repo.update!()

          {type, {light.supports_brightness, sent_level(light, 30)}}
        end)

      # Controls: a Caseta dimmer dims and a switch is on/off only.
      assert results["WallDimmer"] == {true, 30}
      assert results["WallSwitch"] == {false, 100}

      dimmable = Map.take(results, ["Dimmed", "PowPak0-10V", "WhiteTune", "SpectrumTune"])

      assert dimmable == %{
               "Dimmed" => {true, 30},
               "PowPak0-10V" => {true, 30},
               "WhiteTune" => {true, 30},
               "SpectrumTune" => {true, 30}
             },
             "dimmable zones imported as on/off only and sent level 100: #{inspect(dimmable)}"
    end

    # Today the BH-BRG-2 migration sets `supports_brightness` false for every row whose
    # stored `normalized_json` says `capabilities.brightness` is false. Rows imported
    # before the fix carry the old Caseta rule's answer, so an upgrade turns an existing
    # RA3 "Dimmed" zone into on/off only before any reimport. The Lutron type is in the
    # stored `metadata["type"]`.
    test "upgrading does not turn an existing dimmable Lutron zone into on/off only" do
      path =
        Path.join(System.tmp_dir!(), "hueworks_audit_#{System.unique_integer([:positive])}.db")

      start_supervised!({UpgradeRepo, database: path, pool_size: 1, log: false})

      conflict_option = Code.get_compiler_option(:ignore_module_conflict)
      Code.put_compiler_option(:ignore_module_conflict, true)

      on_exit(fn ->
        Code.put_compiler_option(:ignore_module_conflict, conflict_option)
        Enum.each(["", "-shm", "-wal"], &File.rm(path <> &1))
      end)

      migrate(20_261_106_120_000)

      caseta = insert_upgrade_bridge!("caseta", "192.0.2.41")
      ha = insert_upgrade_bridge!("ha", "192.0.2.42")

      rows = %{
        wall_dimmer: insert_upgrade_light!(caseta, "caseta", "21", "WallDimmer", true),
        wall_switch: insert_upgrade_light!(caseta, "caseta", "22", "WallSwitch", false),
        ha_onoff: insert_upgrade_light!(ha, "ha", "light.relay", nil, false),
        dimmed: insert_upgrade_light!(caseta, "caseta", "23", "Dimmed", false),
        powpak: insert_upgrade_light!(caseta, "caseta", "24", "PowPak0-10V", false)
      }

      migrate(20_261_129_120_000)

      after_upgrade = Map.new(rows, fn {key, id} -> {key, upgrade_supports_brightness(id)} end)

      # Controls: rows the old rule got right keep their answer, and an on/off-only light
      # from another bridge is still backfilled as on/off only.
      assert after_upgrade.wall_dimmer == true
      assert after_upgrade.wall_switch == false
      assert after_upgrade.ha_onoff == false

      assert Map.take(after_upgrade, [:dimmed, :powpak]) == %{dimmed: true, powpak: true},
             "existing dimmable Lutron zones became on/off only on upgrade"
    end
  end

  describe "BH-BRG-9: a light or group whose stored calibration is already invalid can still be reimported" do
    # Today `KelvinCalibration.validate_order/1` reads both bounds with `get_field`, so a
    # row saved before BH-BRG-3 with an actual minimum at or above its maximum fails every
    # later changeset, even one that touches no calibration field. Reimport refreshes rows
    # with `Repo.update!`, raises `Ecto.InvalidChangesetError`, and aborts the bridge.
    test "reimporting a bridge whose light and group hold an inverted calibration succeeds" do
      bridge =
        %Bridge{}
        |> Bridge.changeset(%{
          type: :ha,
          name: "Home Assistant",
          host: "192.0.2.43",
          credentials: %{"token" => "token"},
          import_complete: true,
          enabled: true
        })
        |> Repo.insert!()

      # Saved before the order check existed: actual minimum 6000, actual maximum 3000.
      inverted = %{
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500,
        actual_min_kelvin: 6000,
        actual_max_kelvin: 3000,
        metadata: %{},
        normalized_json: %{}
      }

      light =
        Repo.insert!(
          struct(
            Light,
            Map.merge(inverted, %{
              name: "Strip",
              display_name: "Strip",
              source: :ha,
              source_id: "light.strip",
              bridge_id: bridge.id
            })
          )
        )

      group =
        Repo.insert!(
          struct(
            Group,
            Map.merge(inverted, %{
              name: "Shelf",
              display_name: "Shelf",
              source: :ha,
              source_id: "light.shelf",
              bridge_id: bridge.id
            })
          )
        )

      # Controls: a new inverted calibration is still refused on lights and groups.
      refute Light.changeset(%Light{}, %{
               name: "New",
               source: :ha,
               source_id: "light.new",
               bridge_id: bridge.id,
               actual_min_kelvin: 6000,
               actual_max_kelvin: 3000
             }).valid?

      refute Group.changeset(group, %{actual_min_kelvin: 5000, actual_max_kelvin: 4000}).valid?

      capabilities = %{"color_temp" => true, "brightness" => true}

      normalized = %{
        "areas" => [],
        "memberships" => %{},
        "lights" => [
          %{
            "source" => "ha",
            "source_id" => "light.strip",
            "name" => "Strip Renamed",
            "capabilities" => capabilities,
            "metadata" => %{}
          }
        ],
        "groups" => [
          %{
            "source" => "ha",
            "source_id" => "light.shelf",
            "name" => "Shelf Renamed",
            "capabilities" => capabilities,
            "metadata" => %{"members" => []}
          }
        ]
      }

      plan = %{
        lights: %{"light.strip" => %{"selected" => true}},
        groups: %{"light.shelf" => %{"selected" => true}},
        areas: %{}
      }

      result =
        try do
          ReimportApply.apply(bridge, normalized, plan)
        rescue
          error ->
            {:raised, error.__struct__, error |> Exception.message() |> String.slice(0, 120)}
        end

      assert result == :ok, "reimport did not complete: #{inspect(result)}"
      # The reimport refreshed the bridge-owned name and left the calibration alone.
      assert Repo.get!(Light, light.id).name == "Strip Renamed"
      assert Repo.get!(Group, group.id).name == "Shelf Renamed"
    end
  end

  describe "BH-BRG-10: a group is used whenever calibration cannot change what is sent" do
    # Today `Planner.calibration_matches_members?/2` rejects a group for every command
    # whose Kelvin profile differs from a member's, even a command that carries no
    # Kelvin (the encoders read the profile only to convert a Kelvin), compares a blank
    # extended minimum with the 2000 K it means (`Kelvin.extended_min_kelvin/1`), and lets
    # a member with no color temperature disqualify the group.
    test "a group is commanded as a whole when its calibration cannot change the result" do
      kelvin_command = %{power: :on, brightness: 40, kelvin: 3000}

      uncalibrated_group = %{
        @plain_profile
        | reported_min_kelvin: 2000,
          reported_max_kelvin: 6329
      }

      # Controls: BH-BRG-6's own case still goes out per member, and a copied calibration
      # still gives one group command.
      assert plan_group_case(calibrated_bulbs(), uncalibrated_group, kelvin_command) ==
               [light: 1, light: 2]

      assert plan_group_case(calibrated_bulbs(), @calibrated_profile, kelvin_command) ==
               [group: 10]

      cases = %{
        "off, uncalibrated group over calibrated bulbs" =>
          plan_group_case(calibrated_bulbs(), uncalibrated_group, %{power: :off}),
        "brightness only, uncalibrated group over calibrated bulbs" =>
          plan_group_case(calibrated_bulbs(), uncalibrated_group, %{power: :on, brightness: 40}),
        "color, uncalibrated group over calibrated bulbs" =>
          plan_group_case(calibrated_bulbs(), uncalibrated_group, %{
            power: :on,
            brightness: 40,
            x: 0.3,
            y: 0.3
          }),
        "Kelvin, extended minimum blank on the bulbs and 2000 on the group" =>
          plan_group_case(
            calibrated_bulbs(),
            %{@calibrated_profile | extended_min_kelvin: 2000},
            kelvin_command
          ),
        "off, calibrated group whose bulbs share it with a plug" =>
          plan_group_case(
            calibrated_bulbs() ++ [profile_light(3, @plain_profile, @no_temp)],
            @calibrated_profile,
            %{power: :off}
          )
      }

      refused = Enum.reject(cases, fn {_name, result} -> result == [group: 10] end)
      assert refused == [], "group not used: #{inspect(refused)}"
    end
  end

  describe "BH-CTL-4: deleting a group's member re-checks whether the group can be commanded whole" do
    # Today `GroupCompleteness.record/1` runs only at import and reimport.
    # `Bridges.delete_entities/1` deletes another bridge's hidden duplicates together with
    # their `group_lights` rows and leaves that bridge's group with
    # `metadata["unresolved_members"] == []`, so the group is used while the bridge still
    # has the deleted light in it.
    test "a Home Assistant group that lost a hidden duplicate is not commanded as a group" do
      area = Repo.insert!(%Area{name: "Den"})

      hue =
        insert_bridge!(%{
          name: "Hue",
          type: :hue,
          host: "192.0.2.44",
          credentials: %{"api_key" => "k"},
          import_complete: true
        })

      ha =
        insert_bridge!(%{
          name: "HA",
          type: :ha,
          host: "192.0.2.45",
          credentials: %{"token" => "t"},
          import_complete: true
        })

      hue_lamp =
        Repo.insert!(%Light{
          name: "Hue Lamp",
          display_name: "Hue Lamp",
          source: :hue,
          source_id: "1",
          bridge_id: hue.id,
          area_id: area.id
        })

      # The same lamp as Home Assistant shows it, imported as a hidden duplicate.
      duplicate =
        Repo.insert!(%Light{
          name: "Hue Lamp (HA)",
          display_name: "Hue Lamp (HA)",
          source: :ha,
          source_id: "light.hue_lamp",
          bridge_id: ha.id,
          area_id: nil,
          enabled: false,
          canonical_light_id: hue_lamp.id
        })

      zha_lamp =
        Repo.insert!(%Light{
          name: "ZHA Lamp",
          display_name: "ZHA Lamp",
          source: :ha,
          source_id: "light.zha_lamp",
          bridge_id: ha.id,
          area_id: area.id
        })

      group =
        Repo.insert!(%Group{
          name: "Den Lights",
          display_name: "Den Lights",
          source: :ha,
          source_id: "light.den_lights",
          bridge_id: ha.id,
          area_id: area.id,
          metadata: %{"members" => ["light.hue_lamp", "light.zha_lamp"]}
        })

      for light <- [duplicate, zha_lamp],
          do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})

      GroupCompleteness.record([group.id])

      plan_zha_on = fn ->
        DesiredState.put(:light, zha_lamp.id, %{power: :on})
        State.put(:light, zha_lamp.id, %{power: :off})

        area.id
        |> Planner.plan_area(%{{:light, zha_lamp.id} => %{power: :on}},
          operation: Operation.new(transition_policy: TransitionPolicy.new(0, :none))
        )
        |> Enum.map(&{&1.type, &1.id})
      end

      # Control: with the hidden duplicate in no Area the group is not a candidate.
      assert plan_zha_on.() == [light: zha_lamp.id]

      assert {:ok, :ok} = Bridges.delete_entities(Repo.get!(Bridge, hue.id))
      refute Repo.get(Light, duplicate.id)

      # Home Assistant still has light.hue_lamp in light.den_lights; a group command
      # would switch it on too.
      assert plan_zha_on.() == [light: zha_lamp.id],
             "the group was used after losing a member: metadata " <>
               inspect(Repo.get!(Group, group.id).metadata)
    end
  end

  describe "BH-PAR-4: the API's reply reports only what was applied" do
    # Today `Api.Control.control_entity/3` answers with the command's `accepted_intent`
    # whatever `ManualControl.apply_updates/4` did. Under an active scene a color sent to
    # an off light is applied as a power-on through the scene and the color is dropped
    # (BH-PAR-3), but the reply still lists the color as accepted.
    test "a color sent to an off light under an active scene is not reported as accepted" do
      bridge = hue_bridge!("192.0.2.46")

      free_area = Repo.insert!(%Area{name: "Hall"})
      free_light = insert_color_light!(bridge, free_area, "Hall Lamp")
      DesiredState.put(:light, free_light.id, %{power: :off})
      State.put(:light, free_light.id, %{power: :off})

      scene_area = Repo.insert!(%Area{name: "Den"})
      scene_light = insert_color_light!(bridge, scene_area, "Den Lamp")
      activate_scene!(scene_area, [scene_light], nil)
      switch_off_by_hand!(scene_area, [scene_light])

      color = %{"color" => %{"hue" => 0, "saturation" => 100}}

      # Control: with no scene the color is applied and reported.
      assert {:ok, free_reply} = Hueworks.Api.Control.control_entity(:light, free_light.id, color)
      assert Map.has_key?(DesiredState.get(:light, free_light.id), :x)
      assert free_reply.accepted_intent == color

      assert {:ok, scene_reply} =
               Hueworks.Api.Control.control_entity(:light, scene_light.id, color)

      # Control: the light came on at the scene's state and the color was dropped.
      assert DesiredState.get(:light, scene_light.id) == %{power: :on, brightness: 50}

      refute Map.has_key?(scene_reply.accepted_intent, "color"),
             "reply reports the dropped color as accepted: #{inspect(scene_reply.accepted_intent)}"
    end
  end

  describe "BH-PAR-5: after a manual command, Home Assistant is told the state that was committed" do
    setup do
      env_keys = [
        :ha_export_tortoise_module,
        :ha_export_tortoise_supervisor_module,
        :ha_export_dynamic_supervisor_module,
        :ha_export_tortoise_supervisor_name,
        :ha_export_publish_sink,
        :control_executor_enabled
      ]

      original_env = Map.new(env_keys, &{&1, Application.get_env(:hueworks, &1)})

      Application.put_env(:hueworks, :control_executor_enabled, false)
      Application.put_env(:hueworks, :ha_export_tortoise_module, __MODULE__.TortoiseStub)

      Application.put_env(
        :hueworks,
        :ha_export_tortoise_supervisor_module,
        __MODULE__.IdleClients
      )

      Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, __MODULE__.IdleClients)
      Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, __MODULE__.IdleClients)
      Application.put_env(:hueworks, :ha_export_publish_sink, self())

      on_exit(fn ->
        Enum.each(original_env, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
      end)

      Repo.delete_all(AppSetting)

      {:ok, _settings} =
        AppSettings.upsert_global(%{
          latitude: 40.7128,
          longitude: -74.006,
          timezone: "America/New_York",
          ha_export_mqtt_host: "mqtt.test",
          ha_export_discovery_prefix: "homeassistant",
          ha_export_lights_enabled: true
        })

      start_supervised!({Export, []})
      Hueworks.ExportHarness.report_connected()
      :sys.get_state(Export)

      bridge = hue_bridge!("192.0.2.47")
      area = Repo.insert!(%Area{name: "Den"})
      {:ok, bridge: bridge, area: area}
    end

    # Today `EntityCommands.dispatch_light_action({:set_state, ...})` publishes the sent
    # attributes merged over the observed state whenever `apply_updates/4` returns ok.
    # Under a Force Off policy BH-PAR-3 keeps the light off, yet Home Assistant is told
    # "ON" at 60, and nothing corrects it while the bulb stays off and reports nothing new.
    test "an ON with a level to a Force Off light does not publish the light as on", ctx do
      light = insert_color_light!(ctx.bridge, ctx.area, "Forced Lamp")
      activate_scene!(ctx.area, [light], :force_off)
      State.put(:light, light.id, %{power: :off, brightness: 50})
      assert DesiredState.get(:light, light.id) == %{power: :off}
      drain_publishes()

      # Control: a bare ON to the same light publishes nothing.
      ha_command(light, ~s({"state":"ON"}))
      assert state_publishes(light) == []

      ha_command(light, ~s({"state":"ON","brightness":60}))
      published = state_publishes(light)

      # Control: the light stays off.
      assert DesiredState.get(:light, light.id) == %{power: :off}

      assert Enum.filter(published, &(&1["state"] == "ON")) == [],
             "Home Assistant was told the Force Off light is on: #{inspect(published)}"
    end

    # Same path: the light comes on at the active scene's brightness of 50, but the
    # publish carries the refused level of 60 until the bulb reports.
    test "an ON with a level under an active scene publishes the scene's level", ctx do
      light = insert_color_light!(ctx.bridge, ctx.area, "Scene Lamp")
      activate_scene!(ctx.area, [light], nil)
      switch_off_by_hand!(ctx.area, [light])
      drain_publishes()

      ha_command(light, ~s({"state":"ON","brightness":60}))
      published = state_publishes(light)

      # Control: the light came on at the scene's state, and the change was published.
      assert DesiredState.get(:light, light.id) == %{power: :on, brightness: 50}
      assert [_ | _] = published

      assert Enum.map(published, &{&1["state"], &1["brightness"]}) |> List.last() ==
               {"ON", 50},
             "published #{inspect(published)}"
    end

    # With no scene, an off light woken by a level takes the manual baseline for what was
    # not sent (Kelvin 3000 by default), but the publish merges the sent level over the
    # last observed state, so it carries the light's old 4500 K.
    test "an ON with a level to an off light publishes the baseline temperature it was given",
         ctx do
      light = insert_color_light!(ctx.bridge, ctx.area, "Hall Lamp")
      DesiredState.put(:light, light.id, %{power: :off})
      State.put(:light, light.id, %{power: :off, brightness: 50, kelvin: 4500})
      drain_publishes()

      ha_command(light, ~s({"state":"ON","brightness":60}))
      published = state_publishes(light)
      committed = DesiredState.get(:light, light.id)

      # Control: the committed state is the baseline temperature with the sent level, and
      # Home Assistant was told the light is on at 60.
      assert committed == %{power: :on, brightness: 60, kelvin: 3000}
      assert [%{"state" => "ON", "brightness" => 60} = last | _] = Enum.reverse(published)

      assert last["color_temp"] == committed.kelvin,
             "published color_temp #{inspect(last["color_temp"])}, committed #{committed.kelvin}"
    end
  end

  defp calibrated_bulbs,
    do: [
      profile_light(1, @calibrated_profile, @temp),
      profile_light(2, @calibrated_profile, @temp)
    ]

  defp profile_light(id, profile, caps) do
    Map.merge(%{id: id, bridge_id: 1, supports_brightness: true}, Map.merge(profile, caps))
  end

  defp plan_group_case(lights, group_profile, desired) do
    ids = Enum.map(lights, & &1.id)

    snapshot = %{
      area_id: 1,
      area_lights: lights,
      desired_by_light: Map.new(ids, &{&1, desired}),
      desired_revisions_by_light: Map.new(ids, &{&1, 1}),
      physical_by_light: Map.new(ids, &{&1, %{power: :on, brightness: 50, kelvin: 4000}}),
      group_memberships: [
        Map.merge(%{id: 10, bridge_id: 1, lights: MapSet.new(ids)}, group_profile)
      ]
    }

    snapshot
    |> Planner.plan_snapshot(Map.new(ids, &{{:light, &1}, desired}),
      operation: Operation.new(transition_policy: TransitionPolicy.new(0, :none))
    )
    |> Enum.map(&{&1.type, &1.id})
    |> Enum.sort()
  end

  defp hue_bridge!(host) do
    insert_bridge!(%{
      name: "Hue Bridge",
      type: :hue,
      host: host,
      credentials: %{"api_key" => "test"}
    })
  end

  defp caseta_bridge! do
    insert_bridge!(%{
      type: :caseta,
      name: "Lutron",
      host: "192.0.2.48",
      credentials: %{
        "cert_path" => "/nonexistent/client.crt",
        "key_path" => "/nonexistent/client.key",
        "cacert_path" => "/nonexistent/caseta.crt"
      }
    })
  end

  defp insert_hue_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: "light-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: true
    })
  end

  defp insert_hue_group!(bridge, area, name, lights) do
    group =
      Repo.insert!(%Group{
        name: name,
        display_name: name,
        source: :hue,
        source_id: "group-#{System.unique_integer([:positive])}",
        bridge_id: bridge.id,
        area_id: area.id,
        enabled: true
      })

    for light <- lights, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
    group
  end

  defp insert_color_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: "light-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      ha_export_mode: :light,
      homekit_export_mode: :light,
      enabled: true
    })
  end

  # A manual scene at brightness 50, optionally with one power policy for every light.
  defp activate_scene!(area, lights, policy) do
    {:ok, state} =
      Scenes.create_light_state("State #{System.unique_integer([:positive])}", :manual, %{
        "brightness" => 50
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Scene #{area.name}", area_id: area.id})
    component = %{name: "All", light_ids: Enum.map(lights, & &1.id), light_state_id: state.id}

    component =
      if policy,
        do: Map.put(component, :light_defaults, Map.new(lights, &{&1.id, policy})),
        else: component

    {:ok, _} = Scenes.replace_scene_components(scene, [component])
    {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
    scene
  end

  defp switch_off_by_hand!(area, lights) do
    assert {:ok, _} = ManualControl.apply_power_action(area.id, Enum.map(lights, & &1.id), :off)

    for light <- lights do
      State.put(:light, light.id, %{power: :off, brightness: 50})
      assert DesiredState.get(:light, light.id) == %{power: :off}
    end
  end

  # Plans "on at `level`%" for one light through the planner and returns the level the
  # Lutron encoder puts on the wire.
  defp sent_level(light, level) do
    desired = %{power: :on, brightness: level}
    DesiredState.put(:light, light.id, desired)
    State.put(:light, light.id, %{power: :off})

    [action] =
      Planner.plan_area(light.area_id, %{{:light, light.id} => desired},
        operation: Operation.new(transition_policy: TransitionPolicy.new(0, :none))
      )

    {payload, _ms} = CasetaPayload.action_payload({:set_state, action.desired}, light, %{})

    get_in(payload, ["Body", "Command", "Parameter", Access.at(0), "Value"]) ||
      get_in(payload, ["Body", "Command", "DimmedLevelParameters", "Level"])
  end

  defp migrate(version) do
    Ecto.Migrator.run(
      UpgradeRepo,
      Application.app_dir(:hueworks, "priv/repo/migrations"),
      :up,
      to: version,
      log: false,
      log_migrations_sql: false
    )
  end

  @upgrade_timestamp "2026-11-01 12:00:00"

  defp insert_upgrade_bridge!(type, host) do
    %{rows: [[id]]} =
      UpgradeRepo.query!(
        """
        INSERT INTO bridges (type, name, host, credentials, enabled, inserted_at, updated_at)
        VALUES (?, ?, ?, '{}', 1, ?, ?)
        RETURNING id
        """,
        [type, "Bridge #{host}", host, @upgrade_timestamp, @upgrade_timestamp]
      )

    id
  end

  # A light row as an import before BH-BRG-2 wrote it: the old capability rule's answer
  # is in `normalized_json`, the Lutron type in `metadata`.
  defp insert_upgrade_light!(bridge_id, source, source_id, type, brightness) do
    metadata = if type, do: %{"type" => type}, else: %{}

    normalized = %{
      "source" => source,
      "source_id" => source_id,
      "name" => source_id,
      "capabilities" => %{"brightness" => brightness, "color" => false, "color_temp" => false},
      "metadata" => metadata
    }

    %{rows: [[id]]} =
      UpgradeRepo.query!(
        """
        INSERT INTO lights
          (name, source, source_id, bridge_id, metadata, normalized_json, inserted_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        RETURNING id
        """,
        [
          "Zone #{source_id}",
          source,
          source_id,
          bridge_id,
          Jason.encode!(metadata),
          Jason.encode!(normalized),
          @upgrade_timestamp,
          @upgrade_timestamp
        ]
      )

    id
  end

  defp upgrade_supports_brightness(id) do
    %{rows: [[value]]} =
      UpgradeRepo.query!("SELECT supports_brightness FROM lights WHERE id = ?", [id])

    value in [1, true]
  end

  defp queued_actions(ctx) do
    ctx.server
    |> GenServer.whereis()
    |> :sys.get_state()
    |> Map.fetch!(:queues)
    |> Map.get(ctx.bridge.id, :queue.new())
    |> :queue.to_list()
  end

  defp force_drain(ctx, attempts \\ 30)
  defp force_drain(ctx, 0), do: flunk("queue did not drain: #{inspect(queued_actions(ctx))}")

  defp force_drain(ctx, attempts) do
    if queued_actions(ctx) != [] do
      Executor.tick(ctx.server, force: true)
      force_drain(ctx, attempts - 1)
    end
  end

  defp wait_until(fun, attempts \\ 100)
  defp wait_until(_fun, 0), do: flunk("condition not reached")

  defp wait_until(fun, attempts) do
    unless fun.() do
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  defp ha_command(light, payload) do
    levels = ["hueworks", "ha_export", "lights", to_string(light.id), "light", "set"]
    Hueworks.ExportHarness.deliver_message(levels, payload)
    :sys.get_state(Export)
    :sys.get_state(Export)
    :ok
  end

  defp drain_publishes(acc \\ []) do
    receive do
      {:published, topic, payload, _opts} -> drain_publishes([{topic, payload} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  # The decoded light-state payloads published for one light, oldest first.
  defp state_publishes(light) do
    drain_publishes()
    |> Enum.filter(fn {topic, _payload} ->
      String.contains?(topic, "/#{light.id}/") and String.ends_with?(topic, "state")
    end)
    |> Enum.map(fn {_topic, payload} -> Jason.decode!(payload) end)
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
