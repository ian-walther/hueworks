defmodule Hueworks.Scenes.Components do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Repo
  alias Hueworks.Scenes.PowerPolicy
  alias Hueworks.Schemas.LightState.ManualConfig

  alias Hueworks.Schemas.{
    Light,
    LightState,
    Scene,
    SceneComponent,
    SceneComponentLight
  }

  @doc """
  Every light the scene's components hold a row for, whether or not the scene applies to
  it (compare `Scenes.Active.scene_light_ids/1`).
  """
  def light_ids(scene_id) when is_integer(scene_id) do
    Repo.all(
      from(scl in SceneComponentLight,
        join: sc in SceneComponent,
        on: sc.id == scl.scene_component_id,
        where: sc.scene_id == ^scene_id,
        distinct: true,
        select: scl.light_id
      )
    )
  end

  @doc """
  Replaces a scene's components and their lights in one transaction.

  Never raises on a bad component: it rolls back and answers `{:error, reason}`, where
  `reason` is `:invalid_light_state`, `:invalid_color_targets`,
  `{:presence_input_required, light_id}` (a Follow Presence light with no Presence Input),
  `:stale_reference` (a light or Presence Input that no longer exists), or
  `{:invalid_component, changeset}`.
  """
  def replace(%Scene{} = scene, components) when is_list(components) do
    Repo.transaction(fn ->
      components = keep_scene_area_lights(components, scene)

      Repo.delete_all(from(sc in SceneComponent, where: sc.scene_id == ^scene.id))

      Enum.each(components, &insert_component(&1, scene))
    end)
  end

  defp insert_component(component, scene) do
    with {:ok, resolved_light_state} <- resolve_component_light_state(component),
         :ok <- validate_component_targets(component, resolved_light_state.light_state),
         {:ok, scene_component} <- insert_scene_component(component, scene, resolved_light_state),
         :ok <- insert_scene_component_lights(scene_component, component) do
      scene_component
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A light that has moved to another Area is dropped from the scene on save, so a stale
  # member left behind by the move is pruned the next time the editor saves. A light that
  # no longer exists at all was deleted while the editor was open, which the editor reports.
  defp keep_scene_area_lights(components, %Scene{area_id: area_id}) do
    light_ids = components |> Enum.flat_map(&Map.get(&1, :light_ids, [])) |> Enum.uniq()

    area_by_light_id =
      from(l in Light, where: l.id in ^light_ids, select: {l.id, l.area_id})
      |> Repo.all()
      |> Map.new()

    if Enum.all?(light_ids, &Map.has_key?(area_by_light_id, &1)) do
      Enum.map(components, fn component ->
        Map.update(component, :light_ids, [], fn ids ->
          Enum.filter(ids, &(Map.get(area_by_light_id, &1) == area_id))
        end)
      end)
    else
      Repo.rollback(:stale_reference)
    end
  end

  defp insert_scene_component(component, scene, resolved_light_state) do
    %SceneComponent{}
    |> SceneComponent.changeset(%{
      name: Map.get(component, :name),
      scene_id: scene.id,
      light_state_id: resolved_light_state.light_state_id,
      embedded_manual_config: resolved_light_state.embedded_manual_config,
      metadata: %{}
    })
    |> insert()
    |> case do
      {:ok, scene_component} -> {:ok, scene_component}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:invalid_component, changeset}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_scene_component_lights(scene_component, component) do
    component
    |> Map.get(:light_ids, [])
    |> Enum.reduce_while(:ok, fn light_id, :ok ->
      %SceneComponentLight{}
      |> SceneComponentLight.changeset(%{
        scene_component_id: scene_component.id,
        light_id: light_id,
        default_power: default_power_for_light(component, light_id),
        presence_input_id: presence_input_for_light(component, light_id)
      })
      |> insert()
      |> case do
        {:ok, _join} ->
          {:cont, :ok}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:halt, {:error, component_light_error(changeset, light_id)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp component_light_error(%Ecto.Changeset{errors: errors} = changeset, light_id) do
    if Keyword.has_key?(errors, :presence_input_id) do
      {:presence_input_required, light_id}
    else
      {:invalid_component, changeset}
    end
  end

  # SQLite names no constraint in a foreign-key violation, so the changeset cannot catch
  # it and the insert raises: a light or Presence Input the editor still shows was deleted
  # in another tab.
  defp insert(changeset) do
    Repo.insert(changeset)
  rescue
    Ecto.ConstraintError -> {:error, :stale_reference}
  end

  def effective_light_state(component) when is_map(component) do
    component
    |> resolve_component_light_state()
    |> case do
      {:ok, resolved_light_state} -> resolved_light_state.light_state
      _ -> nil
    end
  end

  defp default_power_for_light(component, light_id) do
    component
    |> light_defaults()
    |> light_default_lookup(light_id)
    |> PowerPolicy.parse()
  end

  defp presence_input_for_light(component, light_id) do
    if default_power_for_light(component, light_id) == :follow_presence do
      component
      |> presence_inputs()
      |> light_default_lookup(light_id)
      |> Hueworks.Util.parse_id()
    end
  end

  defp resolve_component_light_state(component) do
    case component_embedded_manual_config(component) do
      nil ->
        resolve_saved_component_light_state(component)

      config ->
        case ManualConfig.normalize(config) do
          {:ok, normalized} ->
            {:ok,
             %{
               light_state_id: nil,
               embedded_manual_config: normalized,
               light_state: %LightState{type: :manual, config: normalized}
             }}

          {:error, _errors} ->
            {:error, :invalid_light_state}
        end
    end
  end

  defp resolve_saved_component_light_state(component) do
    case Map.get(component, :light_state) do
      %LightState{type: type} = state when type in [:manual, :circadian] ->
        {:ok,
         %{
           light_state_id: state.id,
           embedded_manual_config: nil,
           light_state: state
         }}

      _ ->
        with state_id when state_id not in [nil, "new", "new_manual", "new_circadian"] <-
               Map.get(component, :light_state_id),
             id when is_integer(id) <- Hueworks.Util.parse_id(state_id),
             %LightState{type: type} = state when type in [:manual, :circadian] <-
               Repo.get(LightState, id) do
          {:ok,
           %{
             light_state_id: state.id,
             embedded_manual_config: nil,
             light_state: state
           }}
        else
          _ -> {:error, :invalid_light_state}
        end
    end
  end

  defp validate_component_targets(component, %LightState{type: :manual, config: config}) do
    if color_targets_allowed?(config, Map.get(component, :light_ids, [])) do
      :ok
    else
      {:error, :invalid_color_targets}
    end
  end

  defp validate_component_targets(_component, _light_state), do: :ok

  @doc """
  Whether a manual state with `config` may target `light_ids`: a color state may target
  only lights that support color.
  """
  def color_targets_allowed?(config, light_ids) when is_list(light_ids) do
    not (manual_color_mode?(config) and
           Repo.exists?(from(l in Light, where: l.id in ^light_ids and l.supports_color != true)))
  end

  defp manual_color_mode?(config) when is_map(config) do
    LightState.manual_mode(config) == :color
  end

  defp manual_color_mode?(_config), do: false

  defp light_defaults(component) do
    Map.get(component, :light_defaults) ||
      Map.get(component, "light_defaults") ||
      %{}
  end

  defp presence_inputs(component) do
    Map.get(component, :light_presence_inputs) ||
      Map.get(component, "light_presence_inputs") ||
      %{}
  end

  defp light_default_lookup(defaults, light_id) when is_map(defaults) do
    cond do
      Map.has_key?(defaults, light_id) ->
        Map.get(defaults, light_id)

      Map.has_key?(defaults, to_string(light_id)) ->
        Map.get(defaults, to_string(light_id))

      true ->
        nil
    end
  end

  defp light_default_lookup(_defaults, _light_id), do: nil

  defp component_embedded_manual_config(component) do
    component
    |> Map.get(:embedded_manual_config, Map.get(component, "embedded_manual_config"))
    |> case do
      config when is_map(config) and map_size(config) > 0 -> config
      _ -> nil
    end
  end
end
