defmodule HueworksWeb.Audit3PagesBugHuntTest do
  @moduledoc """
  Regression tests for the bug-hunt finding found while auditing the third fix run's
  manual-control changes. They were failing reproductions until the finding was fixed.
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.HomeKit.ValueStore
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Scenes.Active, as: ActiveScene
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  # A scene drives the lights of its Area that are in use (`Scenes.Membership`): a disabled
  # light in an enabled group is one of them (BH-SCN-13), a linked duplicate is not. Within
  # an Area with an active scene, `ManualControl` counts a light no scene can drive with the
  # lights the scene covers, not as a light that joined the Area after the scene was saved.
  # So a group with a disabled member or a linked duplicate stays "owned" by the scene: its
  # level controls are locked on both pages and HomeKit refuses a level for it.
  describe "BH-SCN-12: a disabled member does not take its group out of the active scene's hands" do
    setup do
      area = Repo.insert!(%Area{name: "Den", metadata: %{}})

      bridge =
        insert_bridge!(%{
          type: :hue,
          name: "Hue Bridge",
          host: "192.0.2.#{rem(System.unique_integer([:positive]), 200) + 20}",
          credentials: %{"api_key" => "key"},
          enabled: true
        })

      lamp = light!(bridge, area, "Reading Lamp", enabled: true)
      disabled = light!(bridge, area, "Unplugged Lamp", enabled: false)

      group =
        Repo.insert!(%Group{
          name: "Den Lamps",
          display_name: "Den Lamps",
          source: :hue,
          source_id: "group-#{System.unique_integer([:positive])}",
          bridge_id: bridge.id,
          area_id: area.id,
          enabled: true,
          homekit_export_mode: :light,
          metadata: %{}
        })

      for light <- [lamp, disabled],
          do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})

      # The scene editor asks for every light of an enabled group to be assigned, the
      # disabled one included (`Scenes.Builder`), so the saved scene has a row for both.
      {:ok, light_state} = Scenes.create_manual_light_state("Den Warm", %{"brightness" => "50"})
      {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{
            name: "Lamps",
            light_ids: [lamp.id, disabled.id],
            light_state_id: to_string(light_state.id)
          }
        ])

      {:ok, _active} = ActiveScenes.set_active(scene)
      State.put(:light, lamp.id, %{power: :on, brightness: 50})
      State.put(:light, disabled.id, %{power: :on, brightness: 50})

      # Controls: the scene applies to both members of the enabled group, and owns the
      # enabled lamp's level.
      assert Enum.sort(ActiveScene.scene_light_ids(scene.id)) == Enum.sort([lamp.id, disabled.id])

      assert ManualControl.apply_updates(area.id, [lamp.id], %{brightness: 42}) ==
               {:error, :scene_active_manual_adjustment_not_allowed}

      {:ok, area: area, lamp: lamp, disabled: disabled, group: group}
    end

    test "a level sent to the group is refused, and nothing is stored for the disabled light",
         ctx do
      result =
        ManualControl.apply_updates(ctx.area.id, [ctx.lamp.id, ctx.disabled.id], %{brightness: 42})

      assert {result, DesiredState.get(:light, ctx.disabled.id)} ==
               {{:error, :scene_active_manual_adjustment_not_allowed}, nil},
             "expected the level refused and nothing stored for the disabled light; got " <>
               "#{inspect(result)} and desired state " <>
               "#{inspect(DesiredState.get(:light, ctx.disabled.id))} for the disabled light"
    end

    test "the Lights page keeps the group's level controls locked", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/lights")

      # Control: the covered lamp's own slider is locked.
      assert has_element?(view, "#light-level-#{ctx.lamp.id}[disabled]")

      assert has_element?(view, "#group-level-#{ctx.group.id}[disabled]"),
             "the group's level slider is live while the scene owns its only enabled member"
    end

    test "the Control page offers no level controls for the group", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/control")

      open = fn type, id -> "button[phx-click='open_#{type}_control'][phx-value-id='#{id}']" end

      # Control: the covered lamp offers none either.
      refute has_element?(view, open.("light", ctx.lamp.id))

      refute has_element?(view, open.("group", ctx.group.id)),
             "the Control page offers \"Control\" for the group"
    end

    test "HomeKit refuses a Brightness write to the group", ctx do
      result =
        ValueStore.put_value(30, kind: :group, id: ctx.group.id, characteristic: :brightness)

      assert match?({:error, status} when is_integer(status), result),
             "HomeKit answered #{inspect(result)} for a group the scene owns"
    end

    # Power to the group goes through the scene for both members: the scene switches them
    # and applies its own level on the way back on, and the group card is shown what both
    # were given.
    test "power sent to the group switches both members through the scene", ctx do
      ids = [ctx.lamp.id, ctx.disabled.id]

      assert ManualControl.apply_power_action(ctx.area.id, ids, :off) == {:ok, %{power: :off}}
      assert DesiredState.get(:light, ctx.lamp.id) == %{power: :off}
      assert DesiredState.get(:light, ctx.disabled.id) == %{power: :off}

      assert ManualControl.apply_power_action(ctx.area.id, ids, :on) ==
               {:ok, %{power: :on, brightness: 50}}

      assert DesiredState.get(:light, ctx.lamp.id) == %{power: :on, brightness: 50}
      assert DesiredState.get(:light, ctx.disabled.id) == %{power: :on, brightness: 50}

      assert ActiveScenes.get_for_area(ctx.area.id).power_overrides ==
               %{to_string(ctx.lamp.id) => "on", to_string(ctx.disabled.id) => "on"}
    end

    test "the disabled light's own card is locked on the Lights page", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/lights")

      render_change(view, "toggle_light_disabled", %{"show_disabled_lights" => "true"})

      assert has_element?(view, "#light-level-#{ctx.disabled.id}[disabled]")
    end

    test "a linked duplicate in the group stays in the scene's hands", ctx do
      bridge = Repo.get!(Hueworks.Schemas.Bridge, ctx.lamp.bridge_id)

      duplicate =
        light!(bridge, ctx.area, "Reading Lamp (HA)",
          enabled: true,
          canonical_light_id: ctx.lamp.id
        )

      ids = [ctx.lamp.id, duplicate.id]

      assert ManualControl.scene_owned?(ids)

      assert ManualControl.scene_owned_ids([duplicate.id], %{ctx.group.id => ids}) ==
               %{lights: MapSet.new([duplicate.id]), groups: MapSet.new([ctx.group.id])}

      assert ManualControl.apply_updates(ctx.area.id, ids, %{brightness: 42}) ==
               {:error, :scene_active_manual_adjustment_not_allowed}

      assert DesiredState.get(:light, duplicate.id) == nil
    end

    test "with no scene active the group's level is applied", ctx do
      ids = [ctx.lamp.id, ctx.disabled.id]
      :ok = ActiveScenes.clear_for_area(ctx.area.id)

      refute ManualControl.scene_owned?(ids)
      assert {:ok, _diff} = ManualControl.apply_updates(ctx.area.id, ids, %{brightness: 42})
      assert %{brightness: 42} = DesiredState.get(:light, ctx.lamp.id)
    end
  end

  defp light!(bridge, area, name, extra) do
    Repo.insert!(
      struct(
        %Light{
          name: name,
          display_name: name,
          source: :hue,
          source_id: Integer.to_string(System.unique_integer([:positive])),
          bridge_id: bridge.id,
          area_id: area.id,
          metadata: %{}
        },
        extra
      )
    )
  end
end
