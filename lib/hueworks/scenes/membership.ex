defmodule Hueworks.Scenes.Membership do
  @moduledoc """
  Which of a scene's component lights the scene actually applies to.

  A scene drives the lights in its own Area that are in use and are not linked duplicates.
  A light is in use when it is enabled, or when it is a member of at least one group that
  is enabled and is not a linked duplicate, whatever Area that group is in: a disabled
  light in an enabled group is hidden from the pages but shown and commanded through the
  group, so the scene drives it (Ian, 2026-12-03). Component rows for other lights are
  kept, so a light that moves back, comes back into use, or is unlinked rejoins the scene,
  but they never receive its state.

  This module is the one statement of that rule: `applies?/3` for loaded lights,
  `where_drivable/1` and `where_in_use/1` for queries.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light}

  @doc """
  Whether a scene in `scene_area_id` applies to `light`. `in_use_ids` is the answer of
  `in_use_light_ids/1` for the lights being judged.
  """
  def applies?(%Light{} = light, scene_area_id, %MapSet{} = in_use_ids) do
    is_integer(scene_area_id) and light.area_id == scene_area_id and
      is_nil(light.canonical_light_id) and MapSet.member?(in_use_ids, light.id)
  end

  def applies?(_light, _scene_area_id, _in_use_ids), do: false

  @doc "The lights among `light_ids` that are in use, as a set of IDs."
  def in_use_light_ids([]), do: MapSet.new()

  def in_use_light_ids(light_ids) when is_list(light_ids) do
    from(l in Light, as: :light, where: l.id in ^light_ids, select: l.id)
    |> where_in_use()
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Restricts a query whose `:light` named binding is a light to the lights a scene can
  drive: not a linked duplicate, and in use. The Area condition is the caller's.
  """
  def where_drivable(query) do
    from([light: l] in query, where: is_nil(l.canonical_light_id))
    |> where_in_use()
  end

  @doc """
  Restricts a query whose `:light` named binding is a light to the lights in use.
  """
  def where_in_use(query) do
    from([light: l] in query,
      where:
        l.enabled == true or
          exists(
            from(gl in GroupLight,
              join: g in Group,
              on: g.id == gl.group_id,
              where:
                gl.light_id == parent_as(:light).id and g.enabled == true and
                  is_nil(g.canonical_group_id),
              select: 1
            )
          )
    )
  end
end
