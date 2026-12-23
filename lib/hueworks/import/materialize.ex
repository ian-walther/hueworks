defmodule Hueworks.Import.Materialize do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.{
    Duplicates,
    EntityAttrs,
    GroupCompleteness,
    GroupRequirements,
    Normalize,
    Plan,
    ReimportApply,
    ReviewPlan,
    SpaceMappings,
    Areas
  }

  alias Hueworks.Bridges
  alias Hueworks.DomainEvents
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light}

  def materialize(bridge, normalized) do
    if Bridges.imported?(bridge) do
      {:error, :reimport_requires_review}
    else
      materialize(bridge, normalized, Plan.build_default(normalized))
    end
  end

  def materialize(bridge, normalized, plan) do
    commit(bridge.id, fn -> {:ok, write!(bridge, normalized, plan)} end)
  end

  # The full review also writes review status and bridge settings. Both paths
  # return {result, removals} and notify integrations only after the outer commit.
  def commit(bridge_id, write) do
    if Repo.in_transaction?() do
      {:error, :nested_import_transaction}
    else
      with {:ok, {result, removals}} <- Bridges.catalog_transaction(bridge_id, write) do
        after_commit(bridge_id, removals)
        result
      end
    end
  end

  def prepare(bridge, normalized, plan) do
    mode = if Bridges.imported?(bridge), do: :reimport, else: :initial

    duplicates =
      normalized
      |> Normalize.fetch(:lights)
      |> Normalize.normalize_list()
      |> Duplicates.reject_hueworks_exported()
      |> Duplicates.light_targets()

    normalized
    |> GroupRequirements.resolve(plan, mode, Map.keys(duplicates))
    |> Map.merge(%{mode: mode, duplicate_targets: duplicates})
  end

  def write!(bridge, normalized, plan) do
    write_prepared!(bridge, normalized, prepare(bridge, normalized, plan))
  end

  def write_prepared!(bridge, normalized, %{mode: :reimport} = review) do
    ReimportApply.apply!(bridge, normalized, review)
  end

  def write_prepared!(bridge, normalized, review) do
    :ok = materialize_initial(bridge, normalized, review)
    []
  end

  defp after_commit(bridge_id, removals) do
    Enum.each(removals, fn
      {:remove_entity, :light, id} -> Export.remove_light(id)
      {:remove_entity, :group, id} -> Export.remove_group(id)
    end)

    DomainEvents.bridge_import_applied(bridge_id)
    :ok
  end

  defp materialize_initial(bridge, normalized, review) do
    plan = review.plan
    areas = Normalize.fetch(normalized, :areas) || []
    groups = (Normalize.fetch(normalized, :groups) || []) |> Duplicates.reject_hueworks_exported()
    lights = (Normalize.fetch(normalized, :lights) || []) |> Duplicates.reject_hueworks_exported()

    plan_areas = Normalize.fetch(plan, :areas) || %{}
    plan_lights = Normalize.fetch(plan, :lights) || %{}
    plan_groups = Normalize.fetch(plan, :groups) || %{}

    lights =
      Enum.filter(lights, &ReviewPlan.selected?(plan, :lights, Normalize.entity_source_id(&1)))

    groups =
      groups
      |> Enum.filter(&ReviewPlan.selected?(plan, :groups, Normalize.entity_source_id(&1)))
      |> Enum.reject(&Map.has_key?(review.unavailable, Normalize.entity_source_id(&1)))

    duplicate_light_targets = review.duplicate_targets

    used_areas =
      used_areas(
        areas,
        placed_lights(lights, duplicate_light_targets, plan_lights),
        groups,
        review.members
      )

    area_map = Areas.upsert_all(used_areas, plan_areas)

    {:ok, mapped_space_ids} =
      SpaceMappings.sync_and_apply(
        bridge,
        normalized,
        plan,
        Map.merge(reviewed_merges(areas -- used_areas, plan_areas), area_map)
      )

    light_result =
      insert_lights(
        bridge,
        lights,
        area_map,
        mapped_space_ids,
        plan_lights,
        duplicate_light_targets
      )

    group_map =
      insert_groups(bridge, groups, area_map, mapped_space_ids, plan_groups, light_result)

    GroupCompleteness.replace_memberships(review, group_map, light_result.source_id_to_db_id)
    infer_group_areas(group_map, plan)

    :ok
  end

  # The selected lights that keep an Area of their own: a light imported as a hidden
  # duplicate never has one, so it does not make its room used, unless the review chose to
  # import it as a real entity.
  defp placed_lights(lights, duplicate_light_targets, plan_lights) do
    Enum.reject(lights, fn light ->
      source_id = Normalize.entity_source_id(light)

      Map.has_key?(duplicate_light_targets, source_id) and
        plan_lights |> Normalize.fetch(source_id) |> Normalize.resolution_of() != "import_real"
    end)
  end

  # A room with nothing imported creates no Area, but a merge into an existing Area chosen
  # for it in the review is still that source space's mapping. Nothing is created here:
  # `Areas.upsert/2` only looks a merge target up.
  defp reviewed_merges(unused_areas, plan_areas) do
    Enum.reduce(unused_areas, %{}, fn area, acc ->
      source_id = Normalize.entity_source_id(area)
      area_plan = Normalize.fetch(plan_areas, source_id) || %{}

      with true <- is_binary(source_id),
           "merge" <- Normalize.fetch(area_plan, :action),
           area_id when is_integer(area_id) <- Areas.upsert(area, area_plan) do
        Map.put(acc, source_id, area_id)
      else
        _other -> acc
      end
    end)
  end

  # A bridge room is used when a selected light sits in it, or a selected group that keeps
  # at least one selected member light does. A Hue room's own group does not count by itself.
  defp used_areas(areas, lights, groups, memberships) do
    light_ids = lights |> Enum.map(&Normalize.entity_source_id/1) |> MapSet.new()

    used =
      groups
      |> Enum.filter(fn group ->
        Map.get(memberships, Normalize.entity_source_id(group), [])
        |> Enum.any?(&MapSet.member?(light_ids, &1))
      end)
      |> Kernel.++(lights)
      |> Enum.map(&(&1 |> Normalize.fetch(:area_source_id) |> Normalize.normalize_source_id()))
      |> MapSet.new()

    Enum.filter(areas, &MapSet.member?(used, Normalize.entity_source_id(&1)))
  end

  # Bridges.imported?/1 sends any bridge with even one entity to reimport.
  # An initial import therefore only inserts new entities.
  defp insert_lights(bridge, lights, area_map, mapped_space_ids, plan, duplicates) do
    records =
      for light <- lights, id = Normalize.entity_source_id(light) do
        area_id = SpaceMappings.target_id_for(light, area_map, plan, mapped_space_ids)

        bridge
        |> EntityAttrs.new_light(light, area_id, duplicates[id], plan[id])
        |> Repo.insert!()
      end

    %{
      source_id_to_db_id: Map.new(records, &{&1.source_id, &1.id}),
      source_id_to_canonical_db_id:
        Map.new(records, &{&1.source_id, &1.canonical_light_id || &1.id})
    }
  end

  defp insert_groups(bridge, groups, area_map, mapped_space_ids, plan, light_result) do
    for group <- groups, id = Normalize.entity_source_id(group), into: %{} do
      area_id = SpaceMappings.target_id_for(group, area_map, plan, mapped_space_ids)
      canonical_id = Duplicates.group_target(group, light_result.source_id_to_canonical_db_id)
      record = bridge |> EntityAttrs.new_group(group, area_id, canonical_id) |> Repo.insert!()
      {id, record.id}
    end
  end

  # Infer only when the user left the destination undecided.
  defp infer_group_areas(group_map, plan) do
    group_ids =
      for {source_id, id} <- group_map,
          ReviewPlan.entity_target_area(plan, :groups, source_id) != "unassigned",
          do: id

    if group_ids == [] do
      :ok
    else
      Repo.all(
        from(gl in GroupLight,
          join: g in Group,
          on: g.id == gl.group_id,
          join: l in Light,
          on: l.id == gl.light_id,
          where: gl.group_id in ^group_ids and is_nil(g.area_id) and is_nil(g.canonical_group_id),
          select: {gl.group_id, l.area_id}
        )
      )
      |> Enum.group_by(fn {group_id, _area_id} -> group_id end, fn {_group_id, area_id} ->
        area_id
      end)
      |> Enum.each(fn {group_id, area_ids} ->
        areas =
          area_ids
          |> Enum.filter(&is_integer/1)
          |> Enum.uniq()

        case areas do
          [area_id] ->
            from(g in Group, where: g.id == ^group_id)
            |> Repo.update_all(set: [area_id: area_id])

          _ ->
            :ok
        end
      end)
    end
  end
end
