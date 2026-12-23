defmodule Hueworks.Groups do
  @moduledoc """
  Query helpers for groups.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.EntitySettings
  alias Hueworks.ForeignKeys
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

  # A bridge's join rows describe the hardware. Controls, including scene
  # editing, address each real light once, even through an HA wrapper.
  # Never substitute these IDs for the physical joins in the planner.
  def control_members do
    from(gl in GroupLight,
      join: g in Group,
      as: :group,
      on: g.id == gl.group_id,
      join: source in Light,
      on: source.id == gl.light_id,
      join: l in Light,
      as: :target,
      on: l.id == coalesce(source.canonical_light_id, source.id),
      where: is_nil(g.canonical_group_id) and is_nil(l.canonical_light_id)
    )
    |> Hueworks.Import.GroupCompleteness.where_complete()
  end

  def control_lights(group_id) do
    from([group: g, target: l] in control_members(),
      where: g.id == ^group_id,
      distinct: true,
      select: l
    )
    |> Repo.all()
  end

  def member_light_ids(group_id) when is_integer(group_id) do
    group_id
    |> List.wrap()
    |> light_ids_by_group()
    |> Map.get(group_id, [])
  end

  def light_ids_by_group([]), do: %{}

  def light_ids_by_group(group_ids) when is_list(group_ids) do
    Repo.all(
      from([group: g, target: l] in control_members(),
        where: g.id in ^group_ids,
        distinct: true,
        select: {g.id, l.id}
      )
    )
    |> Enum.group_by(fn {group_id, _light_id} -> group_id end, fn {_group_id, light_id} ->
      light_id
    end)
  end

  def update_settings(%Group{} = group, attrs, expected \\ %{}) when is_map(attrs) do
    attrs = Map.replace_lazy(attrs, :display_name, &Util.normalize_display_name/1)
    EntitySettings.update(group, expected, &update_group(&1, attrs))
  end

  defp update_group(group, attrs) do
    changeset = Group.changeset(group, attrs)

    with {:ok, updated} <- ForeignKeys.write(changeset, @foreign_keys, &Repo.update/1) do
      if Map.has_key?(changeset.changes, :area_id) do
        {:ok, updated, move_members(group, updated.area_id)}
      else
        {:ok, updated, %{group_ids: [group.id], light_ids: []}}
      end
    end
  end

  # All descendants are already proper subsets of this group's membership.
  # Determine containment *before* excluding linked copies from placement.
  defp move_members(group, area_id) do
    # Placement is a catalog edit, not a control: never move the native
    # target of a linked light on another bridge.
    parent =
      from(gl in GroupLight, where: gl.group_id == ^group.id, select: gl.light_id)
      |> Repo.all()
      |> MapSet.new()

    subgroups = if group.canonical_group_id, do: [], else: strict_subgroups(parent)

    light_ids =
      from(l in Light,
        where: l.id in ^MapSet.to_list(parent) and is_nil(l.canonical_light_id),
        select: l.id
      )
      |> Repo.all()

    Repo.update_all(from(l in Light, where: l.id in ^light_ids), set: [area_id: area_id])
    Repo.update_all(from(g in Group, where: g.id in ^subgroups), set: [area_id: area_id])
    %{group_ids: [group.id | subgroups], light_ids: light_ids}
  end

  defp strict_subgroups(parent) do
    from(gl in GroupLight,
      join: g in Group,
      on: gl.group_id == g.id,
      where: is_nil(g.canonical_group_id),
      select: {gl.group_id, gl.light_id}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_id, members} ->
      length(members) < MapSet.size(parent) and Enum.all?(members, &MapSet.member?(parent, &1))
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp maybe_filter_enabled(query, true), do: query

  defp maybe_filter_enabled(query, false) do
    from(g in query, where: g.enabled == true)
  end
end
