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

  def light(snapshot, {entity, _} = entry, attrs) do
    case put(:light, entry, attrs) do
      {:ok, _} ->
        keys = Map.get(snapshot.indexes.groups_by_light, entity.id, [])
        %{snapshot | changed_groups: Enum.into(keys, snapshot.changed_groups)}

      _ ->
        snapshot
    end
  end

  # Publish once per group, after its members. Only a direct frame can
  # supersede a snapshot report; each member has its own freshness check.
  def group(snapshot, key, attrs) when map_size(attrs) > 0 do
    %{snapshot | reports: Map.put_new(snapshot.reports, key, attrs)}
  end

  def group(snapshot, _key, _attrs), do: snapshot

  def finish(snapshot) do
    Enum.each(snapshot.changed_groups, fn key ->
      case Map.fetch(snapshot.reports, key) do
        :error ->
          GroupState.refresh_group(snapshot.indexes, key)

        {:ok, report} ->
          {_group, version} = Map.fetch!(snapshot.groups, key)
          GroupState.refresh_group(snapshot.indexes, key, report_version: version, report: report)
      end
    end)

    snapshot.reports
    |> Map.drop(MapSet.to_list(snapshot.changed_groups))
    |> Enum.each(fn {key, report} ->
      if entry = snapshot.groups[key], do: put(:group, entry, report)
    end)
  end

  defp capture(type, entities) do
    Map.new(entities, fn {source_id, entity} ->
      {source_id, {entity, State.report_version(type, entity.id)}}
    end)
  end

  # A snapshot request can finish after a newer stream event. Do not replace
  # that observation with an older HTTP/MQTT snapshot.
  defp put(type, {entity, version}, attrs) when map_size(attrs) > 0 do
    State.put_if_unobserved_since(type, entity.id, attrs, version)
  end

  defp put(_type, _entry, _attrs), do: :ok
end
