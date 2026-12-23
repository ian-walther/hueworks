defmodule Hueworks.EntitySettings do
  @moduledoc """
  Commit a light or group edit against the latest settings and calibration,
  then notify control and exports. The caller owns link and Area cascade rules.
  """

  alias Hueworks.Bridges
  alias Hueworks.Control.Recalibration
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.HomeKit
  alias Hueworks.Repo

  @export_fields ~w(name display_name enabled area_id canonical_light_id canonical_group_id
    ha_export_mode homekit_export_mode supports_color supports_temp supports_brightness)a

  @doc "Own the outermost commit so a rollback cannot leak control or export work."
  def transaction(write, bridge_id \\ nil) do
    cond do
      Repo.in_transaction?() -> {:error, :nested_settings_transaction}
      is_nil(bridge_id) -> Repo.transaction(write, mode: :immediate)
      true -> Bridges.catalog_transaction(bridge_id, write, mode: :immediate)
    end
  end

  def update(entity, expected, write) do
    with {:ok, {before, updated, affected}} <-
           transaction(fn -> commit(entity, expected, write) end, entity.bridge_id) do
      Recalibration.apply_changes([{before, updated}])

      if Map.take(before, @export_fields) != Map.take(updated, @export_fields) do
        Enum.each(affected.group_ids, &Export.refresh_group/1)
        Enum.each(affected.light_ids, &Export.refresh_light/1)
        HomeKit.reload()
      end

      {:ok, updated}
    end
  end

  defp commit(entity, expected, write) do
    current = Repo.reload(entity) || Repo.rollback(:not_found)

    if Enum.any?(expected, fn
         {:display_name, name} -> (name || entity.name) != (current.display_name || current.name)
         {key, value} -> Map.fetch!(current, key) != value
       end),
       do: Repo.rollback(:edit_conflict)

    before = Repo.preload(current, :extended_warm_profile)

    case write.(current) do
      {:ok, updated, affected} ->
        {before, Repo.preload(updated, :extended_warm_profile), affected}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end
end
