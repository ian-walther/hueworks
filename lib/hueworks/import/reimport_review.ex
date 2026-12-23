defmodule Hueworks.Import.ReimportReview do
  @moduledoc false

  alias Hueworks.Import.{
    EntityAttrs,
    EntityMatch,
    GroupCompleteness,
    GroupRequirements,
    Normalize,
    NormalizeJson,
    ReviewPlan
  }

  alias Hueworks.Util

  @bridge_fields [
    {:name, "Bridge name"},
    {:source_id, "Source ID"},
    {:external_id, "Stable identifier"},
    {:supports_brightness, "Brightness support"},
    {:supports_color, "Color support"},
    {:supports_temp, "Temperature support"},
    {:reported_min_kelvin, "Minimum Kelvin"},
    {:reported_max_kelvin, "Maximum Kelvin"},
    {:metadata, "Bridge metadata"}
  ]

  def build(bridge, normalized_import, reimport, plan, current_lights, current_groups, _areas) do
    incoming_lights = normalized_entries(normalized_import, :lights)
    incoming_groups = normalized_entries(normalized_import, :groups)
    statuses = reimport.statuses
    duplicates = for {id, :duplicate} <- statuses.lights, do: id
    requirements = GroupRequirements.resolve(normalized_import, plan, :reimport, duplicates)
    plan = requirements.plan

    light_items =
      build_items(
        bridge,
        :light,
        incoming_lights,
        current_lights,
        Normalize.fetch(statuses, :lights) || %{},
        {plan, Normalize.fetch(reimport, :plan)},
        normalized_import,
        requirements
      )

    group_items =
      build_items(
        bridge,
        :group,
        incoming_groups,
        current_groups,
        Normalize.fetch(statuses, :groups) || %{},
        {plan, Normalize.fetch(reimport, :plan)},
        normalized_import,
        requirements
      )

    items = light_items ++ group_items

    removed =
      items
      |> Enum.filter(&(&1.status == :missing and not &1.hidden_duplicate?))
      |> group_by_area(:current_area)

    existing_items = Enum.filter(items, &(&1.status == :existing))

    existing =
      existing_items
      |> group_by_area(:current_area)
      |> Enum.map(fn area_group ->
        area_items = area_group.items

        Map.merge(area_group, %{
          automatic_updates: Enum.filter(area_items, &(&1.changes != [])),
          membership_warnings: Enum.filter(area_items, &is_map(&1.membership_warning)),
          unchanged:
            Enum.filter(area_items, &(&1.changes == [] and is_nil(&1.membership_warning)))
        })
      end)

    new =
      items
      |> Enum.filter(&(&1.status in [:new, :duplicate, :ambiguous_identity]))
      |> group_by_area(:bridge_area)

    summary = %{
      removed: count_grouped(removed),
      existing: length(existing_items),
      new: count_grouped(new),
      automatic_updates: Enum.count(existing_items, &(&1.changes != [])),
      unchanged:
        Enum.count(existing_items, &(&1.changes == [] and is_nil(&1.membership_warning))),
      membership_warnings: Enum.count(existing_items, &is_map(&1.membership_warning)),
      hidden_duplicates: Enum.count(items, &(&1.status == :duplicate))
    }

    %{
      removed: removed,
      existing: existing,
      new: new,
      summary: summary,
      transaction: transaction_summary(items, summary)
    }
  end

  # One item per status the plan gave: incoming entities, and the stored rows the plan found
  # missing (`ReimportPlan.missing_entries/3`). A stored row the plan did not find missing
  # (an incoming entity matches it, holds its key, or holds its source ID) is not listed as
  # removed.
  defp build_items(
         bridge,
         type,
         incoming,
         current,
         statuses,
         {plan, reimport_plan},
         normalized_import,
         requirements
       ) do
    incoming_by_source = Map.new(incoming, &{Normalize.entity_source_id(&1), &1})
    bridge_areas = bridge_area_names(normalized_import)
    same_entity_allowed = EntityMatch.same_entity_allowed(current, incoming, type)

    Enum.map(statuses, fn {source_id, status} ->
      incoming_entry = Map.get(incoming_by_source, source_id)
      current_entry = match_current(current, incoming_entry, source_id, status, type)

      item = %{
        type: type,
        type_label: if(type == :light, do: "Light", else: "Group"),
        source_id: source_id,
        status: status,
        incoming: incoming_entry,
        current: current_entry,
        name: display_name(current_entry, incoming_entry, type),
        bridge_name: incoming_name(incoming_entry),
        current_area: current_area_name(current_entry),
        bridge_area: bridge_area_name(incoming_entry, bridge_areas),
        hidden_duplicate?: hidden_duplicate?(current_entry, type),
        resolution: ReviewPlan.entity_resolution(plan, plural(type), source_id),
        selected?: ReviewPlan.selected?(plan, plural(type), source_id),
        target_area_id: ReviewPlan.entity_target_area(plan, plural(type), source_id),
        changes: bridge_changes(bridge, current_entry, incoming_entry, type),
        same_entity_allowed?: MapSet.member?(same_entity_allowed, source_id),
        old_row_deletable?:
          status == :ambiguous_identity and is_map(current_entry) and
            old_row_key?(reimport_plan, type, source_id),
        membership_warning: nil,
        required_by:
          if(type == :light, do: Map.get(requirements.required_by, source_id, []), else: []),
        dependencies: []
      }

      maybe_add_membership(item, requirements)
    end)
  end

  # "Delete old light"/"Delete old group" is offered for an ambiguous item when the plan
  # recorded the key of the stored row holding its source ID (`ReimportPlan`), which apply
  # checks before it deletes that row.
  defp old_row_key?(reimport_plan, type, source_id) do
    reimport_plan
    |> Normalize.fetch(plural(type))
    |> Kernel.||(%{})
    |> Normalize.fetch(source_id)
    |> case do
      %{} = entry -> is_binary(Normalize.fetch(entry, :expected_external_id))
      _other -> false
    end
  end

  defp match_current(current, incoming, source_id, status, type)
       when status in [:existing, :ambiguous_identity] and is_map(incoming) do
    case EntityMatch.match_existing(current, incoming, type) do
      record when is_map(record) -> record
      _ -> Enum.find(current, &(&1.source_id == source_id))
    end
  end

  defp match_current(current, _incoming, source_id, :missing, _type),
    do: Enum.find(current, &(&1.source_id == source_id))

  defp match_current(_current, _incoming, _source_id, _status, _type), do: nil

  defp bridge_changes(_bridge, nil, _incoming, _type), do: []
  defp bridge_changes(_bridge, _current, nil, _type), do: []

  defp bridge_changes(bridge, current, incoming, type) do
    attrs =
      case type do
        :light -> EntityAttrs.light_attrs(bridge, incoming)
        :group -> EntityAttrs.group_attrs(bridge, incoming)
      end

    Enum.flat_map(@bridge_fields, fn {field, label} ->
      current_value = current |> Map.get(field) |> review_value(field)
      bridge_value = attrs |> Map.get(field) |> review_value(field)

      if comparable_value(current_value) == comparable_value(bridge_value) do
        []
      else
        [%{field: field, label: label, current: current_value, bridge: bridge_value}]
      end
    end)
  end

  defp maybe_add_membership(%{type: :group, source_id: id} = item, requirements) do
    case {requirements.unavailable[id], requirements.members[id]} do
      {[_ | _] = missing, _} ->
        %{item | membership_warning: %{unresolved_source_ids: missing}}

      {nil, members} when is_list(members) and item.status == :existing ->
        current = item.current.lights |> Enum.map(& &1.source_id) |> Enum.sort()
        incoming = Enum.sort(members)

        if current == incoming do
          item
        else
          change = %{
            field: :membership,
            label: "Group membership",
            current: current,
            bridge: incoming
          }

          %{item | changes: item.changes ++ [change]}
        end

      _ ->
        item
    end
  end

  defp maybe_add_membership(item, _requirements), do: item

  defp group_by_area(items, field) do
    items
    |> Enum.group_by(&Map.fetch!(&1, field))
    |> Enum.map(fn {area, area_items} ->
      %{area: area, items: Enum.sort_by(area_items, &{&1.type_label, &1.name})}
    end)
    |> Enum.sort_by(fn %{area: area} -> if area == "Unassigned", do: "~~~", else: area end)
  end

  defp transaction_summary(items, summary) do
    import_count =
      Enum.count(items, fn item ->
        item.status in [:new, :duplicate] and is_nil(item.membership_warning) and item.selected?
      end)

    disable_count = Enum.count(items, &(&1.status == :missing and &1.resolution == "disable"))

    delete_count =
      Enum.count(
        items,
        &(&1.status in [:missing, :ambiguous_identity] and &1.resolution == "delete")
      )

    %{
      import: import_count,
      disable: disable_count,
      delete: delete_count,
      automatic_updates: summary.automatic_updates,
      membership_warnings: summary.membership_warnings
    }
  end

  defp bridge_area_names(normalized) do
    normalized
    |> normalized_entries(:areas)
    |> Map.new(fn area ->
      {Normalize.entity_source_id(area), Normalize.fetch(area, :name) || "Unassigned"}
    end)
  end

  defp bridge_area_name(nil, _area_names), do: "Unassigned"

  defp bridge_area_name(entry, area_names) do
    entry
    |> Normalize.fetch(:area_source_id)
    |> Normalize.normalize_source_id()
    |> then(&Map.get(area_names, &1, "Unassigned"))
  end

  defp current_area_name(%{area: area}) when is_map(area), do: Util.display_name(area)
  defp current_area_name(_record), do: "Unassigned"

  defp display_name(record, _incoming, _type) when is_map(record), do: Util.display_name(record)
  defp display_name(_record, incoming, type), do: incoming_name(incoming) || default_name(type)

  defp incoming_name(nil), do: nil
  defp incoming_name(entry), do: Normalize.fetch(entry, :name)

  defp default_name(:light), do: "Light"
  defp default_name(:group), do: "Group"

  defp hidden_duplicate?(nil, _type), do: false

  defp hidden_duplicate?(record, :light),
    do: is_integer(record.canonical_light_id) and !record.enabled

  defp hidden_duplicate?(record, :group),
    do: is_integer(record.canonical_group_id) and !record.enabled

  defp count_grouped(groups), do: Enum.sum(Enum.map(groups, &length(&1.items)))

  # Local availability flags are not bridge facts.
  defp review_value(%{} = metadata, :metadata), do: GroupCompleteness.bridge_metadata(metadata)
  defp review_value(value, _field), do: value

  defp comparable_value(value) when is_map(value), do: NormalizeJson.to_map(value)
  defp comparable_value(value), do: value

  defp normalized_entries(normalized, key), do: Normalize.fetch(normalized, key) || []

  defp plural(:light), do: :lights
  defp plural(:group), do: :groups
end
