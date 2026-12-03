defmodule Hueworks.Import.NormalizeFromDb do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Import.Normalize
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Bridge, Group, GroupLight, Light}

  def normalize(%Bridge{} = bridge) do
    lights =
      Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, select: l.normalized_json))
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize_cached_entry/1)

    groups =
      Repo.all(from(g in Group, where: g.bridge_id == ^bridge.id, select: g.normalized_json))
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize_cached_entry/1)

    memberships = %{
      group_lights: group_lights(bridge.id),
      area_groups: [],
      area_lights: []
    }

    %{
      schema_version: Normalize.schema_version(),
      rows: %{lights: rows(Light, bridge.id), groups: rows(Group, bridge.id)},
      bridge: %{
        id: bridge.id,
        type: bridge.type,
        name: bridge.name,
        host: bridge.host
      },
      normalized_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      external_spaces: [],
      areas: [],
      groups: groups,
      lights: lights,
      memberships: memberships
    }
  end

  # Every stored row of the bridge as the reimport plan matches it: by its own `source_id`
  # and `external_id` columns, the way review and apply do, including rows imported before
  # `normalized_json` existed (they hold NULL there). `entry` is the stored normalized entry,
  # or one built from the columns when there is none, for the details of a removed row.
  defp rows(schema, bridge_id) do
    Repo.all(
      from(r in schema,
        where: r.bridge_id == ^bridge_id,
        order_by: [asc: r.id],
        select: %{
          id: r.id,
          source: r.source,
          source_id: r.source_id,
          external_id: r.external_id,
          name: r.name,
          metadata: r.metadata,
          normalized_json: r.normalized_json
        }
      )
    )
    |> Enum.map(fn row ->
      %{
        id: row.id,
        source_id: row.source_id,
        external_id: row.external_id,
        metadata: row.metadata || %{},
        entry: row_entry(row)
      }
    end)
  end

  defp row_entry(%{normalized_json: json}) when is_map(json), do: normalize_cached_entry(json)

  defp row_entry(row) do
    %{
      "source" => row.source && Atom.to_string(row.source),
      "source_id" => row.source_id,
      "name" => row.name,
      "metadata" => row.metadata || %{}
    }
  end

  defp group_lights(bridge_id) do
    Repo.all(
      from(gl in GroupLight,
        join: g in Group,
        on: g.id == gl.group_id,
        join: l in Light,
        on: l.id == gl.light_id,
        where: g.bridge_id == ^bridge_id and l.bridge_id == ^bridge_id,
        select: {g.normalized_json, l.normalized_json}
      )
    )
    |> Enum.reduce([], fn {group_json, light_json}, acc ->
      group_id = get_source_id(group_json)
      light_id = get_source_id(light_json)

      if is_binary(group_id) and is_binary(light_id) do
        [%{group_source_id: group_id, light_source_id: light_id} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp get_source_id(%{"source_id" => source_id}) when is_binary(source_id), do: source_id
  defp get_source_id(_value), do: nil

  defp normalize_cached_entry(entry) do
    entry
    |> normalize_cached_capabilities("capabilities")
    |> normalize_cached_capabilities(:capabilities)
  end

  defp normalize_cached_capabilities(entry, key) do
    case Map.fetch(entry, key) do
      {:ok, capabilities} ->
        Map.put(entry, key, Normalize.normalize_cached_capabilities(capabilities))

      :error ->
        entry
    end
  end
end
