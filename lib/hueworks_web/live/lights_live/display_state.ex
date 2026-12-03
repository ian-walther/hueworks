defmodule HueworksWeb.LightsLive.DisplayState do
  @moduledoc false

  alias Hueworks.Control.{GroupState, State}
  alias Hueworks.Groups
  alias Hueworks.Kelvin

  # A group's button shows the group's own stored state. A group with none (neither its
  # bridge nor a member report has written one) is drawn from its members instead, the same
  # projection a member report writes. Groups the Control page loads carry `:light_ids`; the
  # others' members are read only for the groups that need them.
  def build_group_state(groups) do
    stored = Map.new(groups, &{&1.id, State.get(:group, &1.id)})

    member_ids =
      groups
      |> Enum.filter(&(is_nil(stored[&1.id]) and not is_list(Map.get(&1, :light_ids))))
      |> Enum.map(& &1.id)
      |> Groups.light_ids_by_group()

    build_entity_state(groups, fn group ->
      stored[group.id] || GroupState.derive_from_light_ids(member_light_ids(group, member_ids))
    end)
  end

  defp member_light_ids(%{light_ids: light_ids}, _member_ids) when is_list(light_ids),
    do: light_ids

  defp member_light_ids(group, member_ids), do: Map.get(member_ids, group.id, [])

  def build_light_state(lights), do: build_entity_state(lights, &State.get(:light, &1.id))

  def merge(existing, updates), do: Map.merge(existing, updates)
  def merge_light(existing, nil, updates), do: merge(existing, updates)

  def merge_light(existing, light, updates) do
    merged = merge(existing, updates)

    if preserve_extended_display_kelvin?(light, existing, updates) do
      Map.put(merged, :kelvin, existing[:kelvin])
    else
      merged
    end
  end

  def replace(_existing, updates), do: updates
  def replace_light(_existing, nil, updates), do: updates

  def replace_light(existing, light, updates) do
    if preserve_extended_display_kelvin?(light, existing, updates) do
      Map.put(updates, :kelvin, existing[:kelvin])
    else
      updates
    end
  end

  defp build_entity_state(entities, stored_state) do
    Enum.reduce(entities, %{}, fn entity, acc ->
      {min_k, max_k} = Hueworks.Kelvin.derive_range(entity)
      kelvin = round((min_k + max_k) / 2)

      defaults = %{
        brightness: 75,
        kelvin: kelvin,
        power: :off
      }

      state =
        defaults
        |> Map.merge(stored_state.(entity) || %{})

      Map.put(acc, entity.id, state)
    end)
  end

  defp preserve_extended_display_kelvin?(
         %{extended_kelvin_range: true} = light,
         existing,
         updates
       ) do
    current_kelvin = existing[:kelvin]
    incoming_kelvin = updates[:kelvin]
    ambiguous_floor = Kelvin.extended_boundary_kelvin(light)
    extended_boundary = Kelvin.extended_boundary_kelvin(light)

    is_number(current_kelvin) and current_kelvin < extended_boundary and
      is_number(incoming_kelvin) and
      incoming_kelvin == ambiguous_floor
  end

  defp preserve_extended_display_kelvin?(_light, _existing, _updates), do: false
end
