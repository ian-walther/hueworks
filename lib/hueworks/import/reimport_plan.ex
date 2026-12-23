defmodule Hueworks.Import.ReimportPlan do
  @moduledoc false

  alias Hueworks.Import.{
    Duplicates,
    EntityMatch,
    Identifiers,
    Normalize,
    NormalizeJson,
    SpaceMappings
  }

  alias Hueworks.Util

  def build(normalized_import, normalized_db, areas) do
    normalized_import = NormalizeJson.to_map(normalized_import)
    normalized_db = NormalizeJson.to_map(normalized_db)
    import_areas = Normalize.fetch(normalized_import, :areas) || []

    import_lights =
      normalized_import
      |> Normalize.fetch(:lights)
      |> Kernel.||([])
      |> Duplicates.reject_hueworks_exported()

    import_groups =
      normalized_import
      |> Normalize.fetch(:groups)
      |> Kernel.||([])
      |> Duplicates.reject_hueworks_exported()

    db_lights = db_records(normalized_db, :lights, :light)
    db_groups = db_records(normalized_db, :groups, :group)

    light_matches = match_map(import_lights, db_lights, :light)
    group_matches = match_map(import_groups, db_groups, :group)
    duplicate_light_targets = Duplicates.light_targets(import_lights)

    light_canonical_targets =
      duplicate_light_targets
      |> Map.merge(
        normalized_db
        |> bridge_id()
        |> Duplicates.existing_light_canonical_targets(import_lights)
      )

    duplicate_group_targets = duplicate_group_targets(import_groups, light_canonical_targets)

    claimed_lights = claimed_row_ids(db_lights, import_lights, :light)
    claimed_groups = claimed_row_ids(db_groups, import_groups, :group)
    missing_lights = missing_entries(db_lights, import_lights, :light, claimed_lights)
    missing_groups = missing_entries(db_groups, import_groups, :group, claimed_groups)

    placements = SpaceMappings.saved_placements(normalized_import)

    spaces =
      %{areas: build_area_plan(import_areas, areas, placements), external_space_mappings: %{}}
      |> SpaceMappings.apply_plan_defaults(normalized_import, placements)

    statuses = %{
      areas: %{},
      lights: status_map(import_lights, missing_lights, light_matches, duplicate_light_targets),
      groups: status_map(import_groups, missing_groups, group_matches, duplicate_group_targets)
    }

    plan =
      %{
        areas: spaces.areas,
        external_space_mappings: spaces.external_space_mappings,
        lights:
          build_selection(
            import_lights,
            light_matches,
            duplicate_light_targets,
            :light,
            {spaces.areas, placements},
            {db_lights, claimed_lights}
          )
          |> add_missing_selection(missing_lights),
        groups:
          build_selection(
            import_groups,
            group_matches,
            duplicate_group_targets,
            :group,
            {spaces.areas, placements},
            {db_groups, claimed_groups}
          )
          |> add_missing_selection(missing_groups)
      }

    merged_normalized =
      normalized_import
      |> Map.put("lights", import_lights ++ Enum.map(missing_lights, & &1.entry))
      |> Map.put("groups", import_groups ++ Enum.map(missing_groups, & &1.entry))

    %{plan: plan, normalized: NormalizeJson.to_map(merged_normalized), statuses: statuses}
  end

  defp build_area_plan(import_areas, areas, placements) do
    area_lookup = Map.new(areas, &{Util.normalize_area_name(&1.name), &1.id})

    for area <- import_areas,
        source_id = Normalize.entity_source_id(area),
        is_binary(source_id),
        into: %{} do
      name = Normalize.fetch(area, :name) || "Area"
      normalized_name = Normalize.fetch(area, :normalized_name) || Util.normalize_area_name(name)

      # A name match must not promote a saved Floor choice to a direct Area mapping.
      parent = {Normalize.fetch(area, :parent_kind), Normalize.fetch(area, :parent_external_id)}
      match = unless is_integer(placements[parent]), do: Map.get(area_lookup, normalized_name)

      default =
        case match do
          nil -> %{"action" => "skip", "target_area_id" => nil}
          id -> %{"action" => "merge", "target_area_id" => Integer.to_string(id)}
        end

      {source_id, Map.put(default, "name", name)}
    end
  end

  defp build_selection(
         import_entries,
         matches,
         duplicate_targets,
         type,
         destinations,
         rows
       ) do
    import_entries
    |> Enum.reduce(%{}, fn entry, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(entry, :source_id))
      external_id = external_id(entry, type)

      if is_binary(source_id) and is_binary(external_id) do
        value =
          cond do
            Map.get(matches, source_id) == :ambiguous ->
              ambiguous_selection(rows, source_id)

            Map.get(matches, source_id) == :matched ->
              true

            Map.has_key?(duplicate_targets, source_id) ->
              %{"selected" => true, "resolution" => "import_hidden_duplicate"}

            true ->
              new_entity_selection(entry, destinations)
          end

        Map.put(acc, source_id, value)
      else
        acc
      end
    end)
  end

  # The key a destructive resolution checks against the stored row: its `external_id`, or its
  # source ID for a row imported before `external_id` existed.
  defp expected_key(record), do: record.external_id || record.source_id

  # An ambiguous entity is kept separate by default. When a stored row holds its source ID
  # and no other incoming entity matches that row, the entry carries the row's key, so the
  # review can offer to delete the old row ("Delete old light") through the same checked
  # delete as a removed row; the incoming entity is then new on the next reimport.
  defp ambiguous_selection({records, claimed_ids}, source_id) do
    selection = %{"selected" => false, "resolution" => "keep_separate"}

    case Enum.find(records, &(&1.source_id == source_id)) do
      %{id: id} = record ->
        if MapSet.member?(claimed_ids, id),
          do: selection,
          else: Map.put(selection, "expected_external_id", expected_key(record))

      nil ->
        selection
    end
  end

  defp new_entity_selection(entry, {area_plan, placements}) do
    source_id = entry |> Normalize.fetch(:area_source_id) |> Normalize.normalize_source_id()

    target =
      get_in(area_plan, [source_id, "target_area_id"]) ||
        SpaceMappings.destination_from_mappings(entry, placements)

    %{
      "selected" => false,
      "resolution" => "do_not_import",
      "target_area_id" => if(target, do: to_string(target), else: "unassigned")
    }
  end

  defp add_missing_selection(selection, missing_records) do
    Enum.reduce(missing_records, selection, fn record, acc ->
      if is_binary(record.source_id) do
        Map.put_new(acc, record.source_id, %{
          "selected" => false,
          "resolution" => "keep",
          "expected_external_id" => expected_key(record)
        })
      else
        acc
      end
    end)
  end

  defp status_map(import_entries, missing_entries, matches, duplicate_targets) do
    import_entries
    |> Enum.reduce(%{}, fn entry, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(entry, :source_id))
      status = import_status(source_id, Map.get(matches, source_id), duplicate_targets)

      if is_binary(source_id), do: Map.put(acc, source_id, status), else: acc
    end)
    |> then(fn acc ->
      Enum.reduce(missing_entries, acc, fn record, inner ->
        if is_binary(record.source_id),
          do: Map.put_new(inner, record.source_id, :missing),
          else: inner
      end)
    end)
  end

  defp import_status(source_id, match, duplicate_targets) do
    cond do
      is_binary(source_id) and match == :ambiguous -> :ambiguous_identity
      match == :matched -> :existing
      is_binary(source_id) and Map.has_key?(duplicate_targets, source_id) -> :duplicate
      true -> :new
    end
  end

  # The bridge's stored rows as plan, review, and apply all match them: by the rows' own
  # `id`, `source_id`, `external_id`, and `metadata` columns, which `NormalizeFromDb` puts
  # under `rows` (rows with no stored `normalized_json` included). A plan built from cached
  # entries alone, with no `rows`, derives the records from those entries.
  defp db_records(normalized_db, key, type) do
    case normalized_db |> Normalize.fetch(:rows) |> Normalize.fetch(key) do
      rows when is_list(rows) ->
        Enum.map(rows, fn row ->
          %{
            id: Normalize.fetch(row, :id),
            source_id: Normalize.normalize_source_id(Normalize.fetch(row, :source_id)),
            external_id: Normalize.fetch(row, :external_id),
            metadata: Normalize.fetch(row, :metadata) || %{},
            entry: Normalize.fetch(row, :entry)
          }
        end)

      _no_rows ->
        normalized_db
        |> Normalize.fetch(key)
        |> Kernel.||([])
        |> Enum.with_index()
        |> Enum.map(fn {entry, index} ->
          %{
            id: {:entry, index},
            source_id: Normalize.normalize_source_id(Normalize.fetch(entry, :source_id)),
            external_id: external_id(entry, type),
            metadata: Normalize.fetch(entry, :metadata) || %{},
            entry: entry
          }
        end)
    end
  end

  # How each incoming entity matches the bridge's stored rows, by `EntityMatch` (the rule
  # review and apply use too): `:matched`, `:ambiguous`, or `nil`, keyed by source ID.
  defp match_map(import_entries, records, type) do
    Enum.reduce(import_entries, %{}, fn entry, acc ->
      case Normalize.entity_source_id(entry) do
        nil ->
          acc

        source_id ->
          match =
            case EntityMatch.match_existing(records, entry, type) do
              :ambiguous -> :ambiguous
              %{} -> :matched
              nil -> nil
            end

          Map.put(acc, source_id, match)
      end
    end)
  end

  defp duplicate_group_targets(import_groups, duplicate_light_targets) do
    Enum.reduce(import_groups, %{}, fn group, acc ->
      source_id = Normalize.normalize_source_id(Normalize.fetch(group, :source_id))

      case Duplicates.group_target(group, duplicate_light_targets) do
        group_id when is_binary(source_id) and is_integer(group_id) ->
          Map.put(acc, source_id, group_id)

        _ ->
          acc
      end
    end)
  end

  # A stored row is missing when no incoming entity matches it, holds its stable key, or
  # holds its source ID. A row whose source ID an incoming entity holds is that entity's
  # match, or the ambiguous candidate the review shows under it.
  defp missing_entries(records, import_entries, type, matched_ids) do
    import_ids = external_id_set(import_entries, type)
    import_source_ids = import_entries |> Enum.map(&Normalize.entity_source_id/1) |> MapSet.new()

    Enum.reject(records, fn record ->
      MapSet.member?(matched_ids, record.id) or
        MapSet.member?(import_ids, record.external_id) or
        MapSet.member?(import_source_ids, record.source_id)
    end)
  end

  # The stored rows some incoming entity matches (`EntityMatch.match_existing/3`).
  defp claimed_row_ids(records, import_entries, type) do
    import_entries
    |> Enum.flat_map(fn entry ->
      case EntityMatch.match_existing(records, entry, type) do
        %{id: id} -> [id]
        _other -> []
      end
    end)
    |> MapSet.new()
  end

  defp external_id_set(entries, type) do
    entries
    |> Enum.reduce(MapSet.new(), fn entry, acc ->
      case external_id(entry, type) do
        nil -> acc
        id -> MapSet.put(acc, id)
      end
    end)
  end

  defp external_id(entry, :light), do: Identifiers.light_external_id(entry)
  defp external_id(entry, :group), do: Identifiers.group_external_id(entry)

  defp bridge_id(normalized_db) do
    normalized_db
    |> Normalize.fetch(:bridge)
    |> Kernel.||(%{})
    |> Normalize.fetch(:id)
    |> Util.parse_optional_integer()
  end
end
