defmodule Hueworks.Kelvin.ExtendedWarmTest do
  use ExUnit.Case, async: true

  alias Hueworks.Kelvin.ExtendedWarm

  defp profile(min_kelvin, crossover_kelvin) do
    %{ExtendedWarm.defaults() | min_kelvin: min_kelvin, crossover_kelvin: crossover_kelvin}
  end

  test "default profile matches reference whites within one xy rounding step" do
    samples = [
      {2000, 0.506250, 0.428750},
      {2031, 0.504158, 0.430777},
      {2350, 0.482625, 0.436250},
      {2500, 0.472500, 0.429133},
      {2600, 0.465750, 0.420944},
      {2699, 0.459068, 0.410123},
      {2700, 0.459000, 0.410000}
    ]

    for {kelvin, x, y} <- samples do
      {actual_x, actual_y} = ExtendedWarm.xy(ExtendedWarm.defaults(), kelvin)
      assert_in_delta actual_x, x, 1.0e-6 + 1.0e-12
      assert_in_delta actual_y, y, 1.0e-6 + 1.0e-12
      assert ExtendedWarm.kelvin(ExtendedWarm.defaults(), x, y) == kelvin
    end
  end

  test "changing only bend never changes x, including at rounding boundaries" do
    profile = ExtendedWarm.defaults()
    tuned = %{profile | bend: 0.01}

    for kelvin <- 2000..2700 do
      {x, _} = ExtendedWarm.xy(profile, kelvin)
      assert {^x, _} = ExtendedWarm.xy(tuned, kelvin)
    end
  end

  test "moving the crossover color leaves the warm end untouched" do
    original = ExtendedWarm.defaults()
    tuned = %{original | crossover_x: 0.462, crossover_y: 0.418}

    assert ExtendedWarm.xy(tuned, 2000) == ExtendedWarm.xy(original, 2000)
    assert ExtendedWarm.xy(tuned, 2700) == {0.462, 0.418}

    {_x, original_y} = ExtendedWarm.xy(original, 2600)
    {_x, tuned_y} = ExtendedWarm.xy(tuned, 2600)
    assert tuned_y > original_y
  end

  test "bend moves the middle of the band and leaves both ends alone" do
    flat = %{ExtendedWarm.defaults() | bend: 0.0}
    bent = %{flat | bend: -0.01}

    assert ExtendedWarm.xy(bent, 2000) == ExtendedWarm.xy(flat, 2000)
    assert ExtendedWarm.xy(bent, 2700) == ExtendedWarm.xy(flat, 2700)

    {flat_x, flat_y} = ExtendedWarm.xy(flat, 2350)
    assert ExtendedWarm.xy(bent, 2350) == {flat_x, Float.round(flat_y - 0.01, 6)}
  end

  test "kelvins outside the band clamp to the endpoint colors" do
    profile = profile(1800, 3000)

    assert ExtendedWarm.xy(profile, 1500) == ExtendedWarm.xy(profile, 1800)
    assert ExtendedWarm.xy(profile, 3300) == ExtendedWarm.xy(profile, 3000)
  end

  test "inverse resolves every Kelvin of a tuned band back to itself" do
    profile = %{profile(1900, 2900) | crossover_x: 0.455, crossover_y: 0.415, bend: 0.004}

    Enum.each(1900..2900, fn kelvin ->
      {x, y} = ExtendedWarm.xy(profile, kelvin)
      assert ExtendedWarm.kelvin(profile, x, y) == kelvin
    end)
  end

  test "inverse resolves transport-rounded readbacks within one mired" do
    profile = ExtendedWarm.defaults()

    Enum.each(2000..2700//7, fn kelvin ->
      {x, y} = ExtendedWarm.xy(profile, kelvin)
      resolved = ExtendedWarm.kelvin(profile, Float.round(x, 4), Float.round(y, 4))

      assert Hueworks.Kelvin.equivalent_temperature?(resolved, kelvin, mired_tolerance: 1)
    end)
  end
end
