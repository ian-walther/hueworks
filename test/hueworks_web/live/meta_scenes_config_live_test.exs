defmodule HueworksWeb.MetaScenesConfigLiveTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Hueworks.{ActiveScenes, MetaScenes, Repo, Scenes}
  alias Hueworks.Schemas.{Area, Scene}

  setup do
    main = Repo.insert!(%Area{name: "First", display_name: "Main Floor"})
    den = Repo.insert!(%Area{name: "Second", display_name: "Den"})
    auto = Repo.insert!(%Scene{area_id: main.id, name: "Day", display_name: "Auto"})
    dim = Repo.insert!(%Scene{area_id: den.id, name: "Dim"})
    %{main: main, den: den, auto: auto, dim: dim}
  end

  test "Config links to the list and the integration uses the existing selector setting", ctx do
    {:ok, _} = MetaScenes.create("Night", %{})
    {:ok, config, _} = live(ctx.conn, "/config")

    assert has_element?(
             config,
             ".hw-config-overview-card[href='/config/meta-scenes']",
             "1 configured"
           )

    {:ok, settings, _} = live(ctx.conn, "/config/integrations")

    assert has_element?(
             settings,
             "label[for=ha_export_area_selects_enabled]",
             "Export Scene Selectors"
           )

    {:ok, view, _} = live(ctx.conn, "/config/meta-scenes")
    assert has_element?(view, "nav a[aria-current='page']", "Meta Scenes")
    assert has_element?(view, ".hw-data-row", "0 Areas")
    refute has_element?(view, "button", "Activate")
  end

  test "create, edit and delete without activating a scene", ctx do
    {:ok, view, _} = live(ctx.conn, "/config/meta-scenes")
    assert has_element?(view, ".hw-empty-state")
    view |> element("#new-meta-scene") |> render_click()
    assert has_element?(view, "[role=dialog]", "New Meta Scene")

    assert view
           |> element("#meta-scene-form")
           |> render()
           |> Floki.parse_fragment!()
           |> Floki.find("label[for^='meta-area-']")
           |> Enum.map(&Floki.text/1) == ["Den", "Main Floor"]

    for area <- [ctx.main, ctx.den] do
      assert has_element?(view, "#meta-area-#{area.id} option:first-child[selected]", "None")
    end

    assert has_element?(view, "#meta-area-#{ctx.main.id} option", "Auto")
    refute has_element?(view, "#meta-area-#{ctx.den.id} option", "Auto")

    save(view, "Night", %{ctx.main.id => ctx.auto.id})
    refute has_element?(view, "[role=dialog]")
    [shortcut] = MetaScenes.list()
    row = "#meta-scene-#{shortcut.id}"
    assert has_element?(view, row, "1 Area")

    view |> element(row <> " button", "Edit") |> render_click()
    assert has_element?(view, "#meta-area-#{ctx.main.id} option[selected]", "Auto")
    save(view, "Bedtime", %{ctx.main.id => "", ctx.den.id => ctx.dim.id})
    assert has_element?(view, row, "Bedtime")
    view |> element(row <> " button", "Edit") |> render_click()
    assert has_element?(view, "#meta-area-#{ctx.main.id} option[selected]", "None")
    assert has_element?(view, "#meta-area-#{ctx.den.id} option[selected]", "Dim")
    view |> element("button", "Cancel") |> render_click()
    view |> element(row <> " button[data-confirm]", "Delete") |> render_click()
    assert has_element?(view, ".hw-empty-state")
    assert MetaScenes.list() == []
    assert ActiveScenes.list_active_scenes() == []
  end

  test "a failed save keeps the modal and choices; stale selections are not committed", ctx do
    {:ok, view, _} = live(ctx.conn, "/config/meta-scenes")
    view |> element("#new-meta-scene") |> render_click()
    save(view, "Ready", %{ctx.main.id => ctx.auto.id})
    assert has_element?(view, "[role=alert]", "reserved")
    assert has_element?(view, "#meta-area-#{ctx.main.id} option[selected]", "Auto")
    {:ok, _} = Scenes.delete_scene(ctx.auto)
    save(view, "Home", %{ctx.main.id => ctx.auto.id})
    assert has_element?(view, "[role=alert]", "review")
    refute has_element?(view, "#meta-area-#{ctx.main.id} option", "Auto")
    assert MetaScenes.list() == []
  end

  defp save(view, name, choices) do
    values = Map.new(choices, fn {area, scene} -> {to_string(area), to_string(scene)} end)
    view |> form("#meta-scene-form", %{"name" => name, "areas" => values}) |> render_submit()
  end
end
