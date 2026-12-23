defmodule Hueworks.Scenes.Persistence do
  @moduledoc false

  alias Hueworks.ActiveScenes
  alias Hueworks.DomainEvents
  alias Hueworks.ForeignKeys
  alias Hueworks.Repo
  alias Hueworks.Scenes.{Components, Coverage}
  alias Hueworks.Schemas.{Area, Scene}

  def create(attrs) when is_map(attrs) do
    %Scene{}
    |> Scene.changeset(attrs)
    |> ForeignKeys.write([{:area_id, Area}], &Repo.insert/1)
    |> sync_upsert()
  end

  def update(%Scene{} = scene, attrs) when is_map(attrs) do
    scene
    |> Scene.changeset(attrs)
    |> ForeignKeys.write([{:area_id, Area}], &Repo.update/1)
    |> sync_upsert()
  end

  # The scene row and its components commit together, so a scene whose components are
  # refused is neither created nor renamed, and `scene_saved` is raised only after the
  # commit. Errors are a scene changeset or a `Components.replace/2` reason.
  def create_with_components(attrs, components) when is_map(attrs) and is_list(components) do
    %Scene{}
    |> Scene.changeset(attrs)
    |> save_with_components(&Repo.insert/1, components)
  end

  def update_with_components(%Scene{} = scene, attrs, components)
      when is_map(attrs) and is_list(components) do
    scene
    |> Scene.changeset(attrs)
    |> save_with_components(&Repo.update/1, components)
  end

  # The Area's `active_scenes` row goes with the scene through the foreign key, which
  # publishes nothing, so a deleted active scene is cleared the way a deactivation is: after
  # the delete commits, and only when this scene was the Area's active one.
  def delete(%Scene{} = scene) do
    ActiveScenes.with_current(scene.area_id, fn current ->
      active? =
        match?(%{scene_id: id} when id == scene.id, current)

      scene
      |> Repo.delete()
      |> tap(fn
        {:ok, _deleted} when active? -> ActiveScenes.clear_locked(scene.area_id)
        _result -> :ok
      end)
    end)
    |> sync_delete()
  end

  defp save_with_components(changeset, write, components) do
    Repo.transaction(fn ->
      with {:ok, scene} <- ForeignKeys.write(changeset, [{:area_id, Area}], write),
           {:ok, _} <- Components.replace(scene, components),
           false <- Coverage.missing?(scene.id) do
        scene
      else
        # The editor may have been open across an import or an Area edit.
        true -> Repo.rollback(:coverage_changed)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> sync_upsert()
  end

  defp sync_upsert({:ok, scene}) do
    DomainEvents.scene_saved(scene)
    {:ok, scene}
  end

  defp sync_upsert(other), do: other

  defp sync_delete({:ok, scene}) do
    DomainEvents.scene_deleted(scene)
    {:ok, scene}
  end

  defp sync_delete(other), do: other
end
