defmodule Hueworks.Control.Indexes do
  @moduledoc """
  Shared indexes for control and subscription pipelines.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Groups
  alias Hueworks.Import.GroupCompleteness
  alias Hueworks.Repo
  alias Hueworks.Scenes.Membership
  alias Hueworks.Schemas.{Group, Light}
  alias HueworksApp.Cache

  # Read before building an index. An edit during the query invalidates that
  # snapshot too, and the next report refreshes it without reconnecting.
  def version(bridge_id), do: Cache.get(:observation_indexes, bridge_id)
  def stale?(indexes, bridge_id), do: Map.get(indexes, :index_version) != version(bridge_id)

  def invalidate(bridge_id), do: Cache.put(:observation_indexes, bridge_id, make_ref())

  # Each stream contributing to a mixed group indexes the whole group.
  # Losing one native member also changes the other native streams' projections.
  def related_bridges(bridge_id) do
    from([group: g, target: l] in Groups.control_members(),
      where: g.bridge_id == ^bridge_id or g.id in subquery(linked_groups(bridge_id)),
      where: g.enabled and g.bridge_id != l.bridge_id,
      select: {g.bridge_id, l.bridge_id},
      distinct: true
    )
    |> Repo.all()
    |> Enum.reduce(MapSet.new([bridge_id]), fn {owner, target}, ids ->
      ids |> MapSet.put(owner) |> MapSet.put(target)
    end)
  end

  def lights_by_source_id(bridge_id, source) do
    query = from(l in Light, as: :light, where: l.bridge_id == ^bridge_id and l.source == ^source)

    if(source in [:ha, :z2m, :caseta], do: Membership.where_drivable(query), else: query)
    |> by_source_id()
  end

  defp by_source_id(query) do
    query |> Repo.all() |> Repo.preload(:extended_warm_profile) |> Map.new(&{&1.source_id, &1})
  end

  # Snapshot consumers and live streams use the same forward and reverse
  # indexes. Keep foreign groups out of the bridge address space: they can
  # receive member projections, but never a direct report on this connection.
  def observation_indexes(bridge_id, source) do
    version = version(bridge_id)
    lights = lights_by_source_id(bridge_id, source)
    groups = groups(bridge_id, source)

    linked_ids = Repo.all(linked_groups(bridge_id))
    ids = Groups.light_ids_by_group(linked_ids ++ Enum.map(groups, fn {_, g} -> g.id end))

    local =
      Map.new(groups, fn {key, group} ->
        {key, Map.get_lazy(ids, group.id, fn -> reported_members(group, lights) end)}
      end)

    members =
      Enum.reduce(linked_ids, local, fn id, acc ->
        Map.put(acc, {:linked, id}, Map.get(ids, id, []))
      end)

    by_light =
      Enum.reduce(members, %{}, fn {key, member_ids}, reverse ->
        Enum.reduce(member_ids, reverse, fn id, acc -> Map.update(acc, id, [key], &[key | &1]) end)
      end)

    %{
      index_version: version,
      lights: lights,
      groups: groups,
      group_members: members,
      groups_by_light: by_light
    }
  end

  defp linked_groups(bridge_id) do
    from([group: g, target: l] in Groups.control_members(),
      where: g.enabled and g.bridge_id != ^bridge_id and l.bridge_id == ^bridge_id,
      distinct: true,
      select: g.id
    )
  end

  defp reported_members(group, lights) do
    if group.source in [:ha, :z2m] and GroupCompleteness.complete?(group.metadata) do
      for source_id <- group.metadata["members"] || [],
          light = lights[to_string(source_id)],
          uniq: true,
          do: light.id
    else
      []
    end
  end

  defp groups(bridge_id, source) do
    query = from(g in Group, as: :group, where: g.bridge_id == ^bridge_id and g.source == ^source)

    case source do
      :hue -> query
      _ -> from(g in query, where: g.enabled and is_nil(g.canonical_group_id))
    end
    |> GroupCompleteness.where_confirmed()
    |> by_source_id()
  end
end
