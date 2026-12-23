defmodule Hueworks.Control.GroupState do
  @moduledoc false

  alias Hueworks.Control.State
  alias Hueworks.Import.GroupCompleteness

  # Streams project immediately. Bootstrap batches the same projections
  # until all accepted member readings have landed.
  def observe_light(indexes, light_id, attrs) when map_size(attrs) > 0 do
    State.put(:light, light_id, attrs)
    refresh_memberships(indexes, light_id)
  end

  def observe_light(_indexes, _light_id, _attrs), do: :ok

  def refresh_memberships(indexes, light_id) do
    indexes.groups_by_light
    |> Map.get(light_id, [])
    |> Enum.each(&refresh_group(indexes, &1))
  end

  def refresh_group(indexes, source_id, opts \\ [])

  def refresh_group(indexes, {:linked, group_id} = key, []) do
    State.project_group(group_id, Map.fetch!(indexes.group_members, key), true)
  end

  def refresh_group(indexes, source_id, opts) do
    group = Map.fetch!(indexes.groups, source_id)
    ids = Map.get(indexes.group_members, source_id, [])
    State.project_group(group.id, ids, complete?(group, ids), opts)
  end

  def complete?(group, ids) do
    GroupCompleteness.complete?(group.metadata) and
      length(group.metadata["members"] || []) <= length(ids)
  end

  # Project from the latest members under the state writer. A group losing
  # consensus is not a sparse report: explicitly retire its old color only
  # when the active members actually disagree, not when data is missing.
  def project(current, ids, complete?) do
    states = member_states(ids)
    projected = derive_members(states, ids, complete?)

    if projected != %{} do
      current =
        if color_disagreement?(states, projected) do
          Map.drop(current, [:kelvin, :x, :y])
        else
          current
        end

      Hueworks.Control.LightStateSemantics.merge_state(current, projected)
    end
  end

  defp color_disagreement?(states, %{power: :on} = projected)
       when not is_map_key(projected, :kelvin) and not is_map_key(projected, :x) do
    colored =
      Enum.filter(states, fn s ->
        s[:power] == :on and
          (is_number(s[:kelvin]) or (is_number(s[:x]) and is_number(s[:y])))
      end)

    length(colored) >= 2 and put_group_color(%{}, colored) == %{}
  end

  defp color_disagreement?(_, _), do: false

  def derive_from_light_ids(ids, complete? \\ true) do
    derive_members(member_states(ids), ids, complete?)
  end

  defp member_states(ids), do: Enum.map(ids, &State.get(:light, &1)) |> Enum.reject(&is_nil/1)

  defp derive_members(states, ids, complete?) do
    case derive_from_states(states, length(ids)) do
      %{power: :off} when not complete? -> %{}
      projected -> projected
    end
  end

  def derive_from_states(states, expected_count)
      when is_list(states) and is_integer(expected_count) do
    on_states = Enum.filter(states, &(normalize_power(fetch_value(&1, :power)) == :on))
    off_states = Enum.filter(states, &(normalize_power(fetch_value(&1, :power)) == :off))

    base =
      cond do
        on_states != [] -> %{power: :on}
        expected_count > 0 and length(off_states) == expected_count -> %{power: :off}
        true -> %{}
      end

    base
    |> maybe_put_group_brightness(on_states)
    |> put_group_color(on_states)
  end

  def derive_from_states(_states, _expected_count), do: %{}

  defp put_group_color(group_state, on_states) do
    group_state
    |> maybe_put_group_kelvin(on_states)
    |> maybe_put_group_xy(on_states)
  end

  defp maybe_put_group_brightness(group_state, on_states) do
    on_states
    |> numeric_values(:brightness)
    |> put_average_if_complete(group_state, :brightness, length(on_states))
  end

  defp maybe_put_group_kelvin(group_state, on_states) do
    kelvin_values = numeric_values(on_states, :kelvin)

    if kelvin_values != [] and length(kelvin_values) == length(on_states) do
      min_k = Enum.min(kelvin_values)
      max_k = Enum.max(kelvin_values)

      if max_k - min_k <= 50 do
        Map.put(group_state, :kelvin, round(Enum.sum(kelvin_values) / length(kelvin_values)))
      else
        group_state
      end
    else
      group_state
    end
  end

  defp maybe_put_group_xy(%{kelvin: _kelvin} = group_state, _on_states), do: group_state

  defp maybe_put_group_xy(group_state, on_states) do
    x_values = numeric_values(on_states, :x)
    y_values = numeric_values(on_states, :y)

    if xy_values_complete?(x_values, y_values, on_states) and values_within?(x_values, 0.01) and
         values_within?(y_values, 0.01) do
      group_state
      |> Map.put(:x, Float.round(Enum.sum(x_values) / length(x_values), 4))
      |> Map.put(:y, Float.round(Enum.sum(y_values) / length(y_values), 4))
    else
      group_state
    end
  end

  defp numeric_values(states, key) do
    states
    |> Enum.map(&fetch_number(&1, key))
    |> Enum.reject(&is_nil/1)
  end

  defp fetch_number(state, key) do
    case fetch_value(state, key) do
      value when is_number(value) -> value
      _ -> nil
    end
  end

  defp fetch_value(state, key) when is_map(state) and is_atom(key) do
    Map.get(state, key)
  end

  defp fetch_value(_state, _key), do: nil

  defp put_average_if_complete([], group_state, _key, _expected_count), do: group_state

  defp put_average_if_complete(values, group_state, key, expected_count) do
    if length(values) == expected_count do
      Map.put(group_state, key, round(Enum.sum(values) / length(values)))
    else
      group_state
    end
  end

  defp xy_values_complete?(x_values, y_values, on_states) do
    expected_count = length(on_states)

    expected_count > 0 and length(x_values) == expected_count and
      length(y_values) == expected_count
  end

  defp values_within?(values, tolerance) when is_list(values) and values != [] do
    Enum.max(values) - Enum.min(values) <= tolerance
  end

  defp values_within?(_values, _tolerance), do: false

  defp normalize_power(:on), do: :on
  defp normalize_power(:off), do: :off
  defp normalize_power(_power), do: nil
end
