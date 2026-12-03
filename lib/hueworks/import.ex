defmodule Hueworks.Import do
  @moduledoc """
  Import review orchestration.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Bridges
  alias Hueworks.DomainEvents
  alias Hueworks.Import.{Materialize, Normalize}
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, Bridge, BridgeImport}
  alias Hueworks.Util

  def apply_review(%Bridge{} = bridge, %BridgeImport{} = bridge_import, normalized, plan) do
    if Repo.in_transaction?() do
      {:error, :nested_import_transaction}
    else
      commit_review(bridge, bridge_import, normalized, plan)
    end
  end

  defp commit_review(bridge, bridge_import, normalized, plan) do
    result =
      Repo.transaction(fn ->
        with :ok <- validate_area_targets(plan),
             {:ok, reviewed} <- update_review_blob(bridge_import, plan),
             :ok <- Materialize.materialize(bridge, normalized, plan),
             {:ok, applied} <- mark_applied(reviewed),
             {:ok, updated_bridge} <- mark_bridge_complete(bridge) do
          %{
            bridge_import: applied,
            bridge: updated_bridge,
            summary: Bridges.import_summary(updated_bridge, plan)
          }
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, %{bridge_import: applied} = applied_review} ->
        DomainEvents.bridge_import_applied(applied.bridge_id)
        Bridges.prune_imports_for_bridge(applied.bridge_id)
        {:ok, applied_review}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Every Area a selected light or group, or a source-space mapping, is sent to must still
  # exist; one deleted since the review was built makes the review stale. A merge target in
  # the area plan is not checked: Import.Areas.upsert/2 tolerates a deleted one. Non-numeric
  # entity targets ("unassigned", "bridge_area") are not Area IDs.
  defp validate_area_targets(plan) do
    targets =
      entity_area_targets(plan, :lights, :light) ++
        entity_area_targets(plan, :groups, :group) ++ space_mapping_area_targets(plan)

    existing =
      targets
      |> Enum.map(fn {area_id, _type, _source_id} -> area_id end)
      |> Enum.uniq()
      |> then(&Repo.all(from(a in Area, where: a.id in ^&1, select: a.id)))
      |> MapSet.new()

    targets
    |> Enum.find(fn {area_id, _type, _source_id} -> not MapSet.member?(existing, area_id) end)
    |> case do
      nil -> :ok
      {_area_id, type, source_id} -> {:error, {:stale_resolution, type, source_id}}
    end
  end

  defp entity_area_targets(plan, key, type) do
    plan
    |> Normalize.fetch(key)
    |> Normalize.normalize_map()
    |> Enum.flat_map(fn
      {source_id, %{} = entry} ->
        area_id = entry |> Normalize.fetch(:target_area_id) |> Util.parse_optional_integer()

        if is_integer(area_id) and Normalize.fetch(entry, :selected) != false,
          do: [{area_id, type, Normalize.normalize_source_id(source_id)}],
          else: []

      _other ->
        []
    end)
  end

  defp space_mapping_area_targets(plan) do
    plan
    |> Normalize.fetch(:external_space_mappings)
    |> Normalize.normalize_map()
    |> Enum.flat_map(fn {_key, entry} ->
      area_id = entry |> Normalize.fetch(:target_area_id) |> Util.parse_optional_integer()

      if is_integer(area_id) and Normalize.fetch(entry, :action) == "map",
        do: [
          {area_id, :external_space,
           "#{Normalize.fetch(entry, :kind)}:#{Normalize.fetch(entry, :external_id)}"}
        ],
        else: []
    end)
  end

  defp update_review_blob(bridge_import, plan) do
    bridge_import
    |> BridgeImport.changeset(%{review_blob: plan, status: :reviewed})
    |> Repo.update(stale_error_field: :review_blob)
  end

  defp mark_applied(bridge_import) do
    bridge_import
    |> BridgeImport.changeset(%{status: :applied})
    |> Repo.update(stale_error_field: :status)
  end

  defp mark_bridge_complete(bridge) do
    bridge
    |> Bridge.changeset(%{import_complete: true})
    |> Repo.update(stale_error_field: :import_complete)
  end
end
