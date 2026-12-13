defmodule Hueworks.Control.GroupTemperature do
  @moduledoc """
  A group command reaches every member as the group's own encoding, so a group may
  stand in for its members only where its temperature command equals each member's.

  The planner applies this when it chooses groups. The executor applies it again
  before dispatch, because an extended-warm profile or calibration can change while
  a group action is queued; a failing action is re-planned like a stale one.
  """

  alias Hueworks.Control.LightStateSemantics
  alias Hueworks.Kelvin

  @doc "Whether `group` commands `desired` as each of `members` would. Missing members never match."
  def matches_members?(group, members, desired) do
    case LightStateSemantics.kelvin_value(desired) do
      nil ->
        true

      kelvin ->
        {min, max} = Kelvin.derive_range(group)
        kelvin >= min and kelvin <= max and matching_commands?(group, members, kelvin)
    end
  end

  defp matching_commands?(group, members, kelvin) do
    command = Kelvin.wire_command(group, kelvin)
    Enum.all?(members, &(not is_nil(&1) and Kelvin.wire_command(&1, kelvin) == command))
  end
end
