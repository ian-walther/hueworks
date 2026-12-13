defmodule Hueworks.BridgeEncodingBugHuntTest do
  use ExUnit.Case, async: true

  alias Hueworks.Color
  alias Hueworks.Control.HomeAssistantPayload
  alias Hueworks.Control.HuePayload
  alias Hueworks.Control.Operation
  alias Hueworks.Control.Planner
  alias Hueworks.Control.StateParser
  alias Hueworks.Control.TransitionPolicy
  alias Hueworks.Control.Z2MPayload

  # Zigbee2MQTT exposes color_temp as 150..500 mired when a device definition gives no
  # range, which the importer stores as 2000..6667 K. The temperature slider, the API,
  # and the planner clamp all use that range.
  @z2m_default_range_light %{
    id: 1,
    bridge_id: 10,
    source: :z2m,
    source_id: "desk_lamp",
    supports_temp: true,
    supports_color: false,
    reported_min_kelvin: 2000,
    reported_max_kelvin: 6667,
    actual_min_kelvin: nil,
    actual_max_kelvin: nil,
    extended_warm_profile: nil
  }

  # The calibrated extended profile used throughout the existing Kelvin tests: the light
  # reports 2000..6329 K, really produces 2700..6500 K, and reaches below 2700 K by xy.
  @ha_calibrated_extended_light %{
    id: 1,
    bridge_id: 10,
    source: :ha,
    source_id: "light.kitchen",
    supports_temp: true,
    supports_color: true,
    reported_min_kelvin: 2000,
    reported_max_kelvin: 6329,
    actual_min_kelvin: 2700,
    actual_max_kelvin: 6500,
    extended_warm_profile: Hueworks.Kelvin.ExtendedWarm.defaults()
  }

  test "a Z2M light sent to its reported maximum Kelvin converges once the bridge echoes the command" do
    light = @z2m_default_range_light

    # Control: 6500 K is encoded as 154 mired and the echo satisfies the planner.
    assert {154, []} = z2m_replan_after_echo(light, 6500)

    # 6667 K is the top of the slider: 150 mired, which the device supports.
    assert {_sent_mired, []} = z2m_replan_after_echo(light, 6667)
  end

  # Ian, 2026-11-29: with extended range on and no calibration, the switch from color
  # temperature to mixed color happens at the lamp's own reported minimum when that is above
  # 2700 K. Below it the lamp has said its color-temperature mode cannot go.
  test "an extended-range light is not sent a color temperature below its reported minimum" do
    extended = %{
      @z2m_default_range_light
      | supports_color: true,
        extended_warm_profile: Hueworks.Kelvin.ExtendedWarm.defaults()
    }

    payload = fn light, kelvin ->
      Z2MPayload.action_payload({:set_state, %{power: :on, kelvin: kelvin}}, light)
    end

    # Control: a light whose reported minimum is below 2700 K switches at 2700 K.
    assert %{"color_temp" => _mired} = payload.(extended, 2800)
    refute Map.has_key?(payload.(extended, 2600), "color_temp")

    # This light reports 3000 K as its minimum, which is 333 mired.
    high_minimum = %{extended | reported_min_kelvin: 3000}

    # Control: at or above its minimum it is sent a color temperature.
    assert %{"color_temp" => 333} = payload.(high_minimum, 3000)

    below = payload.(high_minimum, 2800)
    refute Map.has_key?(below, "color_temp"), "2800 K was sent as #{inspect(below)}"
    assert %{"color" => %{"x" => x, "y" => y}} = below
    echo = %{"color_mode" => "xy", "color" => %{"x" => x, "y" => y}}
    assert %{kelvin: 2800} = StateParser.z2m_state(echo, high_minimum)
    assert high_minimum.extended_warm_profile.crossover_kelvin == 2700
  end

  test "Hue transitiontime stays within the bridge's 16-bit decisecond field for long fades" do
    # Control: the longest fade Hue can express.
    assert %{"transitiontime" => 65_535} =
             HuePayload.action_payload({:set_state, %{power: :on}}, %{transition_ms: 6_553_500})

    # A 120-minute custom activation transition from the scene editor.
    opts = %{transition_ms: 120 * 60_000}
    payload = HuePayload.action_payload({:set_state, %{power: :on, brightness: 50}}, opts)

    assert payload["transitiontime"] <= 65_535
    assert HuePayload.effective_transition_ms(opts) == payload["transitiontime"] * 100
  end

  test "a calibrated extended HA light converges on a warm white once HA echoes color_temp mode" do
    light = @ha_calibrated_extended_light

    # Control: 4000 K maps to a reported value above the extended boundary and converges.
    assert {3227, []} = ha_replan_after_echo(light, 4000)

    # Control: the uncalibrated extended profile converges at 3000 K with the same echo shape.
    uncalibrated = %{light | actual_min_kelvin: nil, actual_max_kelvin: nil}
    assert {3000, []} = ha_replan_after_echo(uncalibrated, 3000)

    # 3000 K is an ordinary white for this light. It is sent as color_temp_kelvin 2265.
    assert {2265, []} = ha_replan_after_echo(light, 3000)
  end

  defp z2m_replan_after_echo(light, kelvin) do
    desired = %{power: :on, kelvin: kelvin}
    assert [%{type: :light, desired: planned}] = plan(light, desired, %{})

    payload = Z2MPayload.action_payload({:set_state, planned}, light)

    echo = %{
      "state" => "ON",
      "color_mode" => "color_temp",
      "color_temp" => payload["color_temp"]
    }

    observed = StateParser.z2m_state(echo, light)
    {payload["color_temp"], plan(light, desired, observed)}
  end

  # Home Assistant reports hs_color, rgb_color, and xy_color derived from the color
  # temperature for every light in color_temp mode. Checked against a live instance on
  # 2026-11-29.
  defp ha_replan_after_echo(light, kelvin) do
    desired = %{power: :on, kelvin: kelvin}
    assert [%{type: :light, desired: planned}] = plan(light, desired, %{})

    assert {"turn_on", %{"color_temp_kelvin" => sent}} =
             HomeAssistantPayload.action_payload({:set_state, planned}, light)

    {x, y} = Color.kelvin_to_xy(sent)

    echo = %{
      "state" => "on",
      "attributes" => %{
        "color_mode" => "color_temp",
        "color_temp_kelvin" => sent,
        "color_temp" => div(1_000_000, sent),
        "xy_color" => [Float.round(x, 3), Float.round(y, 3)]
      }
    }

    observed = StateParser.home_assistant_state(echo, light)
    {sent, plan(light, desired, observed)}
  end

  defp plan(light, desired, physical) do
    snapshot = %{
      area_id: 1,
      area_lights: [light],
      desired_by_light: %{light.id => desired},
      physical_by_light: %{light.id => physical},
      group_memberships: []
    }

    Planner.plan_snapshot(snapshot, %{{:light, light.id} => desired},
      operation: Operation.new(transition_policy: TransitionPolicy.new(0, :none))
    )
  end
end

defmodule Hueworks.BridgeEncodingBugHuntDataTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.CasetaPayload
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.Operation
  alias Hueworks.Control.Planner
  alias Hueworks.Control.State
  alias Hueworks.Control.StateParser
  alias Hueworks.Control.TransitionPolicy
  alias Hueworks.Control.Z2MPayload
  alias Hueworks.Repo
  alias Hueworks.Schemas.Area
  alias Hueworks.Schemas.Group
  alias Hueworks.Schemas.GroupLight
  alias Hueworks.Schemas.Light
  alias HueworksWeb.LightsLive.Editor

  test "a Caseta switch that reports fully on satisfies a dimmed-on intent" do
    area = Repo.insert!(%Area{name: "Mudroom"})

    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "10.0.0.70",
        credentials: %{
          "cert_path" => "/nonexistent/client.crt",
          "key_path" => "/nonexistent/client.key",
          "cacert_path" => "/nonexistent/caseta.crt"
        }
      })

    dimmer = insert_caseta_light!(area, bridge, "21", "WallDimmer")
    switch = insert_caseta_light!(area, bridge, "22", "WallSwitch")

    desired = %{power: :on, brightness: 30}
    diff = %{{:light, dimmer.id} => desired, {:light, switch.id} => desired}
    operation = Operation.new(transition_policy: TransitionPolicy.new(0, :none))

    for light <- [dimmer, switch] do
      DesiredState.put(:light, light.id, desired)
      State.put(:light, light.id, %{power: :off})
    end

    plan = Planner.plan_area(area.id, diff, operation: operation)
    assert plan |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([dimmer.id, switch.id])

    # Dispatch each planned action through the real encoder, then record the zone level
    # the bridge reports back, decoded as the Caseta event stream decodes it.
    levels =
      Map.new(plan, fn action ->
        light = Repo.get!(Light, action.id)

        assert {payload, 0} =
                 CasetaPayload.action_payload({:set_state, action.desired}, light, %{})

        assert [%{"Value" => level}] = get_in(payload, ["Body", "Command", "Parameter"])

        State.put(
          :light,
          light.id,
          Map.merge(StateParser.brightness_from_0_100(level), StateParser.power_from_level(level))
        )

        {light.id, level}
      end)

    assert levels == %{dimmer.id => 30, switch.id => 100}

    # This is the plan convergence verification builds after the dispatch settles.
    recovery = Planner.plan_area(area.id, diff, operation: operation)

    # Control: the dimmer converged.
    refute Enum.any?(recovery, &(&1.id == dimmer.id))
    assert recovery == []
  end

  test "a calibrated Kelvin bound of zero from the light editor cannot crash encoding or decoding" do
    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.71",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    light =
      Repo.insert!(%Light{
        name: "Strip",
        source: :z2m,
        source_id: "strip",
        bridge_id: bridge.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    action = {:set_state, %{power: :on, kelvin: 3000}}
    echo = %{"state" => "ON", "color_mode" => "color_temp", "color_temp" => 333}

    # Control: an ordinary calibration saved through the same form encodes and decodes.
    assert {:ok, calibrated} =
             Editor.save("light", light.id, %{
               "actual_min_kelvin" => "2700",
               "actual_max_kelvin" => "6500"
             })

    assert %{"state" => "ON", "color_temp" => _} = Z2MPayload.action_payload(action, calibrated)
    assert %{power: :on, kelvin: _} = StateParser.z2m_state(echo, calibrated)

    # Rejecting the value at the context boundary is as good as tolerating it downstream.
    case Editor.save("light", light.id, %{
           "actual_min_kelvin" => "0",
           "actual_max_kelvin" => "6500"
         }) do
      {:error, _reason} ->
        :ok

      {:ok, saved} ->
        assert %{"state" => "ON"} = Z2MPayload.action_payload(action, saved)
        assert %{power: :on} = StateParser.z2m_state(echo, saved)
    end
  end

  # Ian, 2026-11-29: a group is an optimization of its members. The planner sends a group
  # command only when the group's Kelvin calibration matches theirs; otherwise each
  # member gets its own command, encoded with its own calibration.
  test "the planner uses a group only when its Kelvin calibration matches its members'" do
    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.72",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    profile = Hueworks.ExtendedWarmFixtures.insert_warm_profile!()

    calibration = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      extended_warm_profile_id: profile.id
    }

    # Two calibrated members in their own Area, and a group over them whose reported range
    # is aggregated from the members, as the importer materializes it.
    setup_area = fn name, group_calibration ->
      area = Repo.insert!(%Area{name: name})

      members =
        for suffix <- ["a", "b"] do
          Repo.insert!(
            struct!(
              %Light{
                name: "#{name} #{suffix}",
                source: :z2m,
                source_id: "#{name}_#{suffix}",
                bridge_id: bridge.id,
                area_id: area.id,
                supports_temp: true,
                supports_color: true,
                reported_min_kelvin: 2000,
                reported_max_kelvin: 6329
              },
              calibration
            )
          )
        end

      group =
        Repo.insert!(
          struct!(
            %Group{
              name: "#{name} Strips",
              source: :z2m,
              source_id: "#{name}_strips",
              bridge_id: bridge.id,
              area_id: area.id,
              supports_temp: true,
              supports_color: true,
              reported_min_kelvin: 2000,
              reported_max_kelvin: 6329
            },
            group_calibration
          )
        )

      for light <- members do
        Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
      end

      {area, Repo.preload(members, :extended_warm_profile),
       Repo.preload(group, :extended_warm_profile)}
    end

    operation = Operation.new(transition_policy: TransitionPolicy.new(0, :none))

    plan = fn area, members, kelvin ->
      desired = %{power: :on, kelvin: kelvin}
      for light <- members, do: DesiredState.put(:light, light.id, desired)
      diff = Map.new(members, &{{:light, &1.id}, desired})
      Planner.plan_area(area.id, diff, operation: operation)
    end

    # Control: with the members' calibration mirrored onto the group, the two identical
    # intents become one group command, and it encodes what each member would receive.
    {mirrored_area, mirrored_members, mirrored_group} = setup_area.("pantry", calibration)
    mirrored_group_id = mirrored_group.id

    for kelvin <- [3000, 2200] do
      assert [%{type: :group, id: ^mirrored_group_id, desired: planned}] =
               plan.(mirrored_area, mirrored_members, kelvin)

      for light <- mirrored_members do
        assert Z2MPayload.action_payload({:set_state, planned}, mirrored_group) ==
                 Z2MPayload.action_payload({:set_state, planned}, light)
      end
    end

    # A group with no calibration would encode 3000 K as 333 mired where each member
    # alone gets 442, so the planner must fall back to one command per member.
    {area, members, _group} = setup_area.("kitchen", %{})

    for kelvin <- [3000, 2200] do
      actions = plan.(area, members, kelvin)

      assert actions |> Enum.map(&{&1.type, &1.id}) |> Enum.sort() ==
               members |> Enum.map(&{:light, &1.id}) |> Enum.sort()
    end
  end

  # `supports_brightness` is what import persists for the device type: the Caseta
  # normalizer marks a switch as unable to dim.
  defp insert_caseta_light!(area, bridge, zone_id, type) do
    Repo.insert!(%Light{
      name: "#{type} #{zone_id}",
      source: :caseta,
      source_id: zone_id,
      bridge_id: bridge.id,
      area_id: area.id,
      supports_brightness: type != "WallSwitch",
      metadata: %{"type" => type}
    })
  end
end
