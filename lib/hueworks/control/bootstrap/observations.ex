defmodule Hueworks.Control.Bootstrap.Observations do
  @moduledoc false

  alias Hueworks.Control.{GroupState, State}

  def capture(indexes) do
    %{
      indexes: indexes,
      lights: capture(:light, indexes.lights),
      groups: capture(:group, indexes.groups),
      changed_groups: MapSet.new(),
      reports: %{}
    }
  end

  def light(snapshot, {entity, version}, attrs) when map_size(attrs) > 0 do
    case State.put_if_unobserved_since(:light, entity.id, attrs, version) do
      {:ok, _} ->
        keys = Map.get(snapshot.indexes.groups_by_light, entity.id, [])
        %{snapshot | changed_groups: Enum.into(keys, snapshot.changed_groups)}

      :superseded ->
        snapshot
    end
  end

  def light(snapshot, _entry, _attrs), do: snapshot

  # Publish once per group, after its members. Only a direct frame can
  # supersede a snapshot report; each member has its own freshness check.
  def group(snapshot, key, attrs) when map_size(attrs) > 0 and is_map_key(snapshot.groups, key) do
    %{snapshot | reports: Map.put_new(snapshot.reports, key, attrs)}
  end

  def group(snapshot, _key, _attrs), do: snapshot

  def finish(snapshot) do
    # A group-only snapshot can still have members already observed on a
    # different bridge. Fill its gaps the same way a live group report does.
    snapshot.reports
    |> Map.keys()
    |> Enum.into(snapshot.changed_groups)
    |> Enum.each(fn key ->
      case Map.fetch(snapshot.reports, key) do
        :error ->
          GroupState.refresh_group(snapshot.indexes, key)

        {:ok, report} ->
          {_group, version} = Map.fetch!(snapshot.groups, key)

          GroupState.refresh_group(snapshot.indexes, key,
            report_version: version,
            report: report,
            members_changed: MapSet.member?(snapshot.changed_groups, key)
          )
      end
    end)
  end

  defp capture(type, entities) do
    Map.new(entities, fn {source_id, entity} ->
      {source_id, {entity, State.report_version(type, entity.id)}}
    end)
  end
end
