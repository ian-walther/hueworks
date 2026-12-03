defmodule HueworksWeb.AuditWebBugHuntTest do
  @moduledoc """
  Bug-hunt tests from the audit of the bug-hunt fixes to the LiveView pages (scene editor,
  light-state editor, Light States page, Areas page, guided setup's Area design).

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/audit_web_bug_hunt_test.exs --only bug_hunt
  """

  use HueworksWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Hueworks.{ExternalSpaces, Repo, Scenes}

  alias Hueworks.Schemas.{
    Area,
    Bridge,
    BridgeImport,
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
      host: "192.0.2.10",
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

  defp insert_scene(area, name, lights, light_state) do
    {:ok, scene} = Scenes.create_scene(%{name: name, area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Component 1",
          light_ids: Enum.map(lights, & &1.id),
          light_state_id: Integer.to_string(light_state.id)
        }
      ])

    scene
  end

  defp scene_light_ids(scene) do
    Repo.all(
      from(scl in SceneComponentLight,
        join: sc in SceneComponent,
        on: sc.id == scl.scene_component_id,
        where: sc.scene_id == ^scene.id,
        order_by: scl.light_id,
        select: scl.light_id
      )
    )
  end

  defp flash(view) do
    %{socket: %{assigns: assigns}} = :sys.get_state(view.pid)
    assigns.flash
  end

  # The scene builder's member row for one light, found through its remove button.
  defp member_row_text(html, light_id) do
    html
    |> Floki.parse_document!()
    |> Floki.find(".hw-scene-member-row")
    |> Enum.find(fn row ->
      Floki.find(row, "button[phx-value-light_id='#{light_id}']") != []
    end)
    |> case do
      nil -> nil
      row -> Floki.text(row)
    end
  end

  defp shown_name(%{display_name: shown}) when is_binary(shown) and shown != "", do: shown
  defp shown_name(%{name: name}), do: name

  defp save_scene(view, name) do
    view |> form("form[phx-change='update_scene']", %{"name" => name}) |> render_change()
    view |> element("button[phx-click='save_scene']") |> render_click()
  end

  # -- BH-WEB2-6: the scene editor's half ----------------------------------------------

  describe "BH-WEB2-6: a scene that still lists a light it no longer applies to" do
    setup do
      kitchen = insert_area("Kitchen")
      den = insert_area("Den")
      bridge = insert_hue_bridge()
      active = insert_light(kitchen, bridge, "Active Lamp")
      disabled = insert_light(kitchen, bridge, "Disabled Lamp")
      linked = insert_light(kitchen, bridge, "Linked Copy")
      moved = insert_light(kitchen, bridge, "Moved Lamp")
      {:ok, state} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      scene = insert_scene(kitchen, "Evening", [active, disabled, linked, moved], state)

      Repo.update!(Ecto.Changeset.change(disabled, enabled: false))
      Repo.update!(Ecto.Changeset.change(linked, canonical_light_id: active.id))
      Repo.update!(Ecto.Changeset.change(moved, area_id: den.id))

      %{
        kitchen: kitchen,
        scene: scene,
        active: active,
        disabled: disabled,
        linked: linked,
        moved: moved
      }
    end

    # Today the disabled light and the linked duplicate are drawn as ordinary rows, and the
    # moved light as "Light <id>" (the editor looks names up in the Area's lights only). The
    # rows need a visible "inactive" mark so the user knows to replace them; the wording is
    # pinned loosely (the word "inactive" in the row, any case).
    test "the scene editor marks a light the scene no longer applies to as inactive", ctx do
      {:ok, _view, html} = live(ctx.conn, "/areas/#{ctx.kitchen.id}/scenes/#{ctx.scene.id}/edit")

      active_row = member_row_text(html, ctx.active.id)
      assert active_row =~ "Active Lamp"
      refute active_row =~ ~r/inactive/i

      unmarked =
        for light <- [ctx.disabled, ctx.linked, ctx.moved],
            row = member_row_text(html, light.id),
            not (is_binary(row) and row =~ ~r/inactive/i),
            do: {light.name, row && String.trim(row)}

      assert unmarked == [],
             "expected each row the scene no longer applies to to be marked inactive; " <>
               "unmarked: #{inspect(unmarked)}"
    end

    # A disabled light in an enabled group is in use (`Scenes.Membership`): the scene drives
    # it, so its row carries no mark. Ian's rooms are built this way (2026-12-03).
    test "a disabled light in an enabled group is not marked inactive", ctx do
      bridge = Repo.get!(Hueworks.Schemas.Bridge, ctx.disabled.bridge_id)

      group =
        Repo.insert!(%Hueworks.Schemas.Group{
          name: "Kitchen Lamps",
          display_name: "Kitchen Lamps",
          source: :hue,
          source_id: "group-#{System.unique_integer([:positive])}",
          bridge_id: bridge.id,
          area_id: ctx.kitchen.id,
          enabled: true,
          metadata: %{}
        })

      # A second member the scene does not hold keeps the group from being drawn as one
      # collapsed row, so the disabled light has a row of its own.
      newer = insert_light(ctx.kitchen, bridge, "Newer Lamp")

      for light <- [ctx.disabled, newer],
          do: Repo.insert!(%Hueworks.Schemas.GroupLight{group_id: group.id, light_id: light.id})

      {:ok, _view, html} = live(ctx.conn, "/areas/#{ctx.kitchen.id}/scenes/#{ctx.scene.id}/edit")

      row = member_row_text(html, ctx.disabled.id)
      assert row =~ "Disabled Lamp"
      refute row =~ ~r/inactive/i
    end

    # Today "Save scene" answers "Scene saved." and drops the moved light's join row
    # (`Scenes.Components.replace/2` keeps only the scene's Area's lights), while the editor
    # keeps listing the row until the page is reloaded. The moved light is not among the
    # editor's Area lights, so a notice that names it has to look the name up.
    test "a save that drops a moved light says so and stops listing it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/areas/#{ctx.kitchen.id}/scenes/#{ctx.scene.id}/edit")

      view |> element("button[phx-click='save_scene']") |> render_click()

      # Controls: the save succeeds; the disabled and linked rows are kept (they come back
      # when the light is enabled or unlinked again); the moved light's row is dropped.
      saved = scene_light_ids(ctx.scene)
      assert ctx.active.id in saved
      assert ctx.disabled.id in saved
      assert ctx.linked.id in saved
      refute ctx.moved.id in saved

      html = render(view)
      still_listed = member_row_text(html, ctx.moved.id)
      notices = flash(view) |> Map.values() |> Enum.join(" | ")

      assert is_nil(still_listed) and notices =~ "Moved Lamp",
             "expected the dropped row gone from the editor and a notice naming Moved Lamp; " <>
               "row still listed: #{inspect(still_listed)}, notices: #{inspect(notices)}"
    end
  end

  # -- BH-WEB2-8: the light-state editor's refusal messages ------------------------------

  describe "BH-WEB2-8: the light-state editor explains a refused save in words" do
    # The editor turns every changeset into `Util.format_changeset_error/1`, which answers
    # "Bridge with this type and host already exists." for any "has already been taken"
    # error, and `inspect` of the error map otherwise.
    test "a name already in use is reported as a name already in use", %{conn: conn} do
      {:ok, _warm} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      {:ok, cool} = Scenes.create_manual_light_state("Cool", %{"brightness" => "80"})

      {:ok, view, _html} = live(conn, "/config/light-states/#{cool.id}/edit")
      render_submit(view, "save", %{"name" => "Warm"})

      # Control: the rename is refused.
      assert Repo.get!(LightState, cool.id).name == "Cool"
      error = flash(view)["error"] || ""
      assert error != ""

      assert not (error =~ "Bridge") and error =~ ~r/name/i and
               error =~ ~r/taken|in use|already/i,
             "expected a message about the light state's name; saw #{inspect(error)}"
    end

    test "a name over the limit is reported in words", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/config/light-states/new/manual")
      render_submit(view, "save", %{"name" => String.duplicate("q", 121), "brightness" => "30"})

      assert Repo.aggregate(LightState, :count) == 0
      error = flash(view)["error"] || ""
      assert error =~ "120"

      refute error =~ "%{",
             "expected a sentence, not an inspected error map; saw #{inspect(error)}"
    end

    # The BH-WEB2-3 refusal reaches the editor as `%{config: ["is a color state, ..."]}`.
    test "the color refusal names the scenes in a sentence", %{conn: conn} do
      area = insert_area("Den")
      bridge = insert_hue_bridge()
      plain = insert_light(area, bridge, "Plain", %{supports_color: false})

      {:ok, state} =
        Scenes.create_manual_light_state("Shared", %{
          "brightness" => "55",
          "temperature" => "3000"
        })

      _scene = insert_scene(area, "Evening", [plain], state)

      {:ok, view, _html} = live(conn, "/config/light-states/#{state.id}/edit")

      render_submit(view, "save", %{
        "name" => "Shared",
        "mode" => "color",
        "brightness" => "55",
        "hue" => "120",
        "saturation" => "80"
      })

      assert LightState.manual_mode(Repo.get!(LightState, state.id).config) == :temperature
      error = flash(view)["error"] || ""
      assert error =~ "Evening"

      refute error =~ "%{",
             "expected a sentence, not an inspected error map; saw #{inspect(error)}"
    end

    # BH-CIR-3 refuses a linear profile with both brightness ramps at zero; the editor
    # shows `inspect` of the nested config error map.
    test "a circadian profile with both ramps at zero is refused in a sentence", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/config/light-states/new/circadian")

      # The ramp fields are locked while both events are inherited.
      render_change(view, "update_form", %{
        "override_sunrise_timing" => "true",
        "override_sunset_timing" => "true"
      })

      render_submit(view, "save", %{
        "name" => "Flat",
        "brightness_mode" => "linear",
        "brightness_mode_time_dark" => "0",
        "brightness_mode_time_light" => "0",
        "save_action" => "save"
      })

      assert Repo.aggregate(LightState, :count) == 0
      error = flash(view)["error"] || ""
      assert error =~ "brightness ramp"

      refute error =~ "%{",
             "expected a sentence, not an inspected error map; saw #{inspect(error)}"
    end
  end

  # -- BH-WEB2-9: guided setup's Area design with a name already in use ------------------

  defp insert_ha_inventory!(spaces) do
    bridge =
      %Bridge{}
      |> Bridge.changeset(%{
        type: :ha,
        name: "Home Assistant",
        host: "ha.test:8123",
        credentials: %{"token" => "token"}
      })
      |> Repo.insert!()

    Repo.insert!(%BridgeImport{
      bridge_id: bridge.id,
      raw_blob: %{"floors" => [], "areas" => [], "config_entries" => []},
      normalized_blob: %{external_spaces: spaces, areas: [], lights: [], groups: []},
      review_blob: %{},
      status: :normalized,
      imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })

    bridge
  end

  defp floor(id, name), do: %{kind: "ha_floor", external_id: id, name: name}

  defp ha_area(id, name, floor_id) do
    %{
      kind: "ha_area",
      external_id: id,
      name: name,
      parent_kind: "ha_floor",
      parent_external_id: floor_id
    }
  end

  defp area_names, do: Repo.all(from(a in Area, select: a.name, order_by: a.id))

  defp mapped(bridge, kind, external_id),
    do: ExternalSpaces.mapped_area_id(bridge, kind, external_id)

  describe "BH-WEB2-9: Area design when an Area name is already in use" do
    setup do
      bridge =
        insert_ha_inventory!([
          floor("ground", "Ground Floor"),
          ha_area("office", "Office", "ground"),
          ha_area("kitchen", "Kitchen", "ground"),
          floor("yard", "Yard"),
          ha_area("garage", "Garage", "yard"),
          ha_area("shed", "Shed", "yard")
        ])

      # An Area an earlier Hue import created from a Hue room called "Kitchen".
      kitchen = insert_area("Kitchen")
      %{bridge: bridge, kitchen: kitchen}
    end

    # Since c3e270c the Area changeset refuses a name already in use, and
    # `AreaDesign.use_floor_areas_separately/2` creates one Area per child inside one
    # transaction, so a single clash rolls back the whole Floor and the page shows
    # `SetupHelpers.operation_error/1`'s "the requested values were not valid".
    test "keeping a Floor's Areas separate maps a clashing Area to the existing one", ctx do
      {:ok, view, _html} = live(ctx.conn, "/setup/areas")
      bridge_id = Integer.to_string(ctx.bridge.id)

      # Control: a Floor with no clash creates one Area per HA Area. Re-deciding (BH-IMPI-3):
      # after combining, "separately" still gives each child its own Area.
      render_submit(view, "use_floor_one", %{
        "bridge_id" => bridge_id,
        "external_id" => "yard",
        "name" => "Outdoors"
      })

      render_click(view, "use_floor_separate", %{
        "bridge_id" => bridge_id,
        "external_id" => "yard"
      })

      garage_area = mapped(ctx.bridge, "ha_area", "garage")
      shed_area = mapped(ctx.bridge, "ha_area", "shed")
      outdoors = Repo.get_by!(Area, name: "Outdoors")
      assert Repo.get!(Area, garage_area).name == "Garage"
      assert Repo.get!(Area, shed_area).name == "Shed"
      refute outdoors.id in [garage_area, shed_area]

      render_click(view, "use_floor_separate", %{
        "bridge_id" => bridge_id,
        "external_id" => "ground"
      })

      seen = %{
        flash: flash(view),
        areas: area_names(),
        office: mapped(ctx.bridge, "ha_area", "office"),
        kitchen: mapped(ctx.bridge, "ha_area", "kitchen")
      }

      assert "Office" in seen.areas and Enum.count(seen.areas, &(&1 == "Kitchen")) == 1 and
               seen.kitchen == ctx.kitchen.id and is_integer(seen.office),
             "expected Office created and the HA Kitchen mapped to the existing Kitchen " <>
               "(id #{ctx.kitchen.id}); saw #{inspect(seen)}"
    end

    test "using a Floor as one Area with a name in use maps it to that Area", ctx do
      {:ok, view, _html} = live(ctx.conn, "/setup/areas")

      render_submit(view, "use_floor_one", %{
        "bridge_id" => Integer.to_string(ctx.bridge.id),
        "external_id" => "ground",
        "name" => "Kitchen"
      })

      seen = %{
        flash: flash(view),
        areas: area_names(),
        floor: mapped(ctx.bridge, "ha_floor", "ground"),
        office: mapped(ctx.bridge, "ha_area", "office")
      }

      assert seen.floor == ctx.kitchen.id and seen.office == ctx.kitchen.id and
               Enum.count(seen.areas, &(&1 == "Kitchen")) == 1,
             "expected the Floor and its HA Areas mapped to the existing Kitchen " <>
               "(id #{ctx.kitchen.id}); saw #{inspect(seen)}"
    end
  end

  # -- BH-WEB2-10: the name rules apply to the shown name ---------------------------------

  describe "BH-WEB2-10: the name rules apply to the name people see" do
    setup do
      area = insert_area("Hall")
      bridge = insert_hue_bridge()
      lamp = insert_light(area, bridge, "Lamp")
      {:ok, warm} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      evening = insert_scene(area, "Evening", [lamp], warm)
      morning = insert_scene(area, "Morning", [lamp], warm)
      %{area: area, evening: evening, morning: morning}
    end

    # The scene editor saves a rename of an existing scene into `display_name`, which the
    # changeset neither trims, bounds, nor checks (`Schemas.Name` covers `name` only).
    test "renaming a scene to a name another scene of its Area shows is refused", ctx do
      {:ok, view, _html} = live(ctx.conn, "/areas/#{ctx.area.id}/scenes/#{ctx.morning.id}/edit")

      # Control: a rename to a free name saves.
      save_scene(view, "Late")
      assert Repo.get!(Scene, ctx.morning.id).display_name == "Late"

      save_scene(view, "Evening")

      shown =
        Repo.all(from(s in Scene, where: s.area_id == ^ctx.area.id)) |> Enum.map(&shown_name/1)

      assert Enum.sort(shown) == ["Evening", "Late"],
             "expected the rename to another scene's shown name refused; scenes show #{inspect(shown)}"
    end

    test "a renamed scene's shown name is trimmed and at most 120 characters", ctx do
      {:ok, view, _html} = live(ctx.conn, "/areas/#{ctx.area.id}/scenes/#{ctx.morning.id}/edit")

      save_scene(view, "  " <> String.duplicate("x", 300) <> "  ")
      shown = Repo.get!(Scene, ctx.morning.id) |> shown_name()

      assert String.length(shown) <= 120 and shown == String.trim(shown),
             "expected a trimmed name of at most 120 characters (or the rename refused); " <>
               "stored #{String.length(shown)} characters, padded: #{shown != String.trim(shown)}"
    end

    # New scenes are checked against the hidden `name` column only: a name no scene shows
    # is refused, and a name another scene shows is accepted.
    test "a new scene is checked against the names scenes show", ctx do
      {:ok, _} = Scenes.update_scene(ctx.morning, %{display_name: "Relax"})

      {:ok, view, _html} =
        live(ctx.conn, "/areas/#{ctx.area.id}/scenes/new?clone_scene_id=#{ctx.evening.id}")

      save_scene(view, "Morning")

      morning_ok? =
        Repo.exists?(from(s in Scene, where: s.name == "Morning" and s.id != ^ctx.morning.id))

      {:ok, view, _html} =
        live(ctx.conn, "/areas/#{ctx.area.id}/scenes/new?clone_scene_id=#{ctx.evening.id}")

      save_scene(view, "Relax")
      relax_count = Repo.aggregate(from(s in Scene, where: s.name == "Relax"), :count)

      assert morning_ok? and relax_count == 0,
             "expected 'Morning' (shown by no scene) accepted and 'Relax' (shown by a scene) " <>
               "refused; Morning created: #{morning_ok?}, Relax created: #{relax_count}"
    end

    # Rows that already clash keep saving while their name is not changed.
    test "renaming an Area to a name another Area shows is refused", %{conn: conn} do
      studio = insert_area("Studio")
      office = insert_area("Office")
      twin_a = Repo.insert!(%Area{name: "Twin", metadata: %{}})
      _twin_b = Repo.insert!(%Area{name: "Twin", metadata: %{}})

      # Control: an Area that already shares its name with another still saves when its name
      # is not changed.
      assert {:ok, _} = Hueworks.Areas.update_area(twin_a, %{metadata: %{"note" => "kept"}})

      {:ok, view, _html} = live(conn, "/areas")

      view
      |> element("button[phx-click='open_edit'][phx-value-id='#{office.id}']")
      |> render_click()

      view |> form("form[phx-submit='save_area']", %{"name" => "Studio"}) |> render_submit()

      shown = [Repo.get!(Area, studio.id), Repo.get!(Area, office.id)] |> Enum.map(&shown_name/1)

      assert shown == ["Studio", "Office"],
             "expected the rename to another Area's shown name refused; Areas show #{inspect(shown)}"
    end
  end

  # -- BH-WEB2-11: Duplicate picks a free name -------------------------------------------

  describe "BH-WEB2-11: duplicating picks a free name" do
    # `LightStates.duplicate/1` always names the copy "<name> Copy", which the name rules
    # from BH-WEB2-7 refuse the second time, and refuse outright for a name of 116
    # characters or more.
    test "duplicating a light state twice gives Copy and Copy 2", %{conn: conn} do
      {:ok, warm} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      duplicate = "button[phx-click='duplicate_light_state'][phx-value-id='#{warm.id}']"

      {:ok, view, _html} = live(conn, "/config/light-states")
      view |> element(duplicate) |> render_click()

      # Control: the first copy is "<name> Copy".
      assert Repo.exists?(from(ls in LightState, where: ls.name == "Warm Copy"))

      {:ok, view, _html} = live(conn, "/config/light-states")
      view |> element(duplicate) |> render_click()

      names = Repo.all(from(ls in LightState, select: ls.name, order_by: ls.id))

      assert names == ["Warm", "Warm Copy", "Warm Copy 2"],
             "expected a second copy named 'Warm Copy 2'; light states: #{inspect(names)}"
    end

    test "duplicating a light state with a long name shortens the copy's name", %{conn: conn} do
      long = String.duplicate("n", 118)
      {:ok, state} = Scenes.create_manual_light_state(long, %{"brightness" => "10"})

      {:ok, view, _html} = live(conn, "/config/light-states")

      view
      |> element("button[phx-click='duplicate_light_state'][phx-value-id='#{state.id}']")
      |> render_click()

      copies = Repo.all(from(ls in LightState, where: ls.id != ^state.id, select: ls.name))

      assert match?([name] when byte_size(name) <= 120, copies) and
               String.ends_with?(hd(copies), " Copy"),
             "expected one copy of at most 120 characters ending in ' Copy'; copies: " <>
               "#{inspect(copies)}"
    end

    # The scene editor prefills a clone with "<shown name> Copy" (`cloned_scene_name/1`); the
    # user can edit it, but the prefilled name is refused when that copy already exists.
    test "a cloned scene is prefilled with a free name", %{conn: conn} do
      area = insert_area("Hall")
      lamp = insert_light(area, insert_hue_bridge(), "Lamp")
      {:ok, warm} = Scenes.create_manual_light_state("Warm", %{"brightness" => "55"})
      evening = insert_scene(area, "Evening", [lamp], warm)

      {:ok, _view, html} = live(conn, "/areas/#{area.id}/scenes/new?clone_scene_id=#{evening.id}")
      # Control: with no copy yet, the prefill is "<name> Copy".
      assert html =~ ~s(value="Evening Copy")

      _copy = insert_scene(area, "Evening Copy", [lamp], warm)
      {:ok, _view, html} = live(conn, "/areas/#{area.id}/scenes/new?clone_scene_id=#{evening.id}")

      assert html =~ ~s(value="Evening Copy 2"),
             "expected the clone prefilled as 'Evening Copy 2' once 'Evening Copy' exists"
    end
  end
end
