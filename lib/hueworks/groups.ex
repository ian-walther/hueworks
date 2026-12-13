defmodule Hueworks.Groups do
  @moduledoc """
  Query helpers for groups.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.EntitySettings
  alias Hueworks.ForeignKeys
  alias Hueworks.Groups.Topology
  alias Hueworks.Util
  alias Hueworks.Schemas.ExtendedWarmProfile
  alias Hueworks.Schemas.Group
  alias Hueworks.Schemas.GroupLight
  alias Hueworks.Schemas.Light
  alias Hueworks.Repo
  alias Hueworks.Schemas.Area

  # Every foreign key a group write can carry, for `ForeignKeys.write/3`.
  @foreign_keys [
    {:area_id, Area},
    {:canonical_group_id, Group},
    {:extended_warm_profile_id, ExtendedWarmProfile}
  ]

  def list_controllable_groups(include_disabled \\ false) do
    query =
      from(g in Group,
        where: is_nil(g.canonical_group_id),
        order_by: [asc: g.name]
      )

    query
    |> maybe_filter_enabled(include_disabled)
    |> Repo.all()
    |> Repo.preload(:extended_warm_profile)
  end

  def get_group(id), do: Group |> Repo.get(id) |> Repo.preload(:extended_warm_profile)

  def member_light_ids(group_id) when is_integer(group_id) do
    group_id
    |> List.wrap()
    |> light_ids_by_group()
    |> Map.get(group_id, [])
  end

  def light_ids_by_group([]), do: %{}

  def light_ids_by_group(group_ids) when is_list(group_ids) do
    Repo.all(
      from(gl in GroupLight,
        where: gl.group_id in ^group_ids,
        select: {gl.group_id, gl.light_id}
      )
    )
    |> Enum.group_by(fn {group_id, _light_id} -> group_id end, fn {_group_id, light_id} ->
      light_id
    end)
  end

  def update_settings(%Group{} = group, attrs) when is_map(attrs) do
    attrs = Map.replace_lazy(attrs, :display_name, &Util.normalize_display_name/1)
    EntitySettings.update(group, &update_group(&1, attrs))
  end

  defp update_group(group, attrs) do
    changeset = Group.changeset(group, attrs)

    with {:ok, updated} <- ForeignKeys.write(changeset, @foreign_keys, &Repo.update/1) do
      # Forms resubmit the Area on every save. Cascade only a real move.
      if Map.has_key?(changeset.changes, :area_id) do
        affected = area_cascade_effects(group.id)
        update_member_lights_area!(affected.group_ids, updated.area_id)
        update_subgroups_area!(List.delete(affected.group_ids, group.id), updated.area_id)
        {:ok, updated, affected}
      else
        {:ok, updated, %{group_ids: [group.id], light_ids: []}}
      end
    end
  end

  defp area_cascade_effects(group_id) do
    subgroup_ids =
      Topology.member_sets()
      |> Topology.derive_subgroups()
      |> then(&Topology.all_subgroups(group_id, &1))

    group_ids = [group_id | subgroup_ids] |> Enum.uniq()

    light_ids =
      group_ids
      |> light_ids_by_group()
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()

    %{group_ids: group_ids, light_ids: light_ids}
  end

  defp update_member_lights_area!(group_ids, area_id) do
    from(l in Light,
      join: gl in GroupLight,
      on: gl.light_id == l.id,
      where: gl.group_id in ^group_ids,
      update: [set: [area_id: ^area_id]]
    )
    |> Repo.update_all([])
  end

  defp update_subgroups_area!([], _area_id), do: {0, nil}

  defp update_subgroups_area!(subgroup_ids, area_id) do
    from(g in Group,
      where: g.id in ^subgroup_ids,
      update: [set: [area_id: ^area_id]]
    )
    |> Repo.update_all([])
  end

  defp maybe_filter_enabled(query, true), do: query

  defp maybe_filter_enabled(query, false) do
    from(g in query, where: g.enabled == true)
  end
end
