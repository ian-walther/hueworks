defmodule Hueworks.Scenes.Membership do
  @moduledoc """
  Which of a scene's component lights the scene actually applies to.

  A scene drives only lights in its own Area that are enabled and are not linked
  duplicates. Component rows for other lights are kept, so a light that moves back,
  is re-enabled, or is unlinked rejoins the scene, but they never receive its state.
  """

  alias Hueworks.Schemas.Light

  def applies?(%Light{} = light, scene_area_id) do
    is_integer(scene_area_id) and light.area_id == scene_area_id and light.enabled != false and
      is_nil(light.canonical_light_id)
  end

  def applies?(_light, _scene_area_id), do: false
end
