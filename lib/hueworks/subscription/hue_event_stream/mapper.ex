defmodule Hueworks.Subscription.HueEventStream.Mapper do
  @moduledoc false

  alias Hueworks.Control.{GroupState, State, StateParser}

  def handle_resource(%{"type" => "light"} = resource, state) do
    with {:ok, v1_id} <- v1_id_from_event(resource, "/lights/"),
         %{id: db_id} <- Map.get(state.lights, v1_id) do
      GroupState.observe_light(state, db_id, StateParser.hue_event_state(resource))
    else
      _ -> :ok
    end
  end

  def handle_resource(%{"type" => "grouped_light"} = resource, state) do
    with {:ok, v1_id} <- v1_group_id(resource),
         %{id: db_id} <- Map.get(state.groups, v1_id) do
      attrs = StateParser.hue_event_state(resource)
      State.put(:group, db_id, attrs)
    else
      _ -> :ok
    end
  end

  def handle_resource(_resource, _state), do: :ok

  def needs_refresh?(resources, state) when is_list(resources) do
    Enum.any?(resources, fn
      %{"type" => "light"} = resource ->
        case v1_id_from_event(resource, "/lights/") do
          {:ok, v1_id} -> Map.get(state.lights, v1_id) == nil
          _ -> false
        end

      %{"type" => "grouped_light"} = resource ->
        case v1_group_id(resource) do
          {:ok, v1_id} -> Map.get(state.groups, v1_id) == nil
          _ -> false
        end

      _ ->
        false
    end)
  end

  defp v1_id_from_event(event, prefix) do
    v1_id_from_id_v1(event["id_v1"], prefix)
  end

  defp v1_id_from_id_v1(id_v1, prefix) when is_binary(id_v1) do
    case String.split(id_v1, prefix) do
      [_before, id] when id != "" -> {:ok, id}
      _ -> :error
    end
  end

  defp v1_id_from_id_v1(_id_v1, _prefix), do: :error

  defp v1_group_id(resource) do
    case v1_id_from_event(resource, "/groups/") do
      {:ok, _id} = ok ->
        ok

      :error ->
        owner_id_v1 = get_in(resource, ["owner", "id_v1"])
        v1_id_from_id_v1(owner_id_v1, "/groups/")
    end
  end
end
