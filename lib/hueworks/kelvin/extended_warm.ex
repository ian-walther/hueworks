defmodule Hueworks.Kelvin.ExtendedWarm do
  @moduledoc """
  The extended-warm curve: the CIE xy color HueWorks sends to simulate whites
  warmer than a light's native white channels can reach.

  A profile anchors two colors in Kelvin: the warm end at `min_kelvin` and the
  crossover end at `crossover_kelvin`, where native white takes over. Between
  them x and y move linearly in Kelvin, and `bend` lifts y by that amount at the
  middle of the band, tapering to zero at both ends. Positive bend leans toward
  green, negative toward magenta.

  The math is source-independent; transports decide whether to use it.
  """

  alias Hueworks.Util

  @defaults %{
    min_kelvin: 2000,
    crossover_kelvin: 2700,
    warm_x: 0.50625,
    warm_y: 0.42875,
    crossover_x: 0.459,
    crossover_y: 0.41,
    bend: 0.016875
  }

  @doc "Starting parameters for an editable profile, not a measured calibration."
  def defaults, do: @defaults

  @doc "The xy sent for `kelvin`, clamped to the profile band."
  def xy(profile, kelvin) when is_number(kelvin) do
    {x, y} = point(profile, position(profile, kelvin))
    {Float.round(x, 6), Float.round(y, 6)}
  end

  @doc "The whole Kelvin in the profile band whose curve color is nearest `{x, y}`."
  def kelvin(profile, x, y) when is_number(x) and is_number(y) do
    Enum.min_by(profile.min_kelvin..profile.crossover_kelvin, fn kelvin ->
      {px, py} = xy(profile, kelvin)
      :math.pow(px - x, 2) + :math.pow(py - y, 2)
    end)
  end

  @doc """
  The lowest y and highest x + y anywhere on the curve. x is linear between the
  endpoints; y and x + y are quadratics whose interior extremes sit at their vertices.
  """
  def bounds(curve) do
    points = Enum.map([0.0, 1.0 | vertices(curve)], &point(curve, &1))

    %{
      min_y: points |> Enum.map(fn {_x, y} -> y end) |> Enum.min(),
      max_sum: points |> Enum.map(fn {x, y} -> x + y end) |> Enum.max()
    }
  end

  defp vertices(%{bend: bend} = curve) when bend != 0 do
    dx = curve.crossover_x - curve.warm_x
    dy = curve.crossover_y - curve.warm_y

    # Only an interior vertex can affect the bounds. Check before dividing:
    # a nearly flat curve can put the vertex beyond floating-point range.
    for slope <- [dy, dx + dy], abs(slope) < 4 * abs(bend), do: 0.5 + slope / (8 * bend)
  end

  defp vertices(_curve), do: []

  defp point(curve, u) do
    {curve.warm_x + (curve.crossover_x - curve.warm_x) * u,
     curve.warm_y + (curve.crossover_y - curve.warm_y) * u + 4 * curve.bend * u * (1 - u)}
  end

  defp position(%{min_kelvin: min_kelvin, crossover_kelvin: crossover_kelvin}, kelvin) do
    ((kelvin - min_kelvin) / (crossover_kelvin - min_kelvin))
    |> Util.clamp(0.0, 1.0)
  end
end
