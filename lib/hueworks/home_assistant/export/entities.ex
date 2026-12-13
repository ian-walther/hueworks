defmodule Hueworks.HomeAssistant.Export.Entities do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ControlTargets
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Messages.AreaSceneOption
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light, PresenceInput, Area, Scene}

  defdelegate fetch_entity(kind, id), to: ControlTargets

  defdelegate control_target(kind, id), to: ControlTargets

  @doc """
  Whether a light or group row is published to Home Assistant: not a linked duplicate,
  enabled, and given an export mode. The `list_exportable_*` queries select the same rows.
  """
  def exportable?(%Light{canonical_light_id: nil, enabled: true, ha_export_mode: mode}),
    do: mode in [:switch, :light]

  def exportable?(%Group{canonical_group_id: nil, enabled: true, ha_export_mode: mode}),
    do: mode in [:switch, :light]

  def exportable?(_entity), do: false

  def list_exportable_scenes do
    Repo.all(
      from(s in Scene,
        join: r in Area,
        on: r.id == s.area_id,
        preload: [area: r],
        order_by: [asc: r.name, asc: s.name]
      )
    )
  end

  def list_areas do
    Repo.all(from(r in Area, order_by: [asc: r.name]))
  end

  def list_presence_inputs do
    Repo.all(
      from(pi in PresenceInput,
        join: r in assoc(pi, :area),
        preload: [area: r],
        order_by: [asc: r.name, asc: pi.name]
      )
    )
  end

  def list_presence_inputs_for_area(area_id) when is_integer(area_id) do
    Repo.all(
      from(pi in PresenceInput,
        join: r in assoc(pi, :area),
        where: pi.area_id == ^area_id,
        preload: [area: r],
        order_by: [asc: pi.name]
      )
    )
  end

  def fetch_presence_input(input_id) when is_integer(input_id) do
    PresenceInput
    |> Repo.get(input_id)
    |> Repo.preload(:area)
  end

  def list_exportable_scenes_for_area(area_id) when is_integer(area_id) do
    Repo.all(
      from(s in Scene,
        join: r in Area,
        on: r.id == s.area_id,
        where: s.area_id == ^area_id,
        preload: [area: r],
        order_by: [asc: s.name]
      )
    )
  end

  def exportable_scene(scene_id) when is_integer(scene_id) do
    Repo.one(
      from(s in Scene,
        join: r in Area,
        on: r.id == s.area_id,
        where: s.id == ^scene_id,
        preload: [area: r]
      )
    )
  end

  def scene_for_area_option(area_id, option_label)
      when is_integer(area_id) and is_binary(option_label) do
    area_id
    |> list_exportable_scenes_for_area()
    |> Messages.area_scene_options()
    |> Enum.find_value(fn %AreaSceneOption{label: label, scene: scene} ->
      if label == option_label, do: scene, else: nil
    end)
  end

  def scene_for_area_option(_area_id, _option_label), do: nil

  def list_exportable_lights do
    Repo.all(
      from(l in Light,
        where: is_nil(l.canonical_light_id) and l.enabled == true and l.ha_export_mode != :none,
        order_by: [asc: l.name]
      )
    )
    |> Repo.preload([:area, :extended_warm_profile])
  end

  def list_exportable_groups do
    Repo.all(
      from(g in Group,
        where: is_nil(g.canonical_group_id) and g.enabled == true and g.ha_export_mode != :none,
        order_by: [asc: g.name]
      )
    )
    |> Repo.preload([:area, :lights, :extended_warm_profile])
  end

  def list_exportable_lights_for_area(area_id) when is_integer(area_id) do
    Repo.all(
      from(l in Light,
        where:
          l.area_id == ^area_id and is_nil(l.canonical_light_id) and l.enabled == true and
            l.ha_export_mode != :none,
        order_by: [asc: l.name]
      )
    )
    |> Repo.preload([:area, :extended_warm_profile])
  end

  def list_exportable_groups_for_area(area_id) when is_integer(area_id) do
    Repo.all(
      from(g in Group,
        where:
          g.area_id == ^area_id and is_nil(g.canonical_group_id) and g.enabled == true and
            g.ha_export_mode != :none,
        order_by: [asc: g.name]
      )
    )
    |> Repo.preload([:area, :lights, :extended_warm_profile])
  end

  def list_exportable_groups_for_light(light_id) when is_integer(light_id) do
    Repo.all(
      from(g in Group,
        join: gl in GroupLight,
        on: gl.group_id == g.id,
        where:
          gl.light_id == ^light_id and is_nil(g.canonical_group_id) and g.enabled == true and
            g.ha_export_mode != :none,
        order_by: [asc: g.name]
      )
    )
    |> Repo.preload([:area, :lights, :extended_warm_profile])
  end

  @doc """
  The IDs of every row that has a command topic, exported or not, by command kind. The
  command subscriptions are wildcards, so a retained command can sit on any of them.
  """
  def command_target_ids do
    %{
      scenes: Repo.all(from(s in Scene, select: s.id)),
      areas: Repo.all(from(r in Area, select: r.id)),
      presence_inputs: Repo.all(from(pi in PresenceInput, select: pi.id)),
      lights: Repo.all(from(l in Light, select: l.id)),
      groups: Repo.all(from(g in Group, select: g.id))
    }
  end

  def list_controllable_light_ids do
    Repo.all(
      from(l in Light,
        where: is_nil(l.canonical_light_id),
        select: l.id
      )
    )
  end

  def list_controllable_group_ids do
    Repo.all(
      from(g in Group,
        where: is_nil(g.canonical_group_id),
        select: g.id
      )
    )
  end
end
