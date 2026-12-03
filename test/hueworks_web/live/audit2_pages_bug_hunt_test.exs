defmodule HueworksWeb.Audit2PagesBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the second fix run's manual-control changes on the Lights and Control pages.
  Excluded from the default run; use `mix test --only bug_hunt`.
  """

  use HueworksWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.DesiredState
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{Area, Light}

  defp bridge! do
    insert_bridge!(%{
      type: :hue,
      name: "Hue Bridge",
      host: "192.0.2.#{rem(System.unique_integer([:positive]), 200) + 20}",
      credentials: %{"api_key" => "key"},
      enabled: true
    })
  end

  defp light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: Integer.to_string(System.unique_integer([:positive])),
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: true,
      metadata: %{}
    })
  end

  # BH-SCN-3's fix words the no-Area refusal for a single light or group on the Lights page
  # ("ERROR light 4: not in an Area. Assign it to an Area to control it."). The Control
  # page's Area buttons still pass the refusal to `Util.format_reason/1`, which prints the
  # Elixir term. The Area's lights lose their Area when the Area is deleted in another tab.
  describe "BH-SCN-11: the Control page words the no-Area refusal" do
    test "All On for an Area whose lights have no Area any more says so in words", %{conn: conn} do
      area = Repo.insert!(%Area{name: "Studio", metadata: %{}})
      light = light!(bridge!(), area, "Lamp")

      {:ok, view, _html} = live(conn, "/control")

      all_on =
        "button[phx-click='toggle_area_power'][phx-value-area_id='#{area.id}'][phx-value-action='on']"

      # Control: the button works while the light is in the Area.
      view |> element(all_on) |> render_click()
      assert %{power: :on} = DesiredState.get(:light, light.id)

      # Another tab deletes the Area, which leaves the light with no Area.
      Repo.update_all(from(l in Light, where: l.id == ^light.id), set: [area_id: nil])

      html = view |> element(all_on) |> render_click()
      notice = ~r/ERROR area:[^<]*/ |> Regex.run(html) |> List.wrap() |> List.first()

      refute html =~ "invalid_area_id", "the page shows #{inspect(notice)}"
    end
  end

  # Within an Area with an active scene, only the lights the scene covers follow it; a light
  # it does not cover takes the no-scene rules, levels included (`planned_architecture.md`,
  # "Preserve Manual Control Semantics"). `Lights.ManualControl` applies that since
  # BH-SCN-1, so Home Assistant and the API can set such a light's level. Both
  # pages still lock by Area: `LightsLive.Presentation.manual_adjustment_locked?/2` reads
  # only whether the entity's Area has an active scene.
  describe "BH-WEB1-9: a light the active scene does not cover keeps its level controls" do
    setup do
      area = Repo.insert!(%Area{name: "Den", metadata: %{}})
      bridge = bridge!()
      covered = light!(bridge, area, "Reading Lamp")
      outside = light!(bridge, area, "Shelf Lamp")

      {:ok, light_state} = Scenes.create_manual_light_state("Den Warm", %{"brightness" => "50"})
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "Reading", light_ids: [covered.id], light_state_id: to_string(light_state.id)}
        ])

      {:ok, _active} = ActiveScenes.set_active(scene)

      {:ok, covered: covered, outside: outside}
    end

    test "on the Lights page", %{conn: conn, covered: covered, outside: outside} do
      {:ok, view, _html} = live(conn, "/lights")

      # Control: the scene owns the level of the light it covers.
      assert has_element?(view, "#light-level-#{covered.id}[disabled]")

      assert has_element?(view, "#light-level-#{outside.id}")
      refute has_element?(view, "#light-level-#{outside.id}[disabled]")
    end

    test "on the Control page", %{conn: conn, covered: covered, outside: outside} do
      {:ok, view, _html} = live(conn, "/control")

      open = fn light ->
        "button[phx-click='open_light_control'][phx-value-id='#{light.id}']"
      end

      # Control: the covered light offers no level controls while the scene is active.
      refute has_element?(view, open.(covered))

      assert has_element?(view, open.(outside))

      _ =
        render_hook(view, "set_brightness", %{
          "type" => "light",
          "id" => Integer.to_string(outside.id),
          "level" => "42"
        })

      assert %{brightness: 42} = DesiredState.get(:light, outside.id)
    end
  end

  # BH-WEB2-6's fix names the lights a save drops because they are now in another Area, and
  # stops listing them. It works out which lights those are from what the editor loaded
  # when it opened (`moved_light_names/1` reads `scene_outside_lights`). A light that moves
  # while the editor is open (another tab, a reimport) is dropped by the save all the same
  # (`Scenes.Components.replace/2`), with "Scene saved." and its row still on the page.
  describe "BH-WEB2-13: a save names every light it drops" do
    test "a light moved to another Area while the editor is open is named and unlisted", %{
      conn: conn
    } do
      kitchen = Repo.insert!(%Area{name: "Kitchen", metadata: %{}})
      den = Repo.insert!(%Area{name: "Den", metadata: %{}})
      bridge = bridge!()
      kept = light!(bridge, kitchen, "Kept Lamp")
      moved = light!(bridge, kitchen, "Moved Lamp")

      {:ok, state} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: kitchen.id})

      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "All", light_ids: [kept.id, moved.id], light_state_id: to_string(state.id)}
        ])

      {:ok, view, _html} = live(conn, "/areas/#{kitchen.id}/scenes/#{scene.id}/edit")

      # Moved in another tab after the editor opened.
      Repo.update!(Ecto.Changeset.change(moved, area_id: den.id))

      view |> element("button[phx-click='save_scene']") |> render_click()

      saved_light_ids =
        Repo.all(
          from(scl in Hueworks.Schemas.SceneComponentLight,
            join: sc in Hueworks.Schemas.SceneComponent,
            on: sc.id == scl.scene_component_id,
            where: sc.scene_id == ^scene.id,
            select: scl.light_id
          )
        )

      # Control: the save kept the light that stayed and dropped the one that moved.
      assert saved_light_ids == [kept.id]

      notices = :sys.get_state(view.pid).socket.assigns.flash |> Map.values() |> Enum.join(" | ")

      still_listed? =
        view
        |> render()
        |> Floki.parse_document!()
        |> Floki.find(".hw-scene-member-row button[phx-value-light_id='#{moved.id}']") != []

      assert {notices =~ "Moved Lamp", still_listed?} == {true, false},
             "the save dropped Moved Lamp; the notice was #{inspect(notices)} and its row is " <>
               "still listed: #{still_listed?}"
    end
  end
end
