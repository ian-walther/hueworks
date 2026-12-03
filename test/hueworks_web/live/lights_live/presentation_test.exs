defmodule HueworksWeb.LightsLive.PresentationTest do
  use ExUnit.Case, async: true

  alias HueworksWeb.LightsLive.Presentation

  test "manual_adjustment_locked? reflects whether the active scenes own the entity's levels" do
    lock = %{lights: MapSet.new([1]), groups: MapSet.new([7])}

    assert Presentation.manual_adjustment_locked?(lock, :light, 1)
    refute Presentation.manual_adjustment_locked?(lock, :light, 2)
    assert Presentation.manual_adjustment_locked?(lock, :group, 7)
    refute Presentation.manual_adjustment_locked?(lock, :group, 1)
    refute Presentation.manual_adjustment_locked?(nil, :light, 1)
  end

  test "area_name names the card's Area or says it has none" do
    areas = [%{id: 1, name: "Kitchen", display_name: nil}]

    assert Presentation.area_name(areas, 1) == "Kitchen"
    assert Presentation.area_name(areas, 2) == "No Area Assigned"
    assert Presentation.area_name(areas, nil) == "No Area Assigned"
  end

  test "color preview falls back sanely when xy state is missing" do
    preview = Presentation.color_preview(%{}, 1)

    assert preview == %{hue: 0, saturation: 100, brightness: 100}

    assert Presentation.color_preview_label(%{}, 1) ==
             "Color: 0°, 100% saturation, 100% brightness"

    assert Presentation.color_preview_style(%{}, 1) =~ "--hw-color-preview:"
    assert Presentation.color_saturation_scale_style(%{}, 1) =~ "--hw-saturation-start:"
    assert Presentation.color_saturation_scale_style(%{}, 1) =~ "--hw-saturation-end:"
  end

  test "state_value returns the keyed value or fallback" do
    state_map = %{1 => %{power: :on, brightness: 42}}

    assert Presentation.state_value(state_map, 1, :brightness, 100) == 42
    assert Presentation.state_value(state_map, 2, :brightness, 100) == 100
  end
end
