defmodule HueworksWeb.LightsLive.ActionFlow do
  @moduledoc false

  alias HueworksWeb.LightsLive.Actions
  alias HueworksWeb.LightsLive.StateUpdates

  @level_events ~w(set_brightness set_color_temp set_color)
  def level_events, do: @level_events
  def action_events, do: ["toggle" | @level_events]

  def run(event, params, assigns) do
    with {:ok, {type, id, action}} <- action_request(event, params, assigns),
         {:ok, result} <- Actions.dispatch(type, id, action) do
      {:ok, StateUpdates.apply_action_result(assigns, result)}
    end
  end

  defp action_request("toggle", %{"type" => "light", "id" => id}, assigns),
    do: {:ok, {"light", id, {:toggle, assigns.light_state}}}

  defp action_request("toggle", %{"type" => "group", "id" => id}, assigns),
    do: {:ok, {"group", id, {:toggle, assigns.group_state}}}

  defp action_request("toggle", %{"type" => type, "id" => id}, _assigns),
    do: {:error, "ERROR #{type} #{id}: unsupported"}

  defp action_request(
         "set_brightness",
         %{"type" => type, "id" => id, "level" => level},
         _assigns
       ),
       do: {:ok, {type, id, {:brightness, level}}}

  defp action_request(
         "set_color_temp",
         %{"type" => type, "id" => id, "kelvin" => kelvin},
         _assigns
       ),
       do: {:ok, {type, id, {:color_temp, kelvin}}}

  defp action_request(
         "set_color",
         %{"type" => type, "id" => id, "hue" => hue, "saturation" => saturation},
         _assigns
       ),
       do: {:ok, {type, id, {:color, hue, saturation}}}

  defp action_request(_, _, _), do: {:error, "Invalid light control"}
end
