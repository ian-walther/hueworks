defmodule Hueworks.Scenes.Active do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ActiveScenes
  alias Hueworks.Control.DesiredState
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Scenes.Membership
  alias Hueworks.Scenes.PowerPolicy
  alias Hueworks.Schemas.{ActiveScene, Light, Scene, SceneComponent, SceneComponentLight}

  def refresh_scene(scene_id, opts) when is_integer(scene_id) do
    scene_id
    |> then(&Repo.get(Scene, &1))
    |> case do
      nil ->
        {:error, :not_found}

      %Scene{} = scene ->
        ActiveScenes.with_current(scene.area_id, fn
          # A save applies the policy the scene now holds. Manual retention comes only from
          # the active scene's stored `power_overrides`, which the apply merges either way; a
          # desired off the scene wrote itself, or one left from the previous scene, is not a
          # manual off.
          %{scene_id: ^scene_id} = active_scene ->
            Scenes.Apply.apply_active_scene(
              scene,
              active_scene,
              Keyword.put_new(opts, :preserve_power_latches, false)
            )

          _ ->
            {:ok, %{}, %{}}
        end)
    end
  end

  def refresh_for_light_state(light_state_id) when is_integer(light_state_id) do
    light_state_id
    |> active_scenes_for_light_state()
    |> Enum.reduce([], fn scene, acc ->
      ActiveScenes.with_current(scene.area_id, fn
        %{scene_id: id} = current when id == scene.id ->
          Scenes.Apply.apply_active_scene(scene, current, preserve_power_latches: true)
          [scene | acc]

        _ ->
          acc
      end)
    end)
    |> Enum.reverse()
    |> then(&{:ok, &1})
  end

  def rehydrate_needed?(scene_id) when is_integer(scene_id) do
    scene_id
    |> scene_light_ids()
    |> Enum.any?(fn light_id ->
      DesiredState.get(:light, light_id) == nil
    end)
  end

  def rehydrate_needed?(_scene_id), do: false

  def follow_presence_light_ids(scene_id, presence_input_id)
      when is_integer(scene_id) and is_integer(presence_input_id) do
    Repo.all(
      from([scl] in applied_scene_lights(scene_id),
        where:
          scl.default_power == :follow_presence and scl.presence_input_id == ^presence_input_id,
        select: scl.light_id
      )
    )
  end

  def follow_presence_light_ids(_scene_id, _presence_input_id), do: []

  def recompute_lights(nil, _light_ids, _opts), do: {:ok, %{}, %{}}

  def recompute_lights(%ActiveScene{} = active_scene, light_ids, opts)
      when is_list(light_ids) do
    light_ids =
      light_ids
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()

    with [_ | _] <- light_ids,
         %Scene{} = scene <- Scenes.get_scene(active_scene.scene_id),
         {:ok, current} <- persist_power_overrides(active_scene, light_ids, opts) do
      Scenes.Apply.apply_active_scene(scene, current,
        preserve_power_latches: true,
        target_light_ids: light_ids,
        now: Keyword.get(opts, :now, DateTime.utc_now()),
        trace: Keyword.get(opts, :trace),
        origin: Keyword.get(opts, :origin, :manual),
        transition_policy: Keyword.get(opts, :transition_policy),
        force_dispatch_light_ids: Keyword.get(opts, :force_dispatch_light_ids),
        group_candidate_light_ids: Keyword.get(opts, :group_candidate_light_ids)
      )
    else
      [] -> {:ok, %{}, %{}}
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp persist_power_overrides(active_scene, light_ids, opts) do
    opts
    |> Keyword.get(:power_override)
    |> case do
      nil ->
        {:ok, active_scene}

      power when power in [:on, :off] ->
        # Only a light the scene applies to under an overridable policy keeps a manual
        # power command; a refused one (Force On/Off) or one for a light the scene does not
        # cover leaves nothing behind. The persist runs even when nothing is left, so a
        # failing store still refuses the command.
        power_overrides =
          active_scene.scene_id
          |> overridable_light_ids(light_ids)
          |> Map.new(&{&1, power})

        persist_fun =
          Keyword.get(opts, :power_override_persist_fun, &ActiveScenes.merge_power_overrides/2)

        persist_fun.(active_scene, power_overrides)

      _power ->
        {:error, :invalid_power_override}
    end
  end

  defp active_scenes_for_light_state(light_state_id) do
    light_state_id
    |> scene_ids_for_light_state()
    |> then(fn scene_ids ->
      Repo.all(
        from(s in Scene,
          join: a in ActiveScene,
          on: a.scene_id == s.id and a.area_id == s.area_id,
          where: s.id in ^scene_ids,
          select: s
        )
      )
    end)
  end

  @doc """
  The lights an active scene covers: those with a `scene_component_lights` row in the
  scene that the scene applies to (`Scenes.Membership`: in its Area, in use, not a linked
  duplicate; a disabled light in an enabled group is in use). A light
  with a row the scene does not apply to is not covered.
  """
  def scene_light_ids(scene_id) do
    Repo.all(from([scl] in applied_scene_lights(scene_id), select: scl.light_id))
  end

  defp overridable_light_ids(scene_id, light_ids) do
    from([scl] in applied_scene_lights(scene_id),
      where: scl.light_id in ^light_ids,
      select: {scl.light_id, scl.default_power}
    )
    |> Repo.all()
    |> Enum.filter(fn {_light_id, policy} -> PowerPolicy.overridable?(policy) end)
    |> Enum.map(fn {light_id, _policy} -> light_id end)
    |> Enum.uniq()
  end

  # A scene's component lights that it applies to: the same lights
  # `Scenes.Membership.applies?/3` keeps (in the scene's Area, in use, not a linked
  # duplicate). The first binding is the component light.
  defp applied_scene_lights(scene_id) do
    from(scl in SceneComponentLight,
      join: sc in SceneComponent,
      on: sc.id == scl.scene_component_id,
      join: s in Scene,
      on: s.id == sc.scene_id,
      join: l in Light,
      as: :light,
      on: l.id == scl.light_id,
      where: sc.scene_id == ^scene_id,
      where: l.area_id == s.area_id
    )
    |> Membership.where_drivable()
  end

  defp scene_ids_for_light_state(light_state_id) do
    Repo.all(
      from(sc in SceneComponent,
        where: sc.light_state_id == ^light_state_id,
        distinct: true,
        select: sc.scene_id
      )
    )
  end
end
