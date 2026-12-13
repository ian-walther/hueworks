defmodule Hueworks.Control.HomeAssistantPayloadTest do
  use ExUnit.Case, async: true

  alias Hueworks.Control.HomeAssistantPayload

  import Hueworks.ExtendedWarmFixtures

  test "set_state includes transition seconds when configured" do
    entity = %{source_id: "light.kitchen"}

    assert {"turn_on", payload} =
             HomeAssistantPayload.action_payload(
               {:set_state, %{power: :on, brightness: 40, kelvin: 3000}},
               entity,
               %{transition_ms: 1250}
             )

    assert payload["entity_id"] == "light.kitchen"
    assert payload["transition"] == 1.25
  end

  test "off payload includes transition seconds when configured" do
    entity = %{source_id: "light.kitchen"}

    assert {"turn_off", payload} =
             HomeAssistantPayload.action_payload(
               {:set_state, %{power: :off}},
               entity,
               %{transition_ms: 500}
             )

    assert payload == %{"entity_id" => "light.kitchen", "transition" => 0.5}
  end

  test "effective transition duration matches the Home Assistant seconds payload" do
    assert HomeAssistantPayload.effective_transition_ms(%{transition_ms: 750}) == 750
    assert HomeAssistantPayload.effective_transition_ms(%{transition_ms: 1_250}) == 1_250
    assert HomeAssistantPayload.effective_transition_ms(%{}) == 0
  end

  test "set_state uses xy_color when desired state includes color" do
    entity = %{source_id: "light.kitchen"}

    assert {"turn_on", payload} =
             HomeAssistantPayload.action_payload(
               {:set_state, %{power: :on, brightness: 60, x: 0.4112, y: 0.321}},
               entity,
               %{}
             )

    assert payload["entity_id"] == "light.kitchen"
    assert payload["brightness"] == 153
    assert payload["xy_color"] == [0.4112, 0.321]
    refute Map.has_key?(payload, "color_temp_kelvin")
  end

  test "extended kelvin range uses configured low-end floor instead of hardcoded 2700K" do
    entity = %{
      source_id: "light.kitchen",
      extended_warm_profile: warm_profile(1800, 3000),
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    assert {"turn_on", low_payload} =
             HomeAssistantPayload.action_payload({:set_state, %{kelvin: 2500}}, entity, %{})

    assert {"turn_on", high_payload} =
             HomeAssistantPayload.action_payload({:set_state, %{kelvin: 3200}}, entity, %{})

    assert is_list(low_payload["xy_color"])
    refute Map.has_key?(low_payload, "color_temp_kelvin")

    assert is_number(high_payload["color_temp_kelvin"])
    refute Map.has_key?(high_payload, "xy_color")
  end

  test "tuning the crossover color keeps the warm endpoint" do
    original = %{source_id: "light.strip", extended_warm_profile: warm_profile(2000, 2700)}

    tuned = %{
      original
      | extended_warm_profile: %{
          original.extended_warm_profile
          | crossover_x: 0.462,
            crossover_y: 0.418
        }
    }

    xy = fn entity, kelvin ->
      {"turn_on", payload} =
        HomeAssistantPayload.action_payload({:set_state, %{kelvin: kelvin}}, entity, %{})

      payload["xy_color"]
    end

    assert xy.(original, 2000) == [0.50625, 0.42875]
    assert xy.(original, 2200) == [0.49275, 0.437168]
    assert xy.(tuned, 2000) == xy.(original, 2000)
    refute xy.(tuned, 2600) == xy.(original, 2600)
  end
end
