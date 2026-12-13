defmodule Hueworks.Kelvin.WhiteEcho do
  @moduledoc """
  A rounded color report can represent several whites. Keep the nearest Kelvin
  for display, plus only those alternatives that reproduce the actual report.
  This is observation evidence, never a change to desired Kelvin or tolerance.
  """

  alias Hueworks.Color
  alias Hueworks.Kelvin.ExtendedWarm

  def observation(profile, nearest, report) do
    case matches(profile, report) do
      [] -> %{kelvin: nearest}
      [^nearest] -> %{kelvin: nearest}
      values -> %{kelvin: nearest, kelvin_matches: values}
    end
  end

  defp matches(profile, {:hs, h, s}) when h == round(h) and s == round(s) do
    for k <- profile.min_kelvin..(profile.crossover_kelvin - 1),
        {x, y} = ExtendedWarm.xy(profile, k),
        Color.xy_to_hs(x, y) == {h, s},
        do: k
  end

  defp matches(profile, {:xy, x, y}) when is_float(x) and is_float(y) do
    case Enum.find([3, 4], &(Float.round(x, &1) == x and Float.round(y, &1) == y)) do
      nil -> []
      digits -> matching_xy(profile, x, y, digits)
    end
  end

  defp matches(_profile, _report), do: []

  # x is linear. Only a narrow slice of the curve can fit in this rounding
  # bin, even when the y curve doubles back. Include endpoint rounding error.
  defp matching_xy(profile, x, y, digits) do
    slope =
      (profile.crossover_kelvin - profile.min_kelvin) / (profile.warm_x - profile.crossover_x)

    center = profile.min_kelvin + (profile.warm_x - x) * slope
    radius = slope * (0.5 * :math.pow(10, -digits) + 0.000001)
    low = max(profile.min_kelvin, floor(center - radius))
    high = min(profile.crossover_kelvin - 1, ceil(center + radius))

    for k <- low..high//1,
        {px, py} = ExtendedWarm.xy(profile, k),
        Float.round(px, digits) == x and Float.round(py, digits) == y,
        do: k
  end
end
