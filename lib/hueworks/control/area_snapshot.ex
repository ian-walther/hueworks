defmodule Hueworks.Control.AreaSnapshot do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.State, as: PhysicalState
  alias Hueworks.Import.GroupCompleteness
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Bridge, Group, GroupLight, Light}

  # Lights and groups on a disabled bridge are left out: disabled means off, so nothing is
  # planned or sent for them (`executor_dispatch_rejected ... :bridge_disabled` would repeat
  # on every circadian tick). A group lives on one bridge, so leaving out the disabled
  # bridge's groups keeps them from becoming dispatch candidates for the remaining members.
  # Scene activation still writes their desired state.
  def load(area_id) when is_integer(area_id) do
    area_lights =
      Repo.all(
        from(l in Light,
          join: b in Bridge,
          on: b.id == l.bridge_id,
          where: l.area_id == ^area_id and b.enabled == true,
          select: %{
            id: l.id,
            bridge_id: l.bridge_id,
            supports_brightness: l.supports_brightness,
            supports_color: l.supports_color,
            supports_temp: l.supports_temp,
            reported_min_kelvin: l.reported_min_kelvin,
            reported_max_kelvin: l.reported_max_kelvin,
            actual_min_kelvin: l.actual_min_kelvin,
            actual_max_kelvin: l.actual_max_kelvin,
            extended_min_kelvin: l.extended_min_kelvin,
            extended_kelvin_range: l.extended_kelvin_range
          }
        )
      )

    desired_snapshot =
      area_lights
      |> Enum.map(&{:light, &1.id})
      |> DesiredState.snapshot()

    %{
      area_id: area_id,
      area_lights: area_lights,
      desired_by_light:
        Map.new(area_lights, fn light ->
          {light.id, Map.get(desired_snapshot.states, {:light, light.id})}
        end),
      desired_revisions_by_light:
        Map.new(area_lights, fn light ->
          {light.id, Map.fetch!(desired_snapshot.revisions, {:light, light.id})}
        end),
      physical_by_light:
        Map.new(area_lights, fn light ->
          {light.id, PhysicalState.get(:light, light.id) || %{}}
        end),
      group_memberships: load_group_memberships(area_id)
    }
  end

  defp load_group_memberships(area_id) do
    groups =
      Repo.all(
        from(g in Group,
          join: b in Bridge,
          on: b.id == g.bridge_id,
          where: g.area_id == ^area_id and b.enabled == true,
          select: %{
            id: g.id,
            bridge_id: g.bridge_id,
            metadata: g.metadata,
            reported_min_kelvin: g.reported_min_kelvin,
            reported_max_kelvin: g.reported_max_kelvin,
            actual_min_kelvin: g.actual_min_kelvin,
            actual_max_kelvin: g.actual_max_kelvin,
            extended_min_kelvin: g.extended_min_kelvin,
            extended_kelvin_range: g.extended_kelvin_range
          }
        )
      )
      # A bridge applies a group command to every real member, so a group with members
      # HueWorks does not track is never a dispatch candidate.
      |> Enum.filter(&GroupCompleteness.complete?(&1.metadata))

    group_ids = Enum.map(groups, & &1.id)

    memberships =
      Repo.all(
        from(gl in GroupLight,
          where: gl.group_id in ^group_ids,
          select: {gl.group_id, gl.light_id}
        )
      )

    base =
      Enum.map(groups, fn group ->
        group
        |> Map.delete(:metadata)
        |> Map.put(:lights, MapSet.new())
      end)

    Enum.reduce(memberships, base, fn {group_id, light_id}, acc ->
      Enum.map(acc, fn group ->
        if group.id == group_id do
          %{group | lights: MapSet.put(group.lights, light_id)}
        else
          group
        end
      end)
    end)
  end
end
