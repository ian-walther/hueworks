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

    actionable_diff_light_ids =
      Context.actionable_diff_light_ids(context, diff, &desired_differs_from_physical?/2)

    log_trace(trace, "planner_input",
      area_id: context.area_id,
      area_light_count: length(context.area_lights),
      diff_light_ids: Enum.sort(diff_light_ids),
      actionable_diff_light_ids: Enum.sort(actionable_diff_light_ids)
    )

    log_light_decisions(
      trace,
      context,
      diff_light_ids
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
          plan_groups(
            groups,
            candidate_ids,
            MapSet.new(ids),
            desired,
            context
          )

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

  defp plan_groups(
         groups,
         candidate_set,
         remaining_diff,
         desired,
         context
       ) do
    case pick_group(groups, remaining_diff) do
      nil ->
        {[], remaining_diff}

      group ->
        log_trace(context.trace, "planner_group_pick",
          group_id: group.id,
          bridge_id: group.bridge_id,
          group_light_ids: group.lights |> MapSet.to_list() |> Enum.sort(),
          candidate_ids: candidate_set |> MapSet.to_list() |> Enum.sort(),
          remaining_diff_ids: remaining_diff |> MapSet.to_list() |> Enum.sort(),
          desired: desired
        )

        updated_remaining = MapSet.difference(remaining_diff, group.lights)

        {rest, final_remaining} =
          plan_groups(
            groups,
            candidate_set,
            updated_remaining,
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

  defp pick_group(groups, remaining_diff) do
    groups
    |> Enum.reject(&MapSet.disjoint?(&1.lights, remaining_diff))
    |> Enum.max_by(&MapSet.size(&1.lights), fn -> nil end)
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

  defp desired_differs_from_physical?(desired, _physical) when map_size(desired) == 0, do: false

  # Keep explicit off intents actionable even when state currently appears off.
  defp desired_differs_from_physical?(desired, physical) do
    if explicit_off_intent?(desired) do
      true
    else
      desired_differs_from_physical_values?(desired, physical)
    end
  end

  defp desired_differs_from_physical_values?(desired, physical)
       when is_map(desired) and is_map(physical) do
    map_size(
      LightStateSemantics.diff_state(physical, desired,
        brightness_tolerance: @brightness_tolerance,
        temperature_mired_tolerance: @temperature_physical_mired_tolerance,
        xy_tolerance: @xy_tolerance
      )
    ) > 0
  end

  defp desired_differs_from_physical_values?(_desired, _physical), do: true

  defp action_apply_opts(
         transition_policy,
         desired,
         light_ids,
         physical_by_light
       ) do
    cond do
      transition_policy.duration_ms <= 0 ->
        %{}

      transition_policy.scaling != :brightness_delta ->
        Transition.apply_opts(transition_policy.duration_ms)

      not Transition.brightness_scalable?(desired) ->
        Transition.apply_opts(transition_policy.duration_ms)

      true ->
        normalize_light_ids(light_ids)
        |> Enum.map(fn id ->
          Transition.brightness_delta_percent(desired, Map.get(physical_by_light, id, %{}))
        end)
        |> Enum.filter(&is_integer/1)
        |> case do
          [] ->
            Transition.apply_opts(transition_policy.duration_ms)

          deltas ->
            # A change that does not move brightness keeps the full fade; scaling only
            # shortens the fade of a dimming step.
            case Enum.max(deltas) do
              0 ->
                Transition.apply_opts(transition_policy.duration_ms)

              max_delta ->
                round(transition_policy.duration_ms * max_delta / 100)
                |> Transition.apply_opts()
            end
        end
    end
  end

  defp normalize_light_ids(%MapSet{} = light_ids), do: MapSet.to_list(light_ids)
  defp normalize_light_ids(light_ids) when is_list(light_ids), do: light_ids

  defp explicit_off_intent?(desired) when is_map(desired) do
    Map.get(desired, :power) == :off
  end

  defp log_light_decisions(
         nil,
         _context,
         _diff_light_ids
       ),
       do: :ok

  defp log_light_decisions(
         trace,
         context,
         diff_light_ids
       ) do
    diff_light_ids = MapSet.new(diff_light_ids)

    Enum.each(context.area_lights, fn light ->
      if MapSet.member?(diff_light_ids, light.id) do
        desired = Context.desired_for_light(context, light.id)
        physical = Context.physical_for_light(context, light.id)
        force_dispatch? = Context.force_dispatch?(context, light.id)
        actionable = force_dispatch? or desired_differs_from_physical?(desired, physical)

        reason =
          cond do
            map_size(desired) == 0 -> :empty_desired
            force_dispatch? -> :explicit_manual_target
            actionable -> :differs_from_physical
            true -> :physical_already_matches
          end

        log_trace(trace, "planner_light_decision",
          light_id: light.id,
          bridge_id: light.bridge_id,
          desired: desired,
          physical: physical,
          actionable: actionable,
          reason: reason
        )
      end
    end)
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
