defmodule Hueworks.Control.AreaSnapshot do
  @moduledoc false

  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Hueworks.Control.{DesiredState, DispatchTarget}
  alias Hueworks.Control.State, as: PhysicalState
  alias Hueworks.Import.GroupCompleteness
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Bridge, ExtendedWarmProfile, Group, GroupLight, Light}

  # Lights and groups on a disabled bridge are left out: disabled means off, so nothing is
  # planned or sent for them (`executor_dispatch_rejected ... :bridge_disabled` would repeat
  # on every circadian tick). A group lives on one bridge, so leaving out the disabled
  # bridge's groups keeps them from becoming dispatch candidates for the remaining members.
  # Scene activation still writes their desired state.
  def load(area_id) when is_integer(area_id) do
    area_lights =
      Repo.all(
        from(l in subquery(DispatchTarget.projection(Light)),
          join: b in Bridge,
          on: b.id == l.bridge_id,
          left_join: p in ExtendedWarmProfile,
          on: p.id == l.extended_warm_profile_id,
          where: l.area_id == ^area_id and b.enabled == true,
          select: merge(l, %{extended_warm_profile: p})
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
    # Calibration and profile let the planner compare a group's temperature
    # command with its members' before letting it stand in for them.
    groups =
      Repo.all(
        from(g in subquery(DispatchTarget.projection(Group)),
          join: b in Bridge,
          on: b.id == g.bridge_id,
          left_join: p in ExtendedWarmProfile,
          on: p.id == g.extended_warm_profile_id,
          where: g.area_id == ^area_id and b.enabled == true,
          select: merge(g, %{extended_warm_profile: p})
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
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Enum.map(groups, fn group ->
      members = memberships |> Map.get(group.id, []) |> MapSet.new()
      Map.put(group, :lights, members)
    end)
  end
end
