defmodule HueworksWeb.HouseholdControlBugHuntTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{Lights, Repo, Scenes}
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  setup do
    first = Repo.insert!(%Area{name: "Study"})
    other = Repo.insert!(%Area{name: "Landing"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hub",
        host: "hue.invalid",
        credentials: %{"api_key" => "test"}
      })

    lamp =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        name: "Lamp",
        area_id: first.id
      })

    strip =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "2",
        bridge_id: bridge.id,
        name: "Strip",
        area_id: first.id
      })

    for light <- [lamp, strip], do: DesiredState.put(:light, light.id, %{power: :on})

    %{first: first, other: other, lamp: lamp, strip: strip}
  end

  test "HH-API-1: Lights shows the dimmer for the lamp, not the on/off relay", ctx do
    relay = ctx.strip |> Ecto.Changeset.change(supports_brightness: false) |> Repo.update!()
    {:ok, view, _} = live(ctx.conn, "/lights")
    assert has_element?(view, "#light-level-#{ctx.lamp.id}")
    refute has_element?(view, "#light-level-#{relay.id}:not([disabled])")
    {:ok, control, _} = live(ctx.conn, "/control")

    assert has_element?(
             control,
             "button[phx-click=open_light_control][phx-value-id='#{ctx.lamp.id}']"
           )

    refute has_element?(
             control,
             "button[phx-click=open_light_control][phx-value-id='#{relay.id}']"
           )
  end

  test "HH-AREA-3: a rename in an older dialog does not cascade a completed Area move back",
       ctx do
    group =
      Repo.insert!(%Group{
        source: :hue,
        source_id: "9",
        name: "Desk",
        bridge_id: ctx.lamp.bridge_id,
        area_id: ctx.first.id
      })

    for lamp <- [ctx.lamp, ctx.strip],
        do: Repo.insert!(%GroupLight{group_id: group.id, light_id: lamp.id})

    [older, newer] =
      for _ <- 1..2 do
        {:ok, view, _} = live(ctx.conn, "/lights")
        view |> element("#group-#{group.id} button[phx-click=open_edit]") |> render_click()
        view
      end

    newer
    |> form("form[phx-submit=save_edit_fields]", %{"area_id" => to_string(ctx.other.id)})
    |> render_submit()

    assert Repo.get!(Group, group.id).area_id == ctx.other.id
    assert Repo.get!(Light, ctx.strip.id).area_id == ctx.other.id

    older
    |> form("form[phx-submit=save_edit_fields]", %{"display_name" => "Desk lamps"})
    |> render_submit()

    assert Repo.get!(Light, ctx.strip.id).area_id == ctx.other.id
    saved = Repo.get!(Group, group.id)
    assert saved.area_id == ctx.other.id
    assert saved.display_name == "Desk lamps"
  end

  test "a conflicting name edit asks for a fresh review", ctx do
    {:ok, view, _} = live(ctx.conn, "/lights")
    view |> element("#light-#{ctx.lamp.id} button[phx-click=open_edit]") |> render_click()
    {:ok, _} = Lights.update_settings(ctx.lamp, %{display_name: "First edit"})

    html =
      view
      |> form("form[phx-submit=save_edit_fields]", %{"display_name" => "Second edit"})
      |> render_submit()

    assert Repo.get!(Light, ctx.lamp.id).display_name == "First edit"
    assert html =~ "changed elsewhere"
  end

  test "HH-WEB-1: Lights Reload reads the snapshot without waiting on bridge discovery", %{
    conn: conn
  } do
    Hueworks.DataCase.await_bootstrap()
    previous = Application.get_env(:hueworks, :control_state_bootstrap_modules)

    Application.put_env(:hueworks, :control_state_bootstrap_modules, [
      {__MODULE__.BridgeProbe, self()}
    ])

    on_exit(fn -> restore_app_env(:hueworks, :control_state_bootstrap_modules, previous) end)

    for page <- ["/control", "/lights"] do
      {:ok, view, _} = live(conn, page)
      html = view |> element("button[phx-click=refresh]", "Reload") |> render_click()
      assert html =~ "Reloaded"
      Hueworks.DataCase.await_bootstrap()
      refute_received :unexpected_bridge_fetch
    end
  end

  defmodule BridgeProbe do
    def run(pid) do
      send(pid, :unexpected_bridge_fetch)

      :ok
    end
  end

  test "HH-AREA-1: All Off in an open tab does not follow a lamp to another Area", ctx do
    {:ok, view, _} = live(ctx.conn, "/control")
    assert {:ok, moved} = Lights.update_settings(ctx.lamp, %{area_id: ctx.other.id})
    assert moved.area_id == ctx.other.id

    off(view, ctx.first)
    assert %{power: :off} = DesiredState.get(:light, ctx.strip.id)
    assert %{power: :on} = DesiredState.get(:light, ctx.lamp.id)
  end

  test "HH-AREA-1: the current inventory includes arrivals and drops removed or unassigned bulbs",
       ctx do
    {:ok, moved} = Lights.update_settings(ctx.lamp, %{area_id: ctx.other.id})
    {:ok, view, _} = live(ctx.conn, "/control")
    assert {:ok, returned} = Lights.update_settings(moved, %{area_id: ctx.first.id})
    off(view, ctx.first)
    assert %{power: :off} = DesiredState.get(:light, returned.id)
    assert has_element?(view, "#control-area-#{ctx.first.id}", "2 lights")

    Repo.delete!(ctx.strip)
    assert {:ok, _} = Lights.update_settings(returned, %{area_id: nil})
    DesiredState.put(:light, returned.id, %{power: :on})
    off(view, ctx.first)
    assert has_element?(view, "#control-area-#{ctx.first.id}", "0 lights")
    assert %{power: :on} = DesiredState.get(:light, returned.id)
  end

  test "HH-AREA-2: a hidden member of a spanning group responds to All Off in its own Area",
       ctx do
    group =
      Repo.insert!(%Group{
        source: :hue,
        source_id: "1",
        bridge_id: ctx.lamp.bridge_id,
        name: "Downstairs",
        area_id: ctx.other.id,
        enabled: true
      })

    {:ok, hidden} = Lights.update_settings(ctx.lamp, %{enabled: false})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: hidden.id})

    elsewhere =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "3",
        bridge_id: hidden.bridge_id,
        name: "Desk",
        area_id: ctx.other.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: elsewhere.id})
    DesiredState.put(:light, elsewhere.id, %{power: :on})
    {:ok, view, _} = live(ctx.conn, "/control")

    off(view, ctx.first)
    assert %{power: :off} = DesiredState.get(:light, ctx.strip.id)
    assert %{power: :on} = DesiredState.get(:light, elsewhere.id)
    assert %{power: :off} = DesiredState.get(:light, hidden.id)
  end

  test "HH-WEB-2: All Off doesn't paint a Force On lamp and an ordinary one with the same result",
       ctx do
    {:ok, state} =
      Scenes.create_manual_light_state("Reading", %{"brightness" => "40", "temperature" => "3000"})

    {:ok, scene} = Scenes.create_scene(%{name: "Stay lit", area_id: ctx.first.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Lamps",
          light_state_id: to_string(state.id),
          light_ids: [ctx.lamp.id, ctx.strip.id],
          light_defaults: %{ctx.lamp.id => :force_on, ctx.strip.id => :default_on}
        }
      ])

    assert {:ok, _, _} = Scenes.activate_scene(scene.id)

    for light <- [ctx.lamp, ctx.strip],
        do: State.put(:light, light.id, %{power: :on, brightness: 40, kelvin: 3000})

    {:ok, view, _} = live(ctx.conn, "/control")

    shown = fn light ->
      has_element?(
        view,
        "button[phx-click=toggle][phx-value-type=light][phx-value-id='#{light.id}'].hw-button-on"
      )
    end

    assert shown.(ctx.lamp) and shown.(ctx.strip)
    off(view, ctx.first)
    assert DesiredState.get(:light, ctx.lamp.id).power == :on
    assert DesiredState.get(:light, ctx.strip.id).power == :off
    # Only the strip changed. No new report is due from the unchanged lamp.
    State.put(:light, ctx.strip.id, %{power: :off})
    assert {shown.(ctx.lamp), shown.(ctx.strip)} == {true, false}
  end

  test "HH-WEB-2: a mixed group turns on in the UI even when one member stays Force Off", ctx do
    group =
      Repo.insert!(%Group{
        source: :hue,
        source_id: "9",
        name: "Desk",
        bridge_id: ctx.lamp.bridge_id,
        area_id: ctx.first.id
      })

    ids = [ctx.lamp.id, ctx.strip.id]
    for id <- ids, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: id})

    {:ok, state} =
      Scenes.create_manual_light_state("Reading", %{"brightness" => "40", "temperature" => "3000"})

    {:ok, scene} = Scenes.create_scene(%{name: "Stay dark", area_id: ctx.first.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Lamps",
          light_state_id: to_string(state.id),
          light_ids: ids,
          light_defaults: %{ctx.lamp.id => :force_off, ctx.strip.id => :default_off}
        }
      ])

    assert {:ok, _, _} = Scenes.activate_scene(scene.id)
    State.put(:group, group.id, %{power: :off})
    {:ok, view, _} = live(ctx.conn, "/control")
    toggle = "button[phx-click=toggle][phx-value-type=group][phx-value-id='#{group.id}']"
    view |> element(toggle) |> render_click()
    assert DesiredState.get(:light, ctx.lamp.id).power == :off
    assert DesiredState.get(:light, ctx.strip.id).power == :on
    assert has_element?(view, toggle <> ".hw-button-on")
    assert State.get(:group, group.id) == %{power: :off}
  end

  defp off(view, area) do
    view
    |> element(
      "#control-area-#{area.id} button[phx-value-action='off'][phx-click='toggle_area_power']"
    )
    |> render_click()
  end
end
