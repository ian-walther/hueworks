defmodule Hueworks.Schemas.KelvinCalibration do
  @moduledoc """
  Changeset rules shared by the light and group calibration fields.

  Every encoder and decoder converts these bounds to mired, so a non-positive value would
  raise on each command and report. The order check keeps the actual range from inverting,
  and the upper bound keeps an absurd value from overflowing the column.
  """

  import Ecto.Changeset

  alias Hueworks.Kelvin

  @calibrated_fields [:actual_min_kelvin, :actual_max_kelvin]
  @max_kelvin 20_000

  def validate(changeset) do
    changeset
    |> validate_source()
    |> validate_bounds()
    |> validate_order()
  end

  defp validate_source(changeset) do
    entity = apply_changes(changeset)

    Enum.reduce([:extended_warm_profile_id | @calibrated_fields], changeset, fn field, acc ->
      cond do
        is_nil(get_change(acc, field)) ->
          acc

        not Kelvin.mapping_supported?(entity) ->
          add_error(acc, field, "only supported for HA and Z2M entities")

        field == :extended_warm_profile_id and not Kelvin.profile_supported?(entity) ->
          add_error(acc, field, "requires both color and temperature support")

        true ->
          acc
      end
    end)
  end

  defp validate_bounds(changeset) do
    Enum.reduce(@calibrated_fields, changeset, fn field, acc ->
      validate_number(acc, field,
        greater_than: 0,
        less_than_or_equal_to: @max_kelvin
      )
    end)
  end

  # Runs when either actual bound is among the changes, comparing the effective values, so
  # changing one bound across a stored other is still refused. A changeset that leaves the
  # calibration alone saves even when a row stored an inverted range before this check
  # existed (a reimport or a rename must not fail on it).
  defp validate_order(changeset) do
    if Map.has_key?(changeset.changes, :actual_min_kelvin) or
         Map.has_key?(changeset.changes, :actual_max_kelvin) do
      {min, max} = changeset |> apply_changes() |> Kelvin.calibrated_range()

      if is_integer(min) and is_integer(max) and min >= max do
        add_error(changeset, :actual_min_kelvin, "must be below the actual max kelvin")
      else
        changeset
      end
    else
      changeset
    end
  end
end
