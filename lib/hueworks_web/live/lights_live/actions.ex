defmodule HueworksWeb.LightsLive.Actions do
  @moduledoc false

  alias Hueworks.Color
  alias Hueworks.ControlTargets
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Util
  alias HueworksWeb.LightsLive.Entities

  defmodule Result do
    @moduledoc false

    @enforce_keys [:target_type, :target_id, :attrs, :status]
    defstruct [:target_type, :target_id, :attrs, :status]
  end

  def dispatch(type, id, action) when type in ["light", "group"] do
    with {:ok, entity} <- Entities.fetch(type, id),
         [_ | _] = ids <- ControlTargets.control_target(entity),
         {:ok, attrs, label, detail} <- apply_action(action, entity, ids) do
      {:ok,
       %Result{
         target_type: if(type == "light", do: :light, else: :group),
         target_id: entity.id,
         attrs: attrs,
         status: "#{label} #{type} #{Util.display_name(entity)}#{detail}"
       }}
    else
      [] ->
        {:error, "ERROR #{type} #{id}: no_members"}

      {:error, :scene_active_manual_adjustment_not_allowed} ->
        {:error, scene_active_manual_adjustment_message()}

      {:error, {:invalid_area_id, _}} ->
        {:error, no_area_message(type, id)}

      {:error, reason} ->
        {:error, "ERROR #{type} #{id}: #{Util.format_reason(reason)}"}
    end
  end

  def dispatch(type, id, _action), do: {:error, "ERROR #{type} #{id}: unsupported"}

  defp apply_action({:toggle, states}, entity, ids),
    do: apply_action(toggle_action(states, entity.id), entity, ids)

  defp apply_action(action, _, ids) when action in [:on, :off] do
    with {:ok, attrs} <- ManualControl.apply_power_action(ids, action) do
      {:ok, attrs, action_label(action), ""}
    end
  end

  defp apply_action({:brightness, _}, %{supports_brightness: false}, _),
    do: {:error, :unsupported_capability}

  defp apply_action({:brightness, value}, _, ids) do
    with {:ok, level} <- Util.parse_level(value),
         {:ok, _} <- ManualControl.apply_updates(ids, %{brightness: level}) do
      {:ok, level_attrs(%{brightness: level}, ids), "BRIGHTNESS", " -> #{level}%"}
    end
  end

  defp apply_action({:color_temp, _}, %{supports_temp: false}, _),
    do: {:error, :unsupported_capability}

  defp apply_action({:color_temp, value}, _, ids) do
    with {:ok, kelvin} <- Util.parse_kelvin(value),
         {:ok, _} <- ManualControl.apply_updates(ids, %{kelvin: kelvin}) do
      {:ok, level_attrs(%{kelvin: kelvin}, ids), "TEMP", " -> #{kelvin}K"}
    end
  end

  defp apply_action({:color, _, _}, %{supports_color: false}, _),
    do: {:error, :unsupported_capability}

  defp apply_action({:color, hue, saturation}, _, ids) do
    with {:ok, h, s, x, y} <- parse_color(hue, saturation),
         {:ok, _} <- ManualControl.apply_updates(ids, %{power: :on, x: x, y: y}) do
      {:ok, %{power: :on, x: x, y: y, kelvin: nil, temperature: nil}, "COLOR",
       " -> #{h}° / #{s}%"}
    end
  end

  defp apply_action(_, _, _), do: {:error, :unsupported}

  # A level sent to a target that is off switches it on (BH-SCN-5), so the card shows the
  # target on at once when the committed state says so. A brightness of 0 wakes nothing.
  defp level_attrs(attrs, light_ids) do
    case ManualControl.committed_state(light_ids) do
      %{power: :on} -> Map.put(attrs, :power, :on)
      _other -> attrs
    end
  end

  defp no_area_message(type, id),
    do: "ERROR #{type} #{id}: not in an Area. Assign it to an Area to control it."

  defp toggle_action(state_map, id) do
    case Map.get(state_map, id, %{}) do
      %{power: :on} -> :off
      _ -> :on
    end
  end

  defp action_label(:on), do: "ON"
  defp action_label(:off), do: "OFF"

  defp scene_active_manual_adjustment_message do
    "Brightness, temperature, and color are read-only while a scene is active. Deactivate the scene to adjust them manually."
  end

  defp parse_color(hue, saturation) do
    with parsed_hue when is_integer(parsed_hue) <- Util.normalize_hue_degrees(hue),
         parsed_saturation when is_integer(parsed_saturation) <-
           Util.normalize_saturation(saturation) do
      {x, y} = Color.hs_to_xy(parsed_hue, parsed_saturation)
      {:ok, parsed_hue, parsed_saturation, x, y}
    else
      _ -> {:error, :invalid_color}
    end
  end
end
