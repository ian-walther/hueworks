defmodule Hueworks.Areas do
  @moduledoc """
  Query helpers for areas.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.HomeAssistant.Export, as: HomeAssistantExport
  alias Hueworks.HomeAssistant.Export.Entities, as: ExportEntities
  alias Hueworks.HomeKit
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, PresenceInput, Scene}

  def list_areas do
    Repo.all(from(r in Area, order_by: [asc: r.name]))
  end

  def list_areas_with_scenes do
    list_areas() |> Repo.preload(:scenes)
  end

  def list_areas_with_children do
    Repo.all(from(r in Area, order_by: [asc: r.name]))
    |> Repo.preload([:groups, :lights, :scenes, :presence_inputs])
  end

  def get_area(id), do: Repo.get(Area, id)

  @doc """
  The Area a create under `name` would clash with, if any: the lowest-ID Area whose stored
  name equals the trimmed name, else the lowest-ID Area that shows it (`display_name`).
  Area names are unique by the name people see, so a caller that would create an Area can
  reuse this one instead.
  """
  def get_area_by_name(name) when is_binary(name) do
    name = String.trim(name)

    [
      from(r in Area, where: r.name == ^name),
      from(r in Area, where: fragment("coalesce(?, ?)", r.display_name, r.name) == ^name)
    ]
    |> Enum.find_value(fn query ->
      query |> Ecto.Query.order_by(asc: :id) |> Ecto.Query.limit(1) |> Repo.one()
    end)
  end

  def get_area_by_name(_name), do: nil

  def create_area(attrs) do
    %Area{}
    |> Area.changeset(attrs)
    |> Repo.insert()
  end

  def update_area(area, attrs) do
    case area
         |> Area.changeset(attrs)
         |> Repo.update() do
      {:ok, updated} ->
        HomeAssistantExport.refresh_area(updated.id)
        {:ok, updated}

      other ->
        other
    end
  end

  def delete_area(area) do
    scene_ids =
      Repo.all(from(s in Scene, where: s.area_id == ^area.id, select: s.id))

    presence_input_ids =
      Repo.all(from(pi in PresenceInput, where: pi.area_id == ^area.id, select: pi.id))

    light_ids = ExportEntities.list_exportable_lights(area_id: area.id) |> Enum.map(& &1.id)
    group_ids = ExportEntities.list_exportable_groups(area_id: area.id) |> Enum.map(& &1.id)

    case Repo.delete(area) do
      {:ok, deleted} ->
        Enum.each(scene_ids, &HomeAssistantExport.remove_scene/1)
        HomeAssistantExport.remove_area(deleted)
        # Presence Inputs cascade with the Area and its lights and groups lose their Area,
        # all without an event, so the export is told here.
        Enum.each(presence_input_ids, &HomeAssistantExport.remove_presence_input/1)
        Enum.each(light_ids, &HomeAssistantExport.refresh_light/1)
        Enum.each(group_ids, &HomeAssistantExport.refresh_group/1)
        # The cascade deletes the Area's scenes without a :scene_deleted event, so HomeKit
        # is rebuilt here to drop their scene switches.
        if scene_ids != [], do: HomeKit.reload()
        {:ok, deleted}

      other ->
        other
    end
  end
end
