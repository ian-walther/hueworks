defmodule HueworksWeb.ControlLiveTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog

  alias Hueworks.Repo
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.ManualBaseline
  alias Hueworks.Control.State
  alias Hueworks.Schemas.{ActiveScene, Group, GroupLight, Light, LightState, Area}
  alias Hueworks.Scenes

  setup do
    original_modules = Application.get_env(:hueworks, :control_state_bootstrap_modules)
    original_runtime_io = Application.get_env(:hueworks, :runtime_io_disabled)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_state_bootstrap_modules, original_modules)
      restore_app_env(:hueworks, :runtime_io_disabled, original_runtime_io)
    end)

    :ok
  end

  defp insert_area(name \\ "Studio") do
    Repo.insert!(%Area{name: name, metadata: %{}})
  end

  defp insert_bridge do
    insert_bridge!(%{
      type: :hue,
      name: "Hue Bridge",
      host: "10.0.0.230",
      credentials: %{"api_key" => "key"},
      import_complete: false,
      enabled: true
    })
  end

  defp insert_light(area, bridge, attrs) do
    defaults = %{
      name: "Light",
      source: :hue,
      source_id: Integer.to_string(System.unique_integer([:positive])),
      bridge_id: bridge.id,
      area_id: area.id,
      metadata: %{}
    }

    attrs = Map.merge(defaults, attrs)
    attrs = Map.put(attrs, :display_name, Map.get(attrs, :display_name) || attrs.name)

    Repo.insert!(struct(Light, attrs))
  end

  defp insert_group(area, bridge, attrs) do
    defaults = %{
      name: "Group",
      source: :hue,
      source_id: Integer.to_string(System.unique_integer([:positive])),
      bridge_id: bridge.id,
      area_id: area.id,
      metadata: %{}
    }

    attrs = Map.merge(defaults, attrs)
    attrs = Map.put(attrs, :display_name, Map.get(attrs, :display_name) || attrs.name)

    Repo.insert!(struct(Group, attrs))
  end

  defp insert_group_light(group, light) do
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
  end

  defp eventually(fun, attempts \\ 20)

  defp eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(25)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false

  test "empty control page points a new installation to bridge setup", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/control")

    assert html =~ "Nothing to control yet"
    assert html =~ ~s(href="/config/bridges/new")
    assert html =~ "Add bridge"
  end

  test "control page explains verification mode when runtime I/O is disabled", %{conn: conn} do
    Application.put_env(:hueworks, :runtime_io_disabled, true)

    {:ok, _view, html} = live(conn, "/control")

    assert html =~ "Verification mode"
    assert html =~ "Physical lighting changes are disabled"
  end

  test "control page renders area cards with scenes and recursive collapsed controls", %{
    conn: conn
  } do
    area = insert_area("Main Floor")
    bridge = insert_bridge()
    upper_left = insert_light(area, bridge, %{name: "Upper Left"})
    upper_right = insert_light(area, bridge, %{name: "Upper Right"})
    lower_left = insert_light(area, bridge, %{name: "Lower Left"})
    loose = insert_light(area, bridge, %{name: "Loose Lamp"})
    all = insert_group(area, bridge, %{name: "All Cabinet"})
    upper = insert_group(area, bridge, %{name: "Upper Cabinet"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

    Enum.each([upper_left, upper_right, lower_left], &insert_group_light(all, &1))
    Enum.each([upper_left, upper_right], &insert_group_light(upper, &1))

    {:ok, view, html} = live(conn, "/control")

    assert html =~ "Control"
    assert html =~ "Choose an Area scene"
    refute html =~ "Choose a area scene"
    assert has_element?(view, "#control-area-#{area.id}", "Main Floor")

    assert has_element?(
             view,
             "button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']",
             "Activate"
           )

    assert has_element?(view, "#control-area-#{area.id}-group-#{all.id}", "All Cabinet")

    refute has_element?(
             view,
             "#control-area-#{area.id}-group-#{all.id} #control-area-#{area.id}-group-#{upper.id}"
           )

    assert has_element?(
             view,
             "button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{loose.id}']"
           )

    view
    |> element(
      "button[phx-click='toggle_group_expanded'][phx-value-area_id='#{area.id}'][phx-value-group_id='#{all.id}']"
    )
    |> render_click()

    assert has_element?(
             view,
             "#control-area-#{area.id}-group-#{all.id} #control-area-#{area.id}-group-#{upper.id}"
           )

    refute has_element?(view, "#control-area-#{area.id}-group-#{all.id}-light-#{upper_left.id}")

    view
    |> element(
      "button[phx-click='toggle_group_expanded'][phx-value-area_id='#{area.id}'][phx-value-group_id='#{upper.id}']"
    )
    |> render_click()

    assert has_element?(view, "#control-area-#{area.id}-group-#{upper.id}-light-#{upper_left.id}")
  end

  test "control page activates and deactivates scenes", %{conn: conn} do
    area = insert_area()
    {:ok, scene} = Scenes.create_scene(%{name: "Chill", area_id: area.id})

    {:ok, view, _html} = live(conn, "/control")

    view
    |> element("button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']")
    |> render_click()

    assert has_element?(
             view,
             "button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']",
             "Deactivate"
           )

    assert Repo.get_by!(ActiveScene, area_id: area.id).scene_id == scene.id

    view
    |> element("button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']")
    |> render_click()

    assert has_element?(
             view,
             "button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']",
             "Activate"
           )

    refute Repo.get_by(ActiveScene, area_id: area.id)
  end

  test "light control modal is available only when no scene is active", %{conn: conn} do
    area = insert_area()
    bridge = insert_bridge()

    light =
      insert_light(area, bridge, %{
        name: "Lamp",
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Chill", area_id: area.id})
    {:ok, light_state} = Scenes.create_manual_light_state("Chill Level", %{"brightness" => "50"})

    # The scene covers the light, so it owns the light's levels while active.
    {:ok, _components} =
      Scenes.replace_scene_components(scene, [
        %{name: "Chill", light_ids: [light.id], light_state_id: to_string(light_state.id)}
      ])

    {:ok, view, _html} = live(conn, "/control")

    assert has_element?(
             view,
             "button[phx-click='open_light_control'][phx-value-id='#{light.id}']",
             "Control"
           )

    view
    |> element("button[phx-click='open_light_control'][phx-value-id='#{light.id}']")
    |> render_click()

    assert has_element?(view, "#control-light-modal-#{light.id}", "Lamp")
    assert has_element?(view, "#control-light-brightness-#{light.id}")
    assert has_element?(view, "#control-light-temp-#{light.id}")
    assert has_element?(view, "#control-light-hue-#{light.id}")
    assert has_element?(view, "#control-light-saturation-#{light.id}")

    _ =
      render_hook(view, "set_brightness", %{
        "type" => "light",
        "id" => Integer.to_string(light.id),
        "level" => "42"
      })

    # A level sent to a light that is not on switches it on, taking the rest from the
    # manual baseline (BH-SCN-5, BH-SCN-7).
    assert DesiredState.get(:light, light.id) ==
             Map.put(ManualBaseline.power_on_state(), :brightness, 42)

    view
    |> element("button[phx-click='close_light_control']")
    |> render_click()

    refute has_element?(view, "#control-light-modal-#{light.id}")

    {:ok, _active} = Hueworks.ActiveScenes.set_active(scene)

    assert eventually(fn ->
             not has_element?(
               view,
               "button[phx-click='open_light_control'][phx-value-id='#{light.id}']",
               "Control"
             )
           end)
  end

  test "group control modal uses member lights and is scene locked", %{conn: conn} do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge, %{name: "Lamp"})

    group =
      insert_group(area, bridge, %{
        name: "Lamps",
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    insert_group_light(group, light)
    {:ok, scene} = Scenes.create_scene(%{name: "Chill", area_id: area.id})
    {:ok, light_state} = Scenes.create_manual_light_state("Chill Level", %{"brightness" => "50"})

    # The scene covers the group's member, so it owns the group's levels while active.
    {:ok, _components} =
      Scenes.replace_scene_components(scene, [
        %{name: "Chill", light_ids: [light.id], light_state_id: to_string(light_state.id)}
      ])

    {:ok, view, _html} = live(conn, "/control")

    assert has_element?(
             view,
             "#control-area-#{area.id}-group-#{group.id} button[phx-click='open_group_control'][phx-value-id='#{group.id}']",
             "Control"
           )

    view
    |> element("button[phx-click='open_group_control'][phx-value-id='#{group.id}']")
    |> render_click()

    assert has_element?(view, "#control-group-modal-#{group.id}", "Lamps")
    assert has_element?(view, "#control-group-brightness-#{group.id}")
    assert has_element?(view, "#control-group-temp-#{group.id}")
    assert has_element?(view, "#control-group-hue-#{group.id}")
    assert has_element?(view, "#control-group-saturation-#{group.id}")

    _ =
      render_hook(view, "set_brightness", %{
        "type" => "group",
        "id" => Integer.to_string(group.id),
        "level" => "38"
      })

    assert DesiredState.get(:light, light.id) ==
             Map.put(ManualBaseline.power_on_state(), :brightness, 38)

    {:ok, _active} = Hueworks.ActiveScenes.set_active(scene)

    assert eventually(fn ->
             not has_element?(view, "#control-group-modal-#{group.id}") and
               not has_element?(
                 view,
                 "#control-area-#{area.id}-group-#{group.id} button[phx-click='open_group_control'][phx-value-id='#{group.id}']",
                 "Control"
               )
           end)
  end

  test "control page shows and area-controls enabled groups whose member lights are disabled", %{
    conn: conn
  } do
    area = insert_area()
    bridge = insert_bridge()
    disabled_light = insert_light(area, bridge, %{name: "Hidden Lamp", enabled: false})
    group = insert_group(area, bridge, %{name: "Hidden Lamp Group"})
    insert_group_light(group, disabled_light)

    {:ok, view, _html} = live(conn, "/control")

    assert has_element?(view, "#control-area-#{area.id}-group-#{group.id}", "Hidden Lamp Group")
    assert has_element?(view, "#control-area-#{area.id} .hw-stat-list", "1 light")

    refute has_element?(
             view,
             "button[phx-click='toggle_group_expanded'][phx-value-area_id='#{area.id}'][phx-value-group_id='#{group.id}']"
           )

    refute has_element?(
             view,
             "#control-area-#{area.id}-group-#{group.id}-light-#{disabled_light.id}"
           )

    refute has_element?(
             view,
             "button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{disabled_light.id}']"
           )

    html =
      view
      |> element(
        "button[phx-click='toggle_area_power'][phx-value-area_id='#{area.id}'][phx-value-action='off']"
      )
      |> render_click()

    refute html =~ "No lights in area"
    assert DesiredState.get(:light, disabled_light.id) == %{power: :off}
  end

  test "control group power label shows ambiguity from member light state", %{conn: conn} do
    area = insert_area()
    bridge = insert_bridge()
    light_a = insert_light(area, bridge, %{name: "Lamp A"})
    light_b = insert_light(area, bridge, %{name: "Lamp B"})
    group = insert_group(area, bridge, %{name: "Lamps"})
    insert_group_light(group, light_a)
    insert_group_light(group, light_b)

    State.put(:light, light_a.id, %{power: :on})
    State.put(:light, light_b.id, %{power: :off})
    State.put(:group, group.id, %{power: :on})

    {:ok, view, _html} = live(conn, "/control")

    assert has_element?(
             view,
             "#control-area-#{area.id}-group-#{group.id} button[phx-click='toggle'][phx-value-type='group'][phx-value-id='#{group.id}'].hw-button-on",
             "..."
           )
  end

  test "control page reload only rereads the current snapshot", %{conn: conn} do
    Application.put_env(
      :hueworks,
      :control_state_bootstrap_modules,
      [{__MODULE__.RefreshBootstrapStub, self()}]
    )

    {:ok, view, _html} = live(conn, "/control")

    view
    |> element("button[phx-click='refresh']", "Reload")
    |> render_click()

    assert render(view) =~ "Reloaded control snapshot"
    refute_receive {:control_reload_bootstrapped, _pid}, 50
  end

  describe "power commands during a failed circadian calculation" do
    setup do
      area = insert_area()
      bridge = insert_bridge()
      held_lamp = insert_light(area, bridge, %{name: "Held Lamp"})
      manual_lamp = insert_light(area, bridge, %{name: "Manual Lamp"})

      # A zero-width ramp fails the calculation on any date. Saving one is refused, so
      # the row is inserted directly, as a database saved before that refusal holds it.
      held =
        Repo.insert!(%LightState{
          name: "Unavailable",
          type: :circadian,
          config: %LightState.Config{
            override_sunrise_timing: true,
            override_sunset_timing: true,
            sunrise_time: "06:00:00",
            sunset_time: "18:00:00",
            brightness_mode: :linear,
            brightness_mode_time_dark: 0,
            brightness_mode_time_light: 0
          }
        })

      {:ok, manual} =
        Scenes.create_manual_light_state("Bright", %{
          "brightness" => "80",
          "temperature" => "3000"
        })

      {:ok, scene} = Scenes.create_scene(%{name: "Evening Auto", area_id: area.id})

      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "Held", light_ids: [held_lamp.id], light_state_id: to_string(held.id)},
          %{name: "Manual", light_ids: [manual_lamp.id], light_state_id: to_string(manual.id)}
        ])

      {:ok, _active} = Hueworks.ActiveScenes.set_active(scene)

      for lamp <- [held_lamp, manual_lamp] do
        State.put(:light, lamp.id, %{power: :off})
        DesiredState.put(:light, lamp.id, %{power: :off})
      end

      %{area: area, held_lamp: held_lamp, manual_lamp: manual_lamp}
    end

    test "area on does not paint the held light on", %{conn: conn} = context do
      {:ok, view, _html} = live(conn, "/control")

      capture_log(fn ->
        view
        |> element(
          "button[phx-click='toggle_area_power'][phx-value-area_id='#{context.area.id}'][phx-value-action='on']"
        )
        |> render_click()
      end)

      light_state = :sys.get_state(view.pid).socket.assigns.light_state

      assert light_state[context.held_lamp.id][:power] == :off
      assert DesiredState.get(:light, context.held_lamp.id) == %{power: :off}
      assert DesiredState.get(:light, context.manual_lamp.id)[:power] == :on
    end

    test "toggling the held light on leaves it displayed off", %{conn: conn} = context do
      {:ok, view, _html} = live(conn, "/control")

      capture_log(fn ->
        render_click(view, "toggle", %{"type" => "light", "id" => "#{context.held_lamp.id}"})
      end)

      light_state = :sys.get_state(view.pid).socket.assigns.light_state

      assert light_state[context.held_lamp.id][:power] == :off
    end
  end

  defmodule RefreshBootstrapStub do
    def run(sink) do
      send(sink, {:control_reload_bootstrapped, self()})
      :ok
    end
  end
end
