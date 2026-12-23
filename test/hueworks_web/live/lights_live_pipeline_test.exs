defmodule Hueworks.LightsLivePipelineTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.AppSettings
  alias Hueworks.ActiveScenes
  alias Hueworks.Color
  alias Hueworks.Control.{DesiredState, Executor, ManualBaseline, State}
  alias Hueworks.Scenes
  alias Hueworks.Repo
  alias HueworksWeb.LightsLive.Editor

  alias Hueworks.Schemas.{
    Group,
    GroupLight,
    Light,
    Area
  }

  setup do
    actions_id = {:executor_lights_pipeline_actions, self()}
    {:ok, actions_agent} = start_supervised({Agent, fn -> [] end}, id: actions_id)

    dispatch_fun = fn action ->
      Agent.update(actions_agent, fn actions -> actions ++ [action] end)
      :ok
    end

    server = {:global, {:executor_lights_pipeline, self()}}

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

    {:ok, actions_agent: actions_agent, executor_server: server}
  end

  test "empty device workspace points a new installation to bridge setup", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/lights")

    assert html =~ "No devices imported yet"
    assert html =~ ~s(href="/config/bridges/new")
    assert html =~ "Add bridge"
  end

  test "manual light toggle enqueues through desired-state pipeline without direct state mutation",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Studio"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.80",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Desk Lamp",
        display_name: "Desk Lamp",
        source: :hue,
        source_id: "light-1",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    clear_light_states(light.id)

    {:ok, view, _html} = live(conn, "/lights")
    refute render(view) =~ "ON light Desk Lamp"

    view
    |> element("button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{light.id}']")
    |> render_click()

    assert render(view) =~ "ON light Desk Lamp"

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{
               type: :light,
               id: light_id,
               desired: %{power: :on, brightness: 100, kelvin: 3000}
             }
           ] = actions

    assert light_id == light.id
    assert DesiredState.get(:light, light.id) == %{power: :on, brightness: 100, kelvin: 3000}

    assert State.get(:light, light.id) == nil
  end

  test "manual group temperature change enqueues planner output and updates desired for member lights",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.81",
        credentials: %{"api_key" => "test"}
      })

    light_a =
      Repo.insert!(%Light{
        name: "Kitchen A",
        display_name: "Kitchen A",
        source: :hue,
        source_id: "light-a",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    light_b =
      Repo.insert!(%Light{
        name: "Kitchen B",
        display_name: "Kitchen B",
        source: :hue,
        source_id: "light-b",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    group =
      Repo.insert!(%Group{
        name: "Kitchen Group",
        display_name: "Kitchen Group",
        source: :hue,
        source_id: "group-kitchen",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    clear_light_states(light_a.id)
    clear_light_states(light_b.id)

    {:ok, view, _html} = live(conn, "/lights")

    _ =
      render_hook(view, "set_color_temp", %{
        "type" => "group",
        "id" => Integer.to_string(group.id),
        "kelvin" => "2400"
      })

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{
               type: :group,
               id: group_id,
               desired: %{kelvin: 2400}
             }
           ] = actions

    assert group_id == group.id
    # A level sent to lights that are not on switches them on, taking the rest from the
    # manual baseline (BH-SCN-5, BH-SCN-7).
    expected = Map.put(ManualBaseline.power_on_state(), :kelvin, 2400)
    assert DesiredState.get(:light, light_a.id) == expected
    assert DesiredState.get(:light, light_b.id) == expected

    physical_group = State.get(:group, group.id)
    assert physical_group[:kelvin] != 2400
  end

  test "manual group toggle replans stale physical members via reconcile diff",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.81",
        credentials: %{"api_key" => "test"}
      })

    light_a =
      Repo.insert!(%Light{
        name: "Kitchen A",
        display_name: "Kitchen A",
        source: :hue,
        source_id: "light-a-reconcile",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    light_b =
      Repo.insert!(%Light{
        name: "Kitchen B",
        display_name: "Kitchen B",
        source: :hue,
        source_id: "light-b-reconcile",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    group =
      Repo.insert!(%Group{
        name: "Kitchen Group",
        display_name: "Kitchen Group",
        source: :hue,
        source_id: "group-kitchen-reconcile",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    _ = DesiredState.put(:light, light_a.id, %{power: :on})
    _ = DesiredState.put(:light, light_b.id, %{power: :on})
    _ = State.put(:light, light_a.id, %{power: :off})
    _ = State.put(:light, light_b.id, %{power: :on})
    # The group's own stored state reads off, so the toggle sends "on". With no stored state
    # the button would be drawn from the members (BH-WEB1-6), and one member is on.
    _ = State.put(:group, group.id, %{power: :off})

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("button[phx-click='toggle'][phx-value-type='group'][phx-value-id='#{group.id}']")
    |> render_click()

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    # Both members' desired state already says on, so "on" leaves it alone (BH-SCN-6).
    # The member observed off is still planned again; the group carries the bare power-on,
    # which the member that is on already matches.
    assert [
             %{
               type: :group,
               id: group_id,
               desired: desired
             }
           ] = actions

    assert desired == %{power: :on}
    assert group_id == group.id
    assert DesiredState.get(:light, light_a.id) == %{power: :on}
    assert DesiredState.get(:light, light_b.id) == %{power: :on}
  end

  test "manual light toggle can be used repeatedly without reload",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Office"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.82",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Office Lamp",
        display_name: "Office Lamp",
        source: :hue,
        source_id: "light-office",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    clear_light_states(light.id)

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{light.id}']")
    |> render_click()

    drain_executor(executor_server)

    view
    |> element("button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{light.id}']")
    |> render_click()

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{
               type: :light,
               id: first_id,
               desired: %{power: :on, brightness: 100, kelvin: 3000}
             },
             %{type: :light, id: second_id, desired: %{power: :off}}
           ] = actions

    assert first_id == light.id
    assert second_id == light.id
    assert DesiredState.get(:light, light.id) == %{power: :off}
  end

  test "manual temperature changes are disabled and rejected while a scene is active",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Scene Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.88",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Scene Lamp",
        display_name: "Scene Lamp",
        source: :hue,
        source_id: "scene-lamp",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})
    {:ok, light_state} = Scenes.create_manual_light_state("Evening Warm", %{"brightness" => "60"})

    {:ok, _components} =
      Scenes.replace_scene_components(scene, [
        %{name: "Lamp", light_ids: [light.id], light_state_id: to_string(light_state.id)}
      ])

    {:ok, _} = ActiveScenes.set_active(scene)

    {:ok, view, html} = live(conn, "/lights")
    {:ok, document} = Floki.parse_document(html)

    assert Floki.find(document, "#light-level-#{light.id}[disabled]") != []
    assert Floki.find(document, "#light-temp-#{light.id}[disabled]") != []
    assert Floki.find(document, "#light-hue-#{light.id}[disabled]") != []
    assert Floki.find(document, "#light-saturation-#{light.id}[disabled]") != []

    _ =
      render_hook(view, "set_color_temp", %{
        "type" => "light",
        "id" => Integer.to_string(light.id),
        "kelvin" => "2400"
      })

    drain_executor(executor_server)

    assert render(view) =~
             "Brightness, temperature, and color are read-only while a scene is active. Deactivate the scene to adjust them manually."

    assert Agent.get(actions_agent, & &1) == []
    assert DesiredState.get(:light, light.id) == nil
  end

  test "lights page updates manual control disabled state when active scene changes live", %{
    conn: conn
  } do
    area = Repo.insert!(%Area{name: "Live Scene Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.98",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Live Scene Lamp",
        display_name: "Live Scene Lamp",
        source: :hue,
        source_id: "live-scene-lamp",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_color: true,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

    {:ok, light_state} =
      Scenes.create_manual_light_state("Evening Level", %{"brightness" => "50"})

    # The scene covers the light, so it owns the light's levels while active.
    {:ok, _components} =
      Scenes.replace_scene_components(scene, [
        %{name: "Evening", light_ids: [light.id], light_state_id: to_string(light_state.id)}
      ])

    {:ok, view, _html} = live(conn, "/lights")

    refute has_element?(view, "#light-level-#{light.id}[disabled]")
    refute has_element?(view, "#light-temp-#{light.id}[disabled]")
    refute has_element?(view, "#light-hue-#{light.id}[disabled]")
    refute has_element?(view, "#light-saturation-#{light.id}[disabled]")

    {:ok, _} = ActiveScenes.set_active(scene)

    assert eventually(fn ->
             has_element?(view, "#light-level-#{light.id}[disabled]") and
               has_element?(view, "#light-temp-#{light.id}[disabled]") and
               has_element?(view, "#light-hue-#{light.id}[disabled]") and
               has_element?(view, "#light-saturation-#{light.id}[disabled]")
           end)

    :ok = ActiveScenes.clear_for_area(area.id)

    assert eventually(fn ->
             not has_element?(view, "#light-level-#{light.id}[disabled]") and
               not has_element?(view, "#light-temp-#{light.id}[disabled]") and
               not has_element?(view, "#light-hue-#{light.id}[disabled]") and
               not has_element?(view, "#light-saturation-#{light.id}[disabled]")
           end)
  end

  test "manual light color change enqueues xy desired state and powers the light on",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Color Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.91",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Color Lamp",
        display_name: "Color Lamp",
        source: :hue,
        source_id: "color-lamp",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_color: true
      })

    clear_light_states(light.id)

    {:ok, view, _html} = live(conn, "/lights")

    _ =
      render_hook(view, "set_color", %{
        "type" => "light",
        "id" => Integer.to_string(light.id),
        "hue" => "210",
        "saturation" => "60"
      })

    drain_executor(executor_server)

    {expected_x, expected_y} = Color.hs_to_xy(210, 60)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{
               type: :light,
               id: light_id,
               desired: %{power: :on, x: actual_x, y: actual_y}
             }
           ] = actions

    assert light_id == light.id
    assert_in_delta actual_x, expected_x, 0.0001
    assert_in_delta actual_y, expected_y, 0.0001

    # The light was not on, so it takes the baseline brightness; the color replaces the
    # baseline temperature (BH-SCN-7).
    %{brightness: baseline_brightness} = ManualBaseline.on_state()

    assert DesiredState.get(:light, light.id) == %{
             power: :on,
             brightness: baseline_brightness,
             x: expected_x,
             y: expected_y
           }
  end

  test "manual power-on while a circadian scene is active immediately reapplies circadian values for only that light",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Bedroom"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.84",
        credentials: %{"api_key" => "test"}
      })

    light_a =
      Repo.insert!(%Light{
        name: "Bed Left",
        display_name: "Bed Left",
        source: :hue,
        source_id: "bed-left",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    light_b =
      Repo.insert!(%Light{
        name: "Bed Right",
        display_name: "Bed Right",
        source: :hue,
        source_id: "bed-right",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, state} =
      Scenes.create_light_state("Circadian", :circadian, %{
        "override_sunrise_timing" => true,
        "override_sunset_timing" => true,
        "sunrise_time" => "06:00:00",
        "sunset_time" => "18:00:00",
        "min_brightness" => 90,
        "max_brightness" => 90,
        "min_color_temp" => 5000,
        "max_color_temp" => 5000
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Circadian", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Circadian Component",
          light_ids: [light_a.id, light_b.id],
          light_state_id: to_string(state.id)
        }
      ])

    {:ok, _} = ActiveScenes.set_active(scene)

    {:ok, _} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.0060,
        timezone: "Etc/UTC"
      })

    _ = DesiredState.put(:light, light_a.id, %{power: :off})
    _ = DesiredState.put(:light, light_b.id, %{power: :off})
    _ = State.put(:light, light_a.id, %{power: :off})
    _ = State.put(:light, light_b.id, %{power: :off})

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{light_a.id}']")
    |> render_click()

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{type: :light, id: light_id, desired: %{power: :on, brightness: 90, kelvin: 5000}}
           ] = actions

    assert light_id == light_a.id
    assert DesiredState.get(:light, light_a.id) == %{power: :on, brightness: 90, kelvin: 5000}
    assert DesiredState.get(:light, light_b.id) == %{power: :off}
  end

  test "manual power-on for a default-off scene light sends one on action with scene state",
       %{
         conn: conn,
         actions_agent: actions_agent,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Den"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.89",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Reading Lamp",
        display_name: "Reading Lamp",
        source: :hue,
        source_id: "reading-lamp",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, state} =
      Scenes.create_light_state("Soft", :manual, %{
        "brightness" => "42",
        "temperature" => "3100"
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Evening Component",
          light_ids: [light.id],
          light_state_id: to_string(state.id),
          light_defaults: %{light.id => :default_off}
        }
      ])

    {:ok, _} = ActiveScenes.set_active(scene)

    _ = DesiredState.put(:light, light.id, %{power: :off})
    _ = State.put(:light, light.id, %{power: :off})

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("button[phx-click='toggle'][phx-value-type='light'][phx-value-id='#{light.id}']")
    |> render_click()

    drain_executor(executor_server)

    actions = Agent.get(actions_agent, & &1)

    assert [
             %{type: :light, id: light_id, desired: %{power: :on, brightness: 42, kelvin: 3100}}
           ] = actions

    assert light_id == light.id
    assert DesiredState.get(:light, light.id) == %{power: :on, brightness: 42, kelvin: 3100}
  end

  test "group/light filter prefs persist across page reload", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Studio"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.91",
        credentials: %{"api_key" => "test"}
      })

    Repo.insert!(%Light{
      name: "Desk Lamp",
      source: :hue,
      source_id: "filter-light",
      bridge_id: bridge.id,
      area_id: area.id
    })

    session_id = Ecto.UUID.generate()
    conn = Plug.Test.init_test_session(conn, %{"filter_session_id" => session_id})

    {:ok, view, _html} = live(conn, "/lights")
    first_session_id = :sys.get_state(view.pid).socket.assigns.filter_session_id
    assert first_session_id == session_id

    view
    |> element("form[phx-change='set_group_filter']")
    |> render_change(%{"group_filter" => "z2m"})

    view
    |> element("form[phx-change='set_light_filter']")
    |> render_change(%{"light_filter" => "hue"})

    {:ok, view_reloaded, html_reloaded} = live(conn, "/lights")
    reloaded_session_id = :sys.get_state(view_reloaded.pid).socket.assigns.filter_session_id
    assert first_session_id == reloaded_session_id

    assert html_reloaded =~ ~r/<option value="z2m" selected(?:="selected")?>Z2M<\/option>/
    assert html_reloaded =~ ~r/<option value="hue" selected(?:="selected")?>Hue<\/option>/
  end

  test "z2m light edit modal shows actual kelvin override fields", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Dining"})

    bridge =
      insert_bridge!(%{
        name: "Z2M Bridge",
        type: :z2m,
        host: "192.168.1.83",
        credentials: %{"broker_port" => 1883}
      })

    light =
      Repo.insert!(%Light{
        name: "Dining Strip",
        display_name: "Dining Strip",
        source: :z2m,
        source_id: "dining.strip",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()

    rendered = render(view)

    assert rendered =~ "Actual min kelvin"
    assert rendered =~ "Actual max kelvin"
  end

  test "a native report replaces the last simulated temperature at the crossover",
       %{
         conn: conn,
         executor_server: executor_server
       } do
    area = Repo.insert!(%Area{name: "Media"})
    profile = insert_warm_profile!(2000, 2700)

    bridge =
      insert_bridge!(%{
        name: "Z2M Bridge",
        type: :z2m,
        host: "192.168.1.88",
        credentials: %{"broker_port" => 1883}
      })

    light =
      Repo.insert!(%Light{
        name: "TV Cabinet",
        display_name: "TV Cabinet",
        source: :z2m,
        source_id: "tv.cabinet",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        supports_color: true,
        reported_min_kelvin: 2288,
        reported_max_kelvin: 6500,
        extended_warm_profile_id: profile.id
      })

    clear_light_states(light.id)

    {:ok, view, _html} = live(conn, "/lights")

    rendered = render(view)
    assert rendered =~ "TV Cabinet"
    assert rendered =~ "4250K"

    _ =
      render_hook(view, "set_color_temp", %{
        "type" => "light",
        "id" => Integer.to_string(light.id),
        "kelvin" => "2000"
      })

    drain_executor(executor_server)

    assert render(view) =~ "2000K"

    send(view.pid, {:control_state, :light, light.id, %{kelvin: 2700}})

    assert render(view) =~ "2700K"
  end

  test "light edit modal title uses display_name when present", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Living Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.85",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "living.area.floor_lamp",
        display_name: "Floor Lamp",
        source: :hue,
        source_id: "floor-lamp",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()

    assert has_element?(view, "div.hw-modal h3", "Floor Lamp")
    refute has_element?(view, "div.hw-modal h3", "living.area.floor_lamp")
  end

  test "light edit modal can link a light to another light", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Mixed Bridge",
        type: :ha,
        host: "192.168.1.86",
        credentials: %{"token" => "test"}
      })

    target =
      Repo.insert!(%Light{
        name: "kitchen.target",
        display_name: "Kitchen Target",
        source: :caseta,
        source_id: "caseta-1",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light =
      Repo.insert!(%Light{
        name: "kitchen.duplicate",
        display_name: "Kitchen Duplicate",
        source: :ha,
        source_id: "light.kitchen_duplicate",
        bridge_id: bridge.id,
        area_id: area.id
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()

    assert has_element?(view, "button[phx-click='show_link_selector']", "Link to another light")
    refute has_element?(view, "select[name='canonical_light_id']")

    view
    |> element("button[phx-click='show_link_selector']")
    |> render_click()

    assert has_element?(view, "select[name='canonical_light_id']")
    assert render(view) =~ "Kitchen Target"

    view
    |> element("form[phx-submit='save_edit_fields']")
    |> render_submit(%{"canonical_light_id" => Integer.to_string(target.id)})

    assert Repo.get!(Light, light.id).canonical_light_id == target.id
  end

  test "light edit modal cannot link a canonical root with dependents", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Mixed Bridge",
        type: :ha,
        host: "192.168.1.87",
        credentials: %{"token" => "test"}
      })

    target =
      Repo.insert!(%Light{
        name: "kitchen.target",
        display_name: "Kitchen Target",
        source: :caseta,
        source_id: "caseta-1",
        bridge_id: bridge.id,
        area_id: area.id
      })

    root =
      Repo.insert!(%Light{
        name: "kitchen.root",
        display_name: "Kitchen Root",
        source: :hue,
        source_id: "hue-root",
        bridge_id: bridge.id,
        area_id: area.id
      })

    dependent =
      Repo.insert!(%Light{
        name: "kitchen.duplicate",
        display_name: "Kitchen Duplicate",
        source: :ha,
        source_id: "light.kitchen_duplicate",
        bridge_id: bridge.id,
        area_id: area.id,
        canonical_light_id: root.id
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{root.id} button[aria-label='Edit light name']")
    |> render_click()

    view
    |> element("button[phx-click='show_link_selector']")
    |> render_click()

    view
    |> element("form[phx-submit='save_edit_fields']")
    |> render_submit(%{"canonical_light_id" => Integer.to_string(target.id)})

    assert render(view) =~ ":has_linked_dependents"
    assert Repo.get!(Light, root.id).canonical_light_id == nil
    assert Repo.get!(Light, dependent.id).canonical_light_id == root.id
  end

  test "light edit modal saves HA export mode", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "HA Bridge",
        type: :ha,
        host: "192.168.1.90",
        credentials: %{"token" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "kitchen.task",
        display_name: "Kitchen Task",
        source: :ha,
        source_id: "light.kitchen_task",
        bridge_id: bridge.id,
        area_id: area.id,
        ha_export_mode: :none
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()

    view
    |> element("form[phx-submit='save_edit_fields']")
    |> render_submit(%{"ha_export_mode" => "light"})

    assert Repo.get!(Light, light.id).ha_export_mode == :light
  end

  describe "warm profile assignment" do
    test "a temperature-only lamp cannot be assigned simulated white", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light} = z2m_strip(%{supports_color: false})
      {:ok, view, _} = live(conn, "/lights")
      open_light_dialog(view, light)
      refute has_element?(view, "#extended_warm_profile_id")
      assert render(view) =~ "Actual min kelvin"

      assert {:error, _} =
               Editor.save(light, %{"extended_warm_profile_id" => "#{profile.id}"})
    end

    test "renaming from an older dialog preserves a profile chosen in another tab", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light} = z2m_strip(%{})
      {:ok, view, _} = live(conn, "/lights")
      open_light_dialog(view, light)

      assert {:ok, _} =
               Hueworks.Lights.update_settings(light, %{extended_warm_profile_id: profile.id})

      view
      |> form("form[phx-submit=save_edit_fields]", %{"display_name" => "Kitchen counter"})
      |> render_submit()

      saved = Repo.get!(Light, light.id)
      assert saved.display_name == "Kitchen counter"
      assert saved.extended_warm_profile_id == profile.id
    end

    test "an open light card follows profile minimum edits", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light} = z2m_strip(%{extended_warm_profile_id: profile.id})
      {:ok, view, _} = live(conn, "/lights")
      assert has_element?(view, "#light-#{light.id} input[min='2000']")
      {:ok, _} = Hueworks.ExtendedWarmProfiles.update_profile(profile, %{min_kelvin: 1800})
      assert has_element?(view, "#light-#{light.id} input[min='1800']")
    end

    test "lights and groups keep omitted calibration fields and clear explicitly blank ones" do
      profile = insert_warm_profile!()
      calibration = %{actual_min_kelvin: 3000, actual_max_kelvin: 6400}
      %{light: light, bridge: bridge, area: area} = z2m_strip(calibration)

      group =
        %Group{
          name: "Strips",
          source: :z2m,
          source_id: "strips",
          bridge_id: bridge.id,
          area_id: area.id,
          supports_color: true,
          supports_temp: true
        }
        |> struct!(calibration)
        |> Repo.insert!()

      for entity <- [light, group] do
        assert {:ok, assigned} =
                 Editor.save(entity, %{"extended_warm_profile_id" => "#{profile.id}"})

        assert assigned.actual_min_kelvin == 3000
        assert assigned.actual_max_kelvin == 6400

        assert {:ok, cleared} =
                 Editor.save(assigned, %{
                   "actual_min_kelvin" => "",
                   "actual_max_kelvin" => ""
                 })

        assert is_nil(cleared.actual_min_kelvin)
        assert is_nil(cleared.actual_max_kelvin)
        assert cleared.extended_warm_profile_id == profile.id
      end
    end

    test "a Z2M light's dialog assigns and clears a warm profile", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light} = z2m_strip(%{})

      {:ok, view, _html} = live(conn, "/lights")
      refute has_element?(view, "#light-#{light.id} input[min='2000']")

      open_light_dialog(view, light)

      assert has_element?(
               view,
               "#extended_warm_profile_id option[value='#{profile.id}']",
               profile.name
             )

      assert render(view) =~ "native range only"

      view
      |> element("form[phx-submit='save_edit_fields']")
      |> render_change(%{"extended_warm_profile_id" => "#{profile.id}"})

      assert render(view) =~ "Color from 2000K up to the 2700K crossover"

      view
      |> element("form[phx-submit='save_edit_fields']")
      |> render_submit(%{"extended_warm_profile_id" => "#{profile.id}"})

      assert Repo.get!(Light, light.id).extended_warm_profile_id == profile.id
      assert has_element?(view, "#light-#{light.id} input[min='2000']")

      open_light_dialog(view, light)

      assert has_element?(
               view,
               "#extended_warm_profile_id option[value='#{profile.id}'][selected]"
             )

      view
      |> element("form[phx-submit='save_edit_fields']")
      |> render_submit(%{"extended_warm_profile_id" => ""})

      assert Repo.get!(Light, light.id).extended_warm_profile_id == nil
    end

    test "a Hue light's dialog offers no warm profile", %{conn: conn} do
      area = Repo.insert!(%Area{name: "Den"})

      bridge =
        insert_bridge!(%{
          name: "Hue",
          type: :hue,
          host: "192.168.1.91",
          credentials: %{"api_key" => "k"}
        })

      light =
        Repo.insert!(%Light{
          name: "Bulb",
          display_name: "Bulb",
          source: :hue,
          source_id: "bulb",
          bridge_id: bridge.id,
          area_id: area.id
        })

      {:ok, view, _html} = live(conn, "/lights")
      open_light_dialog(view, light)

      refute has_element?(view, "#extended_warm_profile_id")
    end

    test "the dialog warns when native white starts above the profile crossover", %{conn: conn} do
      %{light: light} = z2m_strip(%{reported_min_kelvin: 3000})
      profile = insert_warm_profile!(1800, 2700)

      {:ok, view, _html} = live(conn, "/lights")
      open_light_dialog(view, light)

      html =
        view
        |> element("form[phx-submit='save_edit_fields']")
        |> render_change(%{"extended_warm_profile_id" => "#{profile.id}"})

      assert html =~ "Color from 1800K up to the 3000K crossover"
      assert html =~ "The native range starts at 3000K, above this profile&#39;s 2700K crossover"
    end

    test "equal curves under different names agree, but a different native floor matters" do
      profile = insert_warm_profile!()
      {:ok, other} = Hueworks.ExtendedWarmProfiles.duplicate_profile(profile.id)
      %{light: light} = z2m_strip(%{extended_warm_profile_id: profile.id})
      {:ok, assigns} = Editor.open_assigns("light", light.id)
      member = %{light | extended_warm_profile_id: other.id, extended_warm_profile: other}
      group = %{assigns | edit_group_members: [member]}
      assert Editor.profile_notes(group) == []
      changed = %{member | actual_min_kelvin: 3100}
      assert [note] = Editor.profile_notes(%{group | edit_group_members: [changed]})
      assert note =~ changed.display_name
    end

    test "a group's dialog names members on a different profile", %{conn: conn} do
      profile = insert_warm_profile!()

      %{light: profiled, bridge: bridge, area: area} =
        z2m_strip(%{extended_warm_profile_id: profile.id})

      plain =
        Repo.insert!(%Light{
          name: "Plain strip",
          display_name: "Plain strip",
          source: :z2m,
          source_id: "plain_strip",
          bridge_id: bridge.id,
          area_id: area.id,
          reported_min_kelvin: 2700,
          reported_max_kelvin: 6500,
          supports_color: true,
          supports_temp: true
        })

      group =
        Repo.insert!(%Group{
          name: "Strips",
          display_name: "Strips",
          source: :z2m,
          source_id: "strips",
          bridge_id: bridge.id,
          area_id: area.id,
          reported_min_kelvin: 2700,
          reported_max_kelvin: 6500,
          supports_color: true,
          supports_temp: true
        })

      Repo.insert!(%GroupLight{group_id: group.id, light_id: profiled.id})
      Repo.insert!(%GroupLight{group_id: group.id, light_id: plain.id})

      {:ok, view, _html} = live(conn, "/lights")

      view
      |> element("#group-#{group.id} button[aria-label='Edit group name']")
      |> render_click()

      assert render(view) =~
               "Members with different temperature settings: Counter strip (Warm 2000-2700K)"

      html =
        view
        |> element("form[phx-submit='save_edit_fields']")
        |> render_change(%{"extended_warm_profile_id" => "#{profile.id}"})

      assert html =~ "Members with different temperature settings: Plain strip (none)"
      refute html =~ "Counter strip (Warm"
    end
  end

  defp z2m_strip(attrs) do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Z2M",
        type: :z2m,
        host: "192.168.1.92",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    light =
      Repo.insert!(
        struct(
          Light,
          Map.merge(
            %{
              name: "Counter strip",
              display_name: "Counter strip",
              source: :z2m,
              source_id: "counter_strip",
              bridge_id: bridge.id,
              area_id: area.id,
              supports_color: true,
              supports_temp: true,
              reported_min_kelvin: 2700,
              reported_max_kelvin: 6500
            },
            attrs
          )
        )
      )

    %{light: light, bridge: bridge, area: area}
  end

  defp open_light_dialog(view, light) do
    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()
  end

  test "light edit modal saves HomeKit export mode", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.90",
        credentials: %{api_key: "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "kitchen.task",
        display_name: "Kitchen Task",
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        area_id: area.id,
        homekit_export_mode: :none
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#light-#{light.id} button[aria-label='Edit light name']")
    |> render_click()

    view
    |> element("form[phx-submit='save_edit_fields']")
    |> render_submit(%{"homekit_export_mode" => "light"})

    assert Repo.get!(Light, light.id).homekit_export_mode == :light
  end

  test "group edit modal saves HomeKit export mode", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.168.1.90",
        credentials: %{api_key: "test"}
      })

    group =
      Repo.insert!(%Group{
        name: "kitchen.group",
        display_name: "Kitchen Group",
        source: :hue,
        source_id: "10",
        bridge_id: bridge.id,
        area_id: area.id,
        homekit_export_mode: :none
      })

    {:ok, view, _html} = live(conn, "/lights")

    view
    |> element("#group-#{group.id} button[aria-label='Edit group name']")
    |> render_click()

    view
    |> element("form[phx-submit='save_edit_fields']")
    |> render_submit(%{"homekit_export_mode" => "light"})

    assert Repo.get!(Group, group.id).homekit_export_mode == :light
  end

  test "show linked toggle reveals linked lights", %{conn: conn} do
    area = Repo.insert!(%Area{name: "Office"})

    bridge =
      insert_bridge!(%{
        name: "HA Bridge",
        type: :ha,
        host: "192.168.1.87",
        credentials: %{"token" => "test"}
      })

    root =
      Repo.insert!(%Light{
        name: "office.root",
        display_name: "Office Root",
        source: :caseta,
        source_id: "caseta-office",
        bridge_id: bridge.id,
        area_id: area.id
      })

    linked =
      Repo.insert!(%Light{
        name: "office.linked",
        display_name: "Office Linked",
        source: :ha,
        source_id: "light.office_linked",
        bridge_id: bridge.id,
        area_id: area.id,
        canonical_light_id: root.id
      })

    {:ok, view, _html} = live(conn, "/lights")

    refute has_element?(view, "#light-#{linked.id}")

    view
    |> element("form[phx-change='toggle_light_linked']")
    |> render_change(%{"show_linked_lights" => "true"})

    assert has_element?(view, "#light-#{linked.id}")
  end

  defp drain_executor(server, attempts \\ 5)

  defp drain_executor(_server, 0), do: :ok

  defp drain_executor(server, attempts) do
    stats = Executor.stats(server)
    queues = Map.values(stats.queues)

    if Enum.all?(queues, &(&1 == 0)) do
      :ok
    else
      Executor.tick(server, force: true)
      drain_executor(server, attempts - 1)
    end
  end

  defp clear_light_states(light_id) do
    if :ets.whereis(:hueworks_control_state) != :undefined do
      :ets.delete(:hueworks_control_state, {:light, light_id})
    end

    if :ets.whereis(:hueworks_desired_state) != :undefined do
      :ets.delete(:hueworks_desired_state, {:light, light_id})
    end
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
end
