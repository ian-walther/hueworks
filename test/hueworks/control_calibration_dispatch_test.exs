defmodule Hueworks.Control.CalibrationDispatchTest do
  @moduledoc """
  Queue/dispatch safety when calibration changes after planning. A frozen clock and
  a one-per-second bridge rate keep planned actions queued until a forced tick.
  """

  use Hueworks.DataCase, async: false

  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.Control.{Apply, DesiredState, Executor, Planner, State, Z2MTopology, Z2MPayload}
  alias Hueworks.{DomainEvents, ExtendedWarmProfiles, Groups, Lights}
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  setup do
    {:ok, dispatched} = start_supervised({Agent, fn -> [] end})
    server = {:global, {:calibration_dispatch_executor, self()}}

    {:ok, _pid} =
      start_supervised(
        {Executor,
         name: server,
         dispatch_fun: fn action -> Agent.update(dispatched, &(&1 ++ [action])) end,
         now_fn: fn _unit -> 0 end,
         bridge_rate_fun: fn _ -> 1 end,
         group_rate_fun: fn _ -> nil end}
      )

    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    original_server = Application.get_env(:hueworks, :control_executor_server)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    Application.put_env(:hueworks, :control_executor_server, server)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
      restore_app_env(:hueworks, :control_executor_server, original_server)
    end)

    Phoenix.PubSub.subscribe(Hueworks.PubSub, DomainEvents.topic())

    original = insert_warm_profile!()

    {:ok, tuned} =
      ExtendedWarmProfiles.create_profile(
        warm_profile_attrs()
        |> Map.merge(%{name: "Tuned", crossover_x: 0.462, crossover_y: 0.418})
      )

    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "z2m-calibration",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    strip_a = insert_light(area, bridge, "Strip A", original)
    strip_b = insert_light(area, bridge, "Strip B", original)
    lamp = insert_light(area, bridge, "Lamp", nil)
    shelf = insert_light(area, bridge, "Shelf", nil)
    desk = insert_light(area, bridge, "Desk", nil)

    group =
      Repo.insert!(%Group{
        name: "Strips",
        display_name: "Strips",
        source: :z2m,
        source_id: "strips",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        supports_color: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500,
        extended_warm_profile_id: original.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: strip_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: strip_b.id})

    warm = %{power: :on, brightness: 40, kelvin: 2200}
    DesiredState.put(:light, strip_a.id, warm)
    DesiredState.put(:light, strip_b.id, warm)
    DesiredState.put(:light, lamp.id, %{power: :on, brightness: 30})
    DesiredState.put(:light, shelf.id, %{power: :on, brightness: 20})
    DesiredState.put(:light, desk.id, %{power: :on, brightness: 20})

    {:ok,
     dispatched: dispatched,
     server: server,
     area: area,
     tuned: tuned,
     profile: original,
     strip_a: strip_a,
     strip_b: strip_b,
     lamp: lamp,
     shelf: shelf,
     desk: desk,
     group: group,
     warm: warm}
  end

  test "an unrepresentable temperature falls back to individual members at planning and dispatch",
       ctx do
    warm = %{ctx.warm | kelvin: 4500}
    for l <- [ctx.strip_a, ctx.strip_b], do: DesiredState.put(:light, l.id, warm)
    diff = strip_diff(%{ctx | warm: warm})
    [queued] = Planner.plan_area(ctx.area.id, diff)

    {:ok, _} =
      Groups.update_settings(ctx.group, %{actual_min_kelvin: 3000, actual_max_kelvin: 3900})

    assert [%{type: :light}, %{type: :light}] = Planner.plan_area(ctx.area.id, diff)
    :ok = Executor.enqueue([queued], server: ctx.server)
    assert_members_once(ctx)
  end

  test "a forced resend survives loss of group compatibility despite matching observations",
       ctx do
    for l <- [ctx.strip_a, ctx.strip_b], do: State.put(:light, l.id, ctx.warm)
    hold_queue(ctx)
    {:ok, _} = ExtendedWarmProfiles.update_profile(ctx.profile, %{crossover_y: 0.428})
    {:ok, _} = Groups.update_settings(ctx.group, %{extended_warm_profile_id: nil})
    assert_members_once(ctx)
  end

  for target <- [:group, :light] do
    @target target
    test "delayed #{target} plan is projected onto the new minimum before sending", ctx do
      for target <- [ctx.strip_a, ctx.strip_b, ctx.group] do
        target
        |> Ecto.Changeset.change(actual_min_kelvin: 2700, actual_max_kelvin: 6500)
        |> Repo.update!()
      end

      hold_queue(ctx)
      if @target == :light, do: Repo.delete_all(GroupLight)
      [old | _] = Planner.plan_area(ctx.area.id, strip_diff(ctx))
      assert old.type == @target
      {:ok, _} = ExtendedWarmProfiles.update_profile(ctx.profile, %{min_kelvin: 2400})
      :ok = Executor.enqueue([old], server: ctx.server)
      drain(ctx.server)

      sent =
        Agent.get(
          ctx.dispatched,
          &Enum.filter(&1, fn a -> a.type == old.type and a.id == old.id end)
        )

      assert [%{desired: %{kelvin: 2400}}] = sent
    end
  end

  for change <- [:added, :removed, :incomplete, :deleted] do
    @change change
    test "non-temperature group work keeps only the original targets when membership is #{change}",
         ctx do
      for light <- [ctx.strip_a, ctx.strip_b],
          do: DesiredState.put(:light, light.id, %{power: :off})

      diff = Map.new(strip_diff(ctx), fn {k, _} -> {k, %{power: :off}} end)
      assert [%{type: :group} = queued] = Planner.plan_area(ctx.area.id, diff)
      change_membership(ctx, @change)
      :ok = Executor.enqueue([queued], server: ctx.server)
      assert_members_once(ctx)
    end
  end

  test "a wire attempt for the same revision does not suppress a changed projection", ctx do
    plan = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    :ok = Executor.enqueue(plan, server: ctx.server)
    drain(ctx.server)
    assert [%{type: :group}] = Agent.get_and_update(ctx.dispatched, &{&1, []})

    for light <- [ctx.strip_a, ctx.strip_b], do: State.put(:light, light.id, %{power: :off})
    hold_queue(ctx)
    :ok = Executor.enqueue(Planner.plan_area(ctx.area.id, strip_diff(ctx)), server: ctx.server)
    {:ok, _} = Groups.update_settings(ctx.group, %{extended_warm_profile_id: nil})
    assert_members_once(ctx)
  end

  test "pacing starts after the worker has prepared the group", ctx do
    plan = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    clock = :atomics.new(1, [])

    options = [
      name: nil,
      dispatch_fun: fn _ -> :ok end,
      bridge_rate_fun: fn _ -> 10 end,
      group_rate_fun: fn _ -> 1 end,
      now_fn: fn _ -> :atomics.get(clock, 1) end
    ]

    server = start_supervised!({Executor, options}, id: :pacing)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.advance_clock/4,
        clock
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    :ok = Executor.enqueue(plan, server: server)
    drain(server)
    assert :atomics.get(clock, 1) == 800
    assert Executor.stats(server).last_group_sent[ctx.group.bridge_id] == 800
  end

  def advance_clock(_, _, %{query: "SELECT" <> _}, clock), do: :atomics.put(clock, 1, 800)
  def advance_clock(_, _, _, _), do: :ok

  test "a partial-group resend cannot wake a member that went off while queued", ctx do
    hold_queue(ctx)
    {:ok, _} = ExtendedWarmProfiles.update_profile(ctx.profile, %{bend: 0.01})
    State.put(:light, ctx.strip_a.id, %{power: :off})
    drain(ctx.server)
    assert strip_desired(ctx) == [ctx.warm]

    assert dispatched_targets(ctx) ==
             MapSet.new([{:light, ctx.strip_b.id}, {:light, ctx.shelf.id}, {:light, ctx.desk.id}])
  end

  test "an earlier plan cannot erase a queued forced refresh for the same intent", ctx do
    hold_queue(ctx)
    old = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    for l <- [ctx.strip_a, ctx.strip_b], do: State.put(:light, l.id, ctx.warm)
    {:ok, _} = ExtendedWarmProfiles.update_profile(ctx.profile, %{bend: 0.01})
    :ok = Executor.enqueue(old, server: ctx.server)
    {:ok, _} = Groups.update_settings(ctx.group, %{extended_warm_profile_id: nil})
    assert_members_once(ctx)
  end

  test "planning and dispatch agree when only Hue capability metadata provides the temperature floor",
       ctx do
    meta = %{"capabilities" => %{"control" => %{"ct" => %{"min" => 153, "max" => 370}}}}
    bridge = insert_bridge!(%{type: :hue, host: "hue-range", name: "Hue", credentials: %{}})

    light =
      Repo.insert!(%Light{
        name: "White",
        source_id: "white",
        source: :hue,
        bridge_id: bridge.id,
        area_id: ctx.area.id,
        supports_temp: true,
        metadata: meta
      })

    DesiredState.put(:light, light.id, ctx.warm)
    plan = Planner.plan_area(ctx.area.id, %{{:light, light.id} => ctx.warm})
    :ok = Executor.enqueue(plan, server: ctx.server)
    drain(ctx.server)
    assert [%{desired: %{kelvin: 2703}}] = Agent.get(ctx.dispatched, & &1)
  end

  test "a queued warm group command cannot wake a newly added member", ctx do
    [queued] = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    DesiredState.put(:light, ctx.lamp.id, %{power: :off})
    change_membership(ctx, :added)
    :ok = Executor.enqueue([queued], server: ctx.server)
    assert_members_once(ctx)
  end

  test "tint edits skip observed-off, disabled and linked lights but observe disabled group members",
       ctx do
    for light <- [ctx.strip_a, ctx.strip_b], do: State.put(:light, light.id, %{power: :off})
    {:ok, _} = Lights.update_settings(ctx.strip_a, %{enabled: false})

    for light <- [ctx.shelf, ctx.desk] do
      attrs = if light == ctx.shelf, do: [enabled: false], else: [canonical_light_id: ctx.lamp.id]

      light
      |> Ecto.Changeset.change([extended_warm_profile_id: ctx.profile.id] ++ attrs)
      |> Repo.update!()

      DesiredState.put(:light, light.id, ctx.warm)
    end

    {:ok, _} = ExtendedWarmProfiles.update_profile(ctx.profile, %{bend: 0.01})
    drain(ctx.server)
    assert Agent.get(ctx.dispatched, & &1) == []
    index = Z2MTopology.load_indexes(ctx.group.bridge_id)
    assert Map.has_key?(index.lights_by_source_id, ctx.strip_a.source_id)
    refute Map.has_key?(index.lights_by_source_id, ctx.desk.source_id)
    refute Map.has_key?(index.lights_by_source_id, ctx.shelf.source_id)
  end

  defp change_membership(ctx, :added),
    do: Repo.insert!(%GroupLight{group_id: ctx.group.id, light_id: ctx.lamp.id})

  defp change_membership(ctx, :removed),
    do: Repo.delete!(Repo.get_by!(GroupLight, group_id: ctx.group.id, light_id: ctx.strip_b.id))

  defp change_membership(ctx, :incomplete),
    do:
      ctx.group
      |> Ecto.Changeset.change(metadata: %{"unresolved_members" => ["missing"]})
      |> Repo.update!()

  defp change_membership(ctx, :deleted) do
    Repo.delete_all(GroupLight)
    Repo.delete!(ctx.group)
  end

  defp assert_members_once(ctx) do
    drain(ctx.server)

    actual =
      ctx.dispatched
      |> Agent.get(& &1)
      |> Enum.reject(&(&1.type == :light and &1.id in [ctx.shelf.id, ctx.desk.id]))

    assert length(actual) == 2

    assert Enum.sort(Enum.flat_map(actual, & &1.light_ids)) ==
             Enum.sort([ctx.strip_a.id, ctx.strip_b.id])
  end

  test "the worker receives the shared calibration checked at dispatch, not at planning", ctx do
    hold_queue(ctx)
    plan = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    assert [%{type: :group}] = plan
    :ok = Executor.enqueue(plan, server: ctx.server, mode: :append)

    # Change the shared curve without a replacement plan. The group is still
    # usable, but the worker must send the very same curve the check accepted.
    profile = ExtendedWarmProfiles.get_profile(ctx.group.extended_warm_profile_id)
    tuned = profile |> Ecto.Changeset.change(bend: 0.01) |> Repo.update!()
    drain(ctx.server)

    action = Agent.get(ctx.dispatched, &Enum.find(&1, fn action -> action.type == :group end))

    assert Z2MPayload.action_payload({:set_state, action.desired}, action.dispatch_entity) ==
             Z2MPayload.action_payload({:set_state, ctx.warm}, %{
               ctx.group
               | extended_warm_profile: tuned
             })
  end

  test "a group-only profile change re-plans a queued group command as member commands", ctx do
    lamp_plan =
      Planner.plan_area(ctx.area.id, %{{:light, ctx.lamp.id} => %{power: :on, brightness: 30}})

    strip_plan = Planner.plan_area(ctx.area.id, strip_diff(ctx))
    assert [%{type: :group}] = strip_plan

    :ok = Executor.enqueue(lamp_plan ++ strip_plan, server: ctx.server, mode: :append)

    {:ok, _group} =
      Groups.update_settings(ctx.group, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    assert dispatched_targets(ctx) ==
             MapSet.new([
               {:light, ctx.lamp.id},
               {:light, ctx.strip_a.id},
               {:light, ctx.strip_b.id}
             ])

    assert strip_desired(ctx) == [ctx.warm, ctx.warm]
  end

  test "a member's profile change re-plans a queued group command for every member", ctx do
    hold_queue(ctx)
    {:ok, _result} = Apply.plan_and_enqueue(ctx.area.id, strip_diff(ctx), trace: area_trace(ctx))

    {:ok, _light} =
      Lights.update_settings(ctx.strip_a, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    targets = dispatched_targets(ctx)
    refute MapSet.member?(targets, {:group, ctx.group.id})
    assert MapSet.member?(targets, {:light, ctx.strip_a.id})
    assert MapSet.member?(targets, {:light, ctx.strip_b.id})
  end

  test "a queued group command without a temperature still dispatches as a group", ctx do
    dim = %{power: :on, brightness: 10}

    # Desired state merges; turning off first drops the earlier temperature.
    for light <- [ctx.strip_a, ctx.strip_b] do
      DesiredState.put(:light, light.id, %{power: :off})
      DesiredState.put(:light, light.id, dim)
    end

    hold_queue(ctx)

    plan =
      Planner.plan_area(ctx.area.id, %{
        {:light, ctx.strip_a.id} => dim,
        {:light, ctx.strip_b.id} => dim
      })

    assert [%{type: :group, desired: ^dim}] = plan
    :ok = Executor.enqueue(plan, server: ctx.server, mode: :append)

    {:ok, _group} =
      Groups.update_settings(ctx.group, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    targets = dispatched_targets(ctx)
    assert MapSet.member?(targets, {:group, ctx.group.id})
    refute MapSet.member?(targets, {:light, ctx.strip_a.id})
  end

  test "a calibration re-send leaves unrelated queued commands in the area alone", ctx do
    hold_queue(ctx)
    lamp_diff = %{{:light, ctx.lamp.id} => %{power: :on, brightness: 30}}
    {:ok, _result} = Apply.plan_and_enqueue(ctx.area.id, lamp_diff, trace: area_trace(ctx))

    {:ok, _light} =
      Lights.update_settings(ctx.strip_a, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    targets = dispatched_targets(ctx)
    assert MapSet.member?(targets, {:light, ctx.lamp.id})
    assert MapSet.member?(targets, {:light, ctx.strip_a.id})

    resent =
      ctx.dispatched
      |> Agent.get(& &1)
      |> Enum.find(&(&1.type == :light and &1.id == ctx.strip_a.id))

    assert resent.trace_source == "recalibration"
    assert resent.trace_area_id == ctx.area.id
  end

  test "recovery of a group with changed calibration preserves unrelated commands in the same scene plan",
       ctx do
    hold_queue(ctx)

    assert {:ok, %{plan: [%{type: :group}]}} =
             Apply.plan_and_enqueue(ctx.area.id, strip_diff(ctx),
               trace: area_trace(ctx),
               enqueue_mode: :append
             )

    {:ok, _result} =
      Apply.plan_and_enqueue(
        ctx.area.id,
        %{{:light, ctx.lamp.id} => %{power: :on, brightness: 30}},
        trace: area_trace(ctx),
        enqueue_mode: :append
      )

    {:ok, _group} =
      Groups.update_settings(ctx.group, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    targets = dispatched_targets(ctx)
    refute MapSet.member?(targets, {:group, ctx.group.id})
    assert MapSet.member?(targets, {:light, ctx.strip_a.id})
    assert MapSet.member?(targets, {:light, ctx.strip_b.id})
    assert MapSet.member?(targets, {:light, ctx.lamp.id})
  end

  test "recovery of a group with stale desired revisions preserves unrelated commands in the same scene plan",
       ctx do
    hold_queue(ctx)

    {:ok, _result} =
      Apply.plan_and_enqueue(ctx.area.id, strip_diff(ctx),
        trace: area_trace(ctx),
        enqueue_mode: :append
      )

    {:ok, _result} =
      Apply.plan_and_enqueue(
        ctx.area.id,
        %{{:light, ctx.lamp.id} => %{power: :on, brightness: 30}},
        trace: area_trace(ctx),
        enqueue_mode: :append
      )

    # A newer intent for one member, committed without a replacement plan.
    DesiredState.put(:light, ctx.strip_a.id, %{kelvin: 2300})
    drain(ctx.server)

    targets = dispatched_targets(ctx)
    refute MapSet.member?(targets, {:group, ctx.group.id})
    assert MapSet.member?(targets, {:light, ctx.strip_a.id})
    assert MapSet.member?(targets, {:light, ctx.strip_b.id})
    assert MapSet.member?(targets, {:light, ctx.lamp.id})
  end

  test "member recovery keeps the original plan's trace metadata", ctx do
    hold_queue(ctx)
    trace = area_trace(ctx)

    {:ok, _result} =
      Apply.plan_and_enqueue(ctx.area.id, strip_diff(ctx), trace: trace, enqueue_mode: :append)

    {:ok, _group} =
      Groups.update_settings(ctx.group, %{extended_warm_profile_id: ctx.tuned.id})

    drain(ctx.server)

    recovered =
      ctx.dispatched
      |> Agent.get(& &1)
      |> Enum.filter(&(&1.type == :light and &1.id in [ctx.strip_a.id, ctx.strip_b.id]))

    assert length(recovered) == 2

    for action <- recovered do
      assert action.trace_id == trace.trace_id
      assert action.trace_area_id == ctx.area.id
    end
  end

  test "an ordinary plan also preserves queued commands for other targets in the Area", ctx do
    hold_queue(ctx)

    {:ok, _result} =
      Apply.plan_and_enqueue(
        ctx.area.id,
        %{{:light, ctx.lamp.id} => %{power: :on, brightness: 30}},
        trace: area_trace(ctx),
        enqueue_mode: :append
      )

    {:ok, _result} = Apply.plan_and_enqueue(ctx.area.id, strip_diff(ctx), trace: area_trace(ctx))
    drain(ctx.server)

    targets = dispatched_targets(ctx)
    assert MapSet.member?(targets, {:light, ctx.lamp.id})
    assert MapSet.member?(targets, {:group, ctx.group.id})
  end

  test "a committed calibration change stands when the executor is unavailable", ctx do
    Application.put_env(:hueworks, :control_executor_server, {:global, :missing_executor})

    assert {:ok, light} =
             Lights.update_settings(ctx.strip_a, %{extended_warm_profile_id: ctx.tuned.id})

    assert light.extended_warm_profile_id == ctx.tuned.id
    assert Repo.get!(Light, ctx.strip_a.id).extended_warm_profile_id == ctx.tuned.id
    assert_receive {:bridge_calibration_changed, _bridge_id}

    profile = ExtendedWarmProfiles.get_profile(ctx.tuned.id)
    assert {:ok, _profile} = ExtendedWarmProfiles.update_profile(profile, %{bend: 0.0})
    assert ExtendedWarmProfiles.get_profile(ctx.tuned.id).bend == 0.0
  end

  defp strip_diff(ctx) do
    %{{:light, ctx.strip_a.id} => ctx.warm, {:light, ctx.strip_b.id} => ctx.warm}
  end

  # Under the frozen clock the first queued action takes the only dispatch slot and
  # the second keeps the queue non-empty, so later actions wait for a forced tick.
  defp hold_queue(ctx) do
    plan =
      for light <- [ctx.shelf, ctx.desk],
          action <-
            Planner.plan_area(ctx.area.id, %{{:light, light.id} => %{power: :on, brightness: 20}}),
          do: action

    :ok = Executor.enqueue(plan, server: ctx.server, mode: :append)
  end

  # Like a normal scene plan, the trace identifies the Area, not a replacement scope.
  defp area_trace(ctx) do
    %{
      trace_id: "scene-#{System.unique_integer([:positive])}",
      source: "test",
      area_id: ctx.area.id
    }
  end

  defp dispatched_targets(ctx) do
    actions = Agent.get(ctx.dispatched, & &1)
    targets = MapSet.new(actions, &{&1.type, &1.id})
    assert MapSet.size(targets) == length(actions)
    targets
  end

  defp strip_desired(ctx) do
    ctx.dispatched
    |> Agent.get(& &1)
    |> Enum.filter(&(&1.type == :light and &1.id in [ctx.strip_a.id, ctx.strip_b.id]))
    |> Enum.map(& &1.desired)
  end

  defp drain(server, attempts \\ 10)
  defp drain(server, 0), do: flunk("Pending commands: #{inspect(Executor.stats(server).queues)}")

  defp drain(server, attempts) do
    if server
       |> Executor.stats()
       |> Map.fetch!(:queues)
       |> Map.values()
       |> Enum.all?(&(&1 == 0)) do
      :ok
    else
      Executor.tick(server, force: true)
      drain(server, attempts - 1)
    end
  end

  defp insert_light(area, bridge, name, profile) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :z2m,
      source_id: name,
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      extended_warm_profile_id: profile && profile.id
    })
  end
end
