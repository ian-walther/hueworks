defmodule HueworksWeb.LightsLive.Presentation do
  @moduledoc false

  alias Hueworks.Color

  def state_value(state_map, id, key, fallback) do
    state_map
    |> Map.get(id, %{})
    |> Map.get(key, fallback)
  end

  def adjustable?(entity) do
    entity.supports_brightness or entity.supports_temp or entity.supports_color
  end

  # A light's level controls are locked when its own Area's active scene covers it; a group's
  # when every member that has an Area is covered (`ManualControl.scene_owned_ids/2`, which
  # the pages hold as `manual_lock`).
  def manual_adjustment_locked?(%{lights: %MapSet{} = lights}, :light, id),
    do: MapSet.member?(lights, id)

  def manual_adjustment_locked?(%{groups: %MapSet{} = groups}, :group, id),
    do: MapSet.member?(groups, id)

  def manual_adjustment_locked?(_manual_lock, _kind, _id), do: false

  def area_name(areas, area_id) when is_integer(area_id) do
    case Enum.find(areas, &(&1.id == area_id)) do
      nil -> "No Area Assigned"
      area -> Hueworks.Util.display_name(area)
    end
  end

  def area_name(_areas, _area_id), do: "No Area Assigned"

  def color_preview(state_map, id) do
    state = Map.get(state_map, id, %{})

    {hue, saturation} =
      case Color.xy_to_hs(Map.get(state, :x), Map.get(state, :y)) do
        {hue, saturation} -> {hue, saturation}
        nil -> {0, 100}
      end

    brightness =
      case state_value(state_map, id, :brightness, 100) do
        value when is_integer(value) -> value
        value when is_float(value) -> round(value)
        _ -> 100
      end

    %{hue: hue, saturation: saturation, brightness: brightness}
  end

  def color_preview_style(state_map, id) do
    %{hue: hue, saturation: saturation, brightness: brightness} = color_preview(state_map, id)
    {r, g, b} = Color.hsb_to_rgb(hue, saturation, brightness) || {143, 177, 255}
    "--hw-color-preview: #{r} #{g} #{b};"
  end

  def color_preview_label(state_map, id) do
    %{hue: hue, saturation: saturation, brightness: brightness} = color_preview(state_map, id)
    "Color: #{hue}°, #{saturation}% saturation, #{brightness}% brightness"
  end

  def color_saturation_scale_style(state_map, id) do
    %{hue: hue, brightness: brightness} = color_preview(state_map, id)
    {r1, g1, b1} = Color.hsb_to_rgb(hue, 0, brightness) || {255, 255, 255}
    {r2, g2, b2} = Color.hsb_to_rgb(hue, 100, brightness) || {255, 255, 255}
    "--hw-saturation-start: #{r1} #{g1} #{b1}; --hw-saturation-end: #{r2} #{g2} #{b2};"
  end
end
