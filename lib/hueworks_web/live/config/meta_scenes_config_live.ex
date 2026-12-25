defmodule HueworksWeb.MetaScenesConfigLive do
  use Phoenix.LiveView

  import HueworksWeb.Notices

  alias Hueworks.{Areas, MetaScenes, Util}
  alias Hueworks.Schemas.{MetaScene, Name}
  alias Phoenix.LiveView.JS

  def mount(_params, _session, socket) do
    {:ok, reload(socket)}
  end

  def handle_event("new", _, socket) do
    {:noreply, edit(socket, %MetaScene{selections: []})}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case get(id) do
      nil -> {:noreply, missing(socket)}
      meta_scene -> {:noreply, edit(socket, meta_scene)}
    end
  end

  def handle_event("close", _, socket), do: {:noreply, assign(socket, editing: nil)}

  def handle_event("delete", %{"id" => id}, socket) do
    with %MetaScene{} = meta_scene <- get(id),
         {:ok, _} <- MetaScenes.delete(meta_scene) do
      {:noreply, socket |> reload() |> put_notice(:info, "Deleted #{meta_scene.name}.")}
    else
      _ -> {:noreply, missing(socket)}
    end
  end

  def handle_event("save", %{"name" => name} = params, socket) do
    choices =
      for {area, scene} <- Map.get(params, "areas", %{}), scene != "", into: %{} do
        {Util.parse_id(area), Util.parse_id(scene)}
      end

    result =
      case socket.assigns.editing do
        %MetaScene{id: nil} -> MetaScenes.create(name, choices)
        %MetaScene{} = meta_scene -> MetaScenes.update(meta_scene, name, choices)
      end

    case result do
      {:ok, saved} ->
        {:noreply, socket |> reload() |> put_notice(:info, "Saved #{saved.name}.")}

      {:error, :invalid_selection} ->
        {:noreply,
         assign(socket,
           areas: area_options(),
           name: name,
           choices: choices,
           error: "An Area or scene changed. Please review your selections before saving."
         )}

      {:error, changeset} ->
        case Util.changeset_errors(changeset) do
          [{"name", message} | _] ->
            {:noreply, assign(socket, name: name, choices: choices, error: "Name #{message}.")}

          _ ->
            {:noreply, missing(socket)}
        end
    end
  end

  defp get(id) do
    with parsed when is_integer(parsed) <- Util.parse_id(id), do: MetaScenes.get(parsed)
  end

  defp reload(socket), do: assign(socket, editing: nil, meta_scenes: MetaScenes.list())

  defp missing(socket) do
    socket |> reload() |> put_notice(:error, "This meta scene no longer exists.")
  end

  defp edit(socket, meta_scene) do
    assign(socket,
      editing: meta_scene,
      areas: area_options(),
      name: meta_scene.name,
      choices: Map.new(meta_scene.selections, &{&1.area_id, &1.scene_id}),
      error: nil
    )
  end

  defp area_options do
    Areas.list_areas_with_scenes()
    |> Enum.sort_by(&sort_key/1)
    |> Enum.map(fn area -> %{area | scenes: Enum.sort_by(area.scenes, &sort_key/1)} end)
  end

  defp sort_key(entity), do: entity |> Util.display_name() |> String.downcase()
end
