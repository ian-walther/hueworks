defmodule HueworksWeb.SceneEditorLive do
  use Phoenix.LiveView

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ActiveScenes
  alias Hueworks.Groups
  alias Hueworks.Repo
  alias Hueworks.Areas
  alias Hueworks.Control.TransitionPolicy
  alias Hueworks.Scenes
  alias Hueworks.Scenes.Builder
  alias Hueworks.Scenes.Membership
  alias Hueworks.Schemas.{Light, Name}
  alias Hueworks.Util
  alias HueworksWeb.SceneBuilderComponent.Component
  alias HueworksWeb.SceneBuilderComponent.State

  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Hueworks.PubSub, ActiveScenes.topic())
    end

    {:ok,
     assign(socket,
       area_id: nil,
       area_name: "",
       scene_mode: :new,
       scene_id: nil,
       scene_name: "",
       activation_transition_mode: "default",
       activation_transition_value: "",
       activation_transition_unit: "seconds",
       scene_components: [Component.new()],
       scene_builder: nil,
       scene_area_lights: [],
       scene_outside_lights: [],
       scene_inactive_lights: %{},
       scene_area_groups: [],
       scene_presence_inputs: [],
       scene_light_states: [],
       active_scene_id: nil,
       scene_save_error: nil
     )}
  end

  def handle_params(params, _uri, socket) do
    area_id = Util.parse_id(params["area_id"])
    clone_scene_id = Util.parse_id(params["clone_scene_id"])

    cond do
      is_nil(area_id) ->
        {:noreply, push_navigate(socket, to: "/areas")}

      socket.assigns.live_action == :new ->
        {:noreply, load_new_scene(socket, area_id, clone_scene_id)}

      socket.assigns.live_action == :edit ->
        scene_id = Util.parse_id(params["id"])
        {:noreply, load_existing_scene(socket, area_id, scene_id)}

      true ->
        {:noreply, push_navigate(socket, to: "/areas")}
    end
  end

  def handle_event("update_scene", params, socket) do
    {:noreply,
     assign(socket,
       scene_name: Map.get(params, "name", socket.assigns.scene_name),
       activation_transition_mode:
         Map.get(params, "activation_transition_mode", socket.assigns.activation_transition_mode),
       activation_transition_value:
         Map.get(
           params,
           "activation_transition_value",
           socket.assigns.activation_transition_value
         ),
       activation_transition_unit:
         Map.get(params, "activation_transition_unit", socket.assigns.activation_transition_unit)
     )}
  end

  def handle_event("save_scene", params, socket) do
    name = Map.get(params, "name", socket.assigns.scene_name)

    cond do
      is_nil(socket.assigns.scene_builder) ->
        {:noreply, put_scene_error(socket, "Assign all lights once before saving.")}

      socket.assigns.scene_builder.valid? == false ->
        {:noreply, put_scene_error(socket, "Assign all lights once before saving.")}

      socket.assigns.scene_mode == :new ->
        save_new_scene(socket, name)

      socket.assigns.scene_mode == :edit ->
        save_existing_scene(socket, name)

      true ->
        {:noreply, put_scene_error(socket, "Unable to save scene.")}
    end
  end

  def handle_event("toggle_scene_activation", _params, %{assigns: %{scene_id: nil}} = socket) do
    {:noreply, put_scene_error(socket, "Save the scene before activating it.")}
  end

  def handle_event("toggle_scene_activation", _params, socket) do
    case Scenes.toggle_activation(socket.assigns.scene_id, :scene_editor) do
      {:ok, :deactivated, _scene} ->
        {:noreply,
         socket
         |> assign(active_scene_id: nil)
         |> put_flash(:info, "Scene deactivated.")}

      {:ok, :activated, scene, _diff, _updated} ->
        {:noreply,
         socket
         |> assign(active_scene_id: scene.id)
         |> put_flash(:info, "Scene activated.")}

      {:error, :not_found} ->
        {:noreply, push_navigate(socket, to: "/areas")}

      {:error, _reason} ->
        {:noreply, put_scene_error(socket, "Unable to activate scene.")}
    end
  end

  # Rows added or removed in the builder change which members are marked inactive.
  def handle_info({:scene_builder_updated, components, builder}, socket) do
    socket =
      socket
      |> assign(scene_components: components, scene_builder: builder)
      |> assign_scene_membership()
      |> maybe_clear_scene_save_error()

    {:noreply, socket}
  end

  def handle_info({:active_scene_updated, area_id, scene_id}, socket) do
    {:noreply,
     if socket.assigns.area_id == area_id do
       assign(socket, active_scene_id: scene_id)
     else
       socket
     end}
  end

  defp load_new_scene(socket, area_id, clone_scene_id) do
    case clone_source(area_id, clone_scene_id) do
      {:error, :invalid_clone} ->
        push_navigate(socket, to: "/areas")

      {:ok, area, nil} ->
        assign_new_scene(socket, area, "", [Component.new()])

      {:ok, area, scene} ->
        assign_new_scene(
          socket,
          area,
          cloned_scene_name(scene, area.id),
          load_scene_components(scene),
          scene.activation_transition_ms
        )
    end
  end

  defp load_existing_scene(socket, area_id, scene_id) do
    case {Areas.get_area(area_id), scene_id && Scenes.get_scene(scene_id)} do
      {nil, _} ->
        push_navigate(socket, to: "/areas")

      {_, nil} ->
        push_navigate(socket, to: "/areas")

      {area, scene} ->
        if scene.area_id != area_id do
          push_navigate(socket, to: "/areas")
        else
          {area_lights, area_groups, presence_inputs} = scene_area_data(area_id)
          light_states = Scenes.list_editable_light_states()
          components = load_scene_components(scene)
          builder = Builder.build(area_lights, area_groups, components)
          active_scene_id = active_scene_id_for_area(area_id)
          {transition_value, transition_unit} = transition_fields(scene.activation_transition_ms)

          assign(socket,
            area_id: area_id,
            area_name: Hueworks.Util.display_name(area),
            scene_mode: :edit,
            scene_id: scene.id,
            scene_name: Hueworks.Util.display_name(scene),
            activation_transition_mode: transition_mode(scene.activation_transition_ms),
            activation_transition_value: transition_value,
            activation_transition_unit: transition_unit,
            scene_components: components,
            scene_builder: builder,
            scene_area_lights: area_lights,
            scene_area_groups: area_groups,
            scene_presence_inputs: presence_inputs,
            scene_light_states: light_states,
            active_scene_id: active_scene_id,
            scene_save_error: nil
          )
          |> assign_scene_membership()
        end
    end
  end

  defp save_new_scene(socket, name) do
    with {:ok, transition_attrs} <- transition_attrs(socket) do
      attrs = %{name: name, area_id: socket.assigns.area_id} |> Map.merge(transition_attrs)

      case Scenes.create_scene_with_components(attrs, socket.assigns.scene_components) do
        {:ok, scene} ->
          {:noreply,
           socket
           |> put_flash(:info, saved_notice(dropped_lights(socket, scene.id)))
           |> push_patch(to: "/areas/#{scene.area_id}/scenes/#{scene.id}/edit")}

        {:error, reason} ->
          {:noreply, put_scene_error(socket, save_error_message(reason, socket))}
      end
    else
      {:error, message} ->
        {:noreply, put_scene_error(socket, message)}
    end
  end

  defp save_existing_scene(socket, name) do
    case Scenes.get_scene(socket.assigns.scene_id) do
      nil ->
        {:noreply, push_navigate(socket, to: "/areas")}

      scene ->
        with {:ok, transition_attrs} <- transition_attrs(socket) do
          attrs =
            if name == "" do
              %{display_name: nil}
            else
              %{display_name: name}
            end
            |> Map.merge(transition_attrs)

          case Scenes.update_scene_with_components(
                 scene,
                 attrs,
                 socket.assigns.scene_components
               ) do
            {:ok, updated} ->
              _ = Scenes.refresh_active_scene(updated.id)
              moved = dropped_lights(socket, updated.id)

              {:noreply,
               socket
               |> assign(active_scene_id: active_scene_id_for_area(updated.area_id))
               |> drop_moved_lights(moved)
               |> put_flash(:info, saved_notice(moved))}

            {:error, reason} ->
              {:noreply, put_scene_error(socket, save_error_message(reason, socket))}
          end
        else
          {:error, message} ->
            {:noreply, put_scene_error(socket, message)}
        end
    end
  end

  defp save_error_message(%Ecto.Changeset{errors: errors} = changeset, _socket) do
    case Keyword.get(errors, :name) do
      {_message, [validation: :required]} -> "Scene name is required."
      _ -> "Scene not saved: #{Util.format_reason(changeset)}."
    end
  end

  defp save_error_message(:invalid_light_state, _socket),
    do: "Each component must use a saved light state or custom manual state before saving."

  defp save_error_message(:invalid_color_targets, _socket),
    do: "Manual color states can only target lights that support color."

  defp save_error_message({:presence_input_required, light_id}, socket) do
    light_name = State.light_name(socket.assigns.scene_area_lights, light_id)
    "Choose a Presence Input for every Follow Presence light (#{light_name})."
  end

  defp save_error_message(:coverage_changed, _socket),
    do: "The lights in this Area changed. Reload the editor to review the new assignments."

  defp save_error_message(:stale_reference, _socket),
    do: "A light or Presence Input in this scene no longer exists. Reload the page."

  defp save_error_message(_reason, _socket), do: "Unable to save scene components."

  defp assign_new_scene(socket, area, scene_name, components, activation_transition_ms \\ nil) do
    area_id = area.id
    {area_lights, area_groups, presence_inputs} = scene_area_data(area_id)
    light_states = Scenes.list_editable_light_states()
    builder = Builder.build(area_lights, area_groups, components)
    {transition_value, transition_unit} = transition_fields(activation_transition_ms)

    assign(socket,
      area_id: area_id,
      area_name: Hueworks.Util.display_name(area),
      scene_mode: :new,
      scene_id: nil,
      scene_name: scene_name,
      activation_transition_mode: transition_mode(activation_transition_ms),
      activation_transition_value: transition_value,
      activation_transition_unit: transition_unit,
      scene_components: components,
      scene_builder: builder,
      scene_area_lights: area_lights,
      scene_area_groups: area_groups,
      scene_presence_inputs: presence_inputs,
      scene_light_states: light_states,
      active_scene_id: active_scene_id_for_area(area_id),
      scene_save_error: nil
    )
    |> assign_scene_membership()
  end

  # The scene's rows name lights by ID. A light the scene no longer applies to keeps its row
  # but is marked inactive with the reason, by the same three conditions the run-time filter
  # uses (`Scenes.Membership`: in the scene's Area, in use, not a linked duplicate); a
  # disabled light in an enabled group is in use and is not marked. A light moved to another
  # Area is looked up so its row still shows its name.
  defp assign_scene_membership(socket) do
    area_light_ids = MapSet.new(socket.assigns.scene_area_lights, & &1.id)
    member_ids = member_light_ids(socket.assigns.scene_components)
    outside_ids = Enum.reject(member_ids, &MapSet.member?(area_light_ids, &1))

    outside_lights =
      if outside_ids == [],
        do: [],
        else: Repo.all(from(l in Light, where: l.id in ^outside_ids))

    lights = Map.new(socket.assigns.scene_area_lights ++ outside_lights, &{&1.id, &1})
    in_use = Membership.in_use_light_ids(member_ids)

    inactive =
      member_ids
      |> Enum.flat_map(fn light_id ->
        case inactive_reason(Map.get(lights, light_id), socket.assigns.area_id, in_use) do
          nil -> []
          reason -> [{light_id, reason}]
        end
      end)
      |> Map.new()

    assign(socket, scene_outside_lights: outside_lights, scene_inactive_lights: inactive)
  end

  defp member_light_ids(components) do
    components |> Enum.flat_map(&Map.get(&1, :light_ids, [])) |> Enum.uniq()
  end

  defp inactive_reason(nil, _area_id, _in_use), do: "no longer exists"

  defp inactive_reason(%{area_id: area_id}, area_id_now, _in_use) when area_id != area_id_now,
    do: "moved to another Area"

  # A disabled light that is in use (in an enabled group) is driven and is not marked; one
  # that is also a linked duplicate keeps "disabled", as before.
  defp inactive_reason(%{enabled: false} = light, _area_id, in_use) do
    if is_nil(light.canonical_light_id) and MapSet.member?(in_use, light.id),
      do: nil,
      else: "disabled"
  end

  defp inactive_reason(%{canonical_light_id: id}, _area_id, _in_use) when not is_nil(id),
    do: "linked as a duplicate"

  defp inactive_reason(_light, _area_id, _in_use), do: nil

  # A save keeps only the lights in the scene's Area (`Scenes.Components.replace/2`), so the
  # lights it dropped are the ones the editor submitted and the saved scene does not hold:
  # lights now in another Area, whether they moved before the editor opened or while it was
  # open. The notice names them, in the order the editor listed them.
  defp dropped_lights(socket, scene_id) do
    saved = scene_id |> Scenes.scene_component_light_ids() |> MapSet.new()

    dropped_ids =
      socket.assigns.scene_components
      |> member_light_ids()
      |> Enum.reject(&MapSet.member?(saved, &1))

    names =
      if dropped_ids == [],
        do: %{},
        else:
          from(l in Light, where: l.id in ^dropped_ids)
          |> Repo.all()
          |> Map.new(&{&1.id, Util.display_name(&1)})

    Enum.map(dropped_ids, &{&1, Map.get(names, &1, "Light #{&1}")})
  end

  defp drop_moved_lights(socket, []), do: socket

  # The dropped rows go, and the Area's lights and groups are read again, so a light that
  # left the Area while the editor was open is no longer offered for assignment.
  defp drop_moved_lights(socket, moved) do
    moved_ids = Enum.map(moved, &elem(&1, 0))
    {area_lights, area_groups, _presence_inputs} = scene_area_data(socket.assigns.area_id)
    socket = assign(socket, scene_area_lights: area_lights, scene_area_groups: area_groups)

    components =
      Enum.map(socket.assigns.scene_components, fn component ->
        %{component | light_ids: component.light_ids -- moved_ids}
        |> Component.normalize(
          socket.assigns.scene_light_states,
          socket.assigns.scene_presence_inputs
        )
      end)

    builder =
      Builder.build(
        socket.assigns.scene_area_lights,
        socket.assigns.scene_area_groups,
        components
      )

    socket
    |> assign(scene_components: components, scene_builder: builder)
    |> assign_scene_membership()
  end

  defp saved_notice([]), do: "Scene saved."

  defp saved_notice(moved) do
    names = moved |> Enum.map(&elem(&1, 1)) |> Enum.join(", ")
    "Scene saved. Removed from this scene because they are now in another Area: #{names}."
  end

  defp clone_source(area_id, nil) do
    case Areas.get_area(area_id) do
      nil -> {:error, :invalid_clone}
      area -> {:ok, area, nil}
    end
  end

  defp clone_source(area_id, clone_scene_id) do
    case {Areas.get_area(area_id), Scenes.get_scene(clone_scene_id)} do
      {nil, _} ->
        {:error, :invalid_clone}

      {_, nil} ->
        {:error, :invalid_clone}

      {_area, scene} when scene.area_id != area_id ->
        {:error, :invalid_clone}

      {area, scene} ->
        {:ok, area, scene}
    end
  end

  # The first free "<shown name> Copy", "... Copy 2", ... among the shown names of the
  # Area the clone is saved into.
  defp cloned_scene_name(scene, area_id) do
    scene
    |> Util.display_name()
    |> Name.free_copy_name(&Scenes.shown_name_taken?(area_id, &1))
  end

  defp maybe_clear_scene_save_error(socket) do
    if socket.assigns.scene_builder && socket.assigns.scene_builder.valid? do
      socket
      |> assign(scene_save_error: nil)
      |> clear_flash(:error)
    else
      socket
    end
  end

  defp put_scene_error(socket, message) do
    socket
    |> assign(scene_save_error: message)
    |> put_flash(:error, message)
  end

  defp load_scene_components(scene) do
    scene =
      scene
      |> Repo.preload(scene_components: [:lights, :light_state, :scene_component_lights])

    components = Enum.map(scene.scene_components, &Component.from_saved/1)

    case components do
      [] -> [Component.new()]
      _ -> components
    end
  end

  defp scene_area_data(area_id) do
    case Areas.get_area(area_id) do
      nil ->
        {[], [], []}

      area ->
        area = Repo.preload(area, [:lights, :groups, :presence_inputs])
        groups = area.groups
        group_ids = Enum.map(groups, & &1.id)
        group_light_map = Groups.light_ids_by_group(group_ids)

        groups_with_lights =
          Enum.map(groups, fn group ->
            light_ids = Map.get(group_light_map, group.id, [])
            Map.put(group, :light_ids, light_ids)
          end)

        # A hidden bulb may be in use through a group assigned to another Area.
        in_use = area.lights |> Enum.map(& &1.id) |> Hueworks.Scenes.Membership.in_use_light_ids()
        lights = Enum.map(area.lights, &Map.put(&1, :in_use?, MapSet.member?(in_use, &1.id)))
        {lights, groups_with_lights, area.presence_inputs}
    end
  end

  defp active_scene_id_for_area(area_id) when is_integer(area_id) do
    case ActiveScenes.get_for_area(area_id) do
      %{scene_id: scene_id} -> scene_id
      _ -> nil
    end
  end

  defp active_scene_id_for_area(_area_id), do: nil

  defp transition_attrs(%{assigns: %{activation_transition_mode: "default"}}),
    do: {:ok, %{activation_transition_ms: nil}}

  defp transition_attrs(%{assigns: %{activation_transition_mode: "custom"} = assigns}) do
    with {value, ""} when value > 0 <- Integer.parse(assigns.activation_transition_value),
         multiplier when is_integer(multiplier) <-
           transition_unit_multiplier(assigns.activation_transition_unit) do
      duration_ms = value * multiplier

      if duration_ms <= TransitionPolicy.max_duration_ms(),
        do: {:ok, %{activation_transition_ms: duration_ms}},
        else: {:error, "Custom activation transition must be 24 hours or less."}
    else
      _ -> {:error, "Custom activation transition must be a positive duration."}
    end
  end

  defp transition_attrs(_socket), do: {:error, "Choose a valid activation transition."}

  defp transition_mode(duration_ms) when is_integer(duration_ms) and duration_ms > 0, do: "custom"
  defp transition_mode(_duration_ms), do: "default"

  defp transition_fields(duration_ms) when is_integer(duration_ms) and duration_ms > 0 do
    cond do
      rem(duration_ms, 60_000) == 0 -> {Integer.to_string(div(duration_ms, 60_000)), "minutes"}
      rem(duration_ms, 1_000) == 0 -> {Integer.to_string(div(duration_ms, 1_000)), "seconds"}
      true -> {Integer.to_string(duration_ms), "milliseconds"}
    end
  end

  defp transition_fields(_duration_ms), do: {"", "seconds"}

  defp transition_unit_multiplier("milliseconds"), do: 1
  defp transition_unit_multiplier("seconds"), do: 1_000
  defp transition_unit_multiplier("minutes"), do: 60_000
  defp transition_unit_multiplier(_unit), do: nil
end
