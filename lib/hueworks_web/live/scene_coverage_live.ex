defmodule HueworksWeb.SceneCoverageLive do
  use Phoenix.LiveView

  alias Hueworks.{Areas, Util}
  alias Hueworks.Scenes.{Coverage, PowerPolicy}

  def mount(%{"area_id" => id}, _session, socket) do
    with id when is_integer(id) <- Util.parse_id(id),
         %{} = area <- Areas.get_area(id) do
      {:ok, socket |> assign(:area, area) |> load()}
    else
      _ -> {:ok, push_navigate(socket, to: "/areas")}
    end
  end

  def handle_event("select_light", %{"light_id" => id}, socket) do
    {:noreply, load(socket, Util.parse_id(id))}
  end

  def handle_event("copy_from", %{"source_id" => id}, socket) do
    id = Util.parse_id(id)
    choices = Coverage.copy_from(socket.assigns.review, id)
    {:noreply, assign(socket, choices: choices, source_id: id)}
  end

  def handle_event("choose_scene", %{"scene_id" => scene, "source_id" => source}, socket) do
    scene_id = Util.parse_id(scene)
    source_id = Util.parse_id(source)
    choices = socket.assigns.choices

    choices =
      if Map.has_key?(socket.assigns.review.options, {scene_id, source_id}),
        do: Map.put(choices, scene_id, source_id),
        else: Map.delete(choices, scene_id)

    {:noreply, assign(socket, choices: choices, source_id: nil)}
  end

  def handle_event("save_assignments", _params, socket) do
    %{review: review, choices: choices} = socket.assigns

    case Coverage.save(review, choices) do
      :ok ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:info, "Saved scene assignments for #{Util.display_name(review.target)}.")}

      {:error, :stale} ->
        {:noreply,
         socket
         |> load(review.target.id)
         |> put_flash(
           :error,
           "The lights or scenes changed. Review the updated choices before saving."
         )}

      {:error, :no_assignments} ->
        {:noreply, put_flash(socket, :error, "Choose a light to copy first.")}
    end
  end

  defp load(socket, light_id \\ nil) do
    review = Coverage.review(socket.assigns.area.id, light_id)

    sources =
      review.options
      |> Enum.map(fn {{_, id}, option} -> {id, option.source_name} end)
      |> Enum.uniq()
      |> Enum.sort_by(&elem(&1, 1))

    assign(socket, review: review, sources: sources, choices: %{}, source_id: nil)
  end

  defp describe(option) do
    [option.state_name, PowerPolicy.label(option.power), option.input_name]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" / ")
  end
end
