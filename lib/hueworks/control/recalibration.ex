defmodule Hueworks.Control.Recalibration do
  @moduledoc """
  Effects of a committed change to how lights and groups encode or interpret
  temperature: an extended-warm profile edit or assignment, or an actual-range
  calibration edit.

  Invalidate observation indexes before re-sending, so an immediate echo
  uses the new curve. Lights whose current desired temperature now encodes to a
  different command are re-sent that desired state through the planner; their
  logical intent is unchanged.

  These run after the change is committed and do not undo it. If the executor is
  unavailable it logs the failure; the next command uses the new calibration.
  """

  import Ecto.Query, only: [from: 2]
  alias Hueworks.Control.{Apply, DesiredState, Indexes, LightStateSemantics, State}
  alias Hueworks.Repo
  alias Hueworks.DomainEvents
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Kelvin
  alias Hueworks.Scenes.Membership
  alias Hueworks.Schemas.{Group, Light}

  @doc "Takes `{before, after}` pairs of the same light or group, profiles loaded."
  def apply_changes(changes) when is_list(changes) do
    {changed, unchanged} =
      Enum.split_with(changes, fn {before, after_} ->
        Kelvin.calibration(before) != Kelvin.calibration(after_)
      end)

    membership_changes =
      Enum.filter(unchanged, fn {before, after_} -> membership(before) != membership(after_) end)

    for id <- bridge_ids(changed ++ membership_changes), do: Indexes.invalidate(id)

    Enum.each(changed, &refresh_range/1)
    Enum.each(bridge_ids(changed), &DomainEvents.bridge_calibration_changed/1)

    lights = for {_, %Light{id: id}} <- changed, do: id
    in_use = Membership.in_use_light_ids(lights)

    changed
    |> Enum.flat_map(&resend_entry(&1, in_use))
    |> Enum.group_by(fn {area_id, _light_id, _desired} -> area_id end)
    |> Enum.each(fn {area_id, entries} -> resend(area_id, entries) end)

    :ok
  end

  # A tint refresh is not a request to turn a lamp on. A member may have
  # switched off or left service since the save, including during a retry.
  def remaining_targets(%{operation: %{origin: :recalibration}} = action, ids) do
    drivable =
      from(l in Light,
        as: :light,
        where: l.id in ^ids and l.area_id == ^action.area_id,
        select: l.id
      )
      |> Membership.where_drivable()
      |> Repo.all()
      |> MapSet.new()

    Enum.filter(ids, fn id ->
      MapSet.member?(drivable, id) and
        action.desired_revisions[{:light, id}] == DesiredState.revision(:light, id) and
        (State.get(:light, id) || %{})[:power] != :off
    end)
  end

  def remaining_targets(_, ids), do: ids

  defp bridge_ids(changes) do
    changes |> Enum.map(fn {_, e} -> e.bridge_id end) |> Enum.uniq()
  end

  defp membership(entity),
    do: Map.take(entity, [:enabled, :canonical_light_id, :canonical_group_id])

  defp refresh_range({before, after_}) do
    if after_.ha_export_mode == :light and
         Kelvin.derive_range(before) != Kelvin.derive_range(after_) do
      case after_ do
        %Light{} -> Export.refresh_light(after_.id)
        %Group{} -> Export.refresh_group(after_.id)
      end
    end
  end

  defp resend_entry({before, %Light{area_id: area_id} = after_}, in_use)
       when is_integer(area_id) do
    desired = DesiredState.get(:light, after_.id) || %{}

    observed = State.get(:light, after_.id) || %{}

    if Membership.applies?(after_, area_id, in_use) and desired[:power] == :on and
         observed[:power] != :off and command(before, desired) != command(after_, desired) do
      [{area_id, after_.id, desired}]
    else
      []
    end
  end

  defp resend_entry(_change, _in_use), do: []

  defp command(light, desired) do
    case desired
         |> LightStateSemantics.effective_desired_for_light(light)
         |> LightStateSemantics.kelvin_value() do
      nil -> nil
      kelvin -> Kelvin.wire_command(light, kelvin)
    end
  end

  # The re-send covers only the changed lights, so it replaces only their queued
  # commands and leaves the rest of the Area's queued work alone.
  defp resend(area_id, entries) do
    light_ids = Enum.map(entries, fn {_area_id, light_id, _desired} -> light_id end)
    diff = Map.new(entries, fn {_area_id, light_id, desired} -> {{:light, light_id}, desired} end)

    Apply.plan_and_enqueue(area_id, diff,
      force_dispatch_light_ids: light_ids,
      group_candidate_light_ids: light_ids,
      origin: :recalibration,
      trace: %{
        trace_id: "recalibration-#{area_id}-#{System.unique_integer([:positive])}",
        source: "recalibration",
        area_id: area_id,
        started_at_ms: System.monotonic_time(:millisecond)
      }
    )
  end
end
