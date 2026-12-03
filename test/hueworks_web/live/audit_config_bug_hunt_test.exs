defmodule HueworksWeb.AuditConfigBugHuntTest do
  @moduledoc """
  Reviewer findings on the General settings page and the Areas page. Every test here is
  tagged `:bug_hunt` and excluded from the default run:

      mix test test/hueworks_web/live/audit_config_bug_hunt_test.exs --only bug_hunt

  Nothing here reaches a bridge, a broker, or the network.
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{AppSettings, Repo}
  alias Hueworks.Schemas.{AppSetting, Area, PresenceInput}

  # A successful General save navigates away, which ends the view's process; the page it
  # left shows no notice then.
  defp flash(view) do
    if Process.alive?(view.pid), do: :sys.get_state(view.pid).socket.assigns.flash, else: %{}
  end

  defp settings_row, do: Repo.get_by(AppSetting, scope: "global")

  describe "General page on an install with no location (GeneralConfigLive)" do
    # BH-CFG-7 lets a save that does not touch the location skip it, and its entry says a
    # General-page save that changes only the default transition "stops needing a
    # location". The context does; the page does not. The browser hook preselects a zone
    # (BH-WEB4-7), the zone differs from the persisted "" (no coordinates, so no zone
    # chosen), `timezone` goes into the update, and `AppSettings.upsert_global/1` then uses
    # `AppSetting.global_changeset/2`, which requires latitude and longitude.
    test "a transition change saves on a fresh install with no location", %{conn: conn} do
      Repo.delete_all(AppSetting)

      # Control (BH-WEB4-7): coordinates with no zone chosen are refused, and nothing is stored.
      {:ok, view, _html} = live(conn, "/config/general")

      render_submit(view, "save_global_solar", %{
        "latitude" => "41.8781",
        "longitude" => "-87.6298",
        "timezone" => ""
      })

      assert settings_row() == nil

      # Control (BH-CFG-7): a save that does set a location still needs all three fields.
      render_hook(view, "browser_timezone", %{"timezone" => "America/Chicago"})
      render_submit(view, "save_global_solar", %{"latitude" => "41.8781", "longitude" => ""})
      assert settings_row() == nil
      assert flash(view)["error"] =~ "longitude"

      # The realistic flow: open General, the browser reports its zone, change only the
      # transition, press Save.
      {:ok, view, _html} = live(conn, "/config/general")
      render_hook(view, "browser_timezone", %{"timezone" => "America/Chicago"})
      render_submit(view, "save_global_solar", %{"default_transition_ms" => "300"})

      row = settings_row()

      assert row && row.default_transition_ms == 300,
             "the transition was not saved; the page says " <>
               inspect(flash(view)["error"]) <> ", row: " <> inspect(row)

      assert is_nil(row.latitude) and is_nil(row.longitude)
    end

    # The same save on a settings row an Integrations save created (BH-CFG-7): it has the
    # fallback timezone and no coordinates, so the page treats it as no zone chosen.
    test "a transition change saves on a settings row an integration created", %{conn: conn} do
      Repo.delete_all(AppSetting)
      assert {:ok, _} = AppSettings.upsert_global(%{homekit_bridge_name: "Test Bridge"})

      # Control: the row exists, without a location.
      assert %AppSetting{latitude: nil, longitude: nil} = settings_row()

      {:ok, view, _html} = live(conn, "/config/general")
      render_hook(view, "browser_timezone", %{"timezone" => "America/Chicago"})
      render_submit(view, "save_global_solar", %{"default_transition_ms" => "300"})

      row = settings_row()

      assert row.default_transition_ms == 300,
             "the transition was not saved; the page says " <> inspect(flash(view)["error"])

      assert row.homekit_bridge_name == "Test Bridge"
      assert is_nil(row.latitude) and is_nil(row.longitude)
    end
  end

  describe "a Presence Input removed in another tab (AreasLive)" do
    # `update_presence_input` and `delete_presence_input` look the input up and, when it is
    # gone, fall into an `else` branch that returns the socket unchanged: no notice, and the
    # stale row stays on the page. Refused saves elsewhere on this page put a notice
    # (BH-WEB1-3), and a vanished Area gets "Area not saved: it no longer exists.".
    test "renaming or deleting a Presence Input that no longer exists says so", %{conn: conn} do
      area = Repo.insert!(%Area{name: "Hall", metadata: %{}})

      kept =
        Repo.insert!(%PresenceInput{
          area_id: area.id,
          name: "Door",
          occupied: false,
          metadata: %{}
        })

      gone =
        Repo.insert!(%PresenceInput{
          area_id: area.id,
          name: "Motion",
          occupied: false,
          metadata: %{}
        })

      {:ok, view, _html} = live(conn, "/areas")

      # Control: renaming an input that exists works and clears nothing it should not.
      render_submit(view, "update_presence_input", %{
        "input_id" => "#{kept.id}",
        "name" => "Front Door"
      })

      assert Repo.get!(PresenceInput, kept.id).name == "Front Door"
      assert flash(view)["error"] == nil

      Repo.delete!(gone)

      render_submit(view, "update_presence_input", %{
        "input_id" => "#{gone.id}",
        "name" => "Hallway"
      })

      assert (flash(view)["error"] || "") =~ "no longer exists",
             "renaming a deleted Presence Input showed " <> inspect(flash(view))

      refute has_element?(view, "#presence-input-#{gone.id}"),
             "the deleted Presence Input is still listed after the refused rename"

      # Delete, from a page opened before the input was removed (a fresh mount has no notice).
      {:ok, view, _html} = live(conn, "/areas")
      Repo.delete!(Repo.get!(PresenceInput, kept.id))
      render_click(view, "delete_presence_input", %{"id" => "#{kept.id}"})

      assert (flash(view)["error"] || "") =~ "no longer exists",
             "deleting a deleted Presence Input showed " <> inspect(flash(view))

      refute has_element?(view, "#presence-input-#{kept.id}"),
             "the deleted Presence Input is still listed after the refused delete"
    end
  end
end
