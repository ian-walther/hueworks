defmodule Hueworks.HomeAssistant.Export.Sync.PresenceInputs do
  @moduledoc false

  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Publisher
  alias Hueworks.HomeAssistant.Export.Config

  def publish_all(publish_fun, config) when is_function(publish_fun, 3) do
    if Config.export_enabled?(config) do
      Entities.list_presence_inputs()
      |> Enum.each(fn input ->
        :ok = Publisher.publish_presence_input_payloads(publish_fun, input, config)
      end)
    end

    :ok
  end

  def publish_area(publish_fun, area_id, config)
      when is_function(publish_fun, 3) and is_integer(area_id) do
    if Config.export_enabled?(config) do
      Entities.list_presence_inputs_for_area(area_id)
      |> Enum.each(fn input ->
        :ok = Publisher.publish_presence_input_payloads(publish_fun, input, config)
      end)
    end

    :ok
  end

  def publish_one(publish_fun, input_id, config)
      when is_function(publish_fun, 3) and is_integer(input_id) do
    if Config.export_enabled?(config) do
      Publisher.publish_presence_input_payloads(
        publish_fun,
        Entities.fetch_presence_input(input_id),
        config
      )
    else
      :ok
    end
  end

  # Every input that a sync publishes, for when the export as a whole goes off.
  def unpublish_all(publish_fun, config) when is_function(publish_fun, 3) do
    Entities.list_presence_inputs()
    |> Enum.each(fn input ->
      :ok = Publisher.unpublish_presence_input_payloads(publish_fun, input.id, config)
    end)
  end

  def unpublish_one(publish_fun, input_id, config)
      when is_function(publish_fun, 3) and is_integer(input_id) do
    if Config.export_enabled?(config) do
      Publisher.unpublish_presence_input_payloads(publish_fun, input_id, config)
    else
      :ok
    end
  end
end
