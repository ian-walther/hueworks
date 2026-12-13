defmodule HueworksWeb.WarmProfilesLiveTest do
  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, ExtendedWarmProfile, Group, Light}

  describe "profile list" do
    test "an empty list explains where profiles are assigned", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/config/warm-profiles")

      assert html =~ "No warm profiles yet"
      assert html =~ ~s(href="/config/warm-profiles/new")
    end

    test "shows each profile's band and assignments and protects profiles in use", %{conn: conn} do
      used = insert_warm_profile!()
      unused = insert_warm_profile!(1800, 2700)
      %{light: light, group: group} = assign_kitchen(used)

      {:ok, view, html} = live(conn, "/config/warm-profiles")

      assert html =~ "Color from 2000K up to the 2700K crossover"
      assert html =~ "Used by 1 light and 1 group"
      assert html =~ light.display_name
      assert html =~ group.display_name
      assert html =~ "Not assigned"

      assert has_element?(
               view,
               "#warm-profile-#{used.id} button[phx-click='delete_profile'][disabled]"
             )

      refute has_element?(
               view,
               "#warm-profile-#{unused.id} button[phx-click='delete_profile'][disabled]"
             )

      view
      |> element("#warm-profile-#{unused.id} button[phx-click='delete_profile']")
      |> render_click()

      refute has_element?(view, "#warm-profile-#{unused.id}")
      assert ExtendedWarmProfiles.get_profile(unused.id) == nil
      assert ExtendedWarmProfiles.get_profile(used.id)
    end

    test "a delete request for a profile in use is refused with its assignments", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light} = assign_kitchen(profile)

      {:ok, view, _html} = live(conn, "/config/warm-profiles")

      html = render_click(view, "delete_profile", %{"id" => "#{profile.id}"})

      assert html =~ "Reassign these before deleting the profile"
      assert html =~ light.display_name
      assert ExtendedWarmProfiles.get_profile(profile.id)
    end

    test "duplicate opens the copy for editing", %{conn: conn} do
      profile = insert_warm_profile!()
      {:ok, view, _html} = live(conn, "/config/warm-profiles")

      view
      |> element("#warm-profile-#{profile.id} button[phx-click='duplicate_profile']")
      |> render_click()

      copy = Repo.get_by!(ExtendedWarmProfile, name: "Warm 2000-2700K Copy")
      assert_redirect(view, "/config/warm-profiles/#{copy.id}/edit")
    end
  end

  describe "profile editor" do
    test "a new profile starts from the default curve and saves", %{conn: conn} do
      {:ok, view, html} = live(conn, "/config/warm-profiles/new")

      assert html =~ "New Warm Profile"
      assert html =~ "Adjust the starting colors"
      assert has_element?(view, "#warm_profile_warm_x[value='0.50625']")
      assert has_element?(view, "#warm_profile_crossover_kelvin[value='2700']")
      assert has_element?(view, "#warm-profile-samples")

      render_submit(view, "save", %{"profile" => form_params(%{"name" => "Kitchen strips"})})

      profile = Repo.get_by!(ExtendedWarmProfile, name: "Kitchen strips")
      assert_redirect(view, "/config/warm-profiles/#{profile.id}/edit")

      assert ExtendedWarmProfile.encoding(profile) ==
               ExtendedWarmProfile.encoding(warm_profile())
    end

    test "invalid values are reported and nothing is saved", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/config/warm-profiles/new")

      html =
        render_submit(view, "save", %{
          "profile" => form_params(%{"name" => "Too narrow", "crossover_kelvin" => "2050"})
        })

      assert html =~ "Crossover Kelvin must be at least 100K above the warmest Kelvin"
      assert html =~ "Fix the values above to preview the curve."
      refute Repo.get_by(ExtendedWarmProfile, name: "Too narrow")
    end

    test "a bend that carries the curve out of range is reported, not clamped", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/config/warm-profiles/new")

      html =
        render_submit(view, "save", %{
          "profile" =>
            form_params(%{
              "name" => "Too bent",
              "warm_y" => "0.01",
              "crossover_x" => "0.4",
              "crossover_y" => "0.01",
              "warm_x" => "0.5",
              "bend" => "-0.05"
            })
        })

      assert html =~ "Bend takes y to 0 or below inside the band"
      refute has_element?(view, "#warm-profile-samples")
      refute Repo.get_by(ExtendedWarmProfile, name: "Too bent")
    end

    test "a shared profile lists everything a save will change", %{conn: conn} do
      profile = insert_warm_profile!()
      %{light: light, group: group} = assign_kitchen(profile)

      {:ok, view, html} = live(conn, "/config/warm-profiles/#{profile.id}/edit")

      assert html =~ "Used by 1 light and 1 group"
      assert html =~ "Saving changes every one of them"
      assert html =~ light.display_name
      assert html =~ group.display_name
      assert has_element?(view, "#warm-profile-duplicate")
    end

    test "clearing an existing name shows an error and allows retyping", %{conn: conn} do
      profile = insert_warm_profile!()
      {:ok, view, _} = live(conn, "/config/warm-profiles/#{profile.id}/edit")

      for name <- ["", "   "] do
        html = render_change(view, "update_form", %{"profile" => form_params(%{"name" => name})})
        assert html =~ "be blank"
      end

      render_submit(view, "save", %{"profile" => form_params(%{"name" => "Retyped"})})
      assert Repo.reload!(profile).name == "Retyped"
    end

    test "an editor cannot silently change newly assigned devices", %{conn: conn} do
      profile = insert_warm_profile!()
      {:ok, view, _} = live(conn, "/config/warm-profiles/#{profile.id}/edit")
      %{light: light} = assign_kitchen(profile)
      render_submit(view, "save", %{"profile" => form_params(%{"bend" => "0.01"})})
      assert Repo.reload!(profile).bend == profile.bend
      assert view |> element("#warm-profile-reload") |> render_click() =~ light.display_name
    end

    test "editing the crossover color previews the change beside the saved curve", %{conn: conn} do
      profile = insert_warm_profile!()
      {:ok, view, html} = live(conn, "/config/warm-profiles/#{profile.id}/edit")

      refute html =~ ">Saved<"
      assert has_element?(view, "#warm-profile-revert[disabled]")

      html =
        view
        |> form("#warm-profile-form", %{
          "profile" => %{"crossover_x" => "0.462", "crossover_y" => "0.418"}
        })
        |> render_change()

      assert html =~ ">Saved<"
      assert has_element?(view, "#warm-profile-back[data-confirm*='unsaved changes']")
      refute has_element?(view, "#warm-profile-revert[disabled]")
      assert has_element?(view, "#warm-profile-duplicate[data-confirm]")

      # The warm end keeps its color; only the upper band moves.
      assert sample_row(view, "first-child") == [
               "2000K",
               "0.50625",
               "0.42875",
               "0.50625,",
               "0.42875"
             ]

      tuned = %{warm_profile() | crossover_x: 0.462, crossover_y: 0.418}
      {edited_x, edited_y} = ExtendedWarm.xy(tuned, 2699)
      {saved_x, saved_y} = ExtendedWarm.xy(warm_profile(), 2699)

      assert sample_row(view, "last-child") ==
               ["2699K", "#{edited_x}", "#{edited_y}", "#{saved_x},", "#{saved_y}"]
    end

    test "saving applies the edit and revert restores the saved values", %{conn: conn} do
      profile = insert_warm_profile!()
      {:ok, view, _html} = live(conn, "/config/warm-profiles/#{profile.id}/edit")

      html =
        render_submit(view, "save", %{
          "profile" => form_params(%{"name" => "Kitchen strips", "bend" => "0.01"})
        })

      assert html =~ "Saved Kitchen strips."
      assert ExtendedWarmProfiles.get_profile(profile.id).bend == 0.01
      assert has_element?(view, "#warm-profile-revert[disabled]")

      view
      |> form("#warm-profile-form", %{"profile" => %{"bend" => "0.02"}})
      |> render_change()

      render_click(view, "revert", %{})

      assert has_element?(view, "#warm_profile_bend[value='0.01']")
      assert has_element?(view, "#warm-profile-revert[disabled]")
    end

    test "duplicate from the editor opens the unassigned copy", %{conn: conn} do
      profile = insert_warm_profile!()
      assign_kitchen(profile)

      {:ok, view, _html} = live(conn, "/config/warm-profiles/#{profile.id}/edit")
      view |> element("#warm-profile-duplicate") |> render_click()

      copy = Repo.get_by!(ExtendedWarmProfile, name: "Warm 2000-2700K Copy")
      assert_redirect(view, "/config/warm-profiles/#{copy.id}/edit")

      {:ok, _view, html} = live(conn, "/config/warm-profiles/#{copy.id}/edit")
      assert html =~ "Not assigned."
    end

    test "an unknown profile returns to the list", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/config/warm-profiles"}}} =
               live(conn, "/config/warm-profiles/999999/edit")
    end
  end

  test "the config overview and section navigation link to warm profiles", %{conn: conn} do
    insert_warm_profile!()
    {:ok, _view, html} = live(conn, "/config")

    assert html =~ "Warm Profiles"
    assert html =~ "1 configured"
    assert html =~ ~s(href="/config/warm-profiles")
  end

  defp form_params(overrides) do
    warm_profile_attrs()
    |> Map.new(fn {key, value} -> {Atom.to_string(key), to_string(value)} end)
    |> Map.merge(overrides)
  end

  defp sample_row(view, position) do
    view
    |> element("#warm-profile-samples tbody tr:#{position}")
    |> render()
    |> String.replace(~r/<[^>]+>/, " ")
    |> String.split()
  end

  defp assign_kitchen(profile) do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "z2m-ui-#{System.unique_integer([:positive])}",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    light =
      Repo.insert!(%Light{
        name: "Counter strip",
        display_name: "Counter strip",
        source: :z2m,
        source_id: "counter_strip",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        extended_warm_profile_id: profile.id
      })

    group =
      Repo.insert!(%Group{
        name: "Kitchen strips",
        display_name: "Kitchen strips",
        source: :z2m,
        source_id: "kitchen_strips",
        bridge_id: bridge.id,
        area_id: area.id,
        extended_warm_profile_id: profile.id
      })

    %{light: light, group: group}
  end
end
