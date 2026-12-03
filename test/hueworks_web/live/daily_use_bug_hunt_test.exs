defmodule HueworksWeb.DailyUseBugHuntTest do
  @moduledoc """
  Bug-hunt tests for the daily-use LiveViews: Control, Lights, and Areas (chunk WEB-1).

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/daily_use_bug_hunt_test.exs --only bug_hunt
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{ActiveScenes, Repo, Scenes}
  alias Hueworks.Control.State
  alias Hueworks.Schemas.{Area, Light, PresenceInput}

  defp insert_area(name \\ "Studio") do
    Repo.insert!(%Area{name: name, metadata: %{}})
  end

  defp insert_bridge do
    unique = System.unique_integer([:positive])

    insert_bridge!(%{
      type: :hue,
      name: "Hue Bridge #{unique}",
      host: "hue-#{unique}.test",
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

  # Each browser has its own filter session; give every mounted page its own so stored
  # filter choices cannot leak between the views of one test.
  defp new_browser(conn) do
    Plug.Test.init_test_session(conn, %{"filter_session_id" => Ecto.UUID.generate()})
  end

  defp socket_assigns(view) do
    %{socket: %Phoenix.LiveView.Socket{assigns: assigns}} = :sys.get_state(view.pid)
    assigns
  end

  defp get_assign(view, key), do: view |> socket_assigns() |> Map.get(key)

  # Mounts a fresh Lights page, reports `light` as on through the control-state cache (the
  # path every bridge event stream uses), and returns the size of the diff payloads the
  # LiveView process sent to its transport for that one report.
  defp pushed_bytes_for_one_state_report(conn, light) do
    :ets.delete(:hueworks_control_state, {:light, light.id})

    {:ok, view, _html} = live(new_browser(conn), "/lights")
    {_ref, _topic, transport} = view.proxy
    power_button = "#light-#{light.id} button[phx-click='toggle']"

    # Control: the light is shown off before the report.
    assert has_element?(view, power_button <> ".hw-button-off")

    :erlang.trace(view.pid, true, [:send])
    State.put(:light, light.id, %{power: :on, brightness: 50})

    # Control: the page applied the report (this call also waits for the LiveView to
    # finish handling the broadcast).
    assert has_element?(view, power_button <> ".hw-button-on")

    :erlang.trace(view.pid, false, [:send])
    delivered = :erlang.trace_delivered(view.pid)
    assert_receive {:trace_delivered, _pid, ^delivered}

    collect_diff_bytes(view.pid, transport, 0)
  end

  defp collect_diff_bytes(view_pid, transport, total) do
    receive do
      {:trace, ^view_pid, :send, %Phoenix.Socket.Message{event: "diff", payload: payload},
       ^transport} ->
        collect_diff_bytes(view_pid, transport, total + :erlang.external_size(payload))

      {:trace, ^view_pid, :send, _message, _to} ->
        collect_diff_bytes(view_pid, transport, total)
    after
      0 -> total
    end
  end

  defp error_shown?(view) do
    flash = get_assign(view, :flash) || %{}
    is_binary(flash["error"]) or render(view) =~ ~r/blank|required|too long|at most/i
  end

  describe "a scene deleted while it is active" do
    # Three browser tabs (or a wall tablet, a phone, and a laptop): the Lights page, the
    # Control page, and the Areas page. The scene is activated on the Control page and then
    # deleted with the Areas page's "Delete scene" button.
    test "deleting the active scene releases the Area on every open page", %{conn: conn} do
      area = insert_area()
      bridge = insert_bridge()
      light = insert_light(area, bridge, %{name: "Lamp"})
      {:ok, scene} = Scenes.create_scene(%{name: "Chill", area_id: area.id})

      {:ok, light_state} =
        Scenes.create_manual_light_state("Chill Level", %{"brightness" => "50"})

      # The scene covers the light, so it owns the light's level while active.
      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "Chill", light_ids: [light.id], light_state_id: to_string(light_state.id)}
        ])

      {:ok, lights_view, _html} = live(new_browser(conn), "/lights")
      {:ok, control_view, _html} = live(new_browser(conn), "/control")
      {:ok, areas_view, _html} = live(new_browser(conn), "/areas")

      light_control_button =
        "button[phx-click='open_light_control'][phx-value-id='#{light.id}']"

      # Control: with no scene active, both pages offer manual adjustment.
      refute has_element?(lights_view, "#light-level-#{light.id}[disabled]")
      assert has_element?(control_view, light_control_button)

      control_view
      |> element("button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']")
      |> render_click()

      # Control: the activation reached every page through the "active_scenes" broadcast,
      # and manual adjustment is locked while the scene is active.
      assert ActiveScenes.get_for_area(area.id).scene_id == scene.id
      assert has_element?(lights_view, "#light-level-#{light.id}[disabled]")
      refute has_element?(control_view, light_control_button)
      assert render(control_view) =~ "Chill active"

      areas_view
      |> element("#area-#{area.id} button[phx-click='delete_scene'][phx-value-id='#{scene.id}']")
      |> render_click()

      # Control: the scene is gone and so is the Area's active-scene row, so the control
      # core no longer blocks manual brightness or temperature in this Area.
      assert Scenes.get_scene(scene.id) == nil
      assert ActiveScenes.get_for_area(area.id) == nil

      observed = %{
        lights_page_brightness_slider_disabled:
          has_element?(lights_view, "#light-level-#{light.id}[disabled]"),
        control_page_says_scene_active: render(control_view) =~ "Chill active",
        control_page_offers_light_control: has_element?(control_view, light_control_button)
      }

      assert observed == %{
               lights_page_brightness_slider_disabled: false,
               control_page_says_scene_active: false,
               control_page_offers_light_control: true
             },
             "the other open pages still treat the deleted scene as active: " <>
               inspect(%{
                 lights_page: get_assign(lights_view, :active_scene_by_area),
                 control_page: get_assign(control_view, :active_scene_by_area)
               })
    end
  end

  describe "a scene created after the Control page was opened" do
    # A wall tablet shows the Control page. On another device a scene is created (the scene
    # editor saves through `Scenes.create_scene/1`, which publishes `:scene_saved`) and
    # activated.
    test "the Control page names an active scene that was created after it was opened", %{
      conn: conn
    } do
      area = insert_area()
      bridge = insert_bridge()
      light = insert_light(area, bridge, %{name: "Lamp"})

      {:ok, view, html} = live(conn, "/control")

      # Control: no scene yet, direct control offered.
      assert html =~ "Direct control"

      assert has_element?(
               view,
               "button[phx-click='open_light_control'][phx-value-id='#{light.id}']"
             )

      {:ok, scene} = Scenes.create_scene(%{name: "Late", area_id: area.id})
      {:ok, light_state} = Scenes.create_manual_light_state("Late Level", %{"brightness" => "50"})

      # The scene covers the light, so it owns the light's level while active.
      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "Late", light_ids: [light.id], light_state_id: to_string(light_state.id)}
        ])

      {:ok, _active_scene} = ActiveScenes.set_active(scene)

      # Control: the page did hear about the activation and locked manual adjustment.
      assert get_assign(view, :active_scene_by_area) == %{area.id => scene.id}

      refute has_element?(
               view,
               "button[phx-click='open_light_control'][phx-value-id='#{light.id}']"
             )

      html = render(view)

      assert html =~ "Late active" and not (html =~ "Direct control"),
             "a scene is active in the Area and manual adjustment is locked, but the Area " <>
               "card still reads \"Direct control\" and does not list the scene"

      assert has_element?(view, "button[phx-click='toggle_scene'][phx-value-id='#{scene.id}']")
    end
  end

  describe "Lights page filters from the URL" do
    test "an Area filter in the /lights URL filters the list like the Area menu does", %{
      conn: conn
    } do
      kitchen = insert_area("Kitchen")
      office = insert_area("Office")
      bridge = insert_bridge()
      kitchen_light = insert_light(kitchen, bridge, %{name: "Kitchen Lamp"})
      office_light = insert_light(office, bridge, %{name: "Office Lamp"})

      # Control: the Area menu filters the list.
      {:ok, menu_view, _html} = live(new_browser(conn), "/lights")

      menu_view
      |> element("form[phx-change='set_light_area_filter']")
      |> render_change(%{"light_area_filter" => "#{kitchen.id}"})

      assert get_assign(menu_view, :light_area_filter) == kitchen.id
      assert has_element?(menu_view, "#light-#{kitchen_light.id}")
      refute has_element?(menu_view, "#light-#{office_light.id}")

      # Control: URL filters are a working feature; the source filter is honored.
      {:ok, source_view, _html} = live(new_browser(conn), "/lights?light_filter=z2m")
      refute has_element?(source_view, "#light-#{kitchen_light.id}")

      {:ok, url_view, _html} =
        live(new_browser(conn), "/lights?light_area_filter=#{kitchen.id}")

      assert has_element?(url_view, "#light-#{kitchen_light.id}")

      refute has_element?(url_view, "#light-#{office_light.id}"),
             "the URL asked for Area #{kitchen.id} only, but the Office light is listed; " <>
               "light_area_filter assign is #{inspect(get_assign(url_view, :light_area_filter))}"
    end
  end

  describe "bridge state reports on a large Lights page" do
    # `Hueworks.Control.State` broadcasts {:control_state, :light, id, state} for every
    # observation of every light. The size of what the Lights page pushes to the browser
    # for ONE such report is measured on a page listing 20 lights and again on a page
    # listing 200. Sizes are `:erlang.external_size/1` of the diff payload the LiveView
    # hands to its transport, so the test is deterministic.
    test "one light's state report costs about the same to push however many lights are listed",
         %{conn: conn} do
      area = insert_area()
      bridge = insert_bridge()

      temp_light = fn index ->
        insert_light(area, bridge, %{
          name: "Lamp #{index}",
          supports_temp: true,
          reported_min_kelvin: 2000,
          reported_max_kelvin: 6500
        })
      end

      [reporting_light | _rest] = Enum.map(1..20, temp_light)
      small_page_bytes = pushed_bytes_for_one_state_report(conn, reporting_light)

      Enum.each(21..200, temp_light)
      large_page_bytes = pushed_bytes_for_one_state_report(conn, reporting_light)

      # Control: the report produced a diff on both pages.
      assert small_page_bytes > 0
      assert large_page_bytes > 0

      assert large_page_bytes < 3 * small_page_bytes,
             "one light's state report pushed #{small_page_bytes} bytes to a page of 20 " <>
               "lights and #{large_page_bytes} bytes to a page of 200 lights"
    end
  end

  describe "refused saves on the Areas page" do
    test "a refused Area name tells the operator why nothing was saved", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/areas")

      view |> element("button[phx-click='open_new']") |> render_click()
      view |> form("form[phx-submit='save_area']", %{"name" => ""}) |> render_submit()

      # Control: the blank name was refused and the modal is still waiting.
      assert Repo.aggregate(Area, :count) == 0
      assert get_assign(view, :modal_open) == true

      assert error_shown?(view),
             "a blank Area name was refused with no message; flash: " <>
               inspect(get_assign(view, :flash))
    end

    test "a refused Presence Input rename tells the operator the old name was kept", %{
      conn: conn
    } do
      area = insert_area()

      input =
        Repo.insert!(%PresenceInput{
          area_id: area.id,
          name: "Door",
          occupied: false,
          metadata: %{}
        })

      {:ok, view, _html} = live(conn, "/areas")

      # Control: an acceptable rename is saved.
      view
      |> form("#presence-input-#{input.id} form", %{"name" => "Hall door"})
      |> render_submit()

      assert Repo.get!(PresenceInput, input.id).name == "Hall door"

      # 121 characters; the schema allows 120.
      too_long = String.duplicate("x", 121)

      view
      |> form("#presence-input-#{input.id} form", %{"name" => too_long})
      |> render_submit()

      # Control: the rename was refused and the old name is back in the field.
      assert Repo.get!(PresenceInput, input.id).name == "Hall door"
      refute render(view) =~ too_long

      assert error_shown?(view),
             "a Presence Input rename was refused with no message; flash: " <>
               inspect(get_assign(view, :flash))
    end
  end

  describe "BH-WEB1-6: a group with no stored state of its own is drawn from its members" do
    # Ian, 2026-11-29: the group button keeps using the group's stored state, which is the
    # bridge's report refreshed by member reports. Only a group that has no stored state at
    # all falls back to its members, where today it is drawn as off.
    test "with every member on, the button is on and a click turns the group off", %{conn: conn} do
      area = insert_area("Den")
      bridge = insert_bridge()
      lamp_a = insert_light(area, bridge, %{name: "Lamp A"})
      lamp_b = insert_light(area, bridge, %{name: "Lamp B"})

      group =
        Repo.insert!(%Hueworks.Schemas.Group{
          name: "Lamps",
          source: :hue,
          source_id: Integer.to_string(System.unique_integer([:positive])),
          bridge_id: bridge.id,
          area_id: area.id,
          metadata: %{}
        })

      for lamp <- [lamp_a, lamp_b] do
        Repo.insert!(%Hueworks.Schemas.GroupLight{group_id: group.id, light_id: lamp.id})
        State.put(:light, lamp.id, %{power: :on})
      end

      # Neither the bridge nor a member report has written a state for the group.
      assert State.get(:group, group.id) == nil

      {:ok, view, _html} = live(conn, "/control")

      button =
        "#control-area-#{area.id}-group-#{group.id} " <>
          "button[phx-click='toggle'][phx-value-type='group'][phx-value-id='#{group.id}']"

      # Control: the group and its button are on the page.
      assert has_element?(view, button)

      assert has_element?(view, button <> ".hw-button-on")

      view |> element(button) |> render_click()
      assert Hueworks.Control.DesiredState.get(:light, lamp_a.id) == %{power: :off}
    end
  end

  # A scene named "Evening" whose only light follows `input`.
  defp scene_following!(area, light, input) do
    {:ok, state} = Scenes.create_light_state("Half", :manual, %{"brightness" => 50})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "All",
          light_ids: [light.id],
          light_state_id: state.id,
          light_defaults: %{light.id => :follow_presence},
          light_presence_inputs: %{light.id => input.id}
        }
      ])

    scene
  end

  defp insert_presence_input(area, name) do
    Repo.insert!(%PresenceInput{area_id: area.id, name: name, occupied: true, metadata: %{}})
  end

  describe "BH-SCN-8: a Presence Input that scene lights follow cannot be deleted" do
    test "the delete is refused and the scene keeps its input" do
      area = insert_area("Bath")
      light = insert_light(area, insert_bridge(), %{name: "Vanity"})
      input = insert_presence_input(area, "Motion")
      spare = insert_presence_input(area, "Spare")
      _scene = scene_following!(area, light, input)

      # Control: an input no light follows is deleted.
      assert {:ok, _deleted} = Hueworks.PresenceInputs.delete_input(spare)

      assert {:error, _reason} = Hueworks.PresenceInputs.delete_input(input)
      assert Repo.get(PresenceInput, input.id)

      assert [%{default_power: :follow_presence, presence_input_id: followed}] =
               Repo.all(Hueworks.Schemas.SceneComponentLight)

      assert followed == input.id
    end

    test "the Areas page says which scenes still use the input", %{conn: conn} do
      area = insert_area("Bath")
      light = insert_light(area, insert_bridge(), %{name: "Vanity"})
      input = insert_presence_input(area, "Motion")
      spare = insert_presence_input(area, "Spare")
      _scene = scene_following!(area, light, input)

      {:ok, view, _html} = live(conn, "/areas")
      delete = fn id -> "button[phx-click='delete_presence_input'][phx-value-id='#{id}']" end

      # Control: an input no light follows is deleted from the page.
      view |> element(delete.(spare.id)) |> render_click()
      refute has_element?(view, "#presence-input-#{spare.id}")

      view |> element(delete.(input.id)) |> render_click()

      assert has_element?(view, "#presence-input-#{input.id}")
      flash = get_assign(view, :flash) || %{}

      assert is_binary(flash["error"]) and flash["error"] =~ "Evening",
             "deleting an input that the scene \"Evening\" follows showed no message naming " <>
               "the scene; flash: " <> inspect(flash)
    end
  end
end
