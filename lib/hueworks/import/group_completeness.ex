defmodule Hueworks.Import.GroupCompleteness do
  @moduledoc """
  Records which of a bridge group's members HueWorks does not track.

  A bridge applies a group command to every real member, so a group whose bridge
  membership is larger than its `group_lights` rows must never be used for dispatch.
  Import owns the fact: after group memberships are written, each group's bridge-owned
  `metadata["unresolved_members"]` lists the bridge member ids from `metadata["members"]`
  that have no `group_lights` row (an empty list when the group is complete). The area
  snapshot leaves out a group whose list is not empty. A hidden duplicate has a row and
  counts as resolved.

  A missing or conflicting group is a different problem: even its address
  cannot be trusted. Mark it unconfirmed until a positive match replaces
  its metadata, including when the last reported member list was empty.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.Normalize
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light}

  @key "unresolved_members"
  @unconfirmed "unconfirmed_identity"

  def bridge_metadata(metadata), do: Map.drop(metadata, [@key, @unconfirmed])

  def where_confirmed(query) do
    from([group: g] in query,
      where: fragment("COALESCE(json_extract(?, '$.unconfirmed_identity'), 0) = 0", g.metadata)
    )
  end

  def where_complete(query) do
    from([group: g] in where_confirmed(query),
      where: fragment("COALESCE(json_array_length(?, '$.unresolved_members'), 0) = 0", g.metadata)
    )
  end

  def replace_memberships(requirements, group_map, light_map, existing_groups \\ []) do
    # Only a positive identity match authorizes reuse of a bridge address.
    # Keep missing/conflicting rows for settings and references, not dispatch.
    confirmed_ids = MapSet.new(Map.values(group_map))

    for group <- existing_groups,
        not MapSet.member?(confirmed_ids, group.id),
        group.metadata[@unconfirmed] != true do
      Repo.delete_all(from(gl in GroupLight, where: gl.group_id == ^group.id))
      metadata = Map.put(group.metadata || %{}, @unconfirmed, true)
      Repo.update_all(from(g in Group, where: g.id == ^group.id), set: [metadata: metadata])
    end

    for {source_id, group_id} <- group_map,
        members = requirements.members[source_id] do
      # Never expose the resolved subset, or the old membership, as the group.
      # An unresolved group retains its identity/settings for the next review.
      replace(group_id, Enum.map(members, &Map.get(light_map, &1)))
    end

    record(MapSet.to_list(confirmed_ids))
  end

  defp replace(group_id, ids) do
    Repo.delete_all(from(gl in GroupLight, where: gl.group_id == ^group_id))

    if Enum.all?(ids, &is_integer/1) do
      for id <- Enum.uniq(ids), do: Repo.insert!(%GroupLight{group_id: group_id, light_id: id})
    end
  end

  def record(group_ids) when is_list(group_ids) do
    group_ids = Enum.filter(group_ids, &is_integer/1)

    resolved =
      Repo.all(
        from(gl in GroupLight,
          join: l in Light,
          on: l.id == gl.light_id,
          where: gl.group_id in ^group_ids,
          select: {gl.group_id, l.source_id}
        )
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    from(g in Group, where: g.id in ^group_ids)
    |> Repo.all()
    |> Enum.each(fn group ->
      metadata = group.metadata || %{}
      resolved_ids = MapSet.new(Map.get(resolved, group.id, []))

      unresolved =
        metadata
        |> Map.get("members")
        |> Normalize.normalize_list()
        |> Enum.map(&Normalize.normalize_source_id/1)
        |> Enum.reject(&(is_nil(&1) or MapSet.member?(resolved_ids, &1)))
        |> Enum.uniq()

      if Map.get(metadata, @key) != unresolved do
        from(g in Group, where: g.id == ^group.id)
        |> Repo.update_all(set: [metadata: Map.put(metadata, @key, unresolved)])
      end
    end)
  end

  def complete?(%{@unconfirmed => true}), do: false

  def complete?(metadata) when is_map(metadata) do
    case Map.get(metadata, @key) do
      [_ | _] -> false
      _ -> true
    end
  end

  def complete?(_metadata), do: true
end
