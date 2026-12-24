defmodule Hueworks.Control.Planner do
  @moduledoc """
  Plans optimized control actions from desired state diffs.
  """

  alias Hueworks.DebugLogging
  alias Hueworks.Control.LightStateSemantics
  alias Hueworks.Control.Planner.Action
  alias Hueworks.Control.Planner.Context
  alias Hueworks.Control.AreaSnapshot
  alias Hueworks.Control.GroupTemperature
  alias Hueworks.Control.Transition

  @brightness_tolerance 2
  @temperature_physical_mired_tolerance 1
  @xy_tolerance 0.01

  def plan_area(area_id, diff, opts \\ []) when is_integer(area_id) and is_map(diff) do
    area_id
    |> AreaSnapshot.load()
    |> plan_snapshot(diff, opts)
  end

  def plan_snapshot(snapshot, diff, opts \\ []) when is_map(snapshot) and is_map(diff) do
    context = Context.from_snapshot(snapshot, opts)
    trace = context.trace
    diff_light_ids = Context.diff_light_ids(context, diff)

    phase = Keyword.get(opts, :phase, :dispatch)
    actionable_diff_light_ids = Enum.filter(diff_light_ids, &actionable?(context, &1, phase))

    log_trace(trace, "planner_input",
      area_id: context.area_id,
      area_light_count: length(context.area_lights),
      diff_light_ids: Enum.sort(diff_light_ids),
      actionable_diff_light_ids: Enum.sort(actionable_diff_light_ids)
    )

    actions =
      actionable_diff_light_ids
      |> Enum.group_by(fn id ->
        desired = Context.desired_for_light(context, id)
        {desired, Context.bridge_for_light(context, id)}
      end)
      |> Enum.flat_map(fn {{desired, bridge_id}, ids} ->
        candidate_ids =
          context.area_lights
          |> Enum.filter(fn light ->
            light.bridge_id == bridge_id and
              Context.desired_for_light(context, light.id) == desired
          end)
          |> Enum.map(& &1.id)
          |> then(&Context.group_candidate_light_ids(context, &1))

        log_trace(trace, "planner_partition",
          bridge_id: bridge_id,
          desired: desired,
          actionable_ids: Enum.sort(ids),
          candidate_ids: candidate_ids |> MapSet.to_list() |> Enum.sort()
        )

        groups =
          Enum.filter(context.group_memberships, fn group ->
            group.bridge_id == bridge_id and MapSet.subset?(group.lights, candidate_ids) and
              same_temperature_command?(group, desired, context)
          end)

        {group_actions, remaining} =
          plan_groups(groups, MapSet.new(ids), MapSet.new(), desired, context)

        log_trace(trace, "planner_partition_result",
          bridge_id: bridge_id,
          desired: desired,
          group_action_ids: Enum.map(group_actions, & &1.id),
          remaining_light_ids: remaining |> MapSet.to_list() |> Enum.sort()
        )

        group_actions ++
          plan_lights(
            remaining,
            bridge_id,
            desired,
            context
          )
      end)

    log_trace(trace, "planner_output",
      area_id: context.area_id,
      actions_total: length(actions),
      group_actions: Enum.count(actions, &(&1.type == :group)),
      light_actions: Enum.count(actions, &(&1.type == :light))
    )

    actions
  end

  defp plan_groups(groups, remaining_diff, covered, desired, context) do
    case pick_group(groups, remaining_diff, covered) do
      nil ->
        {[], remaining_diff}

      group ->
        log_trace(context.trace, "planner_group_pick",
          group_id: group.id,
          bridge_id: group.bridge_id,
          group_light_ids: group.lights |> MapSet.to_list() |> Enum.sort(),
          remaining_diff_ids: remaining_diff |> MapSet.to_list() |> Enum.sort(),
          desired: desired
        )

        updated_remaining = MapSet.difference(remaining_diff, group.lights)

        {rest, final_remaining} =
          plan_groups(
            groups,
            updated_remaining,
            MapSet.union(covered, group.lights),
            desired,
            context
          )

        apply_opts =
          action_apply_opts(
            context.transition_policy,
            desired,
            group.lights,
            context.physical_by_light
          )

        {[
           Action.new(
             {:group, group.id},
             group.bridge_id,
             desired,
             group.lights,
             apply_opts,
             context
           )
           | rest
         ], final_remaining}
    end
  end

  # A single-light command covers one target without restarting anyone else's fade.
  # Prefer new coverage, then less overlap, then the larger compatible group.
  defp pick_group(groups, remaining, covered) do
    {_, best} =
      Enum.reduce(groups, {{1, 0, 0}, nil}, fn group, {score, _} = best ->
        new = MapSet.size(MapSet.intersection(group.lights, remaining))
        overlap = MapSet.size(MapSet.intersection(group.lights, covered))
        candidate = {new, -overlap, MapSet.size(group.lights)}
        if candidate > score, do: {candidate, group}, else: best
      end)

    best
  end

  defp same_temperature_command?(group, %{kelvin: _} = desired, context) do
    members = Enum.map(group.lights, &Context.light(context, &1))
    same? = GroupTemperature.matches_members?(group, members, desired)

    unless same? do
      log_trace(context.trace, "planner_group_skipped",
        group_id: group.id,
        reason: :temperature_command_mismatch,
        kelvin: LightStateSemantics.kelvin_value(desired)
      )
    end

    same?
  end

  defp same_temperature_command?(_group, _desired, _context), do: true

  defp plan_lights(remaining_diff, bridge_id, desired, context) do
    remaining_diff
    |> MapSet.to_list()
    |> Enum.map(fn id ->
      apply_opts =
        action_apply_opts(
          context.transition_policy,
          desired,
          [id],
          context.physical_by_light
        )

      Action.new({:light, id}, bridge_id, desired, [id], apply_opts, context)
    end)
  end

  defp actionable?(context, id, phase) do
    desired = Context.desired_for_light(context, id)
    physical = Context.physical_for_light(context, id)

    {actionable, reason} =
      cond do
        map_size(desired) == 0 -> {false, :empty_desired}
        Context.force_dispatch?(context, id) -> {true, :forced_dispatch}
        phase == :dispatch and desired[:power] == :off -> {true, :explicit_off}
        differs?(desired, physical) -> {true, :differs_from_physical}
        true -> {false, :physical_already_matches}
      end

    log_trace(context.trace, "planner_light_decision",
      light_id: id,
      bridge_id: Context.bridge_for_light(context, id),
      desired: desired,
      physical: physical,
      actionable: actionable,
      reason: reason
    )

    actionable
  end

  # A powered-off dimmer can retain its last level and color.
  defp differs?(%{power: :off}, %{power: :off}), do: false

  defp differs?(desired, physical)
       when is_map(desired) and is_map(physical) do
    map_size(
      LightStateSemantics.diff_state(physical, desired,
        brightness_tolerance: @brightness_tolerance,
        temperature_mired_tolerance: @temperature_physical_mired_tolerance,
        xy_tolerance: @xy_tolerance
      )
    ) > 0
  end

  defp differs?(_desired, _physical), do: true

  defp action_apply_opts(policy, desired, light_ids, physical_by_light) do
    duration = policy.duration_ms

    if duration > 0 and policy.scaling == :brightness_delta and
         Transition.brightness_scalable?(desired) do
      delta =
        Enum.reduce(light_ids, 0, fn id, largest ->
          step = Transition.brightness_delta_percent(desired, physical_by_light[id])
          max(largest, step || 0)
        end)

      # Unknown or unchanged brightness keeps the full fade, e.g. a color change.
      Transition.apply_opts(if delta > 0, do: round(duration * delta / 100), else: duration)
    else
      Transition.apply_opts(duration)
    end
  end

  defp log_trace(nil, _event, _kv), do: :ok

  defp log_trace(trace, event, kv) when is_map(trace) and is_list(kv) do
    trace_id = Map.get(trace, :trace_id)
    source = Map.get(trace, :source)

    attrs =
      kv
      |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{inspect(value)}" end)

    DebugLogging.info("[control-trace #{trace_id}] #{event} source=#{source} #{attrs}")
  end
end
