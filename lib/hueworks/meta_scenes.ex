defmodule Hueworks.MetaScenes do
  @moduledoc """
  Named shortcuts for setting Area scenes. Only selected Areas have rows.
  Activating a shortcut leaves no state of its own behind.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.{ActiveScenes, DomainEvents, Repo}
  alias Hueworks.Scenes.Apply
  alias Hueworks.Schemas.{MetaScene, MetaSceneSelection, Scene}

  def count, do: Repo.aggregate(MetaScene, :count)
  def names, do: Repo.all(from(m in ordered(), select: m.name))
  def list, do: ordered() |> Repo.all() |> Repo.preload(:selections)
  def get(id), do: MetaScene |> Repo.get(id) |> Repo.preload(:selections)

  defp ordered,
    do: from(m in MetaScene, order_by: [asc: fragment("? COLLATE NOCASE", m.name), asc: m.id])

  def create(name, choices), do: save(%MetaScene{}, name, choices)
  def update(%MetaScene{} = meta_scene, name, choices), do: save(meta_scene, name, choices)

  def delete(%MetaScene{} = meta_scene) do
    meta_scene
    |> Repo.delete(stale_error_field: :id)
    |> notify()
  end

  defp save(meta_scene, name, choices) when is_map(choices) do
    Repo.transaction(fn ->
      changeset = MetaScene.changeset(meta_scene, name)

      with {:ok, saved} <- Repo.insert_or_update(changeset, force: true, stale_error_field: :id),
           :ok <- replace_selections(saved.id, choices) do
        Repo.preload(saved, :selections, force: true)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> notify()
  end

  defp replace_selections(id, choices) do
    # Recheck the submitted pairs inside the transaction. A scene may have
    # disappeared while the editor was open or belong to a different Area.
    scene_ids = Map.values(choices)
    pairs = Repo.all(from(s in Scene, where: s.id in ^scene_ids, select: {s.area_id, s.id}))

    if Map.new(pairs) == choices do
      Repo.delete_all(from(c in MetaSceneSelection, where: c.meta_scene_id == ^id))

      rows =
        for {area_id, scene_id} <- pairs,
            do: %{meta_scene_id: id, area_id: area_id, scene_id: scene_id}

      Repo.insert_all(MetaSceneSelection, rows)
      :ok
    else
      {:error, :invalid_selection}
    end
  end

  defp notify({:ok, _} = result) do
    DomainEvents.meta_scenes_changed()
    result
  end

  defp notify(error), do: error

  def activate(name, opts \\ []) do
    case Repo.get_by(MetaScene, name: name) do
      nil -> {:error, :not_found}
      meta_scene -> activate_selections(Repo.preload(meta_scene, :selections), opts)
    end
  end

  defp activate_selections(meta_scene, opts) do
    failed =
      for selection <- meta_scene.selections,
          {:error, _} <- [activate_selection(selection, opts)],
          do: selection.area_id

    if failed == [], do: :ok, else: {:error, {:failed_areas, failed}}
  end

  # Compare and activate under the same Area lock. Reapplying the same scene
  # would clear manual power overrides and restart its transition.
  defp activate_selection(%{area_id: area_id, scene_id: scene_id}, opts) do
    ActiveScenes.with_current(area_id, fn
      %{scene_id: ^scene_id} ->
        :ok

      _ ->
        case Repo.get_by(Scene, id: scene_id, area_id: area_id) do
          nil -> :ok
          scene -> Apply.activate_locked(scene, opts)
        end
    end)
  end
end
