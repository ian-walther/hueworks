defmodule Hueworks.MetaScenesTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.{ActiveScenes, Api, Areas, MetaScenes, Scenes}
  alias Hueworks.Control.DesiredState
  alias Hueworks.Schemas.{Area, Light, Scene}

  setup do
    hall = Repo.insert!(%Area{name: "Hallway"})
    bedroom = Repo.insert!(%Area{name: "Bedroom"})
    sleep = Repo.insert!(%Scene{name: "Sleep", area_id: hall.id})
    bedtime = Repo.insert!(%Scene{name: "Bedtime", area_id: bedroom.id})
    %{hall: hall, bedroom: bedroom, sleep: sleep, bedtime: bedtime}
  end

  test "only selected Areas are stored, and edits replace the choices", ctx do
    {:ok, shortcut} = MetaScenes.create(" Night ", %{ctx.hall.id => ctx.sleep.id})
    assert shortcut.name == "Night"
    assert choices(shortcut) == %{ctx.hall.id => ctx.sleep.id}
    {:ok, edited} = MetaScenes.update(shortcut, "Evening", %{ctx.bedroom.id => ctx.bedtime.id})
    assert choices(edited) == %{ctx.bedroom.id => ctx.bedtime.id}
    assert {:error, :not_found} = MetaScenes.activate("Night")
    assert {:ok, _} = MetaScenes.delete(edited)
    assert MetaScenes.list() == []
    assert Scenes.get_scene(ctx.bedtime.id)
  end

  test "names are unique, nonblank and distinct from the selector's Ready option" do
    assert {:ok, _} = MetaScenes.create("Sleep", %{})

    for name <- [" Sleep ", "  ", " Ready ", String.duplicate("a", 121)] do
      assert {:error, %Ecto.Changeset{errors: errors}} = MetaScenes.create(name, %{})
      assert errors[:name]
    end
  end

  test "a stale editor cannot save choices to a deleted shortcut", ctx do
    {:ok, shortcut} = MetaScenes.create("Night", %{})
    {:ok, _} = MetaScenes.delete(shortcut)

    assert {:error, %Ecto.Changeset{errors: errors}} =
             MetaScenes.update(shortcut, "Night", %{ctx.hall.id => ctx.sleep.id})

    assert errors[:id]
    assert MetaScenes.list() == []
  end

  test "a stale or cross-Area choice cannot partially save a rename or remove other choices",
       ctx do
    {:ok, shortcut} = MetaScenes.create("Night", %{ctx.hall.id => ctx.sleep.id})

    for id <- [ctx.bedtime.id, -1] do
      assert {:error, _} = MetaScenes.update(shortcut, "Changed", %{ctx.hall.id => id})
      assert [%{name: "Night"}] = MetaScenes.list()
      assert choices(shortcut) == %{ctx.hall.id => ctx.sleep.id}
    end
  end

  test "scene renames follow the ID, deletions clear only that Area, and an empty shortcut is safe",
       ctx do
    {:ok, shortcut} =
      MetaScenes.create("Night", %{ctx.hall.id => ctx.sleep.id, ctx.bedroom.id => ctx.bedtime.id})

    {:ok, other} = MetaScenes.create("Quiet", %{ctx.hall.id => ctx.sleep.id})
    {:ok, renamed} = Scenes.update_scene(ctx.sleep, %{name: "Red"})
    assert :ok = MetaScenes.activate("Night")
    assert ActiveScenes.get_for_area(ctx.hall.id).scene_id == renamed.id
    assert ActiveScenes.get_for_area(ctx.bedroom.id).scene_id == ctx.bedtime.id

    {:ok, _} = Scenes.delete_scene(renamed)
    assert choices(shortcut) == %{ctx.bedroom.id => ctx.bedtime.id}
    assert choices(other) == %{}
    {:ok, _} = Areas.delete_area(ctx.bedroom)
    assert choices(shortcut) == %{}
    assert :ok = MetaScenes.activate("Night")
    assert ActiveScenes.list_active_scenes() == []
  end

  test "applies ordinary scene intent, leaves omitted Areas alone and preserves manual power on repeats",
       ctx do
    bridge = insert_bridge!(%{type: :hue, name: "Hub", host: "hue.invalid", credentials: %{}})

    lamp =
      Repo.insert!(%Light{
        source: :hue,
        bridge_id: bridge.id,
        source_id: "1",
        name: "Lamp",
        area_id: ctx.hall.id
      })

    {:ok, state} =
      Scenes.create_manual_light_state("Dim", %{"brightness" => "20", "temperature" => "3000"})

    {:ok, _} =
      Scenes.replace_scene_components(ctx.sleep, [
        %{name: "Dim", light_ids: [lamp.id], light_state_id: to_string(state.id)}
      ])

    spare = Repo.insert!(%Area{name: "Office"})
    day = Repo.insert!(%Scene{area_id: spare.id, name: "Day"})
    {:ok, _, _} = Scenes.activate_scene(day.id)
    untouched = ActiveScenes.get_for_area(spare.id)

    {:ok, _} =
      MetaScenes.create("Night", %{ctx.hall.id => ctx.sleep.id, ctx.bedroom.id => ctx.bedtime.id})

    assert :ok = MetaScenes.activate("Night")
    assert %{power: :on, brightness: 20} = DesiredState.get(:light, lamp.id)
    assert {:ok, _} = Api.control_entity(:light, lamp.id, %{"power" => "off"})
    active = ActiveScenes.get_for_area(ctx.hall.id)
    assert ActiveScenes.power_overrides(active)[lamp.id] == :off
    :ok = ActiveScenes.clear_for_area(ctx.bedroom.id)
    Phoenix.PubSub.subscribe(Hueworks.PubSub, ActiveScenes.topic())

    assert :ok = MetaScenes.activate("Night")
    assert ActiveScenes.get_for_area(ctx.hall.id) == active
    assert %{power: :off} = DesiredState.get(:light, lamp.id)
    assert ActiveScenes.get_for_area(spare.id) == untouched
    assert ActiveScenes.get_for_area(ctx.bedroom.id).scene_id == ctx.bedtime.id
    assert_received {:active_scene_updated, _, _}
    refute_received {:active_scene_updated, _, _}

    # Ordinary explicit activation still resets the override.
    assert {:ok, _, _} = Scenes.activate_scene(ctx.sleep.id)
    assert %{power: :on} = DesiredState.get(:light, lamp.id)
  end

  defp choices(shortcut) do
    MetaScenes.get(shortcut.id).selections |> Map.new(&{&1.area_id, &1.scene_id})
  end
end
