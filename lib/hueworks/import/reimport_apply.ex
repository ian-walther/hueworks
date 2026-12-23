defmodule Hueworks.Import.ReimportApply do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.{
    Areas,
    Duplicates,
    EntityAttrs,
    EntityMatch,
    GroupCompleteness,
    Identifiers,
    Normalize,
    ReviewPlan,
    SpaceMappings
  }

  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light, SceneComponentLight}

  def apply!(bridge, normalized, review) do
    plan = review.plan
    areas = Normalize.fetch(normalized, :areas) || []

    lights =
      normalized
      |> Normalize.fetch(:lights)
      |> Kernel.||([])
      |> Duplicates.reject_hueworks_exported()

    groups =
      normalized
      |> Normalize.fetch(:groups)
      |> Kernel.||([])
      |> Duplicates.reject_hueworks_exported()

    plan_areas = Normalize.fetch(plan, :areas) || %{}
    plan_lights = Normalize.fetch(plan, :lights) || %{}
    plan_groups = Normalize.fetch(plan, :groups) || %{}

    existing_lights = list_bridge_lights(bridge.id)
    existing_groups = list_bridge_groups(bridge.id)

    duplicate_light_targets = review.duplicate_targets

    # Existing groups keep their settings, but no longer expand to a stale
    # set of lights. A new unusable group does not enter the catalog at all.
    groups =
      Enum.reject(groups, fn group ->
        id = Normalize.entity_source_id(group)

        Map.has_key?(review.unavailable, id) and
          is_nil(EntityMatch.match_existing(existing_groups, group, :group))
      end)

    needed_area_source_ids =
      needed_area_source_ids(
        lights,
        groups,
        existing_lights,
        existing_groups,
        plan_lights,
        plan_groups
      )

    area_map =
      areas
      |> Enum.filter(&MapSet.member?(needed_area_source_ids, Normalize.entity_source_id(&1)))
      |> Areas.upsert_all(plan_areas)

    {:ok, mapped_space_ids} =
      SpaceMappings.sync_and_apply(bridge, normalized, plan, area_map)

    light_result =
      apply_lights(
        bridge,
        lights,
        area_map,
        mapped_space_ids,
        plan_lights,
        existing_lights,
        duplicate_light_targets
      )

    group_result =
      apply_groups(
        bridge,
        groups,
        area_map,
        mapped_space_ids,
        plan_groups,
        existing_groups,
        light_result
      )

    GroupCompleteness.replace_memberships(
      review,
      group_result,
      light_result.source_id_to_db_id,
      existing_groups
    )

    delete_missing_hidden_duplicates(
      bridge,
      lights,
      groups
    )

    apply_selected_resolutions!(bridge, plan_lights, plan_groups)
  end

  defp list_bridge_lights(bridge_id),
    do: Repo.all(from(l in Light, where: l.bridge_id == ^bridge_id))

  defp list_bridge_groups(bridge_id),
    do: Repo.all(from(g in Group, where: g.bridge_id == ^bridge_id))

  defp needed_area_source_ids(
         lights,
         groups,
         existing_lights,
         existing_groups,
         plan_lights,
         plan_groups
       ) do
    light_ids =
      lights
      |> Enum.filter(fn light ->
        source_id = Normalize.entity_source_id(light)

        selected?(plan_lights, source_id) and
          not hidden_duplicate_resolution?(plan_lights, source_id) and
          is_nil(EntityMatch.match_existing(existing_lights, light, :light))
      end)
      |> Enum.map(&area_source_id/1)

    group_ids =
      groups
      |> Enum.filter(fn group ->
        source_id = Normalize.entity_source_id(group)

        selected?(plan_groups, source_id) and
          not hidden_duplicate_resolution?(plan_groups, source_id) and
          is_nil(EntityMatch.match_existing(existing_groups, group, :group))
      end)
      |> Enum.map(&area_source_id/1)

    (light_ids ++ group_ids)
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp apply_lights(
         bridge,
         lights,
         area_map,
         mapped_space_ids,
         plan_lights,
         existing_lights,
         duplicate_targets
       ) do
    initial = %{
      source_id_to_db_id: %{},
      source_id_to_canonical_db_id: %{}
    }

    same_entity_allowed = EntityMatch.same_entity_allowed(existing_lights, lights, :light)

    for light <- lights,
        source_id = Normalize.entity_source_id(light),
        selected?(plan_lights, source_id),
        reduce: initial do
      acc ->
        record =
          case match_for_apply(existing_lights, light, :light, plan_lights, same_entity_allowed) do
            :ambiguous ->
              nil

            %Light{} = existing ->
              refresh_light!(bridge, existing, light)

            nil ->
              target = Map.get(duplicate_targets, source_id)
              canonical_id = duplicate_target!(target, :light, plan_lights, source_id)

              area_id =
                SpaceMappings.target_id_for(light, area_map, plan_lights, mapped_space_ids)

              bridge
              |> EntityAttrs.new_light(light, area_id, canonical_id, plan_lights[source_id])
              |> Repo.insert!()
          end

        if record do
          %{
            source_id_to_db_id: Map.put(acc.source_id_to_db_id, source_id, record.id),
            source_id_to_canonical_db_id:
              Map.put(
                acc.source_id_to_canonical_db_id,
                source_id,
                record.canonical_light_id || record.id
              )
          }
        else
          acc
        end
    end
  end

  defp apply_groups(
         bridge,
         groups,
         area_map,
         mapped_space_ids,
         plan_groups,
         existing_groups,
         light_result
       ) do
    same_entity_allowed = EntityMatch.same_entity_allowed(existing_groups, groups, :group)

    for group <- groups,
        source_id = Normalize.entity_source_id(group),
        selected?(plan_groups, source_id),
        reduce: %{} do
      acc ->
        record =
          case match_for_apply(existing_groups, group, :group, plan_groups, same_entity_allowed) do
            :ambiguous ->
              nil

            %Group{} = existing ->
              refresh_group!(bridge, existing, group)

            nil ->
              target = Duplicates.group_target(group, light_result.source_id_to_canonical_db_id)
              canonical_id = duplicate_target!(target, :group, plan_groups, source_id)

              area_id =
                SpaceMappings.target_id_for(group, area_map, plan_groups, mapped_space_ids)

              bridge |> EntityAttrs.new_group(group, area_id, canonical_id) |> Repo.insert!()
          end

        if record, do: Map.put(acc, source_id, record.id), else: acc
    end
  end

  # Only an explicitly accepted duplicate may be born linked. Recheck the
  # classification at write time rather than trusting the earlier preview.
  defp duplicate_target!(target, kind, plan, source_id) when is_integer(target) do
    cond do
      import_real_resolution?(plan, source_id) -> nil
      hidden_duplicate_resolution?(plan, source_id) -> target
      true -> Repo.rollback({:duplicate_classification_changed, kind, source_id})
    end
  end

  defp duplicate_target!(_, kind, plan, source_id) do
    cond do
      hidden_duplicate_resolution?(plan, source_id) ->
        Repo.rollback({:invalid_duplicate, kind, source_id})

      not explicit_entry?(plan, source_id) ->
        Repo.rollback({:stale_resolution, kind, source_id})

      true ->
        nil
    end
  end

  defp refresh_light!(bridge, existing, light) do
    existing
    |> Light.changeset(EntityAttrs.light_attrs(bridge, light))
    |> Repo.update!()
  end

  defp refresh_group!(bridge, existing, group) do
    existing
    |> Group.changeset(EntityAttrs.group_attrs(bridge, group))
    |> Repo.update!()
  end

  defp delete_missing_hidden_duplicates(bridge, lights, groups) do
    keep_light_ids =
      bridge.id
      |> list_hidden_duplicate_lights()
      |> present_hidden_duplicate_ids(lights, :light)

    keep_group_ids =
      bridge.id
      |> list_hidden_duplicate_groups()
      |> present_hidden_duplicate_ids(groups, :group)

    Repo.delete_all(
      from(l in Light,
        where:
          l.bridge_id == ^bridge.id and not is_nil(l.canonical_light_id) and l.enabled == false and
            is_nil(l.area_id) and l.id not in ^keep_light_ids
      )
    )

    Repo.delete_all(
      from(g in Group,
        where:
          g.bridge_id == ^bridge.id and not is_nil(g.canonical_group_id) and g.enabled == false and
            is_nil(g.area_id) and g.id not in ^keep_group_ids
      )
    )
  end

  defp list_hidden_duplicate_lights(bridge_id) do
    Repo.all(
      from(l in Light,
        where:
          l.bridge_id == ^bridge_id and not is_nil(l.canonical_light_id) and l.enabled == false and
            is_nil(l.area_id)
      )
    )
  end

  defp list_hidden_duplicate_groups(bridge_id) do
    Repo.all(
      from(g in Group,
        where:
          g.bridge_id == ^bridge_id and not is_nil(g.canonical_group_id) and g.enabled == false and
            is_nil(g.area_id)
      )
    )
  end

  defp present_hidden_duplicate_ids(records, incoming, type) do
    records
    |> Enum.filter(&upstream_present?(&1, incoming, type))
    |> Enum.map(& &1.id)
  end

  defp upstream_present?(record, incoming, type) do
    external_id = record.external_id

    Enum.any?(incoming, fn entry ->
      Normalize.entity_source_id(entry) == record.source_id or
        (is_binary(external_id) and incoming_external_id(entry, type) == external_id)
    end)
  end

  defp incoming_external_id(entry, :light), do: Identifiers.light_external_id(entry)
  defp incoming_external_id(entry, :group), do: Identifiers.group_external_id(entry)

  defp apply_selected_resolutions!(bridge, plan_lights, plan_groups) do
    disable_light_entries = resolution_entries(plan_lights, "disable")
    disable_group_entries = resolution_entries(plan_groups, "disable")
    delete_light_entries = resolution_entries(plan_lights, "delete")
    delete_group_entries = resolution_entries(plan_groups, "delete")

    validate_resolution_targets!(bridge, :light, disable_light_entries ++ delete_light_entries)
    validate_resolution_targets!(bridge, :group, disable_group_entries ++ delete_group_entries)

    disabled_light_ids = disable_lights!(bridge, entry_source_ids(disable_light_entries))
    disabled_group_ids = disable_groups!(bridge, entry_source_ids(disable_group_entries))
    deleted_group_ids = delete_groups!(bridge, entry_source_ids(delete_group_entries))
    deleted_light_ids = delete_lights!(bridge, entry_source_ids(delete_light_entries))

    remove_effects(:light, disabled_light_ids ++ deleted_light_ids) ++
      remove_effects(:group, disabled_group_ids ++ deleted_group_ids)
  end

  defp disable_lights!(_bridge, []), do: []

  defp disable_lights!(bridge, source_ids) do
    light_ids = light_ids_for_source_ids(bridge, source_ids)

    Repo.update_all(
      from(l in Light, where: l.bridge_id == ^bridge.id and l.source_id in ^source_ids),
      set: [enabled: false]
    )

    light_ids
  end

  defp disable_groups!(_bridge, []), do: []

  defp disable_groups!(bridge, source_ids) do
    group_ids = group_ids_for_source_ids(bridge, source_ids)

    Repo.update_all(
      from(g in Group, where: g.bridge_id == ^bridge.id and g.source_id in ^source_ids),
      set: [enabled: false]
    )

    group_ids
  end

  defp delete_groups!(_bridge, []), do: []

  defp delete_groups!(bridge, source_ids) do
    group_ids = group_ids_for_source_ids(bridge, source_ids)

    hidden_group_ids =
      Repo.all(
        from(g in Group,
          where: g.canonical_group_id in ^group_ids and g.enabled == false and is_nil(g.area_id),
          select: g.id
        )
      )

    all_group_ids = Enum.uniq(group_ids ++ hidden_group_ids)

    if all_group_ids != [] do
      Repo.delete_all(from(gl in GroupLight, where: gl.group_id in ^all_group_ids))
      Repo.delete_all(from(g in Group, where: g.id in ^all_group_ids))
    end

    all_group_ids
  end

  defp delete_lights!(_bridge, []), do: []

  defp delete_lights!(bridge, source_ids) do
    light_ids = light_ids_for_source_ids(bridge, source_ids)

    hidden_light_ids =
      Repo.all(
        from(l in Light,
          where: l.canonical_light_id in ^light_ids and l.enabled == false and is_nil(l.area_id),
          select: l.id
        )
      )

    all_light_ids = Enum.uniq(light_ids ++ hidden_light_ids)

    if all_light_ids != [] do
      # A group of this or another bridge that held one of these lights (a Home Assistant
      # group holding a hidden duplicate) loses that member; it is recorded again below.
      losing_members =
        Repo.all(
          from(gl in GroupLight,
            where: gl.light_id in ^all_light_ids,
            distinct: true,
            select: gl.group_id
          )
        )

      Repo.delete_all(from(scl in SceneComponentLight, where: scl.light_id in ^all_light_ids))
      Repo.delete_all(from(gl in GroupLight, where: gl.light_id in ^all_light_ids))
      Repo.delete_all(from(l in Light, where: l.id in ^all_light_ids))
      GroupCompleteness.record(losing_members)
    end

    all_light_ids
  end

  defp light_ids_for_source_ids(bridge, source_ids) do
    Repo.all(
      from(l in Light,
        where: l.bridge_id == ^bridge.id and l.source_id in ^source_ids,
        select: l.id
      )
    )
  end

  defp group_ids_for_source_ids(bridge, source_ids) do
    Repo.all(
      from(g in Group,
        where: g.bridge_id == ^bridge.id and g.source_id in ^source_ids,
        select: g.id
      )
    )
  end

  defp remove_effects(kind, ids) do
    ids
    |> Enum.uniq()
    |> Enum.map(&{:remove_entity, kind, &1})
  end

  defp resolution_entries(plan, resolution) do
    plan
    |> Enum.reduce([], fn {source_id, entry}, acc ->
      if match?(%{}, entry) and Normalize.resolution_of(entry) == resolution do
        normalized_source_id = Normalize.normalize_source_id(source_id)

        if is_binary(normalized_source_id) do
          [{normalized_source_id, entry} | acc]
        else
          acc
        end
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp entry_source_ids(entries), do: Enum.map(entries, fn {source_id, _entry} -> source_id end)

  defp validate_resolution_targets!(_bridge, _type, []), do: :ok

  defp validate_resolution_targets!(bridge, type, entries) do
    Enum.each(entries, fn {source_id, entry} ->
      expected_external_id = Normalize.fetch(entry, :expected_external_id)

      if not is_binary(expected_external_id) do
        Repo.rollback({:missing_expected_external_id, type, source_id})
      else
        case fetch_existing_for_resolution(bridge, type, source_id) do
          nil ->
            Repo.rollback({:stale_resolution, type, source_id})

          # A row imported before `external_id` existed is checked by its source ID, the
          # key the review recorded for it.
          record ->
            if (record.external_id || record.source_id) != expected_external_id do
              Repo.rollback({:stale_resolution, type, source_id})
            end
        end
      end
    end)
  end

  defp fetch_existing_for_resolution(bridge, :light, source_id) do
    Repo.get_by(Light, bridge_id: bridge.id, source_id: source_id)
  end

  defp fetch_existing_for_resolution(bridge, :group, source_id) do
    Repo.get_by(Group, bridge_id: bridge.id, source_id: source_id)
  end

  # The row apply refreshes for an incoming entity. An ambiguous match changes nothing
  # unless the review chose "same entity" for it, which refreshes the row holding its source
  # ID in place, and only where the identity rule allows it (`same_entity_allowed`, computed
  # once over every incoming entity). A "same entity" choice it does not allow, or with no
  # such row left, is stale.
  defp match_for_apply(existing, incoming, type, plan, same_entity_allowed) do
    source_id = Normalize.entity_source_id(incoming)
    same_entity? = resolution(plan, source_id) == "same_entity"

    case EntityMatch.match_existing(existing, incoming, type) do
      :ambiguous when same_entity? ->
        (MapSet.member?(same_entity_allowed, source_id) &&
           EntityMatch.source_id_match(existing, incoming)) ||
          Repo.rollback({:stale_resolution, type, source_id})

      nil when same_entity? ->
        Repo.rollback({:stale_resolution, type, source_id})

      match ->
        match
    end
  end

  defp resolution(plan, source_id) do
    case Normalize.fetch(plan, source_id) do
      %{} = entry -> Normalize.resolution_of(entry)
      _ -> nil
    end
  end

  defp selected?(plan, source_id) when is_binary(source_id) do
    plan |> Normalize.fetch(source_id) |> ReviewPlan.selected_entry?()
  end

  defp selected?(_plan, _source_id), do: false

  # A new entity is inserted only when the review wrote an entry for it: `ReimportPlan.build/3`
  # writes one for every new entity, and an entity it listed as existing has only `true`. An
  # entity with no row and no entry of its own was existing when the review was built, and
  # its row has since been deleted, so the review is stale.
  defp explicit_entry?(plan, source_id), do: match?(%{}, Normalize.fetch(plan, source_id))

  defp hidden_duplicate_resolution?(plan, source_id) do
    if is_binary(source_id) do
      case Normalize.fetch(plan, source_id) do
        %{} = entry ->
          Normalize.resolution_of(entry) == "import_hidden_duplicate"

        _ ->
          false
      end
    else
      false
    end
  end

  defp import_real_resolution?(plan, source_id) do
    if is_binary(source_id) do
      case Normalize.fetch(plan, source_id) do
        %{} = entry ->
          Normalize.resolution_of(entry) == "import_real"

        _ ->
          false
      end
    else
      false
    end
  end

  defp area_source_id(entity),
    do: entity |> Normalize.fetch(:area_source_id) |> Normalize.normalize_source_id()
end
