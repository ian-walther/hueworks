defmodule Hueworks.AuditWebBugHuntTest do
  @moduledoc """
  Bug-hunt tests from the audit of the bug-hunt fixes to scene and light-state authoring,
  for the parts that need no LiveView.

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks/audit_web_bug_hunt_test.exs --only bug_hunt
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{Repo, Scenes}
  alias Hueworks.Schemas.{Area, Light, LightState, SceneComponent, SceneComponentLight}

  defp insert_plain_light(area) do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue Bridge",
        host: "192.0.2.11",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    Repo.insert!(%Light{
      name: "Plain",
      display_name: "Plain",
      source: :hue,
      source_id: "plain-1",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: false,
      metadata: %{}
    })
  end

  # Inserts the component rows directly: the scene save refuses a color state on a light
  # without color, so a row like this exists only from before BH-WEB2-3's check, or after a
  # reimport cleared the light's `supports_color`.
  defp use_in_scene!(area, name, light, state) do
    {:ok, scene} = Scenes.create_scene(%{name: name, area_id: area.id})

    component =
      Repo.insert!(%SceneComponent{
        scene_id: scene.id,
        name: "Component 1",
        light_state_id: state.id,
        metadata: %{}
      })

    Repo.insert!(%SceneComponentLight{
      scene_component_id: component.id,
      light_id: light.id,
      default_power: :force_on
    })

    scene
  end

  # `LightStates.update/2` runs the color-target check on every update whose result is a
  # manual color state, not only on one that switches the state to color, so a state that
  # is already color and already used on a light without color can no longer be renamed or
  # have its brightness changed.
  test "a color state already used on a light without color can still be renamed and dimmed" do
    area = Repo.insert!(%Area{name: "Den", metadata: %{}})
    plain = insert_plain_light(area)

    # Control (BH-WEB2-3): switching a used temperature state to color is refused.
    {:ok, shared} =
      Scenes.create_manual_light_state("Shared", %{"brightness" => "55", "temperature" => "3000"})

    _evening = use_in_scene!(area, "Evening", plain, shared)

    assert {:error, %Ecto.Changeset{}} =
             Scenes.update_light_state(shared.id, %{
               config: %{"mode" => "color", "hue" => "120", "saturation" => "80"}
             })

    assert LightState.manual_mode(Repo.get!(LightState, shared.id).config) == :temperature

    {:ok, legacy} =
      Scenes.create_manual_light_state("Legacy Color", %{
        "mode" => "color",
        "brightness" => "60",
        "hue" => "200",
        "saturation" => "70"
      })

    _night = use_in_scene!(area, "Night", plain, legacy)

    rename = Scenes.update_light_state(legacy.id, %{name: "Legacy Renamed"})
    dim = Scenes.update_light_state(legacy.id, %{config: %{"brightness" => "20"}})

    assert match?({:ok, _}, rename) and match?({:ok, _}, dim),
           "expected the rename and the brightness change to save; rename: " <>
             "#{inspect(errors(rename))}, brightness: #{inspect(errors(dim))}"
  end

  defp errors({:error, %Ecto.Changeset{errors: errors}}), do: errors
  defp errors(other), do: other
end
