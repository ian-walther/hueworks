defmodule Hueworks.Picos.Actions do
  @moduledoc false

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Lights.ManualControl
  alias Hueworks.Picos
  alias Hueworks.Picos.Targets
  alias Hueworks.Repo
  alias Hueworks.Scenes
  alias Hueworks.Schemas.PicoButton.ActionConfig
  alias Hueworks.Schemas.{PicoButton, PicoDevice}
  alias Phoenix.PubSub

  def handle_button_press(bridge_id, button_source_id, topic)
      when is_integer(bridge_id) and is_binary(button_source_id) and is_binary(topic) do
    Logger.info(
      "[pico-trace] handle_button_press_start bridge_id=#{bridge_id} button_source_id=#{inspect(button_source_id)}"
    )

    button =
      Repo.one(
        from(pb in PicoButton,
          join: pd in PicoDevice,
          on: pd.id == pb.pico_device_id,
          where: pd.bridge_id == ^bridge_id and pb.source_id == ^button_source_id,
          preload: [pico_device: pd]
        )
      )

    case button do
      nil ->
        Logger.warning(
          "[pico-trace] handle_button_press_missing_mapping bridge_id=#{bridge_id} button_source_id=#{inspect(button_source_id)}"
        )

        :ignored

      %PicoButton{} = button ->
        timestamp = DateTime.utc_now() |> DateTime.truncate(:second)

        button
        |> PicoButton.changeset(%{last_pressed_at: timestamp})
        |> Repo.update!()

        broadcast_press(topic, button.pico_device_id, button.source_id)

        result =
          if button.enabled do
            execute_button_action(button)
          else
            Logger.info(
              "[pico-trace] handle_button_press_ignored bridge_id=#{bridge_id} button_source_id=#{inspect(button_source_id)} reason=:button_disabled"
            )

            :ignored
          end

        Logger.info(
          "[pico-trace] handle_button_press_complete bridge_id=#{bridge_id} pico_device_id=#{button.pico_device_id} button_source_id=#{inspect(button.source_id)} button_number=#{inspect(button.button_number)} slot_index=#{inspect(button.slot_index)} slot_label=#{inspect(Picos.button_slot_label(button.pico_device, button.slot_index))} binding=#{inspect(Picos.button_binding_summary(button, button.pico_device))} action_type=#{inspect(button.action_type)} action_config=#{inspect(button.action_config)} result=#{inspect(result)}"
        )

        result
    end
  end

  defp execute_button_action(%PicoButton{action_type: nil}), do: :ignored

  defp execute_button_action(%PicoButton{pico_device: %{area_id: area_id}})
       when not is_integer(area_id) do
    Logger.warning("[pico-trace] execute_button_action_ignored reason=:missing_area")
    :ignored
  end

  defp execute_button_action(%PicoButton{
         action_type: action_type,
         pico_device: device,
         action_config: config
       })
       when action_type in ["turn_on", "turn_off", "toggle_any_on"] do
    light_ids = action_light_ids(config, device)

    action =
      case action_type do
        "turn_on" ->
          :on

        "turn_off" ->
          :off

        "toggle_any_on" ->
          if Enum.any?(light_ids, &ManualControl.already_on?/1), do: :off, else: :on
      end

    Logger.info(
      "[pico-trace] execute_button_action area_id=#{device.area_id} action=#{inspect(action)} light_ids=#{inspect(light_ids)}"
    )

    _ = ManualControl.apply_power_action(light_ids, action)
    :handled
  end

  defp execute_button_action(%PicoButton{
         action_type: "activate_scene",
         pico_device: device,
         action_config: %ActionConfig{target_kind: :scene, scene_id: scene_id}
       })
       when is_integer(scene_id) do
    Logger.info(
      "[pico-trace] execute_button_action area_id=#{device.area_id} action=:activate_scene scene_id=#{scene_id}"
    )

    case Scenes.activate_scene(scene_id) do
      {:ok, _diff, _updated} -> :handled
      _ -> :ignored
    end
  end

  defp execute_button_action(button) do
    Logger.info(
      "[pico-trace] execute_button_action_ignored action_type=#{inspect(button.action_type)}"
    )

    :ignored
  end

  # The current targets decide: a stored `target_kind` (control groups or a scene) wins over
  # a legacy light list a row bound before BH-PIC-3 may still carry.
  defp action_light_ids(
         %ActionConfig{target_kind: :control_groups, target_ids: target_ids},
         device
       )
       when is_list(target_ids) do
    selected_group_ids = MapSet.new(target_ids)

    groups =
      device
      |> Picos.control_groups()
      |> Enum.filter(&MapSet.member?(selected_group_ids, &1["id"]))

    Targets.expand_area_targets(
      device.area_id,
      Enum.flat_map(groups, & &1["group_ids"]),
      Enum.flat_map(groups, & &1["light_ids"])
    )
  end

  # Legacy five-button preset lights, used only when no current target is stored, held to
  # the lights that still exist in the Pico's Area, as control-group targets are.
  defp action_light_ids(%ActionConfig{target_kind: nil, light_ids: light_ids}, device)
       when light_ids != [] do
    Targets.expand_area_targets(device.area_id, [], light_ids)
  end

  defp action_light_ids(_config, _device), do: []

  defp broadcast_press(topic, pico_device_id, button_source_id) do
    PubSub.broadcast(
      Hueworks.PubSub,
      topic,
      {:pico_button_press, pico_device_id, button_source_id}
    )
  end
end
