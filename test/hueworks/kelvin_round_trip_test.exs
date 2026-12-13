defmodule Hueworks.KelvinRoundTripTest do
  use ExUnit.Case, async: true

  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.Control.{
    GroupTemperature,
    HomeAssistantPayload,
    LightStateSemantics,
    StateParser,
    Z2MPayload
  }

  alias Hueworks.Color
  alias Hueworks.Kelvin

  @profiles [
    %{
      name: "default extended profile",
      source_id: "light.default_extended",
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    },
    %{
      name: "custom extended profile",
      source_id: "light.custom_extended",
      extended_warm_profile: warm_profile(1800, 3000),
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    },
    %{
      name: "tuned crossover curve",
      source_id: "light.tuned_extended",
      extended_warm_profile: %{
        warm_profile(2000, 2700)
        | crossover_x: 0.462,
          crossover_y: 0.418,
          bend: 0.005
      },
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500
    },
    %{
      name: "crossover above the native calibration",
      source_id: "light.late_crossover",
      extended_warm_profile: warm_profile(2000, 2900),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500
    }
  ]

  test "HA control payloads round-trip through simulated reports across extended profiles" do
    check_profiles(&ha_round_trip/2)
  end

  test "Z2M control payloads round-trip through simulated reports across extended profiles" do
    check_profiles(&z2m_round_trip/2)
  end

  defp check_profiles(round_trip) do
    Enum.each(@profiles, fn profile ->
      Enum.each(sample_kelvins(profile), fn requested ->
        reported_values = round_trip.(profile, requested) |> List.wrap()

        Enum.each(reported_values, fn reported ->
          assert Kelvin.equivalent_temperature?(reported, requested, mired_tolerance: 1),
                 "#{profile.name} failed at #{requested}K: parsed #{reported}K"
        end)
      end)
    end)
  end

  defp sample_kelvins(profile) do
    low = profile.extended_warm_profile.min_kelvin
    boundary = profile.extended_warm_profile.crossover_kelvin
    high = profile.actual_max_kelvin

    [
      low,
      low + 1,
      div(low + boundary, 2),
      boundary - 100,
      boundary - 1,
      boundary,
      boundary + 1,
      boundary + 25,
      boundary + 300,
      div(boundary + high, 2),
      high - 1,
      high
    ]
    |> Enum.uniq()
  end

  defp ha_round_trip(profile, requested) do
    assert {"turn_on", payload} =
             HomeAssistantPayload.action_payload({:set_state, %{kelvin: requested}}, profile)

    reports =
      case payload do
        %{"xy_color" => xy} ->
          [
            %{
              "color_mode" => "xy",
              "xy_color" => xy,
              "color_temp_kelvin" => profile.reported_min_kelvin
            }
          ]

        %{"color_temp_kelvin" => kelvin} ->
          [
            %{"color_mode" => "color_temp", "color_temp_kelvin" => kelvin},
            %{"color_mode" => "color_temp", "color_temp" => 1_000_000 / kelvin}
          ]
      end

    Enum.map(reports, fn attrs ->
      StateParser.home_assistant_state(%{"state" => "on", "attributes" => attrs}, profile).kelvin
    end)
  end

  defp z2m_round_trip(profile, requested) do
    payload = Z2MPayload.action_payload({:set_state, %{kelvin: requested}}, profile)

    reports =
      case payload do
        %{"color" => color} ->
          [
            %{
              "state" => "ON",
              "color_mode" => "xy",
              "color" => color,
              "color_temp" => round(1_000_000 / profile.reported_min_kelvin)
            }
          ]

        %{"color_temp" => mired} ->
          direct_kelvin = round(1_000_000 / mired)

          [%{"state" => "ON", "color_mode" => "color_temp", "color_temp" => mired}] ++
            if unambiguous_direct_kelvin?(profile, direct_kelvin) do
              [
                %{
                  "state" => "ON",
                  "color_mode" => "color_temp",
                  "color_temp_kelvin" => direct_kelvin
                }
              ]
            else
              []
            end
      end

    Enum.map(reports, fn report -> StateParser.z2m_state(report, profile).kelvin end)
  end

  # A direct-Kelvin native report inside the extended band is indistinguishable
  # from Z2M's estimate of an extended xy color; see the characterization below.
  defp unambiguous_direct_kelvin?(profile, kelvin) do
    kelvin <= profile.reported_min_kelvin + 25 or not Kelvin.extended_low_kelvin?(profile, kelvin)
  end

  test "Z2M direct-Kelvin native reports inside the extended band read as logical Kelvin" do
    # Known ambiguity, unchanged by profiles: native 3000K on this calibration is
    # reported as 2265K, which also matches Z2M's estimate after an extended xy
    # command. The standard mired report of the same command reads correctly.
    profile = hd(@profiles)
    %{"color_temp" => mired} = Z2MPayload.action_payload({:set_state, %{kelvin: 3000}}, profile)

    mired_report = %{"color_mode" => "color_temp", "color_temp" => mired}

    direct_report = %{
      "color_mode" => "color_temp",
      "color_temp_kelvin" => round(1_000_000 / mired)
    }

    assert Kelvin.equivalent_temperature?(
             StateParser.z2m_state(mired_report, profile).kelvin,
             3000,
             mired_tolerance: 1
           )

    assert StateParser.z2m_state(direct_report, profile).kelvin == round(1_000_000 / mired)
  end

  defp controller, do: Map.put(hd(@profiles), :source, :z2m)

  test "all 700 starting whites survive simulated four-decimal Z2M report precision" do
    assert rounded_misses(controller(), 2000..2699) == []
  end

  test "no retries for a narrow xy span at four decimals" do
    attrs =
      Map.merge(warm_profile_attrs(1500, 3000), %{
        warm_x: 0.490,
        crossover_x: 0.478,
        warm_y: 0.42,
        crossover_y: 0.42,
        bend: 0.0
      })

    assert rounded_misses(%{controller() | extended_warm_profile: attrs}, 1500..2999) == []
  end

  test "coarse xy echoes match their own wire step, not unrelated whites" do
    assert rounded_misses(controller(), 2000..2699, 3) == []
    {x, y} = Kelvin.extended_xy(controller(), 2200)

    report = %{
      "color_mode" => "xy",
      "color" => %{"x" => Float.round(x, 3), "y" => Float.round(y, 3)}
    }

    observed = StateParser.z2m_state(report, controller())
    assert LightStateSemantics.diverging_keys(%{kelvin: 2200}, observed) == []
    assert LightStateSemantics.diverging_keys(%{kelvin: 2300}, observed) == [:kelvin]
    assert LightStateSemantics.merge_state(observed, %{kelvin: 3100}) == %{kelvin: 3100}
    assert LightStateSemantics.merge_state(observed, %{x: 0.2, y: 0.3}) == %{x: 0.2, y: 0.3}
  end

  test "a tuned warm white echoed as integer HA hue/saturation should not force retries" do
    curve = %{controller().extended_warm_profile | crossover_y: 0.418}
    lamp = %{controller() | extended_warm_profile: curve, source: :ha}
    {x, y} = Kelvin.extended_xy(lamp, 2500)
    {h, s} = Color.xy_to_hs(x, y)
    attrs = %{"color_mode" => "hs", "hs_color" => [h, s]}
    state = StateParser.home_assistant_state(%{"attributes" => attrs}, lamp)

    assert LightStateSemantics.diff_state(state, %{kelvin: 2500}, temperature_mired_tolerance: 1) ==
             %{},
           "2500 K echoed as #{inspect(state)}"
  end

  test "a simultaneous mired reading disambiguates direct Kelvin in native mode" do
    %{"color_temp" => m} = Z2MPayload.action_payload({:set_state, %{kelvin: 3000}}, controller())
    report = %{"color_mode" => "color_temp", "color_temp" => m}
    native = StateParser.z2m_state(report, controller())

    both =
      StateParser.z2m_state(
        Map.put(report, "color_temp_kelvin", round(1_000_000 / m)),
        controller()
      )

    assert native == both
  end

  test "group comparison handles numeric capability limits without constructing an integer range" do
    group = %{source: :z2m, reported_min_kelvin: 2700.0, reported_max_kelvin: 6500.0}
    assert GroupTemperature.matches_members?(group, [group], %{kelvin: 2700})
    refute GroupTemperature.matches_members?(group, [group], %{kelvin: 2699})
  end

  test "do not split identical Z2M wire commands over a rounding difference" do
    group = %{controller() | reported_max_kelvin: 6330}
    desired = %{power: :on, kelvin: 6000}
    payload = fn target -> Z2MPayload.action_payload({:set_state, desired}, target) end
    assert payload.(group) == payload.(controller())
    assert GroupTemperature.matches_members?(group, [controller()], desired)

    refute GroupTemperature.matches_members?(
             %{group | source: :ha},
             [%{controller() | source: :ha}],
             desired
           )
  end

  defp rounded_misses(lamp, range, digits \\ 4) do
    Enum.reject(range, fn k ->
      %{"color" => %{"x" => x, "y" => y}} =
        Z2MPayload.action_payload({:set_state, %{kelvin: k}}, lamp)

      echo = %{
        "color_mode" => "xy",
        "color" => %{"x" => Float.round(x, digits), "y" => Float.round(y, digits)}
      }

      state = StateParser.z2m_state(echo, lamp)
      LightStateSemantics.diff_state(state, %{kelvin: k}, temperature_mired_tolerance: 1) == %{}
    end)
  end
end
