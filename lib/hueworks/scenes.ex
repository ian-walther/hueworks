defmodule Hueworks.Scenes do
  @moduledoc """
  Query helpers for scenes.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Scenes.Active
  alias Hueworks.Scenes.Apply, as: SceneApply
  alias Hueworks.Scenes.Components
  alias Hueworks.Scenes.LightStates
  alias Hueworks.Scenes.Persistence
  alias Hueworks.ActiveScenes
  alias Hueworks.Repo
  alias Hueworks.Schemas.Scene

  @type scene_apply_result :: {:ok, map(), map()} | {:error, term()}
  @type scene_result :: {:ok, struct()} | {:error, term()}
  @type light_state_type :: :manual | :circadian

  @spec list_scenes_for_area(integer()) :: list(struct())
  def list_scenes_for_area(area_id) do
    Repo.all(from(s in Scene, where: s.area_id == ^area_id, order_by: [asc: s.name]))
  end

  @spec list_manual_light_states() :: list(struct())
  def list_manual_light_states do
    LightStates.list_manual()
  end

  @spec list_editable_light_states() :: list(struct())
  def list_editable_light_states do
    LightStates.list_editable()
  end

  @spec list_editable_light_states_with_usage() :: list(map())
  def list_editable_light_states_with_usage do
    LightStates.list_editable_with_usage()
  end

  @spec get_editable_light_state(integer() | term()) :: struct() | nil
  def get_editable_light_state(id), do: LightStates.get_editable(id)

  @spec light_state_usages(integer() | term()) :: list(map())
  def light_state_usages(id), do: LightStates.usages(id)

  @spec create_light_state(String.t(), light_state_type(), map()) ::
          {:ok, struct()} | {:error, term()}
  def create_light_state(name, type, config \\ %{})

  def create_light_state(name, type, config), do: LightStates.create(name, type, config)

  @spec update_light_state(integer(), map()) :: {:ok, struct()} | {:error, term()}
  def update_light_state(id, attrs), do: LightStates.update(id, attrs)

  @spec duplicate_light_state(integer()) :: {:ok, struct()} | {:error, term()}
  def duplicate_light_state(id), do: LightStates.duplicate(id)

  @spec delete_light_state(integer()) :: :ok | {:error, term()}
  def delete_light_state(id) do
    LightStates.delete(id)
  end

  def create_manual_light_state(name, config \\ %{}),
    do: create_light_state(name, :manual, config)

  def create_scene(attrs) do
    Persistence.create(attrs)
  end

  @spec get_scene(term()) :: struct() | nil
  def get_scene(id), do: Repo.get(Scene, id)

  @doc "Whether a scene of the Area shows `name` (its `display_name`, else its `name`)."
  def shown_name_taken?(area_id, name) when is_binary(name) do
    Repo.exists?(
      from(s in Scene,
        where:
          s.area_id == ^area_id and
            fragment("coalesce(?, ?)", s.display_name, s.name) == ^name
      )
    )
  end

  @spec update_scene(struct(), map()) :: scene_result()
  def update_scene(scene, attrs) do
    Persistence.update(scene, attrs)
  end

  @doc """
  Creates a scene together with its components in one transaction. Answers
  `{:error, %Ecto.Changeset{}}` for a refused scene row, or a `replace_scene_components/2`
  reason for refused components; either way nothing is saved.
  """
  @spec create_scene_with_components(map(), list(map())) :: scene_result()
  def create_scene_with_components(attrs, components),
    do: Persistence.create_with_components(attrs, components)

  @doc """
  Updates a scene and replaces its components in one transaction, with the errors of
  `create_scene_with_components/2`.
  """
  @spec update_scene_with_components(struct(), map(), list(map())) :: scene_result()
  def update_scene_with_components(scene, attrs, components),
    do: Persistence.update_with_components(scene, attrs, components)

  @spec delete_scene(struct()) :: scene_result()
  def delete_scene(scene) do
    Persistence.delete(scene)
  end

  @spec refresh_active_scene(integer()) :: scene_apply_result()
  def refresh_active_scene(scene_id), do: Active.refresh_scene(scene_id)

  def active_scene_rehydrate_needed?(scene_id), do: Active.rehydrate_needed?(scene_id)

  def active_scene_follow_presence_light_ids(scene_id, presence_input_id),
    do: Active.follow_presence_light_ids(scene_id, presence_input_id)

  @spec refresh_active_scenes_for_light_state(integer()) :: {:ok, list(struct())}
  def refresh_active_scenes_for_light_state(light_state_id),
    do: Active.refresh_for_light_state(light_state_id)

  @spec activate_scene(integer(), keyword()) :: scene_apply_result()
  defdelegate activate_scene(scene_id, opts \\ []), to: SceneApply

  def toggle_activation(scene_id, trace_source) when is_integer(scene_id) do
    case get_scene(scene_id) do
      nil ->
        {:error, :not_found}

      %Scene{} = scene ->
        case ActiveScenes.get_for_area(scene.area_id) do
          %{scene_id: ^scene_id} ->
            :ok = ActiveScenes.clear_for_area(scene.area_id)
            {:ok, :deactivated, scene}

          current_active ->
            trace = activation_trace(scene, current_active, trace_source)

            case activate_scene(scene_id, trace: trace) do
              {:ok, diff, updated} -> {:ok, :activated, scene, diff, updated}
              {:error, reason} -> {:error, reason}
            end
        end
    end
  end

  def toggle_activation(_scene_id, _trace_source), do: {:error, :invalid_args}

  @spec apply_scene(struct(), keyword()) :: scene_apply_result()
  defdelegate apply_scene(scene, opts \\ []), to: SceneApply

  @spec apply_active_scene(struct(), map(), keyword()) :: scene_apply_result()
  defdelegate apply_active_scene(scene, active_scene, opts \\ []), to: SceneApply

  @spec recompute_active_scene_lights(integer(), list(integer()), keyword()) ::
          scene_apply_result()
  def recompute_active_scene_lights(area_id, light_ids, opts \\ [])

  def recompute_active_scene_lights(area_id, light_ids, opts),
    do: Active.recompute_lights(area_id, light_ids, opts)

  @spec recompute_active_circadian_lights(integer(), list(integer()), keyword()) ::
          scene_apply_result()
  def recompute_active_circadian_lights(area_id, light_ids, opts \\ [])

  def recompute_active_circadian_lights(area_id, light_ids, opts),
    do: Active.recompute_circadian_lights(area_id, light_ids, opts)

  @spec replace_scene_components(struct(), list(map())) :: :ok | {:error, term()}
  def replace_scene_components(%Scene{} = scene, components) when is_list(components) do
    Components.replace(scene, components)
  end

  defdelegate scene_component_light_ids(scene_id), to: Components, as: :light_ids

  defp activation_trace(scene, current_active, source) do
    %{
      trace_id: "scene-toggle-#{scene.area_id}-#{System.unique_integer([:positive])}",
      source: to_string(source),
      area_id: scene.area_id,
      previous_scene_id: Map.get(current_active || %{}, :scene_id),
      scene_id: scene.id,
      started_at_ms: System.monotonic_time(:millisecond)
    }
  end
end
