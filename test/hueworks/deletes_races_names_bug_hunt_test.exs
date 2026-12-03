defmodule Hueworks.DeletesRacesNamesBugHuntTest do
  @moduledoc """
  Candidate reproductions from the X-DELETE, X-RACE, and X-NAME sweeps of the
  pre-release bug hunt (planning/bug-hunt/00-plan.md). Excluded from the default
  run; use `mix test test/hueworks/deletes_races_names_bug_hunt_test.exs --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.Bridges
  alias Hueworks.Control.{CircadianPoller, DesiredState, Executor}
  alias Hueworks.Control.State, as: PhysicalState
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Picos
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{Area, Light, PicoButton}

  setup do
    {:ok, actions} = start_supervised({Agent, fn -> [] end}, id: {:swp_actions, self()})

    test_pid = self()

    dispatch_fun = fn action ->
      Agent.update(actions, &(&1 ++ [action]))
      send(test_pid, {:dispatched, action})
      :ok
    end

    server = {:global, {:swp_bug_hunt_executor, self()}}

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

  describe "BH-WEB2-7: names of light states, scenes, and Areas are trimmed, bounded, and unique" do
    # Ian, 2026-11-29. The rules apply when a name is saved; rows that already break them keep
    # working.
    test "surrounding spaces are removed" do
      {:ok, area} = Hueworks.Areas.create_area(%{name: "  Studio "})
      {:ok, state} = Scenes.create_light_state(" Warm  ", :manual, %{"brightness" => 50})
      {:ok, scene} = Scenes.create_scene(%{name: " Evening ", area_id: area.id})

      assert {area.name, state.name, scene.name} == {"Studio", "Warm", "Evening"}
    end

    test "a name longer than 120 characters is refused" do
      at_limit = String.duplicate("n", 120)
      too_long = String.duplicate("n", 121)

      # Control: 120 characters is accepted for all three.
      assert {:ok, area} = Hueworks.Areas.create_area(%{name: at_limit})
      assert {:ok, _state} = Scenes.create_light_state(at_limit, :manual, %{"brightness" => 50})
      assert {:ok, _scene} = Scenes.create_scene(%{name: at_limit, area_id: area.id})

      results = [
        area: Hueworks.Areas.create_area(%{name: too_long}),
        light_state: Scenes.create_light_state(too_long, :manual, %{"brightness" => 50}),
        scene: Scenes.create_scene(%{name: too_long, area_id: area.id})
      ]

      assert for({kind, {:ok, _saved}} <- results, do: kind) == []
    end

    test "a second light state, scene in the same Area, or Area with a taken name is refused" do
      {:ok, studio} = Hueworks.Areas.create_area(%{name: "Studio"})
      {:ok, den} = Hueworks.Areas.create_area(%{name: "Den"})
      {:ok, _warm} = Scenes.create_light_state("Warm", :manual, %{"brightness" => 50})
      {:ok, _evening} = Scenes.create_scene(%{name: "Evening", area_id: studio.id})

      # Control: the same scene name in a different Area is fine.
      assert {:ok, _scene} = Scenes.create_scene(%{name: "Evening", area_id: den.id})

      # Control: rows that already share a name keep working. Two light states named "Cool"
      # are stored directly, and editing one of them without renaming it still saves.
      first = Repo.insert!(%Hueworks.Schemas.LightState{name: "Cool", type: :manual})
      _second = Repo.insert!(%Hueworks.Schemas.LightState{name: "Cool", type: :manual})

      assert {:ok, _updated} =
               Scenes.update_light_state(first.id, %{config: %{"brightness" => 40}})

      results = [
        area: Hueworks.Areas.create_area(%{name: "Studio"}),
        light_state: Scenes.create_light_state("Warm", :manual, %{"brightness" => 50}),
        scene: Scenes.create_scene(%{name: "Evening", area_id: studio.id})
      ]

      assert for({kind, {:ok, _saved}} <- results, do: kind) == []
    end
  end

  describe "BH-SWP-1: saving the active scene applies the power policy the scene now holds" do
    # The scene editor saves with Scenes.replace_scene_components/2 and then
    # Scenes.refresh_active_scene/1 (scene_editor_live.ex:263-265).
    test "a light switched from Default Off to Default On turns on when the scene is saved",
         ctx do
      area = Repo.insert!(%Area{name: "Den"})
      lamp = insert_light!(ctx.bridge, area, "Lamp")
      sconce = insert_light!(ctx.bridge, area, "Sconce")
      state = manual_state!(50)
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [lamp.id, sconce.id],
            light_state_id: state.id,
            light_defaults: %{sconce.id => :default_off}
          }
        ])

      {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
      drain(ctx)

      assert DesiredState.get(:light, lamp.id).power == :on
      assert DesiredState.get(:light, sconce.id) == %{power: :off}
      # Nobody switched the sconce off by hand: the scene did.
      assert ActiveScenes.get_for_area(area.id).power_overrides == %{}

      # One edit flips both lights: the lamp to Default Off, the sconce to Default On.
      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [lamp.id, sconce.id],
            light_state_id: state.id,
            light_defaults: %{lamp.id => :default_off, sconce.id => :default_on}
          }
        ])

      assert {:ok, _diff, _updated} = Scenes.refresh_active_scene(scene.id)
      drain(ctx)

      # Control: the same save does apply the edit in the other direction.
      assert DesiredState.get(:light, lamp.id) == %{power: :off}

      assert DesiredState.get(:light, sconce.id)[:power] == :on,
             "the saved scene says Default On and no manual off exists, but desired state is " <>
               inspect(DesiredState.get(:light, sconce.id))

      assert dispatched_power(ctx, sconce.id) == :on
    end

    test "a manual off from the previous scene is not carried into a scene edited to cover the light",
         ctx do
      area = Repo.insert!(%Area{name: "Den"})
      lamp = insert_light!(ctx.bridge, area, "Lamp")
      sconce = insert_light!(ctx.bridge, area, "Sconce")
      state = manual_state!(50)
      {:ok, reading} = Scenes.create_scene(%{name: "Reading", area_id: area.id})
      {:ok, movie} = Scenes.create_scene(%{name: "Movie", area_id: area.id})

      {:ok, _} =
        Scenes.replace_scene_components(reading, [
          %{name: "All", light_ids: [lamp.id, sconce.id], light_state_id: state.id}
        ])

      {:ok, _} =
        Scenes.replace_scene_components(movie, [
          %{name: "All", light_ids: [lamp.id], light_state_id: state.id}
        ])

      {:ok, _diff, _updated} = Scenes.activate_scene(reading.id)
      drain(ctx)

      assert {:ok, _attrs} = ManualControl.apply_power_action(area.id, [sconce.id], :off)
      drain(ctx)
      assert DesiredState.get(:light, sconce.id) == %{power: :off}

      # A scene change: the rulebook says it clears old manual power retention.
      {:ok, _diff, _updated} = Scenes.activate_scene(movie.id)
      drain(ctx)
      assert ActiveScenes.get_for_area(area.id).scene_id == movie.id
      assert ActiveScenes.get_for_area(area.id).power_overrides == %{}

      # The owner adds the sconce to the scene that is now active and saves.
      {:ok, _} =
        Scenes.replace_scene_components(movie, [
          %{name: "All", light_ids: [lamp.id, sconce.id], light_state_id: state.id}
        ])

      assert {:ok, _diff, _updated} = Scenes.refresh_active_scene(movie.id)
      drain(ctx)

      assert DesiredState.get(:light, lamp.id).power == :on

      assert DesiredState.get(:light, sconce.id)[:power] == :on,
             "Movie covers the sconce as Default On and holds no manual off, but desired state is " <>
               inspect(DesiredState.get(:light, sconce.id))
    end
  end

  describe "BH-SWP-1: a manual off in the active scene survives a save" do
    test "the light stays off after the active scene is saved", ctx do
      area = Repo.insert!(%Area{name: "Den"})
      lamp = insert_light!(ctx.bridge, area, "Lamp")
      sconce = insert_light!(ctx.bridge, area, "Sconce")
      state = manual_state!(50)
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
      component = %{name: "All", light_ids: [lamp.id, sconce.id], light_state_id: state.id}

      {:ok, _} = Scenes.replace_scene_components(scene, [component])
      {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
      drain(ctx)

      assert {:ok, _attrs} = ManualControl.apply_power_action(area.id, [sconce.id], :off)
      drain(ctx)
      assert ActiveScenes.get_for_area(area.id).power_overrides != %{}

      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{component | light_state_id: manual_state!(70).id}
        ])

      assert {:ok, _diff, _updated} = Scenes.refresh_active_scene(scene.id)
      drain(ctx)

      assert DesiredState.get(:light, lamp.id)[:brightness] == 70
      assert DesiredState.get(:light, sconce.id) == %{power: :off}
    end
  end

  describe "BH-SWP-2: a Pico toggle keeps working after one of its lights is deleted" do
    test "the toggle turns the remaining light back on while a scene is active", ctx do
      area = Repo.insert!(%Area{name: "Den"})

      second_bridge =
        insert_bridge!(%{
          name: "Second Hue Bridge",
          type: :hue,
          host: "192.0.2.11",
          credentials: %{"api_key" => "test"}
        })

      kept = insert_light!(ctx.bridge, area, "Kept Lamp")
      removed = insert_light!(second_bridge, area, "Removed Lamp")

      caseta = insert_caseta_bridge!()
      assert {:ok, [device]} = Picos.sync_bridge_picos(caseta, pico_snapshot())
      assert {:ok, device} = Picos.set_device_area(device, area.id)

      # The five-button preset stores the expanded light IDs on each button.
      assert {:ok, device} =
               Picos.save_five_button_preset(device, %{
                 "primary_group_ids" => [],
                 "primary_light_ids" => [kept.id],
                 "secondary_group_ids" => [],
                 "secondary_light_ids" => [removed.id]
               })

      toggle =
        Repo.one!(
          from(pb in PicoButton,
            where: pb.pico_device_id == ^device.id and pb.action_type == "toggle_any_on"
          )
        )

      assert Enum.sort(toggle.action_config.light_ids) == Enum.sort([kept.id, removed.id])

      scene = activate_manual_scene!(area, [kept, removed], 50)
      drain(ctx)
      assert ActiveScenes.get_for_area(area.id).scene_id == scene.id

      # Control: with both lights present the toggle alternates.
      assert :handled = Picos.handle_button_press(caseta.id, toggle.source_id)
      drain(ctx)
      assert DesiredState.get(:light, kept.id)[:power] == :off

      assert :handled = Picos.handle_button_press(caseta.id, toggle.source_id)
      drain(ctx)
      assert DesiredState.get(:light, kept.id)[:power] == :on

      # The second bridge is deleted, and its lamp with it.
      assert {:ok, _} = Bridges.delete_bridge(second_bridge)
      assert Repo.get(Light, removed.id) == nil

      assert :handled = Picos.handle_button_press(caseta.id, toggle.source_id)
      drain(ctx)
      assert DesiredState.get(:light, kept.id)[:power] == :off

      assert :handled = Picos.handle_button_press(caseta.id, toggle.source_id)
      drain(ctx)

      assert DesiredState.get(:light, kept.id)[:power] == :on,
             "every light that still exists is off, so the toggle should switch on; " <>
               "the deleted lamp's leftover desired state is " <>
               inspect(DesiredState.get(:light, removed.id))
    end
  end

  describe "BH-SWP-2: a Pico preset button leaves a light alone after it moved to another Area" do
    test "the Den Pico's off button does not rewrite the desired state of a lamp now in the Office",
         ctx do
      %{caseta: caseta, off_button: off_button, kept: kept, moved: moved} =
        moved_lamp_fixture(ctx)

      assert :handled = Picos.handle_button_press(caseta.id, off_button.source_id)
      drain(ctx)

      # Control: the Den's own lamp is switched off.
      assert DesiredState.get(:light, kept.id)[:power] == :off

      assert DesiredState.get(:light, moved.id) == %{brightness: 50, power: :on}
    end

    test "the Office scene's next poll sends the moved lamp no off command", ctx do
      %{caseta: caseta, off_button: off_button, kept: kept, moved: moved} =
        moved_lamp_fixture(ctx)

      moved_id = moved.id
      kept_id = kept.id

      assert :handled = Picos.handle_button_press(caseta.id, off_button.source_id)
      drain(ctx)

      # Control: the press reaches the Den's own lamp.
      assert_receive {:dispatched, %{type: :light, id: ^kept_id, desired: %{power: :off}}}, 1_000

      # The Office scene's next circadian poll, an hour on so that it is clear of the
      # activation's transition window. The bridge reports the lamp on.
      CircadianPoller.run_tick(DateTime.add(DateTime.utc_now(), 3600, :second))
      drain(ctx)

      refute_receive {:dispatched, %{type: :light, id: ^moved_id, desired: %{power: :off}}},
                     1_000,
                     "the Office poll switched the Office lamp off after a press on the Den Pico"
    end
  end

  describe "BH-SWP-3: a manual power command the scene refused has no later effect" do
    test "a refused manual off on a Force On light does not switch it off at a later policy edit",
         ctx do
      area = Repo.insert!(%Area{name: "Hall"})
      light = insert_light!(ctx.bridge, area, "Night Light")
      state = manual_state!(50)
      {:ok, scene} = Scenes.create_scene(%{name: "Night", area_id: area.id})

      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [light.id],
            light_state_id: state.id,
            light_defaults: %{light.id => :force_on}
          }
        ])

      {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
      drain(ctx)

      # Force On refuses the manual off: the light stays on, as designed.
      assert {:ok, _attrs} = ManualControl.apply_power_action(area.id, [light.id], :off)
      drain(ctx)
      assert DesiredState.get(:light, light.id)[:power] == :on

      # Later the owner relaxes the policy to Default On and saves the scene.
      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [light.id],
            light_state_id: state.id,
            light_defaults: %{light.id => :default_on}
          }
        ])

      assert {:ok, _diff, _updated} = Scenes.refresh_active_scene(scene.id)
      drain(ctx)

      assert DesiredState.get(:light, light.id)[:power] == :on,
             "the light was on under both policies and the edit asks for Default On, but the " <>
               "refused manual off was stored (" <>
               inspect(ActiveScenes.get_for_area(area.id).power_overrides) <>
               ") and now switches it off: " <> inspect(DesiredState.get(:light, light.id))
    end
  end

  describe "BH-SWP-3: which manual power commands are stored" do
    test "only a covered light under an overridable policy keeps an override", ctx do
      area = Repo.insert!(%Area{name: "Hall"})
      forced = insert_light!(ctx.bridge, area, "Forced")
      relaxed = insert_light!(ctx.bridge, area, "Relaxed")
      outside = insert_light!(ctx.bridge, area, "Outside")
      state = manual_state!(50)
      {:ok, scene} = Scenes.create_scene(%{name: "Night", area_id: area.id})

      {:ok, _} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [forced.id, relaxed.id],
            light_state_id: state.id,
            light_defaults: %{forced.id => :force_on}
          }
        ])

      {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)
      drain(ctx)

      ManualControl.apply_power_action(area.id, [forced.id, relaxed.id, outside.id], :off)
      drain(ctx)

      assert area.id |> ActiveScenes.get_for_area() |> ActiveScenes.power_overrides() ==
               %{relaxed.id => :off}
    end
  end

  # A Den Pico whose five-button preset names two lamps; one of them is then moved
  # to the Office, where an active scene holds it on at 50%.
  defp moved_lamp_fixture(ctx) do
    den = Repo.insert!(%Area{name: "Den"})
    office = Repo.insert!(%Area{name: "Office"})
    kept = insert_light!(ctx.bridge, den, "Den Lamp")
    moved = insert_light!(ctx.bridge, den, "Desk Lamp")

    caseta = insert_caseta_bridge!()
    {:ok, [device]} = Picos.sync_bridge_picos(caseta, pico_snapshot())
    {:ok, device} = Picos.set_device_area(device, den.id)

    {:ok, device} =
      Picos.save_five_button_preset(device, %{
        "primary_group_ids" => [],
        "primary_light_ids" => [kept.id, moved.id],
        "secondary_group_ids" => [],
        "secondary_light_ids" => []
      })

    off_button =
      from(pb in PicoButton,
        where: pb.pico_device_id == ^device.id and pb.action_type == "turn_off"
      )
      |> Repo.all()
      |> Enum.find(&(kept.id in &1.action_config.light_ids))

    assert Enum.sort(off_button.action_config.light_ids) == Enum.sort([kept.id, moved.id])

    moved = moved |> Ecto.Changeset.change(area_id: office.id) |> Repo.update!()
    _office_scene = activate_manual_scene!(office, [moved], 50)
    drain(ctx)
    assert DesiredState.get(:light, moved.id) == %{brightness: 50, power: :on}
    moved_id = moved.id
    assert_receive {:dispatched, %{type: :light, id: ^moved_id, desired: %{power: :on}}}, 1_000
    # The bridge reports the lamp on, as the Office scene left it.
    PhysicalState.put(:light, moved.id, %{power: :on, brightness: 50})

    %{caseta: caseta, off_button: off_button, kept: kept, moved: moved}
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

  defp insert_caseta_bridge! do
    insert_bridge!(%{
      type: :caseta,
      name: "Caseta",
      host: "192.0.2.50",
      credentials: %{
        "cert_path" => "/credentials/caseta.crt",
        "key_path" => "/credentials/caseta.key",
        "cacert_path" => "/credentials/caseta-ca.crt"
      },
      enabled: true,
      import_complete: true
    })
  end

  # A synthetic five-button Pico. Nothing is read from a bridge: the snapshot is
  # handed to the sync directly.
  defp pico_snapshot do
    %{
      lights: [],
      pico_buttons:
        for {button_id, number} <- [{"1", 2}, {"2", 3}, {"3", 4}, {"4", 5}, {"5", 6}] do
          %{
            button_id: button_id,
            button_number: number,
            parent_device_id: "device-1",
            device_name: "Den Pico",
            area_id: "100"
          }
        end
    }
  end

  defp manual_state!(brightness) do
    {:ok, state} =
      Scenes.create_light_state("State #{System.unique_integer([:positive])}", :manual, %{
        "brightness" => brightness
      })

    state
  end

  defp activate_manual_scene!(area, lights, brightness) do
    state = manual_state!(brightness)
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
end
