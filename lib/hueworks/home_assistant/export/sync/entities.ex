defmodule Hueworks.HomeAssistant.Export.Sync.Entities do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Publisher
  alias Hueworks.HomeAssistant.Export.Config

  def publish_all(publish_fun, config) when is_function(publish_fun, 3) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      publish_each(publish_fun, :light, Entities.list_exportable_lights(), config)
      publish_each(publish_fun, :group, Entities.list_exportable_groups(), config)
    end

    :ok
  end

  def publish_area(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      publish_each(publish_fun, :light, Entities.list_exportable_lights_for_area(area_id), config)
      publish_each(publish_fun, :group, Entities.list_exportable_groups_for_area(area_id), config)
    end

    :ok
  end

  def publish_one(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      entity = Entities.fetch_entity(kind, id)

      # A row that stopped being exportable (disabled, linked, or set to none) is removed.
      if Entities.exportable?(entity) do
        Publisher.sync_entity_payloads(publish_fun, kind, entity, config)
      else
        Publisher.unpublish_entity_payloads(publish_fun, kind, id, config)
      end
    else
      :ok
    end
  end

  @doc """
  For a state report: publishes an exported light or group and does nothing for one that is
  not exported. Its removal from Home Assistant happens once, when the change that made it
  not exported is saved (`publish_one/4`), not on every report.
  """
  def publish_exported(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      entity = Entities.fetch_entity(kind, id)

      if Entities.exportable?(entity) do
        Publisher.sync_entity_payloads(publish_fun, kind, entity, config)
      else
        :ok
      end
    else
      :ok
    end
  end

  def publish_groups_for_light(publish_fun, light_id, config)
      when is_function(publish_fun, 3) and is_integer(light_id) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      publish_each(
        publish_fun,
        :group,
        Entities.list_exportable_groups_for_light(light_id),
        config
      )
    end

    :ok
  end

  def unpublish_one(publish_fun, kind, id, config)
      when is_function(publish_fun, 3) and kind in [:light, :group] and is_integer(id) do
    if Config.export_enabled?(config) and Config.lights_enabled?(config) do
      Publisher.unpublish_entity_payloads(publish_fun, kind, id, config)
    else
      :ok
    end
  end

  def unpublish_all(publish_fun, config) when is_function(publish_fun, 3) do
    Entities.list_controllable_light_ids()
    |> Enum.each(fn light_id ->
      :ok = Publisher.unpublish_entity_payloads(publish_fun, :light, light_id, config)
    end)

    Entities.list_controllable_group_ids()
    |> Enum.each(fn group_id ->
      :ok = Publisher.unpublish_entity_payloads(publish_fun, :group, group_id, config)
    end)

    :ok
  end

  defp publish_each(publish_fun, kind, entities, config) do
    entities
    |> Enum.each(fn entity ->
      :ok = Publisher.sync_entity_payloads(publish_fun, kind, entity, config)
    end)
  end
end
