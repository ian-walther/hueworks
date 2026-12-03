defmodule Hueworks.Control.TransitionPolicyTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{Operation, TransitionPolicy}
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{AppSetting, Area, Scene}

  setup do
    Repo.delete_all(AppSetting)
    :ok
  end

  test "manual policy uses the global transition and brightness scaling setting" do
    Repo.insert!(%AppSetting{
      scope: "global",
      default_transition_ms: 750,
      scale_transition_by_brightness: true
    })

    assert TransitionPolicy.manual() == %TransitionPolicy{
             duration_ms: 750,
             scaling: :brightness_delta
           }
  end

  test "no transition is longer than 24 hours" do
    day_ms = 24 * 60 * 60 * 1000

    assert TransitionPolicy.max_duration_ms() == day_ms
    assert TransitionPolicy.new(day_ms + 1, :none).duration_ms == day_ms
    assert TransitionPolicy.new(1_000_000_000_000_000, :none).duration_ms == day_ms
    assert TransitionPolicy.new(day_ms, :none).duration_ms == day_ms

    assert TransitionPolicy.scene_activation(%{activation_transition_ms: nil}, day_ms * 2) ==
             %TransitionPolicy{duration_ms: day_ms, scaling: :none}

    scene = Repo.insert!(%Scene{name: "Long", area_id: Repo.insert!(%Area{name: "Den"}).id})

    assert {:error, changeset} =
             Scenes.update_scene(scene, %{activation_transition_ms: day_ms + 1})

    assert Keyword.has_key?(changeset.errors, :activation_transition_ms)

    changeset = AppSetting.changeset(%AppSetting{}, %{default_transition_ms: day_ms + 1})
    assert Keyword.has_key?(changeset.errors, :default_transition_ms)
  end

  test "circadian policy is fixed and unscaled" do
    assert TransitionPolicy.circadian() == %TransitionPolicy{
             duration_ms: 500,
             scaling: :none
           }
  end

  test "a legacy direct transition override is represented on its operation" do
    Repo.insert!(%AppSetting{
      scope: "global",
      default_transition_ms: 750,
      scale_transition_by_brightness: true
    })

    assert Operation.new(transition_ms: 1_200).transition_policy == %TransitionPolicy{
             duration_ms: 1_200,
             scaling: :brightness_delta
           }
  end

  test "scene activation uses a saved custom duration or a one-shot override" do
    scene = %Scene{activation_transition_ms: 30_000}

    assert TransitionPolicy.scene_activation(scene) == %TransitionPolicy{
             duration_ms: 30_000,
             scaling: :none
           }

    assert TransitionPolicy.scene_activation(scene, 45_000) == %TransitionPolicy{
             duration_ms: 45_000,
             scaling: :none
           }
  end

  test "scene persistence accepts a ten-minute custom activation transition" do
    area = Repo.insert!(%Area{name: "Transition Policy Area"})

    assert {:ok, scene} =
             Scenes.create_scene(%{
               name: "Slow Evening",
               area_id: area.id,
               activation_transition_ms: 600_000
             })

    assert Repo.get!(Scene, scene.id).activation_transition_ms == 600_000

    assert {:error, changeset} = Scenes.update_scene(scene, %{activation_transition_ms: 0})
    assert Keyword.has_key?(changeset.errors, :activation_transition_ms)
  end
end
