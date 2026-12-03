defmodule Hueworks.Lights.ManualControl do
  @moduledoc """
  The shared path for manual light commands from every entry point.

  With no scene active (Ian, 2026-11-29): an off command switches a light off and drops
  any levels sent with it. A level or color sent to a light that is off switches it on,
  taking the attributes it was not sent from the manual baseline (a color replaces the
  baseline temperature). A level or color sent to a light that is already on changes only
  what was sent. A bare on leaves a light that is already on alone and brings one that is
  off to the baseline. Each target light is judged on its own.

  With a scene active, levels are refused and power follows the scene. An on that carries
  a level, sent to a target with a light that is not already on, is applied as a power-on
  through the scene and its levels are dropped.

  Each target light is commanded under its own Area, whatever Area the caller names: a group's
  members placed in other Areas are planned there and follow their own Area's active scene. Within
  an Area with an active scene, only the lights the scene covers
  (`Scenes.Active.scene_light_ids/1`) follow it; a light it does not cover (one that joined the
  Area after the scene was last saved) takes the no-scene path. A disabled light in an enabled
  group is in use (`Scenes.Membership`), so it is treated like an enabled light: the scene covers
  it when it holds it, and power sent through the group switches it. A light no scene can drive (a
  linked duplicate, or a disabled light in no enabled, unlinked group) counts with the covered
  lights there, so it stays in the scene's hands and the scene stores nothing for it. A command is
  applied to every target light that allows it; it is refused
  (`:scene_active_manual_adjustment_not_allowed`) only when every target refuses it, and answered
  `{:invalid_area_id, nil}` only when no target light has an Area. Lights with no Area are
  otherwise skipped. Nothing is committed for a command that is refused.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.Apply, as: ControlApply
  alias Hueworks.Control.{DesiredState, GroupState, LightStateSemantics, ManualBaseline, State}
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Scenes.Active, as: ActiveScene
  alias Hueworks.Scenes.Membership
  alias Hueworks.Schemas.Light

  @level_keys [:brightness, :kelvin, :x, :y]

  # The caller's Area is not used for membership; each light's own Area is.
  def apply_updates(_area_id, light_ids, desired_update, opts \\ [])
      when is_list(light_ids) and is_map(desired_update) and is_list(opts) do
    update = LightStateSemantics.normalize_keys(desired_update)
    levels? = manual_adjustment_keys?(desired_update)

    with {:ok, parts} <- partition_by_area(light_ids) do
      parts
      |> Enum.flat_map(fn part -> update_part(part, update, levels?, opts) end)
      |> merge_update_results()
    end
  end

  def apply_power_action(_area_id, light_ids, power, opts \\ [])
      when is_list(light_ids) and power in [:on, :off] and is_list(opts) do
    with {:ok, parts} <- partition_by_area(light_ids) do
      parts
      |> Enum.flat_map(fn part -> power_part(part, power, opts) end)
      |> merge_power_results()
    end
  end

  @doc """
  Whether the active scenes own the levels of every target light: each light with an Area
  is covered by its own Area's active scene.
  """
  def scene_owned?(light_ids) when is_list(light_ids) do
    case partition_by_area(light_ids) do
      {:ok, [_ | _] = parts} -> Enum.all?(parts, &(&1.uncovered == []))
      _other -> false
    end
  end

  @doc """
  `scene_owned?/1` for every light and group a page shows, with one query per active scene
  and one for the group members' Areas: the IDs of the lights, and of the groups, whose
  levels the active scenes own. A light is owned when its own Area's active scene covers
  it; a group when at least one member has an Area and every member that has one is
  covered. `light_ids_by_group` maps each group ID to its member light IDs. Pages hold the
  answer as an assign instead of calling `scene_owned?/1` for each card.
  """
  def scene_owned_ids(light_ids, light_ids_by_group)
      when is_list(light_ids) and is_map(light_ids_by_group) do
    covered = covered_light_ids()

    %{
      lights: light_ids |> Enum.filter(&MapSet.member?(covered, &1)) |> MapSet.new(),
      groups: owned_group_ids(light_ids_by_group, covered)
    }
  end

  # The lights the active scenes cover, with the lights of those Areas no scene can drive.
  defp covered_light_ids do
    active_scenes = ActiveScenes.list_active_scenes()

    active_scenes
    |> Enum.flat_map(&ActiveScene.scene_light_ids(&1.scene_id))
    |> Enum.concat(undrivable_light_ids(Enum.map(active_scenes, & &1.area_id)))
    |> MapSet.new()
  end

  # Lights in the given Areas that no scene drives (`Scenes.Membership`): linked duplicates,
  # and lights not in use (disabled and in no enabled, unlinked group). A disabled light in
  # an enabled group is drivable and is not among them. Within an Area with an active scene
  # they stay in its hands.
  defp undrivable_light_ids([]), do: []

  defp undrivable_light_ids(area_ids) do
    drivable =
      from(l in Light, as: :light, where: l.area_id in ^area_ids, select: l.id)
      |> Membership.where_drivable()

    from(l in Light,
      where: l.area_id in ^area_ids and l.id not in subquery(drivable),
      select: l.id
    )
    |> Repo.all()
  end

  defp owned_group_ids(light_ids_by_group, covered) do
    if MapSet.size(covered) == 0 do
      MapSet.new()
    else
      member_areas =
        light_ids_by_group
        |> Map.values()
        |> List.flatten()
        |> Enum.filter(&is_integer/1)
        |> Enum.uniq()
        |> light_areas()

      for {group_id, member_ids} <- light_ids_by_group,
          placed = Enum.filter(member_ids, &is_integer(Map.get(member_areas, &1))),
          placed != [] and Enum.all?(placed, &MapSet.member?(covered, &1)),
          into: MapSet.new(),
          do: group_id
    end
  end

  # The target lights by their own Area, in the order the Areas first appear, each split
  # into the lights the Area's active scene covers and the rest (all of them when no scene
  # is active). IDs without a row or an Area are left out; `skipped?` says some were.
  defp partition_by_area(light_ids) do
    ids = light_ids |> Enum.filter(&is_integer/1) |> Enum.uniq()
    areas = light_areas(ids)
    placed = Enum.filter(ids, &is_integer(Map.get(areas, &1)))
    skipped? = length(placed) < length(ids)

    cond do
      ids == [] ->
        {:ok, []}

      placed == [] ->
        {:error, {:invalid_area_id, nil}}

      true ->
        placed
        |> Enum.group_by(&Map.fetch!(areas, &1))
        |> Enum.sort_by(fn {_area_id, [first | _]} -> Enum.find_index(placed, &(&1 == first)) end)
        |> Enum.map(fn {area_id, area_light_ids} ->
          area_id |> split_covered(area_light_ids) |> Map.put(:skipped?, skipped?)
        end)
        |> then(&{:ok, &1})
    end
  end

  defp light_areas([]), do: %{}

  defp light_areas(ids) do
    Repo.all(from(l in Light, where: l.id in ^ids, select: {l.id, l.area_id}))
    |> Map.new()
  end

  defp split_covered(area_id, light_ids) do
    {covered, uncovered} =
      case ActiveScenes.get_for_area(area_id) do
        nil ->
          {[], light_ids}

        active_scene ->
          scene_lights =
            active_scene.scene_id
            |> ActiveScene.scene_light_ids()
            |> Enum.concat(undrivable_light_ids([area_id]))
            |> MapSet.new()

          Enum.split_with(light_ids, &MapSet.member?(scene_lights, &1))
      end

    %{area_id: area_id, covered: covered, uncovered: uncovered}
  end

  # A level update: lights outside an active scene take it as with no scene; covered lights
  # refuse levels, except that an on carrying them, sent to covered lights that are not all
  # on, is a power-on through the scene with the levels dropped. An update without levels
  # (a bare power) is committed as given.
  defp update_part(part, update, levels?, opts) do
    opts = area_opts(opts, part.area_id)

    no_scene =
      if part.uncovered == [],
        do: [],
        else: [commit_updates(part.area_id, part.uncovered, update, opts)]

    scene =
      cond do
        part.covered == [] ->
          []

        not levels? ->
          [commit_updates(part.area_id, part.covered, update, opts)]

        scene_power_on?(update, part.covered) ->
          trace = Keyword.get(opts, :trace) || power_trace(part.area_id, :on)

          case recompute_scene_power(part.area_id, part.covered, :on, trace) do
            {:ok, diff, _updated} -> [{:ok, diff}]
            other -> [other]
          end

        true ->
          [{:error, :scene_active_manual_adjustment_not_allowed}]
      end

    no_scene ++ scene
  end

  defp commit_updates(area_id, light_ids, update, opts) do
    light_ids
    |> Enum.map(&{&1, light_update(update, &1)})
    |> commit_light_updates(area_id, opts)
    |> case do
      {:ok, %{plan_diff: plan_diff}} -> {:ok, plan_diff}
      other -> other
    end
  end

  # The command is applied where it is allowed; it is refused only when every part refused
  # it. Any other error is returned as is.
  defp merge_update_results(results) do
    refused = {:error, :scene_active_manual_adjustment_not_allowed}

    cond do
      results == [] ->
        {:ok, %{}}

      error = Enum.find(results, &(match?({:error, _}, &1) and &1 != refused)) ->
        error

      Enum.all?(results, &(&1 == refused)) ->
        refused

      true ->
        results
        |> Enum.flat_map(fn
          {:ok, diff} when is_map(diff) -> [diff]
          _other -> []
        end)
        |> Enum.reduce(%{}, &Map.merge(&2, &1))
        |> then(&{:ok, &1})
    end
  end

  defp power_part(part, power, opts) do
    trace = area_trace(Keyword.get(opts, :trace), part.area_id, power)

    no_scene =
      if part.uncovered == [] do
        []
      else
        light_updates = Enum.map(part.uncovered, &{&1, power_update(power, &1)})

        case commit_light_updates(light_updates, part.area_id, trace: trace) do
          {:ok, _result} -> [{:ok, power_display_attrs(power, light_updates)}]
          other -> [other]
        end
      end

    scene =
      if part.covered == [] do
        []
      else
        case recompute_scene_power(part.area_id, part.covered, power, trace) do
          {:ok, _diff, updated} -> [{:ok, display_attrs(updated, part.covered)}]
          other -> [other]
        end
      end

    # A light with no Area was not applied, so the group's card shows nothing optimistic.
    skipped = if part.skipped?, do: [{:ok, %{}}], else: []

    no_scene ++ scene ++ skipped
  end

  # One part's display attributes stand as they are. Several parts show what they agree on;
  # a part (or a skipped light) that shows nothing makes the whole show nothing, so a group
  # card never borrows the state of lights the command did not apply.
  defp merge_power_results(results) do
    case Enum.find(results, &match?({:error, _}, &1)) do
      nil ->
        attrs = Enum.map(results, fn {:ok, attrs} -> attrs end)

        cond do
          attrs == [] -> {:ok, %{}}
          Enum.any?(attrs, &(&1 == %{})) -> {:ok, %{}}
          true -> {:ok, Enum.reduce(attrs, &common_attrs/2)}
        end

      error ->
        error
    end
  end

  defp common_attrs(left, right) do
    left
    |> Enum.filter(fn {key, value} -> Map.get(right, key) == value end)
    |> Map.new()
  end

  # Each per-Area commit carries its own trace with that Area's id: queue replacement and
  # trace summaries key on it.
  defp area_opts(opts, area_id) do
    case Keyword.get(opts, :trace) do
      %{} = trace -> Keyword.put(opts, :trace, Map.put(trace, :area_id, area_id))
      _none -> opts
    end
  end

  defp area_trace(%{} = trace, area_id, _power), do: Map.put(trace, :area_id, area_id)
  defp area_trace(_none, area_id, power), do: power_trace(area_id, power)

  @doc """
  What a manual command left committed for its target, to show before the bridge reports:
  each light's desired state over its observed state (for the keys desired state lacks),
  and for several lights what `GroupState.derive_from_states/2` makes of those. The pages
  and the Home Assistant export show this, not the attributes the command asked for, which
  an active scene or a Force Off policy may have changed.
  """
  def committed_state(light_ids) when is_list(light_ids) do
    states =
      Enum.map(light_ids, fn light_id ->
        LightStateSemantics.merge_state(
          State.get(:light, light_id) || %{},
          DesiredState.get(:light, light_id) || %{}
        )
      end)

    case states do
      [state] -> state
      states -> GroupState.derive_from_states(states, length(light_ids))
    end
  end

  @doc """
  Whether a light counts as already on: its stored desired state says `power: :on`, or
  that state has no `:power` key and the observed state says on.
  """
  def already_on?(light_id) do
    LightStateSemantics.powered_on?(
      DesiredState.get(:light, light_id),
      State.get(:light, light_id)
    )
  end

  defp recompute_scene_power(area_id, light_ids, power, trace) do
    Scenes.recompute_active_scene_lights(area_id, light_ids,
      force_dispatch_light_ids: light_ids,
      group_candidate_light_ids: light_ids,
      power_override: power,
      origin: :manual,
      trace: trace
    )
  end

  defp scene_power_on?(update, light_ids) do
    Map.get(update, :power) == :on and not Enum.all?(light_ids, &already_on?/1)
  end

  # One transaction for every target light, each with its own attributes, so group
  # promotion still sees every target.
  defp commit_light_updates(light_updates, area_id, opts) do
    trace = Keyword.get(opts, :trace)
    light_ids = Enum.map(light_updates, fn {light_id, _attrs} -> light_id end)

    txn =
      Enum.reduce(
        light_updates,
        trace |> trace_transaction_id() |> DesiredState.begin(),
        fn {light_id, attrs}, acc -> DesiredState.apply(acc, :light, light_id, attrs) end
      )

    apply_opts =
      [
        enqueue_mode: Keyword.get(opts, :enqueue_mode, :replace_targets),
        force_dispatch_light_ids: light_ids,
        group_candidate_light_ids: light_ids,
        origin: :manual,
        trace: trace
      ] ++ Keyword.take(opts, [:transition_ms, :transition_policy])

    ControlApply.commit_and_enqueue(txn, area_id, apply_opts)
  end

  # A level or color switches a light that is off on at the baseline, overridden by what
  # was sent; a light that is already on takes only what was sent.
  defp light_update(update, light_id) do
    cond do
      not wakes?(update) -> update
      already_on?(light_id) -> Map.put(update, :power, :on)
      true -> update |> over_baseline() |> Map.put(:power, :on)
    end
  end

  # An explicit off wins and its levels are dropped; a brightness of 0 is left to each
  # entry point, as before.
  defp wakes?(update) do
    Map.get(update, :power, :on) == :on and
      Enum.any?(@level_keys, &Map.has_key?(update, &1)) and
      Map.get(update, :brightness) != 0
  end

  defp over_baseline(update) do
    baseline = ManualBaseline.on_state()

    baseline =
      if Map.has_key?(update, :x) or Map.has_key?(update, :y),
        do: Map.delete(baseline, :kelvin),
        else: baseline

    Map.merge(baseline, update)
  end

  defp power_update(:off, _light_id), do: %{power: :off}

  defp power_update(:on, light_id) do
    if already_on?(light_id), do: %{power: :on}, else: ManualBaseline.power_on_state()
  end

  defp power_display_attrs(:off, _light_updates), do: %{power: :off}

  defp power_display_attrs(:on, light_updates) do
    baseline = ManualBaseline.power_on_state()

    if Enum.all?(light_updates, fn {_light_id, attrs} -> attrs == baseline end),
      do: baseline,
      else: %{power: :on}
  end

  # Every light the scene applied has an entry, changed or not. A light without
  # one was held or is outside the scene, so it has no attrs and must not borrow
  # another member's. Observed state then updates the members that did change.
  defp display_attrs(updated, light_ids) do
    if Enum.all?(light_ids, &Map.has_key?(updated, {:light, &1})) do
      merged_updated_light_attrs(updated, light_ids)
    else
      %{}
    end
  end

  defp merged_updated_light_attrs(updated, light_ids) do
    light_ids
    |> Enum.reduce(%{}, fn light_id, acc ->
      Map.merge(acc, Map.get(updated, {:light, light_id}, %{}))
    end)
  end

  defp trace_transaction_id(%{trace_id: trace_id}) when is_binary(trace_id), do: trace_id
  defp trace_transaction_id(_trace), do: :manual_ui

  defp power_trace(area_id, action) do
    %{
      trace_id: "manual-#{action}-#{area_id}-#{System.unique_integer([:positive])}",
      source: "lights_live.manual_power_#{action}",
      area_id: area_id,
      started_at_ms: System.monotonic_time(:millisecond)
    }
  end

  defp manual_adjustment_keys?(attrs) when is_map(attrs) do
    Enum.any?(Map.keys(attrs), fn
      :brightness -> true
      "brightness" -> true
      :kelvin -> true
      "kelvin" -> true
      :temperature -> true
      "temperature" -> true
      :x -> true
      "x" -> true
      :y -> true
      "y" -> true
      _ -> false
    end)
  end
end
