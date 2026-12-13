defmodule Hueworks.Schemas.ExtendedWarmProfile do
  @moduledoc """
  A named, reusable extended-warm curve shared by lights and groups.

  See `Hueworks.Kelvin.ExtendedWarm` for how the parameters shape the curve.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Hueworks.Kelvin.ExtendedWarm

  @curve_fields [:warm_x, :warm_y, :crossover_x, :crossover_y, :bend]
  @encoding_fields [:min_kelvin, :crossover_kelvin | @curve_fields]
  @fields [:name | @encoding_fields]

  # Wide enough for any plausible tuning while keeping the band invertible.
  @min_band_kelvin 100
  @min_x_span 0.01
  @max_bend 0.05

  schema "extended_warm_profiles" do
    field(:name, :string)
    field(:min_kelvin, :integer)
    field(:crossover_kelvin, :integer)
    field(:warm_x, :float)
    field(:warm_y, :float)
    field(:crossover_x, :float)
    field(:crossover_y, :float)
    field(:bend, :float)

    has_many(:lights, Hueworks.Schemas.Light)
    has_many(:groups, Hueworks.Schemas.Group)

    timestamps()
  end

  def fields, do: @fields

  @doc "The parameters that decide what is sent and how reports are read."
  def encoding(nil), do: nil
  def encoding(profile), do: Map.take(profile, @encoding_fields)

  def changeset(profile, attrs) do
    profile
    |> cast(attrs, @fields)
    |> update_change(:name, fn name -> name && String.trim(name) end)
    |> validate_required(@fields)
    |> validate_length(:name, max: 60)
    |> validate_number(:min_kelvin, greater_than_or_equal_to: 1000)
    |> validate_number(:crossover_kelvin, less_than_or_equal_to: 6500)
    |> validate_band()
    |> validate_chromaticity(:warm_x, :warm_y)
    |> validate_chromaticity(:crossover_x, :crossover_y)
    |> validate_x_span()
    |> validate_number(:bend,
      greater_than_or_equal_to: -@max_bend,
      less_than_or_equal_to: @max_bend
    )
    |> validate_curve()
    |> unique_constraint(:name)
  end

  defp validate_band(changeset) do
    min_kelvin = get_field(changeset, :min_kelvin)
    crossover_kelvin = get_field(changeset, :crossover_kelvin)

    if is_integer(min_kelvin) and is_integer(crossover_kelvin) and
         crossover_kelvin - min_kelvin < @min_band_kelvin do
      add_error(
        changeset,
        :crossover_kelvin,
        "must be at least #{@min_band_kelvin}K above the warmest Kelvin"
      )
    else
      changeset
    end
  end

  defp validate_chromaticity(changeset, x_field, y_field) do
    changeset =
      Enum.reduce([x_field, y_field], changeset, fn field, acc ->
        validate_number(acc, field, greater_than: 0.0, less_than: 1.0)
      end)

    x = get_field(changeset, x_field)
    y = get_field(changeset, y_field)

    if coordinate?(x) and coordinate?(y) and x + y >= 1.0 do
      add_error(changeset, y_field, "must keep x + y below 1")
    else
      changeset
    end
  end

  defp coordinate?(value), do: is_number(value) and value > 0 and value < 1

  # Warm whites sit at higher x. Requiring a clear x drop toward the crossover
  # also keeps the curve one-to-one, so a reported color resolves to one Kelvin.
  defp validate_x_span(changeset) do
    warm_x = get_field(changeset, :warm_x)
    crossover_x = get_field(changeset, :crossover_x)

    if coordinate?(warm_x) and coordinate?(crossover_x) and warm_x - crossover_x < @min_x_span do
      add_error(changeset, :crossover_x, "must be at least #{@min_x_span} below the warm-end x")
    else
      changeset
    end
  end

  # The endpoints are checked above; the bend can still carry the middle of the
  # band outside 0 < y and x + y < 1. Rejecting it keeps every emitted color valid
  # without clamping what is sent. Six-decimal rounding can turn a small positive
  # y into zero or add up to 1e-6 to x + y.
  defp validate_curve(changeset) do
    curve = Map.new(@curve_fields, &{&1, get_field(changeset, &1)})

    if Enum.all?(Map.values(curve), &is_number/1) and
         not Enum.any?(@curve_fields, &Keyword.has_key?(changeset.errors, &1)) do
      %{min_y: min_y, max_sum: max_sum} = ExtendedWarm.bounds(curve)

      changeset
      |> add_error_when(
        Float.round(curve.crossover_x, 6) <= 0,
        :crossover_x,
        "must be positive after rounding to six decimals"
      )
      |> add_error_when(
        Float.round(min_y, 6) <= 0,
        :bend,
        "takes y to 0 or below inside the band"
      )
      |> add_error_when(
        max_sum + 1.0e-6 >= 1,
        :bend,
        "takes x + y to 1 or above inside the band"
      )
    else
      changeset
    end
  end

  defp add_error_when(changeset, true, field, message), do: add_error(changeset, field, message)
  defp add_error_when(changeset, false, _field, _message), do: changeset
end
