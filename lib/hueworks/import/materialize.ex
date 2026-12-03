defmodule Hueworks.Import.Materialize do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.{
    Duplicates,
    EntityAttrs,
    GroupCompleteness,
    Normalize,
    Plan,
    ReimportApply,
    SpaceMappings,
    Areas
  }

  alias Hueworks.Bridges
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
    if Bridges.imported?(bridge) do
      ReimportApply.apply(bridge, normalized, plan)
    else
      materialize_initial(bridge, normalized, plan)
    end
  end

  defp materialize_initial(bridge, normalized, plan) do
    areas = Normalize.fetch(normalized, :areas) || []
    groups = (Normalize.fetch(normalized, :groups) || []) |> Duplicates.reject_hueworks_exported()
    lights = (Normalize.fetch(normalized, :lights) || []) |> Duplicates.reject_hueworks_exported()
    memberships = Normalize.fetch(normalized, :memberships) || %{}

    plan_areas = Normalize.fetch(plan, :areas) || %{}
    plan_lights = Normalize.fetch(plan, :lights) || %{}
    plan_groups = Normalize.fetch(plan, :groups) || %{}

    lights = filter_entities(lights, plan_lights)
    groups = filter_entities(groups, plan_groups)
    memberships = filter_memberships(memberships, plan_lights, plan_groups)

    duplicate_light_targets = Duplicates.light_targets(lights)

    used_areas =
      used_areas(
        areas,
        placed_lights(lights, duplicate_light_targets, plan_lights),
        groups,
        memberships
      )

    area_map = upsert_areas(used_areas, plan_areas)

    {:ok, mapped_space_ids} =
      SpaceMappings.sync_and_apply(
        bridge,
        normalized,
        plan,
        Map.merge(reviewed_merges(areas -- used_areas, plan_areas), area_map)
      )

    light_result =
      upsert_lights(
        bridge,
        lights,
        area_map,
        mapped_space_ids,
        plan_lights,
        duplicate_light_targets
      )

    group_map =
      upsert_groups(bridge, groups, area_map, mapped_space_ids, plan_groups, light_result)

    upsert_group_lights(memberships, light_result.source_id_to_db_id, group_map)
    infer_group_areas(group_map)
    GroupCompleteness.record(Map.values(group_map))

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

    grouped_ids =
      memberships
      |> Normalize.fetch(:group_lights)
      |> Normalize.normalize_list()
      |> Enum.filter(fn member ->
        member
        |> Normalize.fetch(:light_source_id)
        |> Normalize.normalize_source_id()
        |> then(&MapSet.member?(light_ids, &1))
      end)
      |> Enum.map(&(&1 |> Normalize.fetch(:group_source_id) |> Normalize.normalize_source_id()))
      |> MapSet.new()

    used =
      groups
      |> Enum.filter(&MapSet.member?(grouped_ids, Normalize.entity_source_id(&1)))
      |> Kernel.++(lights)
      |> Enum.map(&(&1 |> Normalize.fetch(:area_source_id) |> Normalize.normalize_source_id()))
      |> MapSet.new()

    Enum.filter(areas, &MapSet.member?(used, Normalize.entity_source_id(&1)))
  end

  defp upsert_areas(areas, plan_areas) do
    Enum.reduce(areas, %{}, fn area, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(area, :source_id))

      if is_binary(source_id) do
        case Areas.upsert(area, Normalize.fetch(plan_areas, source_id) || %{}) do
          nil -> acc
          area_id -> Map.put(acc, source_id, area_id)
        end
      else
        acc
      end
    end)
  end

  defp upsert_lights(
         bridge,
         lights,
         area_map,
         mapped_space_ids,
         plan_lights,
         duplicate_targets
       ) do
    bridge_id = bridge.id

    initial = %{source_id_to_db_id: %{}, source_id_to_canonical_db_id: %{}}

    Enum.reduce(lights, initial, fn light, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(light, :source_id))

      if is_binary(source_id) do
        attrs =
          bridge
          |> EntityAttrs.light_attrs(light)
          |> Map.put(
            :area_id,
            SpaceMappings.target_id_for(light, area_map, plan_lights, mapped_space_ids)
          )

        canonical_light_id = Map.get(duplicate_targets, source_id)

        attrs =
          if is_integer(canonical_light_id) do
            EntityAttrs.hidden_duplicate_overlay(attrs, canonical_light_id, :light)
          else
            attrs
          end

        record =
          case Repo.get_by(Light, bridge_id: bridge_id, source_id: source_id) do
            nil ->
              %Light{}
              |> Light.changeset(attrs)
              |> Repo.insert!()

            existing ->
              existing
              |> Light.changeset(attrs)
              |> Repo.update!()
          end

        canonical_id = canonical_light_id || record.canonical_light_id || record.id

        %{
          acc
          | source_id_to_db_id: Map.put(acc.source_id_to_db_id, source_id, record.id),
            source_id_to_canonical_db_id:
              Map.put(acc.source_id_to_canonical_db_id, source_id, canonical_id)
        }
      else
        acc
      end
    end)
  end

  defp upsert_groups(bridge, groups, area_map, mapped_space_ids, plan_groups, light_result) do
    bridge_id = bridge.id

    Enum.reduce(groups, %{}, fn group, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(group, :source_id))

      if is_binary(source_id) do
        attrs =
          bridge
          |> EntityAttrs.group_attrs(group)
          |> Map.put(
            :area_id,
            SpaceMappings.target_id_for(group, area_map, plan_groups, mapped_space_ids)
          )

        attrs =
          case Duplicates.group_target(group, light_result.source_id_to_canonical_db_id) do
            canonical_group_id when is_integer(canonical_group_id) ->
              EntityAttrs.hidden_duplicate_overlay(attrs, canonical_group_id, :group)

            _ ->
              attrs
          end

        record =
          case Repo.get_by(Group, bridge_id: bridge_id, source_id: source_id) do
            nil ->
              %Group{}
              |> Group.changeset(attrs)
              |> Repo.insert!()

            existing ->
              existing
              |> Group.changeset(attrs)
              |> Repo.update!()
          end

        Map.put(acc, source_id, record.id)
      else
        acc
      end
    end)
  end

  defp upsert_group_lights(memberships, light_map, group_map) do
    group_lights = Normalize.fetch(memberships, :group_lights) || []

    Enum.each(group_lights, fn member ->
      group_id = Normalize.normalize_source_id(Normalize.fetch(member, :group_source_id))
      light_id = Normalize.normalize_source_id(Normalize.fetch(member, :light_source_id))

      with true <- is_binary(group_id),
           true <- is_binary(light_id),
           db_group_id when is_integer(db_group_id) <- Map.get(group_map, group_id),
           db_light_id when is_integer(db_light_id) <- Map.get(light_map, light_id) do
        %GroupLight{}
        |> GroupLight.changeset(%{group_id: db_group_id, light_id: db_light_id})
        |> Repo.insert(on_conflict: :nothing, conflict_target: [:group_id, :light_id])
      else
        _ -> :ok
      end
    end)
  end

  # A group with no Area after its explicit target takes the one Area all its members
  # share. A group placed by the review keeps that Area, and a hidden duplicate stays
  # without one.
  defp infer_group_areas(group_map) do
    group_ids = Map.values(group_map)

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

  defp filter_entities(entities, plan_map) do
    Enum.filter(entities, fn entity ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(entity, :source_id))

      case Normalize.fetch(plan_map, source_id) do
        false -> false
        %{} = entry -> Map.get(entry, "selected", true)
        true -> true
        nil -> true
        _ -> true
      end
    end)
  end

  defp filter_memberships(memberships, plan_lights, plan_groups) do
    group_lights = Normalize.fetch(memberships, :group_lights) || []

    filtered =
      Enum.filter(group_lights, fn membership ->
        group_id = Normalize.normalize_source_id(Normalize.fetch(membership, :group_source_id))
        light_id = Normalize.normalize_source_id(Normalize.fetch(membership, :light_source_id))

        group_ok = plan_selected?(plan_groups, group_id)
        light_ok = plan_selected?(plan_lights, light_id)

        group_ok and light_ok
      end)

    Map.put(memberships, :group_lights, filtered)
  end

  defp plan_selected?(_plan, nil), do: false

  defp plan_selected?(plan, source_id) do
    case Normalize.fetch(plan, source_id) do
      false -> false
      %{} = entry -> Map.get(entry, "selected", true)
      true -> true
      nil -> true
      _ -> true
    end
  end
end
