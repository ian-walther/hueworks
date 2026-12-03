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
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.Normalize
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light}

  @key "unresolved_members"

  def key, do: @key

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

  @doc "A group with no recorded list is treated as complete (imported before the list existed)."
  def complete?(metadata) when is_map(metadata) do
    case Map.get(metadata, @key) do
      [_ | _] -> false
      _ -> true
    end
  end

  def complete?(_metadata), do: true
end
