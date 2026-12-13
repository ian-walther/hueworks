defmodule Hueworks.Control.PlannerTest do
  use Hueworks.DataCase, async: false
  import Ecto.Query, only: [from: 2]

  alias Hueworks.Control.Planner.Action
  alias Hueworks.Control.Planner.Context
  alias Hueworks.Control.{DesiredState, Operation, Planner, State, TransitionPolicy}
  import Hueworks.ExtendedWarmFixtures, only: [warm_profile_attrs: 0]
  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Repo
  alias Hueworks.Schemas.{AppSetting, Group, GroupLight, Light, Area}

  setup do
    Repo.delete_all(AppSetting)

    if :ets.whereis(:hueworks_desired_state) != :undefined do
      :ets.delete_all_objects(:hueworks_desired_state)
    end

    if :ets.whereis(:hueworks_control_state) != :undefined do
      :ets.delete_all_objects(:hueworks_control_state)
    end

    :ok
  end

  test "planner action omits empty optional values" do
    context = %Hueworks.Control.Planner.Context{area_id: 1}

    assert Action.new({:light, 1}, 10, %{power: :on}, [1], %{}, context) == %{
             area_id: 1,
             type: :light,
             id: 1,
             bridge_id: 10,
             desired: %{power: :on},
             light_ids: [1]
           }
  end

  test "planner context normalizes effective desired state per light" do
    context =
      Context.from_snapshot(
        %{
          area_id: 123,
          area_lights: [
            %{
              id: 1,
              bridge_id: 10,
              supports_temp: false,
              supports_color: false,
              reported_min_kelvin: 2000,
              reported_max_kelvin: 6500,
              actual_min_kelvin: nil,
              actual_max_kelvin: nil
            }
          ],
          desired_by_light: %{1 => %{power: :on, brightness: 75, x: 0.2, y: 0.3}},
          physical_by_light: %{},
          group_memberships: []
        },
        []
      )

    assert Context.desired_for_light(context, 1) == %{power: :on, brightness: 75}
    assert Context.bridge_for_light(context, 1) == 10
    assert Context.diff_light_ids(context, %{{:light, 1} => %{power: :on}}) == [1]
  end

  test "plan_area prefers largest exact-match group and ignores in-state lights for individual actions" do
    area = Repo.insert!(%Area{name: "Studio"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-1",
        credentials: %{}
      })

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")
    light_c = insert_light(area, bridge, "C")

    group_big = insert_group(area, bridge, "All")
    group_small = insert_group(area, bridge, "Pair")

    insert_group_light(group_big, light_a)
    insert_group_light(group_big, light_b)
    insert_group_light(group_big, light_c)
    insert_group_light(group_small, light_a)
    insert_group_light(group_small, light_b)

    desired = %{power: :on, brightness: 50, kelvin: 3000}
    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)
    DesiredState.put(:light, light_c.id, desired)

    diff = %{
      {:light, light_a.id} => %{power: :on, brightness: 50, kelvin: 3000},
      {:light, light_b.id} => %{power: :on, brightness: 50, kelvin: 3000}
    }

    actions = Planner.plan_area(area.id, diff)

    assert [
             %{type: :group, id: group_id, desired: ^desired}
           ] = actions

    assert group_id == group_big.id
  end

  test "strict candidate scope keeps a targeted operation from selecting unrelated group members" do
    area = Repo.insert!(%Area{name: "Scoped Planner Area"})

    bridge =
      insert_bridge!(%{name: "Hue", type: :hue, host: "scope-bridge", credentials: %{}})

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")
    group = insert_group(area, bridge, "Both")
    insert_group_light(group, light_a)
    insert_group_light(group, light_b)

    desired = %{power: :on, brightness: 50}
    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)
    State.put(:light, light_a.id, %{power: :off})
    State.put(:light, light_b.id, %{power: :off})

    assert [%{type: :light, id: light_id}] =
             Planner.plan_area(area.id, %{{:light, light_b.id} => desired},
               group_candidate_light_ids: [light_b.id]
             )

    assert light_id == light_b.id
  end

  test "protected lights are excluded from convergence recovery group candidates" do
    area = Repo.insert!(%Area{name: "Protected Planner Area"})

    bridge =
      insert_bridge!(%{name: "Hue", type: :hue, host: "protected-bridge", credentials: %{}})

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")
    group = insert_group(area, bridge, "Both")
    insert_group_light(group, light_a)
    insert_group_light(group, light_b)

    desired = %{power: :on, brightness: 50}
    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)
    State.put(:light, light_a.id, %{power: :off})
    State.put(:light, light_b.id, %{power: :off})

    assert [%{type: :light, id: light_id}] =
             Planner.plan_area(area.id, %{{:light, light_b.id} => desired},
               protected_light_ids: [light_a.id]
             )

    assert light_id == light_b.id
  end

  test "an operation policy controls planner transitions independently of the global setting" do
    area = Repo.insert!(%Area{name: "Circadian Policy Area"})

    bridge =
      insert_bridge!(%{name: "Hue", type: :hue, host: "circadian-bridge", credentials: %{}})

    light = insert_light(area, bridge, "Lamp")
    desired = %{power: :on, brightness: 60}
    DesiredState.put(:light, light.id, desired)
    State.put(:light, light.id, %{power: :on, brightness: 50})

    operation =
      Operation.new(
        origin: :circadian,
        transition_policy: TransitionPolicy.circadian()
      )

    assert [%{apply_opts: %{transition_ms: 500}, operation: ^operation}] =
             Planner.plan_area(area.id, %{{:light, light.id} => desired}, operation: operation)
  end

  test "plan_snapshot plans from a preloaded area snapshot without repo lookups" do
    desired = %{power: :on, brightness: 50, kelvin: 3000}

    snapshot = %{
      area_id: 123,
      area_lights: [
        %{
          id: 1,
          bridge_id: 10,
          supports_temp: true,
          reported_min_kelvin: 2000,
          reported_max_kelvin: 6500,
          actual_min_kelvin: nil,
          actual_max_kelvin: nil
        },
        %{
          id: 2,
          bridge_id: 10,
          supports_temp: true,
          reported_min_kelvin: 2000,
          reported_max_kelvin: 6500,
          actual_min_kelvin: nil,
          actual_max_kelvin: nil
        }
      ],
      desired_by_light: %{1 => desired, 2 => desired},
      physical_by_light: %{1 => %{}, 2 => %{}},
      group_memberships: [%{id: 99, bridge_id: 10, lights: MapSet.new([1, 2])}]
    }

    diff = %{
      {:light, 1} => desired,
      {:light, 2} => desired
    }

    assert [
             %{type: :group, id: 99, bridge_id: 10, desired: ^desired}
           ] = Planner.plan_snapshot(snapshot, diff)
  end

  describe "groups stand in for members only when they command the same white" do
    test "a group without the members' profile is skipped inside the extended-warm band" do
      desired = %{power: :on, brightness: 50, kelvin: 2200}
      snapshot = profile_snapshot(desired, profile_with_id(1), nil)

      assert [%{type: :light, id: 1}, %{type: :light, id: 2}] =
               snapshot |> Planner.plan_snapshot(snapshot_diff(desired)) |> Enum.sort_by(& &1.id)
    end

    test "a group with a different profile is skipped inside the extended-warm band" do
      desired = %{power: :on, brightness: 50, kelvin: 2500}
      tuned = %{profile_with_id(2) | crossover_x: 0.462, crossover_y: 0.418}
      snapshot = profile_snapshot(desired, profile_with_id(1), tuned)

      assert [%{type: :light, id: 1}, %{type: :light, id: 2}] =
               snapshot |> Planner.plan_snapshot(snapshot_diff(desired)) |> Enum.sort_by(& &1.id)
    end

    test "a group sharing the members' profile still stands in inside the band" do
      desired = %{power: :on, brightness: 50, kelvin: 2200}
      snapshot = profile_snapshot(desired, profile_with_id(1), profile_with_id(1))

      assert [%{type: :group, id: 99}] = Planner.plan_snapshot(snapshot, snapshot_diff(desired))
    end

    test "a mismatched group still stands in where both use native white" do
      desired = %{power: :on, brightness: 50, kelvin: 3000}
      snapshot = profile_snapshot(desired, profile_with_id(1), nil)

      assert [%{type: :group, id: 99}] = Planner.plan_snapshot(snapshot, snapshot_diff(desired))
    end

    test "a mismatched group still stands in when no temperature is commanded" do
      desired = %{power: :on, brightness: 50}
      snapshot = profile_snapshot(desired, profile_with_id(1), nil)

      assert [%{type: :group, id: 99}] = Planner.plan_snapshot(snapshot, snapshot_diff(desired))
    end

    test "a group without the members' normal-white calibration is skipped for native temperatures" do
      desired = %{power: :on, brightness: 50, kelvin: 3000}
      calibration = %{actual_min_kelvin: 2700, actual_max_kelvin: 6500}

      snapshot =
        profile_snapshot(desired, nil, nil)
        |> Map.update!(:area_lights, fn lights ->
          Enum.map(lights, &Map.merge(&1, calibration))
        end)

      assert [%{type: :light, id: 1}, %{type: :light, id: 2}] =
               snapshot |> Planner.plan_snapshot(snapshot_diff(desired)) |> Enum.sort_by(& &1.id)
    end

    test "plan_area reads member and group profiles from the database" do
      area = Repo.insert!(%Area{name: "Kitchen Profiles"})
      bridge = insert_bridge!(%{name: "Z2M", type: :z2m, host: "z2m-profiles", credentials: %{}})

      {:ok, profile} =
        ExtendedWarmProfiles.create_profile(warm_profile_attrs())

      strip_a =
        insert_light(area, bridge, "Strip A",
          source: :z2m,
          supports_color: true,
          profile: profile
        )

      strip_b =
        insert_light(area, bridge, "Strip B",
          source: :z2m,
          supports_color: true,
          profile: profile
        )

      group =
        insert_group(area, bridge, "Strips",
          source: :z2m,
          supports_color: true,
          supports_temp: true
        )

      insert_group_light(group, strip_a)
      insert_group_light(group, strip_b)

      desired = %{power: :on, brightness: 50, kelvin: 2200}
      DesiredState.put(:light, strip_a.id, desired)
      DesiredState.put(:light, strip_b.id, desired)
      diff = %{{:light, strip_a.id} => desired, {:light, strip_b.id} => desired}

      assert area.id |> Planner.plan_area(diff) |> Enum.map(& &1.type) == [:light, :light]

      {:ok, _group} =
        Hueworks.Groups.update_settings(group, %{extended_warm_profile_id: profile.id})

      assert [%{type: :group, id: group_id}] = Planner.plan_area(area.id, diff)
      assert group_id == group.id
    end
  end

  defp profile_with_id(id) do
    warm_profile_attrs()
    |> Map.merge(%{id: id})
  end

  defp profile_snapshot(desired, light_profile, group_profile) do
    light = fn id ->
      %{
        id: id,
        bridge_id: 10,
        supports_temp: true,
        supports_color: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500,
        actual_min_kelvin: nil,
        actual_max_kelvin: nil,
        extended_warm_profile_id: light_profile && light_profile.id,
        extended_warm_profile: light_profile
      }
    end

    %{
      area_id: 123,
      area_lights: [light.(1), light.(2)],
      desired_by_light: %{1 => desired, 2 => desired},
      physical_by_light: %{1 => %{}, 2 => %{}},
      group_memberships: [
        %{
          id: 99,
          bridge_id: 10,
          lights: MapSet.new([1, 2]),
          reported_min_kelvin: 2000,
          reported_max_kelvin: 6500,
          actual_min_kelvin: nil,
          actual_max_kelvin: nil,
          extended_warm_profile_id: group_profile && group_profile.id,
          extended_warm_profile: group_profile
        }
      ]
    }
  end

  defp snapshot_diff(desired), do: %{{:light, 1} => desired, {:light, 2} => desired}

  test "plan_area attaches global transition apply_opts to actions" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 800,
      scale_transition_by_brightness: false
    })

    area = Repo.insert!(%Area{name: "Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-transition",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Lamp")
    desired = %{power: :on, brightness: 55}

    DesiredState.put(:light, light.id, desired)

    diff = %{{:light, light.id} => desired}
    [action] = Planner.plan_area(area.id, diff)

    assert action.type == :light
    assert action.id == light.id
    assert action.apply_opts == %{transition_ms: 800}
  end

  test "plan_area scales transition for brightness-to-off using current brightness delta" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Scaled Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-scaled-transition",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Lamp")

    DesiredState.put(:light, light.id, %{power: :off})
    State.put(:light, light.id, %{power: :on, brightness: 35})

    [action] = Planner.plan_area(area.id, %{{:light, light.id} => %{power: :off}})

    assert action.apply_opts == %{transition_ms: 350}
  end

  test "plan_area keeps full transition for non-brightness changes when scaling is enabled" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Kelvin Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-kelvin-transition",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Lamp")

    DesiredState.put(:light, light.id, %{power: :on, kelvin: 3200})
    State.put(:light, light.id, %{power: :on, brightness: 40, kelvin: 2700})

    [action] = Planner.plan_area(area.id, %{{:light, light.id} => %{power: :on, kelvin: 3200}})

    assert action.apply_opts == %{transition_ms: 1000}
  end

  test "plan_area keeps full transition for power-on when target brightness is unknown" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Unknown Brightness Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-unknown-brightness-transition",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Lamp")

    DesiredState.put(:light, light.id, %{power: :on})
    State.put(:light, light.id, %{power: :off})

    [action] = Planner.plan_area(area.id, %{{:light, light.id} => %{power: :on}})

    assert action.apply_opts == %{transition_ms: 1000}
  end

  test "plan_area scales brightness-to-brightness changes by the brightness delta" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Brightness Delta Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-brightness-delta-transition",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Lamp")

    DesiredState.put(:light, light.id, %{power: :on, brightness: 80})
    State.put(:light, light.id, %{power: :on, brightness: 20})

    [action] =
      Planner.plan_area(area.id, %{{:light, light.id} => %{power: :on, brightness: 80}})

    assert action.apply_opts == %{transition_ms: 600}
  end

  test "plan_area uses the max brightness delta for grouped actions when scaling is enabled" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Grouped Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-grouped-transition",
        credentials: %{}
      })

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")

    group = insert_group(area, bridge, "All")
    insert_group_light(group, light_a)
    insert_group_light(group, light_b)

    DesiredState.put(:light, light_a.id, %{power: :off})
    DesiredState.put(:light, light_b.id, %{power: :off})
    State.put(:light, light_a.id, %{power: :on, brightness: 20})
    State.put(:light, light_b.id, %{power: :on, brightness: 80})

    [action] =
      Planner.plan_area(area.id, %{
        {:light, light_a.id} => %{power: :off},
        {:light, light_b.id} => %{power: :off}
      })

    assert action.type == :group
    assert action.id == group.id
    assert action.apply_opts == %{transition_ms: 800}
  end

  test "plan_area group scaling uses the max known brightness delta when one light is unknown" do
    Repo.insert!(%AppSetting{
      scope: "global",
      latitude: 40.7128,
      longitude: -74.0060,
      timezone: "America/New_York",
      default_transition_ms: 1000,
      scale_transition_by_brightness: true
    })

    area = Repo.insert!(%Area{name: "Grouped Mixed Knowledge Transition Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-grouped-mixed-transition",
        credentials: %{}
      })

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")

    group = insert_group(area, bridge, "All")
    insert_group_light(group, light_a)
    insert_group_light(group, light_b)

    DesiredState.put(:light, light_a.id, %{power: :off})
    DesiredState.put(:light, light_b.id, %{power: :off})
    State.put(:light, light_a.id, %{power: :on, brightness: 35})
    State.put(:light, light_b.id, %{power: :on})

    [action] =
      Planner.plan_area(area.id, %{
        {:light, light_a.id} => %{power: :off},
        {:light, light_b.id} => %{power: :off}
      })

    assert action.type == :group
    assert action.id == group.id
    assert action.apply_opts == %{transition_ms: 350}
  end

  test "plan_area falls back to individual lights when no exact-match group exists" do
    area = Repo.insert!(%Area{name: "Office"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-2",
        credentials: %{}
      })

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")
    light_c = insert_light(area, bridge, "C")

    group_big = insert_group(area, bridge, "All")

    insert_group_light(group_big, light_a)
    insert_group_light(group_big, light_b)
    insert_group_light(group_big, light_c)

    desired = %{power: :on, brightness: 80, kelvin: 3200}
    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)
    DesiredState.put(:light, light_c.id, %{power: :off})

    diff = %{
      {:light, light_a.id} => %{power: :on, brightness: 80, kelvin: 3200},
      {:light, light_b.id} => %{power: :on, brightness: 80, kelvin: 3200}
    }

    actions = Planner.plan_area(area.id, diff)

    assert Enum.all?(actions, &(&1.type == :light))
    assert Enum.map(actions, & &1.id) |> Enum.sort() == [light_a.id, light_b.id]
  end

  test "plan_area ignores groups on other bridges" do
    area = Repo.insert!(%Area{name: "Den"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-3",
        credentials: %{}
      })

    other_bridge =
      insert_bridge!(%{
        name: "HA",
        type: :ha,
        host: "bridge-4",
        credentials: %{}
      })

    light_a = insert_light(area, bridge, "A")
    light_b = insert_light(area, bridge, "B")

    group_other = insert_group(area, other_bridge, "Other")
    insert_group_light(group_other, light_a)
    insert_group_light(group_other, light_b)

    desired = %{power: :on, brightness: 40, kelvin: 2700}
    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)

    diff = %{
      {:light, light_a.id} => %{power: :on, brightness: 40, kelvin: 2700},
      {:light, light_b.id} => %{power: :on, brightness: 40, kelvin: 2700}
    }

    actions = Planner.plan_area(area.id, diff)

    assert Enum.all?(actions, &(&1.type == :light))
    assert Enum.map(actions, & &1.id) |> Enum.sort() == [light_a.id, light_b.id]
  end

  test "plan_area partitions clamped kelvin values and still optimizes with groups" do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-5",
        credentials: %{}
      })

    ceiling_a =
      insert_light(area, bridge, "CeilingA", reported_min_kelvin: 2000, reported_max_kelvin: 6500)

    ceiling_b =
      insert_light(area, bridge, "CeilingB", reported_min_kelvin: 2000, reported_max_kelvin: 6500)

    table_a =
      insert_light(area, bridge, "TableA", reported_min_kelvin: 2200, reported_max_kelvin: 4500)

    table_b =
      insert_light(area, bridge, "TableB", reported_min_kelvin: 2200, reported_max_kelvin: 4500)

    ceiling_group = insert_group(area, bridge, "Ceiling")
    table_group = insert_group(area, bridge, "Table")

    insert_group_light(ceiling_group, ceiling_a)
    insert_group_light(ceiling_group, ceiling_b)
    insert_group_light(table_group, table_a)
    insert_group_light(table_group, table_b)

    desired = %{power: :on, brightness: 65, kelvin: 2000}

    for light <- [ceiling_a, ceiling_b, table_a, table_b] do
      DesiredState.put(:light, light.id, desired)
    end

    diff =
      Enum.into([ceiling_a, ceiling_b, table_a, table_b], %{}, fn light ->
        {{:light, light.id}, desired}
      end)

    actions = Planner.plan_area(area.id, diff)

    assert length(actions) == 2

    table_action =
      Enum.find(actions, fn action ->
        action.type == :group and Map.get(action.desired, :kelvin) == 2200
      end)

    ceiling_action =
      Enum.find(actions, fn action ->
        action.type == :group and Map.get(action.desired, :kelvin) == 2000
      end)

    assert table_action
    assert ceiling_action

    assert MapSet.new([table_action.id, ceiling_action.id]) ==
             MapSet.new([table_group.id, ceiling_group.id])
  end

  test "plan_area treats adjacent mirek kelvin drift as already in state" do
    area = Repo.insert!(%Area{name: "Warm Drift"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-warm-drift",
        credentials: %{}
      })

    light = insert_light(area, bridge, "A", supports_temp: true)
    desired = %{power: :on, brightness: 100, kelvin: 3715}
    DesiredState.put(:light, light.id, desired)
    _ = State.put(:light, light.id, %{power: :on, brightness: 100, kelvin: 3704})

    diff = %{{:light, light.id} => desired}

    assert Planner.plan_area(area.id, diff) == []
  end

  test "plan_area preserves xy desired state for color-capable lights" do
    area = Repo.insert!(%Area{name: "Color Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Color",
        type: :hue,
        host: "bridge-color-#{System.unique_integer([:positive])}",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Color Lamp", supports_color: true, supports_temp: true)

    desired = %{power: :on, brightness: 75, x: 0.1854, y: 0.2234}
    DesiredState.put(:light, light.id, desired)

    plan = Planner.plan_area(area.id, %{{:light, light.id} => desired})

    assert [%{type: :light, id: planned_id, desired: planned_desired}] = plan
    assert planned_id == light.id
    assert planned_desired[:power] == :on
    assert planned_desired[:brightness] == 75
    assert_in_delta planned_desired[:x], 0.1854, 0.0001
    assert_in_delta planned_desired[:y], 0.2234, 0.0001
  end

  test "plan_area drops xy desired state for non-color lights" do
    area = Repo.insert!(%Area{name: "Mono Area"})

    bridge =
      insert_bridge!(%{
        name: "Hue Mono",
        type: :hue,
        host: "bridge-mono-#{System.unique_integer([:positive])}",
        credentials: %{}
      })

    light = insert_light(area, bridge, "Mono Lamp", supports_color: false, supports_temp: true)

    desired = %{power: :on, brightness: 75, x: 0.1854, y: 0.2234}
    DesiredState.put(:light, light.id, desired)

    plan = Planner.plan_area(area.id, %{{:light, light.id} => desired})

    assert [%{type: :light, id: planned_id, desired: planned_desired}] = plan
    assert planned_id == light.id
    assert planned_desired[:power] == :on
    assert planned_desired[:brightness] == 75
    refute Map.has_key?(planned_desired, :x)
    refute Map.has_key?(planned_desired, :y)
  end

  test "plan_area removes kelvin from non-temp partitions while preserving temp partitions" do
    area = Repo.insert!(%Area{name: "Mixed"})

    bridge =
      insert_bridge!(%{
        name: "HA",
        type: :ha,
        host: "bridge-6",
        credentials: %{}
      })

    temp_a =
      insert_light(area, bridge, "TempA",
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      )

    temp_b =
      insert_light(area, bridge, "TempB",
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      )

    dim_a = insert_light(area, bridge, "DimA", supports_temp: false)
    dim_b = insert_light(area, bridge, "DimB", supports_temp: false)

    temp_group = insert_group(area, bridge, "TempGroup")
    dim_group = insert_group(area, bridge, "DimGroup")

    insert_group_light(temp_group, temp_a)
    insert_group_light(temp_group, temp_b)
    insert_group_light(dim_group, dim_a)
    insert_group_light(dim_group, dim_b)

    desired = %{power: :on, brightness: 50, kelvin: 2600}

    for light <- [temp_a, temp_b, dim_a, dim_b] do
      DesiredState.put(:light, light.id, desired)
    end

    diff =
      Enum.into([temp_a, temp_b, dim_a, dim_b], %{}, fn light ->
        {{:light, light.id}, desired}
      end)

    actions = Planner.plan_area(area.id, diff)

    assert length(actions) == 2

    temp_action =
      Enum.find(actions, fn action ->
        action.type == :group and Map.get(action.desired, :kelvin) == 2600
      end)

    dim_action =
      Enum.find(actions, fn action ->
        action.type == :group and
          not Map.has_key?(action.desired, :kelvin)
      end)

    assert temp_action
    assert dim_action

    assert MapSet.new([temp_action.id, dim_action.id]) ==
             MapSet.new([temp_group.id, dim_group.id])
  end

  test "plan_area clamps and partitions using full main-floor export topology" do
    {area, _bridge, lights_by_source, groups_by_source} = insert_main_floor_fixture()

    desired = %{power: :on, brightness: 55, kelvin: 2000}

    for {_source_id, light} <- lights_by_source do
      DesiredState.put(:light, light.id, desired)
    end

    diff =
      Enum.into(lights_by_source, %{}, fn {_source_id, light} ->
        {{:light, light.id}, desired}
      end)

    actions = Planner.plan_area(area.id, diff)

    assert length(actions) < map_size(lights_by_source)
    assert Enum.any?(actions, &(&1.type == :group))

    assert Enum.any?(actions, fn action ->
             Map.get(action.desired, :kelvin) == 2202
           end)

    assert Enum.any?(actions, fn action ->
             Map.get(action.desired, :kelvin) == 2000
           end)

    group_lights =
      groups_by_source
      |> Enum.map(fn {_source_id, group} -> {group.id, load_group_light_ids(group.id)} end)
      |> Map.new()

    expected_kelvin_by_light =
      Map.new(lights_by_source, fn {_source_id, light} ->
        clamped =
          min(max(2000, light.reported_min_kelvin || 2000), light.reported_max_kelvin || 6535)

        {light.id, clamped}
      end)

    actual_kelvin_by_light =
      Enum.reduce(actions, %{}, fn action, acc ->
        kelvin = action.desired[:kelvin]

        cond do
          is_nil(kelvin) ->
            acc

          action.type == :light ->
            Map.update(acc, action.id, MapSet.new([kelvin]), &MapSet.put(&1, kelvin))

          action.type == :group ->
            member_ids = Map.get(group_lights, action.id, MapSet.new())

            Enum.reduce(member_ids, acc, fn light_id, inner ->
              Map.update(inner, light_id, MapSet.new([kelvin]), &MapSet.put(&1, kelvin))
            end)

          true ->
            acc
        end
      end)

    Enum.each(expected_kelvin_by_light, fn {light_id, expected_kelvin} ->
      values = Map.get(actual_kelvin_by_light, light_id, MapSet.new())
      assert values != MapSet.new()
      assert values == MapSet.new([expected_kelvin])
    end)
  end

  test "plan_area uses one group for uniform manual scene but five groups for clamped circadian scene on same main-floor lights" do
    {area, _bridge, lights_by_source, groups_by_source} = insert_main_floor_fixture()

    uniform_desired = %{power: :on, brightness: 100, kelvin: 3501}

    for {_source_id, light} <- lights_by_source do
      DesiredState.put(:light, light.id, uniform_desired)
    end

    uniform_diff =
      Enum.into(lights_by_source, %{}, fn {_source_id, light} ->
        {{:light, light.id}, uniform_desired}
      end)

    uniform_actions = Planner.plan_area(area.id, uniform_diff)

    assert [
             %{
               type: :group,
               id: main_floor_group_id,
               desired: ^uniform_desired
             }
           ] = uniform_actions

    assert groups_by_source["light.main_floor"].id == main_floor_group_id

    clamped_desired = %{power: :on, brightness: 77, kelvin: 2000}

    for {_source_id, light} <- lights_by_source do
      DesiredState.put(:light, light.id, clamped_desired)
    end

    clamped_diff =
      Enum.into(lights_by_source, %{}, fn {_source_id, light} ->
        {{:light, light.id}, clamped_desired}
      end)

    clamped_actions = Planner.plan_area(area.id, clamped_diff)

    assert length(clamped_actions) == 5
    assert Enum.all?(clamped_actions, &(&1.type == :group))

    action_source_ids =
      clamped_actions
      |> Enum.map(fn action ->
        Enum.find_value(groups_by_source, fn {source_id, group} ->
          if group.id == action.id, do: source_id
        end)
      end)
      |> MapSet.new()

    assert action_source_ids ==
             MapSet.new([
               "light.main_floor_ceiling",
               "light.living_area",
               "light.kitchen_ceiling",
               "light.ians_office",
               "light.kitchen_hanging"
             ])

    kelvins =
      clamped_actions
      |> Enum.map(fn action -> action.desired[:kelvin] end)
      |> Enum.sort()

    assert kelvins == [2000, 2000, 2000, 2000, 2202]
  end

  test "plan_area skips actions when effective desired already matches physical state" do
    area = Repo.insert!(%Area{name: "Clamp Match"})

    bridge =
      insert_bridge!(%{
        name: "Hue",
        type: :hue,
        host: "bridge-clamp-match",
        credentials: %{}
      })

    light_a =
      insert_light(area, bridge, "A", reported_min_kelvin: 2200, reported_max_kelvin: 4500)

    light_b =
      insert_light(area, bridge, "B", reported_min_kelvin: 2200, reported_max_kelvin: 4500)

    desired = %{power: :on, brightness: 65, kelvin: 2000}

    DesiredState.put(:light, light_a.id, desired)
    DesiredState.put(:light, light_b.id, desired)

    if :ets.whereis(:hueworks_control_state) != :undefined do
      :ets.insert(
        :hueworks_control_state,
        {{:light, light_a.id}, %{power: :on, brightness: 65, kelvin: 2200}}
      )

      :ets.insert(
        :hueworks_control_state,
        {{:light, light_b.id}, %{power: :on, brightness: 65, kelvin: 2200}}
      )
    end

    diff = %{
      {:light, light_a.id} => desired,
      {:light, light_b.id} => desired
    }

    assert Planner.plan_area(area.id, diff) == []
  end

  defp insert_light(area, bridge, name, opts \\ []) do
    profile = Keyword.get(opts, :profile)

    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: Keyword.get(opts, :source, :hue),
      source_id: "light-#{name}-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_color: Keyword.get(opts, :supports_color, false),
      supports_temp: Keyword.get(opts, :supports_temp, true),
      reported_min_kelvin: Keyword.get(opts, :reported_min_kelvin, 2000),
      reported_max_kelvin: Keyword.get(opts, :reported_max_kelvin, 6500),
      extended_warm_profile_id: profile && profile.id
    })
  end

  defp insert_group(area, bridge, name, opts \\ []) do
    Repo.insert!(%Group{
      name: name,
      display_name: name,
      source: Keyword.get(opts, :source, :hue),
      supports_color: Keyword.get(opts, :supports_color, false),
      supports_temp: Keyword.get(opts, :supports_temp, false),
      source_id: "group-#{name}-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id
    })
  end

  defp insert_group_light(group, light) do
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
  end

  defp load_group_light_ids(group_id) do
    Repo.all(
      from(gl in GroupLight,
        where: gl.group_id == ^group_id,
        select: gl.light_id
      )
    )
    |> MapSet.new()
  end

  defp load_main_floor_fixture do
    "test/fixtures/planner/main_floor_export.json"
    |> File.read!()
    |> Jason.decode!()
  end

  defp insert_main_floor_fixture do
    fixture = load_main_floor_fixture()

    area = Repo.insert!(%Area{name: "Main Floor Fixture"})

    bridge =
      insert_bridge!(%{
        name: "HA",
        type: :ha,
        host: "bridge-main-floor-#{System.unique_integer([:positive])}",
        credentials: %{}
      })

    light_ranges = ranges_for_main_floor_lights(fixture)

    lights_by_source =
      fixture["lights"]
      |> Enum.reduce(%{}, fn light_data, acc ->
        source_id = light_data["source_id"]
        {min_kelvin, max_kelvin} = Map.get(light_ranges, source_id, {2000, 6535})
        name = light_data["name"] || source_id

        light =
          Repo.insert!(%Light{
            name: name,
            display_name: name,
            source: :ha,
            source_id: source_id,
            bridge_id: bridge.id,
            area_id: area.id,
            supports_temp: true,
            reported_min_kelvin: min_kelvin,
            reported_max_kelvin: max_kelvin
          })

        Map.put(acc, source_id, light)
      end)

    groups_by_source =
      fixture["groups"]
      |> Enum.reduce(%{}, fn group_data, acc ->
        source_id = group_data["source_id"]
        name = group_data["name"] || source_id

        group =
          Repo.insert!(%Group{
            name: name,
            display_name: name,
            source: :ha,
            source_id: source_id,
            bridge_id: bridge.id,
            area_id: area.id
          })

        Enum.each(group_data["members"] || [], fn light_source_id ->
          case Map.get(lights_by_source, light_source_id) do
            nil -> :ok
            light -> insert_group_light(group, light)
          end
        end)

        Map.put(acc, source_id, group)
      end)

    {area, bridge, lights_by_source, groups_by_source}
  end

  defp ranges_for_main_floor_lights(fixture) do
    light_ids =
      fixture["lights"]
      |> Enum.map(& &1["source_id"])
      |> Enum.filter(&is_binary/1)

    filament_ids =
      light_ids
      |> Enum.filter(&String.contains?(&1, "filament_bulb"))
      |> MapSet.new()

    Enum.reduce(light_ids, %{}, fn light_id, acc ->
      range =
        if MapSet.member?(filament_ids, light_id) do
          {2202, 4504}
        else
          {2000, 6535}
        end

      Map.put(acc, light_id, range)
    end)
  end
end
