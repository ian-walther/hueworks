defmodule Hueworks.ControlStateActiveSceneTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.State
  alias Hueworks.Repo
  alias Hueworks.Scenes

  alias Hueworks.Schemas.{
    ActiveScene,
    Light,
    Area,
    Scene
  }

  defp insert_area do
    Repo.insert!(%Area{name: "Studio", metadata: %{}})
  end

  defp insert_bridge(type \\ :hue) do
    insert_bridge!(%{
      type: type,
      name: "Hue Bridge",
      host: "10.0.0.230",
      credentials: %{"api_key" => "key"},
      import_complete: false,
      enabled: true
    })
  end

  defp insert_light(area, bridge, attrs \\ %{}) do
    defaults = %{
      name: "Lamp",
      source: :hue,
      source_id: Integer.to_string(System.unique_integer([:positive])),
      bridge_id: bridge.id,
      area_id: area.id,
      metadata: %{}
    }

    Repo.insert!(struct(Light, Map.merge(defaults, attrs)))
  end

  defp insert_scene(area) do
    Repo.insert!(%Scene{name: "Chill", area_id: area.id, metadata: %{}})
  end

  test "external state divergence does not clear active scene for the area" do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge)
    scene = insert_scene(area)

    {:ok, _} = ActiveScenes.set_active(scene)
    _ = DesiredState.put(:light, light.id, %{power: :on, brightness: 50, kelvin: 3000})

    _ = State.put(:light, light.id, %{power: :on, brightness: 40, kelvin: 3000})

    assert %ActiveScene{scene_id: scene_id} = Repo.get_by(ActiveScene, area_id: area.id)
    assert scene_id == scene.id
  end

  test "power-only state changes do not clear active scene" do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge)
    scene = insert_scene(area)

    {:ok, _} = ActiveScenes.set_active(scene)
    _ = DesiredState.put(:light, light.id, %{power: :on, brightness: 46, kelvin: 3000})

    _ = State.put(:light, light.id, %{power: :off, brightness: 46, kelvin: 3000})

    assert %ActiveScene{scene_id: scene_id} = Repo.get_by(ActiveScene, area_id: area.id)
    assert scene_id == scene.id
  end

  test "bootstrap state refresh does not clear active scene" do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge)
    scene = insert_scene(area)

    {:ok, _} = ActiveScenes.set_active(scene)
    _ = DesiredState.put(:light, light.id, %{power: :on, brightness: 24, kelvin: 3000})

    _ =
      State.put(:light, light.id, %{power: :on, brightness: 31, kelvin: 3000})

    assert %ActiveScene{scene_id: scene_id} = Repo.get_by(ActiveScene, area_id: area.id)
    assert scene_id == scene.id
  end

  defp activate_for_light(area, light) do
    scene = insert_scene(area)

    {:ok, state} =
      Scenes.create_manual_light_state("Desk", %{"brightness" => "45", "temperature" => "3000"})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{name: "Desk", light_ids: [light.id], light_state_id: state.id}
      ])

    {:ok, _, _} = Scenes.activate_scene(scene.id)
    scene
  end

  test "manual scene reapply keeps the active scene row after later physical updates land" do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge, %{supports_temp: true})
    scene = activate_for_light(area, light)

    assert {:ok, _} = Hueworks.Lights.ManualControl.apply_power_action([light.id], :off)
    assert %{power: :off} = DesiredState.get(:light, light.id)
    _ = State.put(:light, light.id, %{power: :on, brightness: 50, kelvin: 3000})

    assert %ActiveScene{scene_id: scene_id} = Repo.get_by(ActiveScene, area_id: area.id)
    assert scene_id == scene.id
  end

  test "manual power override does not apply when its active-scene latch fails to persist" do
    area = insert_area()
    bridge = insert_bridge()
    light = insert_light(area, bridge)
    activate_for_light(area, light)
    before = DesiredState.get(:light, light.id)
    assert %{power: :on} = before

    persist_fun = fn _active_scene, _power_overrides -> {:error, :forced_persist_failure} end

    assert {:error, :forced_persist_failure} =
             ActiveScenes.with_current(area.id, fn current ->
               Scenes.Active.recompute_lights(current, [light.id],
                 power_override: :off,
                 power_override_persist_fun: persist_fun
               )
             end)

    assert DesiredState.get(:light, light.id) == before
    assert ActiveScenes.get_for_area(area.id).power_overrides == %{}
  end
end
