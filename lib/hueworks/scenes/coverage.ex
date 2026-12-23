defmodule Hueworks.Scenes.Coverage do
  @moduledoc """
  Scene assignments still needed by the current catalog. There is no stored
  checklist: placement, enablement and group membership can all change it.

  Copying a sibling means inserting one membership in its component, with its
  power policy and presence input. It never binds the lights together or
  replaces an existing scene, component, or assignment.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.{DomainEvents, Repo, Scenes, Util}
  alias Hueworks.Scenes.Membership

  alias Hueworks.Schemas.{
    Area,
    Light,
    LightState,
    PresenceInput,
    Scene,
    SceneComponent,
    SceneComponentLight
  }

  def missing?(scene_id) do
    from([scene: s] in gaps(), where: s.id == ^scene_id) |> Repo.exists?()
  end

  def counts_by_area do
    from([light: l] in gaps(), group_by: l.area_id, select: {l.area_id, count(l.id)})
    |> Repo.all()
    |> Map.new()
  end

  def affected_areas(bridge_id) do
    from([light: l] in gaps(),
      join: a in Area,
      on: a.id == l.area_id,
      where: l.bridge_id == ^bridge_id,
      order_by: a.name,
      distinct: true,
      select: a
    )
    |> Repo.all()
  end

  defp gaps do
    from(l in Light,
      as: :light,
      join: s in Scene,
      as: :scene,
      on: s.area_id == l.area_id,
      where:
        not exists(
          from(m in SceneComponentLight,
            join: c in SceneComponent,
            on: c.id == m.scene_component_id,
            where: c.scene_id == parent_as(:scene).id and m.light_id == parent_as(:light).id,
            select: 1
          )
        )
    )
    |> Membership.where_drivable()
  end

  def review(area_id, light_id \\ nil) do
    missing =
      from([light: l, scene: s] in gaps(),
        where: l.area_id == ^area_id,
        order_by: [l.display_name, l.id, s.name],
        select: {struct(l, [:id, :area_id, :display_name, :supports_color]), s}
      )
      |> Repo.all()

    lights = missing |> Enum.map(&elem(&1, 0)) |> Enum.uniq_by(& &1.id)
    target = Enum.find(lights, List.first(lights), &(&1.id == light_id))
    scenes = for {^target, scene} <- missing, do: scene

    %{
      area_id: area_id,
      lights: lights,
      target: target,
      scenes: scenes,
      options: options(target, scenes)
    }
  end

  defp options(nil, []), do: %{}

  defp options(target, scenes) do
    ids = Enum.map(scenes, & &1.id)

    from(m in SceneComponentLight,
      join: c in SceneComponent,
      on: m.scene_component_id == c.id,
      join: l in Light,
      as: :light,
      on: m.light_id == l.id,
      left_join: state in LightState,
      on: c.light_state_id == state.id,
      left_join: input in PresenceInput,
      on: input.id == m.presence_input_id,
      where: c.scene_id in ^ids and l.area_id == ^target.area_id,
      select: {m, c, struct(l, [:id, :display_name]), state, input}
    )
    |> Membership.where_drivable()
    |> Repo.all()
    |> Enum.group_by(fn {_, c, l, _, _} -> {c.scene_id, l.id} end)
    |> then(fn examples ->
      # A light with two assignments in the same scene has no unique example.
      for {key, [row]} <- examples, option = example(row, target), into: %{}, do: {key, option}
    end)
  end

  defp example({membership, component, light, state, input}, target) do
    config = if state, do: state.config, else: component.embedded_manual_config

    if compatible_state?(target, state, config) and valid_input?(membership, input, target) do
      %{
        source_name: Util.display_name(light),
        state_name: if(state, do: state.name, else: component.name || "Custom state"),
        config: config,
        component_id: component.id,
        power: membership.default_power,
        input_id: membership.presence_input_id,
        input_name: input && input.name
      }
    end
  end

  defp compatible_state?(%{supports_color: true}, _, _), do: true
  defp compatible_state?(_, %{type: :circadian}, _), do: true
  defp compatible_state?(_, _, config), do: LightState.manual_mode(config) != :color

  defp valid_input?(%{default_power: :follow_presence}, input, target),
    do: not is_nil(input) and input.area_id == target.area_id

  defp valid_input?(_, _, _), do: true

  def copy_from(review, source_id) do
    for {{scene_id, ^source_id}, _} <- review.options, into: %{}, do: {scene_id, source_id}
  end

  def save(review, choices) when map_size(choices) > 0 do
    with {:ok, _} <-
           Repo.transaction(fn -> insert_assignments(review, choices) end, mode: :immediate) do
      for scene <- review.scenes, Map.has_key?(choices, scene.id) do
        DomainEvents.scene_saved(scene)
        Scenes.refresh_active_scene(scene.id)
      end

      :ok
    end
  end

  def save(_review, _choices), do: {:error, :no_assignments}

  defp insert_assignments(review, choices) do
    current = review(review.area_id, review.target.id)
    if current.target != review.target, do: Repo.rollback(:stale)

    for {scene_id, source_id} <- choices do
      key = {scene_id, source_id}
      option = current.options[key]
      if is_nil(option) or option != review.options[key], do: Repo.rollback(:stale)

      %SceneComponentLight{}
      |> SceneComponentLight.changeset(%{
        scene_component_id: option.component_id,
        light_id: current.target.id,
        default_power: option.power,
        presence_input_id: option.input_id
      })
      |> Repo.insert!()
    end
  end
end
