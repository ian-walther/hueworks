defmodule Hueworks.DisabledGroupMembersBugHuntTest do
  @moduledoc """
  A disabled light that belongs to an enabled group is in use: the group is how it is
  shown and commanded (Ian, 2026-12-03: most bulbs disabled, almost everything controlled
  through groups). The scene builder already counts such a light among the lights a scene
  must cover (`Scenes.Builder`, `scene_relevant_light_ids/2`), and the run-time rule in
  `Scenes.Membership` agrees with it. The first block were failing reproductions until
  BH-SCN-13 was fixed; the second pins what that fix left as it was.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.HomeKit.ValueStore
  alias Hueworks.HomeKit.Writer
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Scenes
  alias Hueworks.Scenes.Active, as: ActiveScene
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  # A room as Ian runs it: two bulbs, both disabled, in one enabled group. A third bulb is
  # disabled and in no enabled group (its only group is disabled too): nothing shows it.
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

    left = light!(bridge, area, "Den Left")
    right = light!(bridge, area, "Den Right")
    spare = light!(bridge, area, "Den Spare")

    group = group!(bridge, area, "Den Lamps", [left, right], enabled: true)
    _unused = group!(bridge, area, "Den Spares", [spare], enabled: false)

    {:ok, half} = Scenes.create_manual_light_state("Den Half", %{"brightness" => "50"})
    {:ok, scene} = Scenes.create_scene(%{name: "Evening", area_id: area.id})

    # The spare's row is one left from before it was disabled.
    {:ok, _components} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Lamps",
          light_ids: [left.id, right.id, spare.id],
          light_state_id: to_string(half.id)
        }
      ])

    for light <- [left, right, spare], do: State.put(:light, light.id, %{power: :off})

    {:ok, area: area, scene: scene, group: group, left: left, right: right, spare: spare}
  end

  describe "BH-SCN-13: a scene drives the disabled members of an enabled group" do
    test "activation sets the scene's state for them", ctx do
      assert {:ok, _diff, _updated} = Scenes.activate_scene(ctx.scene.id)

      assert %{power: :on, brightness: 50} = DesiredState.get(:light, ctx.left.id)
      assert %{power: :on, brightness: 50} = DesiredState.get(:light, ctx.right.id)
    end

    test "the active scene covers them", ctx do
      assert Enum.sort(ActiveScene.scene_light_ids(ctx.scene.id)) ==
               Enum.sort([ctx.left.id, ctx.right.id])
    end

    test "power sent to the group under the active scene switches them", ctx do
      assert {:ok, _diff, _updated} = Scenes.activate_scene(ctx.scene.id)
      ids = [ctx.left.id, ctx.right.id]

      assert {:ok, %{power: :off}} = ManualControl.apply_power_action(ctx.area.id, ids, :off)
      assert %{power: :off} = DesiredState.get(:light, ctx.left.id)
      assert %{power: :off} = DesiredState.get(:light, ctx.right.id)

      assert {:ok, %{power: :on, brightness: 50}} =
               ManualControl.apply_power_action(ctx.area.id, ids, :on)

      assert %{power: :on, brightness: 50} = DesiredState.get(:light, ctx.left.id)
      assert %{power: :on, brightness: 50} = DesiredState.get(:light, ctx.right.id)
    end

    test "HomeKit switches the group off under the active scene", ctx do
      assert {:ok, _diff, _updated} = Scenes.activate_scene(ctx.scene.id)

      assert :ok =
               ValueStore.put_value(false, kind: :group, id: ctx.group.id, characteristic: :on)

      :ok = Writer.flush()

      assert %{power: :off} = DesiredState.get(:light, ctx.left.id)
      assert %{power: :off} = DesiredState.get(:light, ctx.right.id)
    end
  end

  describe "controls: what stays as it is" do
    test "a disabled light in no enabled group is left out of the scene", ctx do
      assert {:ok, _diff, _updated} = Scenes.activate_scene(ctx.scene.id)

      assert DesiredState.get(:light, ctx.spare.id) == nil
      refute ctx.spare.id in ActiveScene.scene_light_ids(ctx.scene.id)
    end

    test "a level sent to the group under the active scene is refused", ctx do
      {:ok, _active} = ActiveScenes.set_active(ctx.scene)

      assert ManualControl.apply_updates(ctx.area.id, [ctx.left.id, ctx.right.id], %{
               brightness: 42
             }) == {:error, :scene_active_manual_adjustment_not_allowed}

      assert DesiredState.get(:light, ctx.left.id) == nil
    end

    test "with no scene active the group is commanded as before", ctx do
      ids = [ctx.left.id, ctx.right.id]

      assert {:ok, _attrs} = ManualControl.apply_power_action(ctx.area.id, ids, :on)
      assert %{power: :on} = DesiredState.get(:light, ctx.left.id)
      assert %{power: :on} = DesiredState.get(:light, ctx.right.id)
    end
  end

  defp light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: Integer.to_string(System.unique_integer([:positive])),
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: false,
      metadata: %{}
    })
  end

  defp group!(bridge, area, name, lights, enabled: enabled) do
    group =
      Repo.insert!(%Group{
        name: name,
        display_name: name,
        source: :hue,
        source_id: "group-#{System.unique_integer([:positive])}",
        bridge_id: bridge.id,
        area_id: area.id,
        enabled: enabled,
        homekit_export_mode: :light,
        metadata: %{}
      })

    for light <- lights, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})

    group
  end
end
