defmodule Hueworks.KelvinTest do
  use ExUnit.Case, async: true

  import Hueworks.ExtendedWarmFixtures

  alias Hueworks.Kelvin
  alias Hueworks.Schemas.Light

  test "maps kelvin values between actual and reported ranges" do
    entity = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500
    }

    assert Kelvin.map_for_control(entity, 2700) == 2000
    assert Kelvin.map_for_control(entity, 6500) == 6500
    assert Kelvin.map_for_control(entity, 4600) == 3915

    assert Kelvin.map_from_event(entity, 2000) == 2700
    assert Kelvin.map_from_event(entity, 6500) == 6500
    assert Kelvin.map_from_event(entity, 3915) == 4600
  end

  test "returns the original kelvin when ranges are missing" do
    entity = %{reported_min_kelvin: 2000, reported_max_kelvin: 6500}

    assert Kelvin.map_for_control(entity, 3000) == 3000
    assert Kelvin.map_from_event(entity, 3000) == 3000
  end

  test "derive_range extends to the profile's warmest Kelvin" do
    entity = %{reported_min_kelvin: 2700, reported_max_kelvin: 6500}
    assert Kelvin.derive_range(entity) == {2700, 6500}

    extended = Map.put(entity, :extended_warm_profile, warm_profile())
    assert Kelvin.derive_range(extended) == {2000, 6500}
    assert Kelvin.native_range(extended) == {2700, 6500}
  end

  test "derive_range and extended_range use a custom profile band" do
    entity = %{
      reported_min_kelvin: 3000,
      reported_max_kelvin: 6500,
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      extended_warm_profile: warm_profile(1800, 3000)
    }

    assert Kelvin.derive_range(entity) == {1800, 6500}
    assert Kelvin.extended_range(entity) == {1800, 3000}
  end

  test "extended xy helpers round-trip across a custom low-end range" do
    entity = %{actual_min_kelvin: 3000, extended_warm_profile: warm_profile(1800, 3000)}

    {x, y} = Kelvin.extended_xy(entity, 1850)
    assert is_float(x)
    assert is_float(y)
    assert Kelvin.inverse_extended_xy(entity, x, y) == 1850
  end

  test "extended xy matches the reference whites for the 2000K..2700K band" do
    entity = %{actual_min_kelvin: 2700, extended_warm_profile: warm_profile(2000, 2700)}

    assert Kelvin.extended_xy(entity, 2000) == {0.50625, 0.42875}
    assert Kelvin.extended_xy(entity, 2200) == {0.49275, 0.437168}
    assert Kelvin.extended_xy(entity, 2700) == {0.459, 0.41}
  end

  test "a device with decimal limits still fits and decodes a whole-Kelvin curve" do
    entity = %{
      reported_min_kelvin: 3000.0,
      actual_max_kelvin: 6400.1,
      extended_warm_profile: warm_profile(2000, 2700)
    }

    {x, y} = Kelvin.extended_xy(entity, 2800)
    assert Kelvin.extended_xy_kelvin(entity, x, y) == 2800
    assert {3000, 6400} = Kelvin.native_range(entity)
  end

  test "map_extended_reported_floor respects custom extended minimum" do
    entity = %{
      actual_min_kelvin: 3000,
      reported_min_kelvin: 2400,
      extended_warm_profile: warm_profile(1800, 3000)
    }

    assert Kelvin.map_extended_reported_floor(entity, 2400) == 1800
  end

  test "mapping_supported includes HA and Z2M sources" do
    assert Kelvin.mapping_supported?(%{source: :ha})
    assert Kelvin.mapping_supported?(%{source: :z2m})
    refute Kelvin.mapping_supported?(%{source: :hue})
  end

  test "extended range uses the same mired-space remap as the HA template for normal whites" do
    entity = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329,
      extended_warm_profile: warm_profile(2000, 2700)
    }

    assert Kelvin.map_for_control(entity, 2700) == 2000
    assert Kelvin.map_for_control(entity, 2880) == 2158
    assert Kelvin.map_for_control(entity, 3000) == 2265
    assert Kelvin.map_for_control(entity, 3900) == 3125

    assert Kelvin.map_from_event(entity, 2158) == 2880
    assert Kelvin.map_from_event(entity, 2265) == 3000
    assert Kelvin.map_from_event(entity, 3125) == 3900
  end

  test "temperature equivalence treats adjacent mirek steps as equal while keeping exact-step checks strict" do
    assert Kelvin.same_temperature_step?(3700, 3704)
    refute Kelvin.same_temperature_step?(3715, 3704)

    assert Kelvin.equivalent_temperature?(3715, 3704, mired_tolerance: 1)
    assert Kelvin.equivalent_temperature?(3715, 3699, mired_tolerance: 1)
    refute Kelvin.equivalent_temperature?(3800, 3704, mired_tolerance: 1)
  end

  test "range mapping round-trips representative control values within a small kelvin tolerance" do
    entity = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    Enum.each([2700, 3000, 3900, 5000, 6500], fn kelvin ->
      mapped = Kelvin.map_for_control(entity, kelvin)
      round_tripped = Kelvin.map_from_event(entity, mapped)

      assert_in_delta round_tripped, kelvin, 10
    end)
  end

  test "extended_xy clamps values outside the supported low-end range to the endpoints" do
    entity = %{actual_min_kelvin: 3000, extended_warm_profile: warm_profile(1800, 3000)}

    assert Kelvin.extended_xy(entity, 1500) == Kelvin.extended_xy(entity, 1800)
    assert Kelvin.extended_xy(entity, 3300) == Kelvin.extended_xy(entity, 3000)
  end

  test "map_extended_reported_floor returns nil when the reported floor is outside the extended band" do
    too_low = %{
      actual_min_kelvin: 3000,
      reported_min_kelvin: 1700,
      extended_warm_profile: warm_profile(1800, 3000)
    }

    too_high = %{
      actual_min_kelvin: 3000,
      reported_min_kelvin: 3000,
      extended_warm_profile: warm_profile(1800, 3000)
    }

    assert Kelvin.map_extended_reported_floor(too_low, 1700) == nil
    assert Kelvin.map_extended_reported_floor(too_high, 3000) == nil
  end

  test "the profile crossover is independent of the normal-white calibration" do
    entity = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      extended_warm_profile: warm_profile(2000, 2900)
    }

    assert Kelvin.extended_range(entity) == {2000, 2900}
    assert Kelvin.extended_low_kelvin?(entity, 2850)
    refute Kelvin.extended_low_kelvin?(entity, 2900)

    assert Kelvin.map_for_control(entity, 2900) ==
             Kelvin.map_for_control(Map.delete(entity, :extended_warm_profile), 2900)
  end

  test "temperature_command uses xy inside the band and the calibrated native white elsewhere" do
    entity = %{
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      extended_warm_profile: warm_profile(2000, 2700)
    }

    assert Kelvin.temperature_command(entity, 2000) == {:xy, 0.50625, 0.42875}
    {x, y} = Kelvin.extended_xy(entity, 2699)
    assert Kelvin.temperature_command(entity, 2699) == {:xy, x, y}
    assert Kelvin.temperature_command(entity, 2700) == {:kelvin, 2000}
    assert Kelvin.temperature_command(entity, 4600) == {:kelvin, 3915}

    native = Map.delete(entity, :extended_warm_profile)
    assert Kelvin.temperature_command(native, 2200) == {:kelvin, 2000}
  end

  test "partial projections and string keys still respect explicit capability and source limits" do
    profile = warm_profile()

    for entity <- [
          %{supports_color: false, extended_warm_profile: profile},
          %{"source" => "hue", "extended_warm_profile" => profile},
          %{"source" => "z2m", "supports_temp" => false, "extended_warm_profile" => profile},
          %{
            "source" => "ha",
            "extended_warm_profile_id" => nil,
            "extended_warm_profile" => profile
          }
        ] do
      assert Kelvin.extended_warm_profile(entity) == nil
    end
  end

  test "a referenced profile must be loaded and current" do
    profile = %{warm_profile() | id: 7}

    assert Kelvin.extended_warm_profile(%Light{}) == nil

    assert_raise ArgumentError, ~r/profile 7 is not loaded/, fn ->
      Kelvin.derive_range(%Light{id: 1, extended_warm_profile_id: 7})
    end

    assert_raise ArgumentError, ~r/profile 8 is not loaded/, fn ->
      Kelvin.derive_range(%Light{
        id: 1,
        extended_warm_profile_id: 8,
        extended_warm_profile: profile
      })
    end

    assert Kelvin.extended_warm_profile(%Light{
             source: :z2m,
             supports_temp: true,
             supports_color: true,
             extended_warm_profile_id: 7,
             extended_warm_profile: profile
           }) ==
             Map.take(profile, [:id | Hueworks.Schemas.ExtendedWarmProfile.fields()])

    # An unassigned light ignores a stale association left from before the change.
    assert Kelvin.extended_warm_profile(%Light{
             extended_warm_profile_id: nil,
             extended_warm_profile: profile
           }) ==
             nil
  end
end
