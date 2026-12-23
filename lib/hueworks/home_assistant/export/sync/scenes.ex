defmodule Hueworks.HomeAssistant.Export.Sync.Scenes do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Publisher
  alias Hueworks.HomeAssistant.Export.Config

  def publish_all(publish_fun, config) when is_function(publish_fun, 3) do
    if Config.export_enabled?(config) and Config.scenes_enabled?(config) do
      Entities.list_exportable_scenes()
      |> Enum.each(fn scene ->
        :ok = Publisher.publish_scene_payloads(publish_fun, scene, config)
      end)
    end

    :ok
  end

  def publish_area(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    if Config.export_enabled?(config) and Config.scenes_enabled?(config) do
      Entities.list_exportable_scenes_for_area(area_id)
      |> Enum.each(fn scene ->
        :ok = Publisher.publish_scene_payloads(publish_fun, scene, config)
      end)
    end

    :ok
  end

  def publish_one(publish_fun, scene_id, config)
      when is_function(publish_fun, 3) and is_integer(scene_id) do
    if Config.export_enabled?(config) and Config.scenes_enabled?(config) do
      if scene = Entities.exportable_scene(scene_id) do
        :ok = Publisher.publish_scene_payloads(publish_fun, scene, config)
      end
    end

    :ok
  end

  def unpublish_one(publish_fun, scene_id, config)
      when is_function(publish_fun, 3) and is_integer(scene_id) do
    if Config.export_enabled?(config) and Config.scenes_enabled?(config) do
      :ok = Publisher.unpublish_scene_payloads(publish_fun, scene_id, config)
    end

    :ok
  end

  def unpublish_all(publish_fun, config) when is_function(publish_fun, 3) do
    Entities.list_exportable_scenes()
    |> Enum.each(fn scene ->
      :ok = Publisher.unpublish_scene_payloads(publish_fun, scene.id, config)
    end)

    :ok
  end
end
