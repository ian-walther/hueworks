defmodule HueworksWeb.HouseholdImportBugHuntTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Hueworks.Import.Normalize.Hue
  alias Hueworks.Import.Plan
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, BridgeImport, Group, Light}

  test "HH-IMPORT-4: clearing a suggested or chosen Zone destination leaves it unassigned on initial import",
       %{conn: conn} do
    previous = Application.get_env(:hueworks, :import_pipeline)
    Application.put_env(:hueworks, :import_pipeline, __MODULE__.ZoneInventory)
    on_exit(fn -> restore_app_env(:hueworks, :import_pipeline, previous) end)

    hue =
      insert_bridge!(%{
        type: :hue,
        name: "Upstairs",
        host: "hue.invalid",
        credentials: %{"api_key" => "test"}
      })

    area = Repo.insert!(%Area{name: "Bedroom"})

    {:ok, view, _html} = live(conn, "/config/bridges/#{hue.id}/import")
    render(view)

    for id <- ["3", "4", "8"] do
      select_area(view, id, to_string(area.id))
    end

    assert has_element?(view, "#unassigned-area-groups-8 option[selected][value='#{area.id}']")
    select_area(view, "8", "")
    refute has_element?(view, "#unassigned-area-groups-8 option[selected][value='#{area.id}']")
    view |> element("button[phx-click='apply_materialization']") |> render_click()

    for id <- ["3", "4"],
        do: assert(Repo.get_by!(Light, bridge_id: hue.id, source_id: id).area_id == area.id)

    assert is_nil(Repo.get_by!(Group, bridge_id: hue.id, source_id: "8").area_id)
  end

  defp select_area(view, id, target) do
    view
    |> form("form[phx-change='set_entity_area'][data-source-id='#{id}']", %{
      target_area_id: target
    })
    |> render_change()
  end

  defmodule ZoneInventory do
    def create_import(bridge) do
      incoming =
        Hue.normalize(bridge, %{
          "lights" => %{"3" => %{"name" => "Left"}, "4" => %{"name" => "Right"}},
          "groups" => %{"8" => %{"type" => "Zone", "name" => "Reading", "lights" => ["3", "4"]}}
        })

      Repo.insert(%BridgeImport{
        bridge_id: bridge.id,
        raw_blob: %{},
        normalized_blob: incoming,
        review_blob: Plan.build_default(incoming),
        status: :normalized,
        imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
    end
  end
end
