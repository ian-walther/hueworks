defmodule HueworksWeb.AuditImportBugHuntTest do
  @moduledoc """
  Open findings from the audit of the import fixes, at the page level (BridgeReimportLive).
  Every test here is expected to fail until its finding is fixed; see
  planning/bug-hunt/01-findings.md.

      mix test test/hueworks_web/live/audit_import_bug_hunt_test.exs --only bug_hunt
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{Areas, Repo}
  alias Hueworks.Schemas.{Area, BridgeImport, Light}

  @env_keys [:import_pipeline, :import_pipeline_payload]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})
    Application.put_env(:hueworks, :import_pipeline, __MODULE__.PayloadPipeline)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
    end)

    :ok
  end

  # -- BH-WEB3-12: the review rebuilt after an out-of-date error uses the current Areas ------

  # Today BridgeReimportLive loads the Areas once, at mount, and maybe_refresh_stale_review/2
  # rebuilds the plan with `socket.assigns.areas`. A new light in a bridge room called "Den"
  # is prefilled with the HueWorks Area "Den"; after that Area is deleted the first Apply is
  # refused as out of date, and the rebuilt review prefills the deleted Area again, so every
  # further Apply is refused until the page is reloaded.
  test "the review rebuilt after an out-of-date error no longer targets a deleted Area", %{
    conn: conn
  } do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "hue-web3-12.test",
        credentials: %{"api_key" => "test-key"},
        enabled: true
      })

    put_payload(payload([], [hue_light("1", "Lamp", nil)]))

    {:ok, setup_view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
    render(setup_view)
    setup_view |> element("button[phx-click='apply_materialization']") |> render_click()

    den = Repo.insert!(%Area{name: "Den"})

    # The bridge now reports a room called "Den" with a new lamp in it.
    put_payload(
      payload([%{source: :hue, source_id: "9", name: "Den"}], [
        hue_light("1", "Lamp", nil),
        hue_light("2", "Den lamp", "9")
      ])
    )

    {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/reimport")
    render(view)

    import_den_lamp = fn ->
      render_change(view, "set_entity_resolution", %{
        "type" => "lights",
        "source_id" => "2",
        "resolution" => "import"
      })
    end

    import_den_lamp.()
    assert {:ok, _} = Areas.delete_area(den)

    # Controls: the first Apply after the delete is refused as out of date and imports
    # nothing; the rebuilt review lists the lamp again, and the operator chooses Import.
    first = view |> element("#apply-reimport") |> render_click()
    assert first =~ "out of date"
    assert Repo.aggregate(Light, :count) == 1

    import_den_lamp.()
    second = view |> element("#apply-reimport") |> render_click()

    lamp_area =
      case Repo.get_by(Light, bridge_id: bridge.id, source_id: "2") do
        nil -> :not_imported
        lamp -> lamp.area_id
      end

    seen = {second =~ "out of date", lamp_area}

    assert match?({false, area_id} when area_id != den.id and area_id != :not_imported, seen),
           "expected the second Apply to import the lamp outside the deleted Den " <>
             "(#{den.id}); got {second apply out of date, lamp area_id}=#{inspect(seen)}"
  end

  # -- fixtures ------------------------------------------------------------------------------

  defp hue_light(source_id, name, area_source_id) do
    %{
      source: :hue,
      source_id: source_id,
      name: name,
      area_source_id: area_source_id,
      capabilities: %{brightness: true},
      identifiers: %{},
      metadata: %{"uniqueid" => "uid-" <> source_id}
    }
  end

  defp payload(areas, lights),
    do: %{areas: areas, lights: lights, groups: [], memberships: %{group_lights: []}}

  defp put_payload(normalized),
    do: Application.put_env(:hueworks, :import_pipeline_payload, normalized)

  defmodule PayloadPipeline do
    @moduledoc false
    alias Hueworks.Import.Plan

    def create_import(bridge) do
      normalized = Application.get_env(:hueworks, :import_pipeline_payload)

      %BridgeImport{}
      |> BridgeImport.changeset(%{
        bridge_id: bridge.id,
        raw_blob: %{},
        normalized_blob: normalized,
        review_blob: Plan.build_default(normalized),
        status: :normalized,
        imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()
    end
  end
end
