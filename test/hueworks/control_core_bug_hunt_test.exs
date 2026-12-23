defmodule Hueworks.ControlCoreBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md.
  Excluded from the default run; use `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{DesiredState, Executor, Operation, Planner, State, TransitionPolicy}
  alias Hueworks.HomeKit.{ValueStore, Writer}
  alias Hueworks.ControlTargets
  alias Hueworks.Import
  alias Hueworks.Import.{Normalize, Plan}
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{Area, BridgeImport, Group, GroupLight, Light}
  alias HueworksWeb.LightsLive.Actions, as: LightsLiveActions
  alias HueworksWeb.LightsLive.Editor, as: LightsLiveEditor

  setup do
    {:ok, actions} = start_supervised({Agent, fn -> [] end}, id: {:bug_hunt_actions, self()})

    dispatch_fun = fn action ->
      Agent.update(actions, &(&1 ++ [action]))
      :ok
    end

    server = {:global, {:bug_hunt_executor, self()}}

    {:ok, _pid} =
      start_supervised(
        {Executor,
         name: server,
         dispatch_fun: dispatch_fun,
         bridge_rate_fun: fn _ -> 1 end,
         settlement_floor_ms: 10}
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
        host: "192.0.2.10",
        credentials: %{"api_key" => "test"}
      })

    {:ok, actions: actions, server: server, bridge: bridge}
  end

  describe "BH-SCN-1: manual power reaches every light in an Area with an active scene" do
    test "a light added to the Area after the scene was authored still turns on", ctx do
      area = Repo.insert!(%Area{name: "Den"})
      covered = insert_light!(ctx.bridge, area, "Covered Lamp")
      added_later = insert_light!(ctx.bridge, area, "New Lamp")

      activate_manual_scene!(area, [covered], 50)
      drain(ctx)

      assert {:ok, _attrs} = ManualControl.apply_power_action([covered.id], :off)
      drain(ctx)
      assert dispatched_power(ctx, covered.id) == :off

      assert {:ok, _attrs} = ManualControl.apply_power_action([added_later.id], :on)
      drain(ctx)
      assert dispatched_power(ctx, added_later.id) == :on
    end
  end

  describe "BH-SCN-1: a level that switches on a light the active scene does not cover" do
    # Before BH-SCN-1 an on carrying a level (Home Assistant, the API's color path) and a
    # HomeKit Brightness write to such a light answered success and changed nothing. The
    # light takes the no-scene path: on at the level, over the manual baseline.
    test "an on with a level and a HomeKit Brightness write switch it on", ctx do
      area = Repo.insert!(%Area{name: "Study"})
      covered = insert_light!(ctx.bridge, area, "Covered Lamp")
      added_later = insert_light!(ctx.bridge, area, "New Lamp")

      homekit_lamp =
        Repo.insert!(%Light{
          name: "HomeKit Lamp",
          display_name: "HomeKit Lamp",
          source: :hue,
          source_id: "light-#{System.unique_integer([:positive])}",
          bridge_id: ctx.bridge.id,
          area_id: area.id,
          enabled: true,
          homekit_export_mode: :light
        })

      activate_manual_scene!(area, [covered], 50)
      drain(ctx)
      State.put(:light, homekit_lamp.id, %{power: :off})

      assert {:ok, _diff} =
               ManualControl.apply_updates([added_later.id], %{
                 power: :on,
                 brightness: 40
               })

      assert %{power: :on, brightness: 40} = DesiredState.get(:light, added_later.id)

      assert :ok =
               ValueStore.put_value(30,
                 kind: :light,
                 id: homekit_lamp.id,
                 characteristic: :brightness
               )

      :ok = Writer.flush()
      assert %{power: :on, brightness: 30} = DesiredState.get(:light, homekit_lamp.id)
    end
  end

  describe "BH-SCN-2: a group command applies to each member under that member's own Area" do
    test "power reaches a member placed in a different Area than the group", ctx do
      kitchen = Repo.insert!(%Area{name: "Kitchen"})
      dining = Repo.insert!(%Area{name: "Dining"})
      kitchen_light = insert_light!(ctx.bridge, kitchen, "Kitchen Pendant")
      dining_light = insert_light!(ctx.bridge, dining, "Dining Pendant")
      zone = insert_group!(ctx.bridge, kitchen, "Downstairs Zone", [kitchen_light, dining_light])

      light_ids = ControlTargets.control_target(zone)
      assert Enum.sort(light_ids) == Enum.sort([kitchen_light.id, dining_light.id])

      assert {:ok, _attrs} = ManualControl.apply_power_action(light_ids, :on)
      drain(ctx)

      assert dispatched_power(ctx, kitchen_light.id) == :on
      assert dispatched_power(ctx, dining_light.id) == :on
    end

    test "brightness stays blocked for a member whose own Area has an active scene", ctx do
      kitchen = Repo.insert!(%Area{name: "Kitchen"})
      dining = Repo.insert!(%Area{name: "Dining"})
      kitchen_light = insert_light!(ctx.bridge, kitchen, "Kitchen Pendant")
      dining_light = insert_light!(ctx.bridge, dining, "Dining Pendant")
      zone = insert_group!(ctx.bridge, kitchen, "Downstairs Zone", [kitchen_light, dining_light])

      activate_manual_scene!(dining, [dining_light], 50)
      drain(ctx)
      assert DesiredState.get(:light, dining_light.id).brightness == 50

      assert {:error, :scene_active_manual_adjustment_not_allowed} =
               ManualControl.apply_updates([dining_light.id], %{brightness: 10})

      light_ids = ControlTargets.control_target(zone)
      _result = ManualControl.apply_updates(light_ids, %{brightness: 10})

      assert DesiredState.get(:light, dining_light.id).brightness == 50
    end
  end

  describe "BH-SCN-3: manual power on an unassigned light fails as an error" do
    test "the Lights page power action returns an error tuple", ctx do
      unassigned = insert_light!(ctx.bridge, nil, "Unassigned Lamp")

      assert {:error, {:invalid_area_id, nil}} =
               ManualControl.apply_updates([unassigned.id], %{brightness: 50})

      assert {:error, message} = LightsLiveActions.dispatch("light", unassigned.id, :on)
      assert is_binary(message)
    end
  end

  describe "BH-SCN-4: saving a group without changing its Area leaves its members where they are" do
    # The Lights editor submits its whole form, so a group's unchanged Area rides along
    # with every save.
    test "renaming a group that spans Areas does not move its members", ctx do
      kitchen = Repo.insert!(%Area{name: "Kitchen"})
      dining = Repo.insert!(%Area{name: "Dining"})
      kitchen_light = insert_light!(ctx.bridge, kitchen, "Kitchen Pendant")
      dining_light = insert_light!(ctx.bridge, dining, "Dining Pendant")
      zone = insert_group!(ctx.bridge, kitchen, "Downstairs Zone", [kitchen_light, dining_light])

      assert {:ok, _group} =
               LightsLiveEditor.save(zone, %{
                 "display_name" => "Downstairs",
                 "area_id" => Integer.to_string(kitchen.id),
                 "enabled" => "true",
                 "ha_export_mode" => "none",
                 "homekit_export_mode" => "none"
               })

      assert Repo.get!(Group, zone.id).display_name == "Downstairs"
      assert Repo.get!(Light, kitchen_light.id).area_id == kitchen.id
      assert Repo.get!(Light, dining_light.id).area_id == dining.id
    end

    test "renaming an unassigned group does not unassign its members", ctx do
      kitchen = Repo.insert!(%Area{name: "Kitchen"})
      dining = Repo.insert!(%Area{name: "Dining"})
      kitchen_light = insert_light!(ctx.bridge, kitchen, "Kitchen Pendant")
      dining_light = insert_light!(ctx.bridge, dining, "Dining Pendant")
      zone = insert_group!(ctx.bridge, nil, "Whole House", [kitchen_light, dining_light])

      assert {:ok, _group} =
               LightsLiveEditor.save(zone, %{
                 "display_name" => "Everything",
                 "area_id" => "",
                 "enabled" => "true",
                 "ha_export_mode" => "none",
                 "homekit_export_mode" => "none"
               })

      assert Repo.get!(Group, zone.id).display_name == "Everything"
      assert Repo.get!(Light, kitchen_light.id).area_id == kitchen.id
      assert Repo.get!(Light, dining_light.id).area_id == dining.id
    end
  end

  describe "BH-CTL-3: a change that does not move brightness fades over the full duration" do
    # Ian, 2026-11-29. With "scale transition by brightness" on, a brightness difference of
    # zero scales the fade to nothing, so a temperature or color change snaps.
    test "temperature-only and color-only changes are not sent with a zero-length fade" do
      plan = fn desired, physical ->
        snapshot = %{
          area_id: 1,
          area_lights: [
            %{
              id: 1,
              bridge_id: 1,
              supports_color: true,
              supports_temp: true,
              reported_min_kelvin: 2000,
              reported_max_kelvin: 6500,
              actual_min_kelvin: nil,
              actual_max_kelvin: nil,
              extended_warm_profile: nil
            }
          ],
          desired_by_light: %{1 => desired},
          desired_revisions_by_light: %{1 => 1},
          physical_by_light: %{1 => physical},
          group_memberships: []
        }

        operation =
          Operation.new(
            origin: :manual,
            transition_policy: TransitionPolicy.new(1_000, :brightness_delta)
          )

        [action] =
          Planner.plan_snapshot(snapshot, %{{:light, 1} => desired}, operation: operation)

        action |> Map.get(:apply_opts, %{}) |> Map.get(:transition_ms)
      end

      at_4000 = %{power: :on, brightness: 80, kelvin: 4000}

      # Control: a brightness change is scaled by how far it moves.
      assert plan.(%{at_4000 | brightness: 30}, at_4000) == 500

      assert plan.(%{at_4000 | kelvin: 2200}, at_4000) == 1_000
      assert plan.(%{power: :on, brightness: 80, x: 0.6, y: 0.3}, at_4000) == 1_000
    end
  end

  describe "BH-CTL-1: brightness-scaled transitions treat an off light as brightness zero" do
    test "turning on to the level the light last had still fades" do
      assert planned_transition_ms(%{power: :on, brightness: 30}) == 500

      assert planned_transition_ms(%{power: :off, brightness: 80}) == 800
    end
  end

  describe "BH-CTL-2: a bridge group is commanded only when HueWorks tracks every light in it" do
    test "a Hue room's required hidden light is not switched by a command meant for its sibling" do
      hue =
        insert_bridge!(%{
          type: :hue,
          name: "Hue Import",
          host: "192.0.2.20",
          credentials: %{"api_key" => "test"}
        })

      hue_light = fn name, suffix ->
        %{
          "name" => name,
          "uniqueid" => "00:17:88:01:00:00:00:0#{suffix}-0b",
          "mac" => "00:17:88:01:00:00:00:0#{suffix}",
          "capabilities" => %{"brightness" => true}
        }
      end

      raw = %{
        "lights" => %{"1" => hue_light.("Sofa", 1), "2" => hue_light.("Aquarium", 2)},
        "groups" => %{"1" => %{"name" => "Den", "type" => "Room", "lights" => ["1", "2"]}}
      }

      normalized = Normalize.normalize(hue, raw)

      # The operator unchecks the aquarium light in the import review.
      plan = normalized |> Plan.build_default() |> put_in([:lights, "2"], false)

      bridge_import =
        Repo.insert!(%BridgeImport{
          bridge_id: hue.id,
          raw_blob: %{},
          normalized_blob: blob_shaped(normalized),
          review_blob: %{},
          status: :normalized,
          imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert {:ok, _applied} = Import.apply_review(hue, bridge_import, normalized, plan)

      sofa = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")
      room = Repo.get_by!(Group, bridge_id: hue.id, source_id: "1")

      aquarium = Repo.get_by!(Light, bridge_id: hue.id, source_id: "2")
      refute aquarium.enabled
      assert aquarium.area_id == sofa.area_id
      assert is_integer(sofa.area_id)
      assert room.area_id == sofa.area_id

      DesiredState.put(:light, aquarium.id, %{power: :off})
      DesiredState.put(:light, sofa.id, %{power: :on})
      actions = Planner.plan_area(sofa.area_id, %{{:light, sofa.id} => %{power: :on}})

      # A command to the room group on the bridge also switches the aquarium light.
      assert Enum.map(actions, &{&1.type, &1.id}) == [{:light, sofa.id}]

      DesiredState.put(:light, aquarium.id, %{power: :on})
      both = Map.new([sofa, aquarium], &{{:light, &1.id}, %{power: :on}})
      assert [%{type: :group, id: id}] = Planner.plan_area(sofa.area_id, both)
      assert id == room.id
    end
  end

  describe "BH-EXE-1: a new command leaves queued commands for other lights in place" do
    test "a command queued for another light in the same Area survives a new command", ctx do
      area = Repo.insert!(%Area{name: "Studio"})
      queued_light = insert_light!(ctx.bridge, area, "Lamp A")
      tapped_light = insert_light!(ctx.bridge, area, "Lamp B")

      # A planned action for Lamp A that is waiting its turn, as one does behind bridge
      # pacing or a slow request. It is not due for a minute, so no tick dispatches it.
      queued = %{
        type: :light,
        id: queued_light.id,
        bridge_id: ctx.bridge.id,
        desired: %{power: :on},
        light_ids: [queued_light.id],
        trace_area_id: area.id,
        not_before: System.monotonic_time(:millisecond) + 60_000
      }

      assert :ok = Executor.enqueue([queued], server: ctx.server, mode: :append)
      assert {:light, queued_light.id} in queued_targets(ctx)

      assert {:ok, _attrs} = ManualControl.apply_power_action([tapped_light.id], :on)

      assert {:light, queued_light.id} in queued_targets(ctx)
    end
  end

  describe "BH-EXE-2: accepting a command does not wait on an in-flight bridge request" do
    test "enqueue returns while another bridge's dispatch is still blocked" do
      test_pid = self()
      server = {:global, {:bug_hunt_blocking_executor, self()}}

      dispatch_fun = fn action ->
        send(test_pid, {:dispatching, self(), action.id})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end

      {:ok, _pid} =
        start_supervised(
          {Executor, name: server, dispatch_fun: dispatch_fun, bridge_rate_fun: fn _ -> 10 end},
          id: :bug_hunt_blocking_executor
        )

      slow = %{type: :light, id: 1, bridge_id: 101, desired: %{power: :on}, light_ids: [1]}
      other = %{type: :light, id: 2, bridge_id: 102, desired: %{power: :on}, light_ids: [2]}

      assert :ok = Executor.enqueue([slow], server: server, mode: :append)
      assert_receive {:dispatching, executor_pid, 1}, 1_000

      task = Task.async(fn -> Executor.enqueue([other], server: server, mode: :append) end)
      result = Task.yield(task, 500)

      send(executor_pid, :release)
      send(executor_pid, :release)
      Task.shutdown(task, :brutal_kill)

      assert result == {:ok, :ok}
    end
  end

  describe "BH-EXE-3: settlement verification survives a light losing its Area" do
    test "the executor keeps running when a dispatched light is unassigned", ctx do
      server = {:global, {:bug_hunt_settling_executor, self()}}

      {:ok, pid} =
        start_supervised(
          {Executor,
           name: server,
           dispatch_fun: fn _action -> :ok end,
           bridge_rate_fun: fn _ -> 10 end,
           settlement_floor_ms: 200},
          id: :bug_hunt_settling_executor
        )

      area = Repo.insert!(%Area{name: "Porch"})
      light = insert_light!(ctx.bridge, area, "Porch Light")
      ref = Process.monitor(pid)

      action = %{
        type: :light,
        id: light.id,
        bridge_id: ctx.bridge.id,
        desired: %{power: :on},
        light_ids: [light.id]
      }

      assert :ok = Executor.enqueue([action], server: server, mode: :append)
      Executor.tick(server, force: true)
      assert %{settlements: 1} = Executor.stats(server)

      Repo.update_all(from(l in Light, where: l.id == ^light.id), set: [area_id: nil])

      refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_500
    end
  end

  describe "BH-CIR-2: a circadian tick that raises does not stop the application" do
    @tag capture_log: true
    test "an unreadable active-scene row leaves the poller's supervisor and siblings running" do
      area = Repo.insert!(%Area{name: "Studio"})
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
      {:ok, _active} = Hueworks.ActiveScenes.set_active(scene)

      # Control: a healthy row is read by a tick without trouble.
      assert :ok = Hueworks.Control.CircadianPoller.run_tick(DateTime.utc_now())

      # The row BH-HAX-10 writes: a resume time past the year 9999, which SQLite stores
      # and Ecto cannot load. Written directly so this test does not depend on that bug.
      Repo.query!(
        "UPDATE active_scenes SET circadian_resume_at = '33715-08-26T03:10:59.674424Z' WHERE area_id = ?",
        [area.id]
      )

      # Control: the row is unreadable, so every tick raises.
      assert_raise ArgumentError, fn -> Hueworks.ActiveScenes.list_active_scenes() end

      # Stand-in for `Hueworks.Supervisor` (lib/hueworks/application.ex:10): one_for_one,
      # default restart intensity, the poller as a permanent child beside other children.
      children = [
        Supervisor.child_spec({Agent, fn -> :sibling end}, id: :sibling),
        {Hueworks.Control.CircadianPoller, name: :bug_hunt_circadian_poller, interval_ms: 60_000}
      ]

      {:ok, supervisor} =
        start_supervised(%{
          id: :stand_in_application_supervisor,
          start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
          type: :supervisor,
          restart: :temporary
        })

      monitor = Process.monitor(supervisor)

      refute_receive {:DOWN, ^monitor, :process, ^supervisor, _reason}, 1_000
      assert is_pid(Process.whereis(:bug_hunt_circadian_poller))
    end
  end

  defp insert_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: "light-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area && area.id,
      enabled: true
    })
  end

  defp insert_group!(bridge, area, name, lights) do
    group =
      Repo.insert!(%Group{
        name: name,
        display_name: name,
        source: :hue,
        source_id: "group-#{System.unique_integer([:positive])}",
        bridge_id: bridge.id,
        area_id: area && area.id,
        enabled: true
      })

    for light <- lights, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
    group
  end

  defp activate_manual_scene!(area, lights, brightness) do
    {:ok, state} =
      Scenes.create_light_state("State #{System.unique_integer([:positive])}", :manual, %{
        "brightness" => brightness
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Scene #{area.name}", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{name: "All", light_ids: Enum.map(lights, & &1.id), light_state_id: state.id}
      ])

    {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
    scene
  end

  defp drain(ctx, attempts \\ 20)
  defp drain(_ctx, 0), do: :ok

  defp drain(ctx, attempts) do
    if ctx.server
       |> Executor.stats()
       |> Map.fetch!(:queues)
       |> Map.values()
       |> Enum.all?(&(&1 == 0)) do
      :ok
    else
      Executor.tick(ctx.server, force: true)
      drain(ctx, attempts - 1)
    end
  end

  defp queued_targets(ctx) do
    ctx.server
    |> GenServer.whereis()
    |> :sys.get_state()
    |> Map.fetch!(:queues)
    |> Map.get(ctx.bridge.id, :queue.new())
    |> :queue.to_list()
    |> Enum.map(&{&1.type, &1.id})
  end

  # Power of the most recent dispatched action that covered the light, if any.
  defp dispatched_power(ctx, light_id) do
    ctx.actions
    |> Agent.get(& &1)
    |> Enum.filter(&(light_id in Map.get(&1, :light_ids, [])))
    |> List.last()
    |> case do
      nil -> nil
      action -> Map.get(action.desired, :power)
    end
  end

  defp planned_transition_ms(physical) do
    snapshot = %{
      area_id: 1,
      area_lights: [
        %{
          id: 1,
          bridge_id: 1,
          supports_color: false,
          supports_temp: false,
          reported_min_kelvin: nil,
          reported_max_kelvin: nil,
          actual_min_kelvin: nil,
          actual_max_kelvin: nil,
          extended_warm_profile: nil
        }
      ],
      desired_by_light: %{1 => %{power: :on, brightness: 80}},
      desired_revisions_by_light: %{1 => 1},
      physical_by_light: %{1 => physical},
      group_memberships: []
    }

    operation =
      Operation.new(
        origin: :manual,
        transition_policy: TransitionPolicy.new(1_000, :brightness_delta)
      )

    [action] =
      Planner.plan_snapshot(snapshot, %{{:light, 1} => %{power: :on, brightness: 80}},
        operation: operation
      )

    action |> Map.get(:apply_opts, %{}) |> Map.get(:transition_ms)
  end
end
