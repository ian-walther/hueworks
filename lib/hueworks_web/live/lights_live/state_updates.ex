defmodule HueworksWeb.LightsLive.StateUpdates do
  @moduledoc false

  alias HueworksWeb.LightsLive.Actions.Result

  def apply_action_result(assigns, %Result{
        target_type: :light,
        target_id: id,
        attrs: attrs,
        status: status
      }) do
    %{
      light_state: Map.update(assigns.light_state, id, attrs, &Map.merge(&1, attrs)),
      status: status
    }
  end

  def apply_action_result(assigns, %Result{
        target_type: :group,
        target_id: id,
        attrs: attrs,
        status: status
      }) do
    %{
      group_state: Map.update(assigns.group_state, id, attrs, &Map.merge(&1, attrs)),
      status: status
    }
  end

  def replace_control_state(assigns, :light, id, state) when is_integer(id) and is_map(state) do
    %{light_state: Map.put(assigns.light_state, id, state)}
  end

  def replace_control_state(assigns, :group, id, state) when is_integer(id) and is_map(state) do
    %{group_state: Map.put(assigns.group_state, id, state)}
  end

  def put_active_scene(assigns, area_id, scene_id) when is_integer(area_id) do
    active_scene_by_area = assigns.active_scene_by_area || %{}

    active_scene_by_area =
      case scene_id do
        value when is_integer(value) -> Map.put(active_scene_by_area, area_id, value)
        _ -> Map.delete(active_scene_by_area, area_id)
      end

    %{active_scene_by_area: active_scene_by_area}
  end
end
