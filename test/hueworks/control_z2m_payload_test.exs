defmodule Hueworks.Control.Z2MPayloadTest do
  use ExUnit.Case, async: true

  alias Hueworks.Control.Z2MPayload

  import Hueworks.ExtendedWarmFixtures

  test "set_state builds off payload" do
    assert Z2MPayload.action_payload({:set_state, %{power: :off, brightness: 30}}, %{}) == %{
             "state" => "OFF"
           }
  end

  test "set_state maps brightness and kelvin to z2m fields" do
    payload =
      Z2MPayload.action_payload(
        {:set_state, %{power: :on, brightness: 50, kelvin: 4000}},
        %{}
      )

    assert payload["state"] == "ON"
    assert payload["brightness"] == 127
    assert payload["color_temp"] == 250
  end

  test "payload includes transition seconds when configured" do
    payload =
      Z2MPayload.action_payload(
        {:set_state, %{power: :on, brightness: 50, kelvin: 4000}},
        %{},
        %{transition_ms: 750}
      )

    assert payload["transition"] == 0.75
  end

  test "effective transition duration matches the Z2M seconds payload" do
    assert Z2MPayload.effective_transition_ms(%{transition_ms: 750}) == 750
    assert Z2MPayload.effective_transition_ms(%{transition_ms: 1_250}) == 1_250
    assert Z2MPayload.effective_transition_ms(%{}) == 0
  end

  test "set_state returns ignore for empty desired" do
    assert Z2MPayload.action_payload({:set_state, %{}}, %{}) == :ignore
  end

  test "brightness-only and kelvin-only set_state payloads include power on" do
    assert Z2MPayload.action_payload({:set_state, %{brightness: 100}}, %{}) == %{
             "state" => "ON",
             "brightness" => 254
           }

    assert Z2MPayload.action_payload({:set_state, %{kelvin: 2000}}, %{}) == %{
             "state" => "ON",
             "color_temp" => 500
           }
  end

  test "extended kelvin range uses color mode payload below 2700K" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(2000, 2200),
      actual_min_kelvin: 2200,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    payload = Z2MPayload.action_payload({:set_state, %{kelvin: 2000}}, entity)

    assert payload["state"] == "ON"
    assert is_map(payload["color"])
    assert is_number(payload["color"]["x"])
    assert is_number(payload["color"]["y"])
    refute Map.has_key?(payload, "color_temp")
  end

  test "set_state uses color mode payload below 2700K when extended kelvin is enabled" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(2000, 2200),
      actual_min_kelvin: 2200,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    payload = Z2MPayload.action_payload({:set_state, %{power: :on, kelvin: 2000}}, entity)

    assert payload["state"] == "ON"
    assert is_map(payload["color"])
    refute Map.has_key?(payload, "color_temp")
  end

  test "z2m color_temp payload applies actual->reported mapping above extended range floor" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    payload = Z2MPayload.action_payload({:set_state, %{kelvin: 3000}}, entity)

    assert payload["state"] == "ON"
    assert payload["color_temp"] == 442
  end

  test "set_state applies actual->reported mapping above extended range floor" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    payload = Z2MPayload.action_payload({:set_state, %{power: :on, kelvin: 3000}}, entity)

    assert payload["state"] == "ON"
    assert payload["color_temp"] == 442
  end

  test "set_state uses xy color payload when desired state includes color" do
    payload =
      Z2MPayload.action_payload(
        {:set_state, %{power: :on, brightness: 60, x: 0.4112, y: 0.321}},
        %{}
      )

    assert payload["state"] == "ON"
    assert payload["brightness"] == 152
    assert payload["color"] == %{"x" => 0.4112, "y" => 0.321}
    refute Map.has_key?(payload, "color_temp")
  end

  test "extended kelvin range uses configured low-end floor instead of hardcoded 2700K" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(1800, 3000),
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    low_payload = Z2MPayload.action_payload({:set_state, %{kelvin: 2500}}, entity)
    high_payload = Z2MPayload.action_payload({:set_state, %{kelvin: 3200}}, entity)

    assert is_map(low_payload["color"])
    refute Map.has_key?(low_payload, "color_temp")

    assert is_number(high_payload["color_temp"])
    refute Map.has_key?(high_payload, "color")
  end

  test "a profile crossover above the native calibration sends xy up to the crossover" do
    entity = %{
      source: :z2m,
      extended_warm_profile: warm_profile(2000, 2900),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert %{"color" => %{"x" => _, "y" => _}} =
             Z2MPayload.action_payload({:set_state, %{kelvin: 2800}}, entity)

    assert %{"color_temp" => mired} =
             Z2MPayload.action_payload({:set_state, %{kelvin: 2900}}, entity)

    assert mired > 442
  end
end
