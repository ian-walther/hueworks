defmodule HueworksWeb.AuthoringBugHuntTest do
  @moduledoc """
  Bug-hunt tests for scene and light-state authoring (chunk WEB-2): the scene editor, the
  scene builder component, the light-state editor, and the save path underneath them.

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/authoring_bug_hunt_test.exs --only bug_hunt
  """

  use HueworksWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Hueworks.{ActiveScenes, AppSettings, Circadian, PresenceInputs, Repo, Scenes}
  alias Hueworks.Control.{CircadianPoller, DesiredState, Executor, State}
  alias Hueworks.Lights.ManualControl

  alias Hueworks.Schemas.{
    AppSetting,
    Area,
    Light,
    LightState,
    Scene,
    SceneComponent,
    SceneComponentLight
  }

  defp insert_area(name), do: Repo.insert!(%Area{name: name, metadata: %{}})

  defp insert_hue_bridge do
    insert_bridge!(%{
      type: :hue,
      name: "Hue Bridge",
      host: "10.0.0.230",
      credentials: %{"api_key" => "key"},
      import_complete: false,
      enabled: true
    })
  end

  defp insert_light(area, bridge, name, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: name,
          display_name: name,
          source: :hue,
          source_id: Integer.to_string(System.unique_integer([:positive])),
          bridge_id: bridge.id,
          area_id: area.id,
          supports_temp: true,
          reported_min_kelvin: 2000,
          reported_max_kelvin: 6500,
          metadata: %{}
        },
        extra
      )

    Repo.insert!(struct(Light, attrs))
  end

  # Builds a saved scene through the same context calls the scene editor uses.
  defp insert_scene(area, name, lights, light_state, opts \\ []) do
    {:ok, scene} = Scenes.create_scene(%{name: name, area_id: area.id})

    component = %{
      name: "Component 1",
      light_ids: Enum.map(lights, & &1.id),
      light_state_id: Integer.to_string(light_state.id),
      light_defaults: Keyword.get(opts, :light_defaults, %{}),
      light_presence_inputs: Keyword.get(opts, :light_presence_inputs, %{})
    }

    {:ok, _} = Scenes.replace_scene_components(scene, [component])
    scene
  end

  defp scene_light_rows(scene) do
    Repo.all(
      from(scl in SceneComponentLight,
        join: sc in SceneComponent,
        on: sc.id == scl.scene_component_id,
        where: sc.scene_id == ^scene.id,
        order_by: scl.light_id,
        select: {scl.light_id, scl.default_power, scl.presence_input_id}
      )
    )
  end

  # A LiveView that raises takes the test process down with it unless exits are trapped.
  defp click_and_catch(view, selector) do
    Process.flag(:trap_exit, true)

    try do
      {:ok, view |> element(selector) |> render_click()}
    catch
      kind, reason -> {kind, reason}
    end
  end

  defp crash_summary({:ok, _html}), do: "no crash"

  defp crash_summary({kind, reason}),
    do: "#{kind}: #{reason |> inspect(limit: 8, printable_limit: 200) |> String.slice(0, 400)}"

  describe "scene editor: Follow Presence lights whose Presence Input was deleted" do
    setup do
      area = insert_area("Hall")
      light = insert_light(area, insert_hue_bridge(), "Hall Lamp")

      {:ok, state} =
        Scenes.create_manual_light_state("Warm", %{"brightness" => "55", "temperature" => "3000"})

      {:ok, input} = PresenceInputs.create_input(area.id, %{name: "Hall Motion"})

      scene =
        insert_scene(area, "Evening", [light], state,
          light_defaults: %{light.id => :follow_presence},
          light_presence_inputs: %{light.id => input.id}
        )

      # The state an install can already hold: the input was deleted on the Areas page, the
      # foreign key nilified the scene row, and the light stayed on the Follow Presence
      # policy. The row is removed with `Repo.delete!` and not `PresenceInputs.delete_input/1`
      # because BH-SCN-8 makes that function refuse this delete; rows left by earlier
      # deletes still have to open and save.
      Repo.delete!(input)
      assert scene_light_rows(scene) == [{light.id, :follow_presence, nil}]

      {:ok, area: area, light: light, scene: scene}
    end

    test "saving the scene keeps the editor open", %{conn: conn, area: area, scene: scene} do
      {:ok, view, html} = live(conn, "/areas/#{area.id}/scenes/#{scene.id}/edit")
      assert html =~ "Edit Scene"
      assert html =~ "Hall Lamp"

      result = click_and_catch(view, "button[phx-click='save_scene']")

      assert Process.alive?(view.pid),
             "saving an untouched scene crashed the editor (#{crash_summary(result)})"

      assert {:ok, _html} = result
    end

    test "a clone whose components cannot be saved leaves no scene behind", %{
      conn: conn,
      area: area,
      scene: scene
    } do
      {:ok, view, html} = live(conn, "/areas/#{area.id}/scenes/new?clone_scene_id=#{scene.id}")
      assert html =~ "Add Scene"
      assert Repo.all(from(s in Scene, select: s.name)) == ["Evening"]

      _result = click_and_catch(view, "button[phx-click='save_scene']")

      scenes_with_component_counts =
        Repo.all(
          from(s in Scene,
            left_join: sc in SceneComponent,
            on: sc.scene_id == s.id,
            group_by: s.id,
            order_by: s.id,
            select: {s.name, count(sc.id)}
          )
        )

      # Either the clone saved with its component or it was not created at all. A scene
      # row with no components is the leftover of a save that died half way.
      refute Enum.any?(scenes_with_component_counts, fn {_name, count} -> count == 0 end),
             "a scene with no components was left behind: #{inspect(scenes_with_component_counts)}"
    end
  end

  describe "scene editor: something a component references is deleted in another tab" do
    setup do
      area = insert_area("Studio")
      bridge = insert_hue_bridge()
      lamp = insert_light(area, bridge, "Lamp")
      ceiling = insert_light(area, bridge, "Ceiling")

      {:ok, state} =
        Scenes.create_manual_light_state("Warm", %{"brightness" => "55", "temperature" => "3000"})

      {:ok, area: area, lamp: lamp, ceiling: ceiling, state: state}
    end

    test "saving after one of the scene's lights was deleted keeps the editor open", %{
      conn: conn,
      area: area,
      lamp: lamp,
      ceiling: ceiling,
      state: state
    } do
      scene = insert_scene(area, "Evening", [lamp, ceiling], state)
      {:ok, view, html} = live(conn, "/areas/#{area.id}/scenes/#{scene.id}/edit")
      assert html =~ "Ceiling"

      Repo.delete!(ceiling)

      result = click_and_catch(view, "button[phx-click='save_scene']")

      assert Process.alive?(view.pid),
             "saving after a light was deleted crashed the editor (#{crash_summary(result)})"
    end

    test "saving after the scene's Presence Input was deleted keeps the editor open", %{
      conn: conn,
      area: area,
      lamp: lamp,
      ceiling: ceiling,
      state: state
    } do
      # One light keeps the fixture small; the builder needs every Area light assigned.
      Repo.delete!(ceiling)
      {:ok, input} = PresenceInputs.create_input(area.id, %{name: "Motion"})

      scene =
        insert_scene(area, "Evening", [lamp], state,
          light_defaults: %{lamp.id => :follow_presence},
          light_presence_inputs: %{lamp.id => input.id}
        )

      {:ok, view, html} = live(conn, "/areas/#{area.id}/scenes/#{scene.id}/edit")
      assert html =~ "Follow Presence"

      # The open editor now holds the id of an input that no longer exists. `Repo.delete!`
      # and not `PresenceInputs.delete_input/1`: BH-SCN-8 makes that function refuse while
      # a saved scene follows the input.
      Repo.delete!(input)

      result = click_and_catch(view, "button[phx-click='save_scene']")

      assert Process.alive?(view.pid),
             "saving after the Presence Input was deleted crashed the editor (#{crash_summary(result)})"
    end

    # Verified fine, kept as the control for the two tests above: a light state deleted in
    # another tab (possible while the open editor has not saved it into a component yet)
    # comes back as an ordinary validation error.
    test "control: saving after the selected light state was deleted shows an error", %{
      conn: conn,
      area: area,
      lamp: lamp,
      ceiling: ceiling,
      state: state
    } do
      {:ok, view, _html} = live(conn, "/areas/#{area.id}/scenes/new")

      view
      |> form("form[phx-change='select_light_state'][data-component-id='1']", %{
        "component_id" => "1",
        "light_state_id" => Integer.to_string(state.id)
      })
      |> render_change()

      for light <- [lamp, ceiling] do
        view
        |> form("form[phx-change='select_light'][data-component-id='1']", %{
          "light_id" => Integer.to_string(light.id)
        })
        |> render_change()
      end

      view |> form("form[phx-change='update_scene']", %{"name" => "Chill"}) |> render_change()

      {:ok, _} = Scenes.delete_light_state(state.id)

      assert {:ok, html} = click_and_catch(view, "button[phx-click='save_scene']")
      assert html =~ "Each component must use a saved light state"
      assert Repo.aggregate(Scene, :count) == 0
    end
  end

  describe "scene editor: custom activation transition" do
    # New entry point for BH-HAX-10: the scene editor's custom transition has no ceiling
    # either, and the unreadable active-scene row is written by an ordinary Activate click.
    test "a huge custom transition leaves the Area's active scene readable", %{conn: conn} do
      area = insert_area("Studio")
      lamp = insert_light(area, insert_hue_bridge(), "Lamp")

      {:ok, state} =
        Scenes.create_manual_light_state("Warm", %{"brightness" => "55", "temperature" => "3000"})

      scene = insert_scene(area, "Evening", [lamp], state)
      {:ok, view, _html} = live(conn, "/areas/#{area.id}/scenes/#{scene.id}/edit")

      view
      |> form("form[phx-change='update_scene']", %{"activation_transition_mode" => "custom"})
      |> render_change()

      html =
        view
        |> form("form[phx-change='update_scene']", %{
          "activation_transition_mode" => "custom",
          "activation_transition_value" => "1000000000000",
          "activation_transition_unit" => "minutes"
        })
        |> render_change()

      assert html =~ ~s(value="1000000000000")

      assert {:ok, _html} = click_and_catch(view, "button[phx-click='save_scene']")
      _ = click_and_catch(view, "#scene-toggle-activation")

      readable =
        try do
          {:ok, ActiveScenes.get_for_area(area.id)}
        rescue
          error -> {:raised, error}
        end

      assert {:ok, _active_scene_or_nil} = readable
    end
  end

  describe "a scene that still lists a light which moved to another Area" do
    setup do
      {:ok, agent} = start_supervised({Agent, fn -> [] end}, id: {:web2_actions, self()})

      dispatch_fun = fn action ->
        Agent.update(agent, fn actions -> actions ++ [action] end)
        :ok
      end

      server = {:global, {:web2_executor, self()}}

      {:ok, _pid} =
        start_supervised(
          {Executor, name: server, dispatch_fun: dispatch_fun, bridge_rate_fun: fn _ -> 10 end}
        )

      original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
      original_server = Application.get_env(:hueworks, :control_executor_server)
      Application.put_env(:hueworks, :control_executor_enabled, true)
      Application.put_env(:hueworks, :control_executor_server, server)

      on_exit(fn ->
        restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
        restore_app_env(:hueworks, :control_executor_server, original_server)
      end)

      kitchen = insert_area("Kitchen")
      den = insert_area("Den")
      bridge = insert_hue_bridge()
      stay = insert_light(kitchen, bridge, "Counter")
      mover = insert_light(kitchen, bridge, "Floor Lamp")

      {:ok, bright} =
        Scenes.create_manual_light_state("Bright", %{
          "brightness" => "55",
          "temperature" => "3000"
        })

      scene = insert_scene(kitchen, "Cook", [stay, mover], bright)
      State.put(:light, stay.id, %{power: :off})
      State.put(:light, mover.id, %{power: :off})

      # The floor lamp is carried to the Den and reassigned there. Nothing removes it from
      # the Kitchen scene.
      mover |> Ecto.Changeset.change(area_id: den.id) |> Repo.update!()
      assert Enum.map(scene_light_rows(scene), &elem(&1, 0)) == [stay.id, mover.id]

      {:ok, :activated, _scene, _diff, _updated} = Scenes.toggle_activation(scene.id, :bug_hunt)
      drain_executor(server)

      # Control: the Kitchen plan dispatches only the light that is still in the Kitchen.
      stay_id = stay.id

      assert [{:light, ^stay_id, %{power: :on, brightness: 55, kelvin: 3000}}] =
               take_actions(agent)

      State.put(:light, stay.id, %{power: :on, brightness: 55, kelvin: 3000})

      # The Den has no active scene, so a manual change to the lamp is allowed and dispatched.
      manual = %{power: :on, brightness: 30, kelvin: 2700}
      assert {:ok, _diff} = ManualControl.apply_updates(den.id, [mover.id], manual)
      drain_executor(server)
      mover_id = mover.id
      assert [{:light, ^mover_id, ^manual}] = take_actions(agent)
      State.put(:light, mover.id, manual)
      assert DesiredState.get(:light, mover.id) == manual

      # A poll well after the activation fade, so the Kitchen scene is not deferred.
      CircadianPoller.run_tick(DateTime.add(DateTime.utc_now(), 2, :hour))
      drain_executor(server)

      # Control: the Kitchen tick still sends nothing to the lamp.
      assert take_actions(agent) == []

      {:ok, agent: agent, server: server, den: den, mover: mover, manual: manual}
    end

    test "the old Area's scene tick leaves the light's desired state alone", %{
      mover: mover,
      manual: manual
    } do
      assert DesiredState.get(:light, mover.id) == manual
    end

    test "a later manual temperature change keeps the brightness the light has", %{
      agent: agent,
      server: server,
      den: den,
      mover: mover
    } do
      assert {:ok, _diff} = ManualControl.apply_updates(den.id, [mover.id], %{kelvin: 2500})
      drain_executor(server)

      mover_id = mover.id
      assert [{:light, ^mover_id, sent}] = take_actions(agent)
      assert sent[:kelvin] == 2500

      # The lamp is at 30%. The Kitchen scene's 55% must not ride along.
      assert Map.get(sent, :brightness, 30) == 30
    end
  end

  describe "BH-WEB2-6: a scene leaves out lights that are disabled or linked as duplicates" do
    # Ian, 2026-11-29. The scene builder already refuses to offer such lights; this is the
    # run-time half, for lights that changed after the scene was authored.
    test "activation sets state only for the scene's usable lights" do
      area = insert_area("Kitchen")
      bridge = insert_hue_bridge()
      usable = insert_light(area, bridge, "Counter")
      disabled = insert_light(area, bridge, "Pantry")
      main = insert_light(area, bridge, "Table")
      duplicate = insert_light(area, bridge, "Table (second bridge)")

      {:ok, half} = Scenes.create_light_state("Half", :manual, %{"brightness" => 50})
      scene = insert_scene(area, "Evening", [usable, disabled, duplicate], half)

      # After the scene was authored, one light is disabled and one is linked to another.
      disabled |> Ecto.Changeset.change(enabled: false) |> Repo.update!()
      assert {:ok, _linked} = Hueworks.Lights.update_link(duplicate, main.id)

      assert {:ok, _diff, _updated} = Scenes.activate_scene(scene.id)

      # Control: the usable light takes the scene's state.
      assert %{power: :on, brightness: 50} = DesiredState.get(:light, usable.id)

      assert DesiredState.get(:light, disabled.id) == nil
      assert DesiredState.get(:light, duplicate.id) == nil
    end
  end

  describe "light state editor" do
    # The scene save path refuses a manual color state on a light without color
    # (`Scenes.Components.validate_component_targets/2`). Switching the state's mode
    # afterwards reaches the same combination through the other door.
    test "switching a manual state to color is refused while a scene uses it on a light without color",
         %{conn: conn} do
      area = insert_area("Kitchen")
      plain = insert_light(area, insert_hue_bridge(), "Plain White", %{supports_color: false})

      {:ok, warm} =
        Scenes.create_manual_light_state("Warm", %{"brightness" => "55", "temperature" => "3000"})

      {:ok, blue} =
        Scenes.create_manual_light_state("Blue", %{
          "mode" => "color",
          "hue" => "240",
          "saturation" => "100",
          "brightness" => "80"
        })

      scene = insert_scene(area, "Cook", [plain], warm)

      # Control: the rule exists and the scene save path enforces it.
      assert {:error, :invalid_color_targets} =
               Scenes.replace_scene_components(scene, [
                 %{name: "C", light_ids: [plain.id], light_state_id: Integer.to_string(blue.id)}
               ])

      {:ok, view, _html} = live(conn, "/config/light-states/#{warm.id}/edit")
      render_change(view, "update_form", %{"mode" => "color"})

      view
      |> form("form[phx-submit='save']", %{
        "mode" => "color",
        "hue" => "240",
        "saturation" => "100",
        "brightness" => "80"
      })
      |> render_submit()

      assert LightState.manual_mode(Repo.get!(LightState, warm.id)) == :temperature
    end

    # `sunset_offset` has no upper limit, and the editor's event-order check does not count
    # "no sunset before solar midnight" as an order problem.
    test "a circadian state the editor saves can be evaluated in the evening", %{conn: conn} do
      Repo.delete_all(AppSetting)

      {:ok, _settings} =
        AppSettings.upsert_global(%{
          latitude: 40.0,
          longitude: -74.0,
          timezone: "America/New_York"
        })

      evening = ~U[2026-06-21 23:00:00Z]

      # Control: a one-hour offset saves through the same form and evaluates.
      assert {:ok, %LightState{} = control} = save_circadian_state(conn, "Late", "3600")
      assert {:ok, _} = evaluate(control, evening)

      case save_circadian_state(conn, "Very late", "36000") do
        {:refused, html} ->
          # Refusing the value is a correct outcome.
          assert html =~ "sunset"

        {:ok, %LightState{} = state} ->
          assert {:ok, _targets} = evaluate(state, evening)
      end
    end
  end

  defp save_circadian_state(conn, name, sunset_offset) do
    {:ok, view, _html} = live(conn, "/config/light-states/new/circadian")
    render_change(view, "update_form", %{"override_sunset_timing" => "true"})

    html =
      view
      |> form("form[phx-submit='save']", %{"name" => name, "sunset_offset" => sunset_offset})
      |> render_submit()

    case Repo.one(from(ls in LightState, where: ls.name == ^name)) do
      nil -> {:refused, html}
      state -> {:ok, state}
    end
  end

  defp evaluate(%LightState{} = state, %DateTime{} = now) do
    Circadian.calculate(LightState.circadian_config(state), AppSettings.solar_config(), now)
  end

  defp take_actions(agent) do
    agent
    |> Agent.get_and_update(fn actions -> {actions, []} end)
    |> Enum.map(&{&1.type, &1.id, &1.desired})
  end

  defp drain_executor(server, attempts \\ 5)
  defp drain_executor(_server, 0), do: :ok

  defp drain_executor(server, attempts) do
    if Enum.all?(Map.values(Executor.stats(server).queues), &(&1 == 0)) do
      :ok
    else
      Executor.tick(server, force: true)
      drain_executor(server, attempts - 1)
    end
  end
end
