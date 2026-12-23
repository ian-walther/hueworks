defmodule Hueworks.Import.GroupRequirements do
  @moduledoc """
  Derive the effective import from the user's choices, never the other way around.
  Removing a group releases just the requirements it contributed. Review and
  apply both run this against the incoming inventory, not last import's joins.
  """

  alias Hueworks.Import.{Duplicates, Normalize, ReviewPlan}

  def resolve(normalized, plan, mode, duplicate_ids \\ []) do
    groups = entries(normalized, :groups)
    lights = entries(normalized, :lights)
    members = members_by_group(normalized, groups)
    duplicates = MapSet.new(duplicate_ids)

    available =
      for light <- lights,
          id = Normalize.entity_source_id(light),
          eligible?(plan, id, mode, duplicates),
          into: MapSet.new(),
          do: id

    unavailable =
      for {id, ids} <- members,
          missing = Enum.reject(ids, &MapSet.member?(available, &1)),
          missing != [],
          into: %{},
          do: {id, missing}

    required_by =
      for group <- groups,
          id = Normalize.entity_source_id(group),
          ReviewPlan.selected?(plan, :groups, id),
          not Map.has_key?(unavailable, id),
          light_id <- Map.get(members, id, []) do
        {light_id, Normalize.fetch(group, :name) || id}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    effective =
      Enum.reduce(required_by, plan, fn {id, _}, acc ->
        if ReviewPlan.selected?(plan, :lights, id),
          do: acc,
          else: ReviewPlan.put_entity_resolution(acc, :lights, id, "import_hidden")
      end)

    %{plan: effective, required_by: required_by, unavailable: unavailable, members: members}
  end

  defp entries(normalized, key) do
    normalized
    |> Normalize.fetch(key)
    |> Normalize.normalize_list()
    |> Duplicates.reject_hueworks_exported()
  end

  defp eligible?(_plan, _id, :initial, _duplicates), do: true

  # A group can require a new bulb, but cannot decide an identity conflict or
  # override an explicit refusal to link a duplicate.
  defp eligible?(plan, id, :reimport, duplicates) do
    case plan |> Normalize.fetch(:lights) |> Normalize.fetch(id) do
      nil ->
        false

      entry ->
        ReviewPlan.selected?(plan, :lights, id) or
          (Normalize.resolution_of(entry) in [nil, "do_not_import"] and
             not MapSet.member?(duplicates, id))
    end
  end

  defp members_by_group(normalized, groups) do
    rows =
      normalized
      |> Normalize.fetch(:memberships)
      |> Normalize.fetch(:group_lights)
      |> Normalize.normalize_list()
      |> Enum.group_by(&source_id(&1, :group_source_id), &source_id(&1, :light_source_id))

    # An explicitly empty list clears a group. No list at all is not an
    # observation of empty membership.
    Enum.reduce(groups, %{}, fn group, acc ->
      id = Normalize.entity_source_id(group)
      reported = group |> Normalize.fetch(:metadata) |> Normalize.fetch(:members)

      case Map.get(rows, id, reported) do
        ids when is_list(ids) ->
          Map.put(acc, id, ids |> Enum.map(&Normalize.normalize_source_id/1) |> Enum.uniq())

        _ ->
          acc
      end
    end)
  end

  defp source_id(row, key), do: row |> Normalize.fetch(key) |> Normalize.normalize_source_id()
end
