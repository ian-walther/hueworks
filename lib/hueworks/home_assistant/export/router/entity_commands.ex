defmodule Hueworks.HomeAssistant.Export.Router.EntityCommands do
  @moduledoc false

  require Logger

  alias Hueworks.HomeAssistant.Export.Commands
  alias Hueworks.Control.DesiredState
  alias Hueworks.Control.GroupState
  alias Hueworks.HomeAssistant.Export.Entities
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeAssistant.Export.Publisher
  alias Hueworks.HomeAssistant.Export.Sync
  alias Hueworks.Lights.ManualControl
  alias Hueworks.PresenceInputs

  def handle_switch_command(kind, id, payload, config, publish_fun)
      when kind in [:light, :group, :presence_input] and is_integer(id) and is_binary(payload) and
             is_function(publish_fun, 3) do
    case Messages.normalize_power_payload(payload) do
      :on ->
        apply_power_command(kind, id, :on, config, publish_fun)

      :off ->
        apply_power_command(kind, id, :off, config, publish_fun)

      _ ->
        :ok
    end
  end

  def handle_switch_command(_kind, _id, _payload, _config, _publish_fun), do: :ok

  def handle_light_command(kind, id, payload, config, publish_fun)
      when kind in [:light, :group] and is_integer(id) and is_function(publish_fun, 3) do
    with entity when not is_nil(entity) <- exported_entity(kind, id, :light),
         {:ok, decoded} <- Commands.decode_json_payload(payload),
         {area_id, light_ids} when light_ids != [] <- Entities.control_target(kind, id),
         {:ok, action} <- Commands.normalize_light_command(decoded, entity) do
      dispatch_light_action(action, kind, entity, area_id, light_ids, config, publish_fun)
    else
      _ -> :ok
    end
  end

  def handle_light_command(_kind, _id, _payload, _config, _publish_fun), do: :ok

  defp dispatch_light_action(
         {:power, power},
         kind,
         entity,
         area_id,
         light_ids,
         _config,
         publish_fun
       ) do
    case ManualControl.apply_power_action(area_id, light_ids, power) do
      {:ok, _diff} ->
        publish_optimistic_power_state(kind, entity, light_ids, power, publish_fun)
        :ok

      {:error, reason} ->
        log_refused("power", kind, entity, reason)
    end
  end

  defp dispatch_light_action(
         {:set_state, attrs},
         kind,
         entity,
         area_id,
         light_ids,
         _config,
         publish_fun
       ) do
    case ManualControl.apply_updates(area_id, light_ids, attrs) do
      {:ok, _diff} ->
        publish_optimistic_light_state(kind, entity, light_ids, publish_fun)
        :ok

      {:error, reason} ->
        log_refused("light", kind, entity, reason)
    end
  end

  defp apply_power_command(kind, id, power, _config, publish_fun)
       when kind in [:light, :group] and power in [:on, :off] do
    with entity when not is_nil(entity) <- exported_entity(kind, id, :switch),
         {area_id, light_ids} when light_ids != [] <- Entities.control_target(kind, id) do
      case ManualControl.apply_power_action(area_id, light_ids, power) do
        {:ok, _diff} ->
          publish_optimistic_power_state(kind, entity, light_ids, power, publish_fun)
          :ok

        {:error, reason} ->
          log_refused("switch", kind, entity, reason)
      end
    else
      _ -> :ok
    end
  end

  defp apply_power_command(:presence_input, id, power, config, publish_fun)
       when power in [:on, :off] do
    occupied = power == :on

    case PresenceInputs.set_occupied(id, occupied, refresh_home_assistant: false) do
      # Republished from a fresh read so the discovery keeps naming the input's Area.
      {:ok, input} ->
        Sync.publish_presence_input(publish_fun, input.id, config)

      {:error, reason} ->
        Logger.warning("HA export presence input command failed: #{inspect(reason)}")
    end
  end

  # Each target light is commanded under its own Area, so a group with no Area of its own
  # goes through its placed members; a command none of whose lights has an Area is refused.
  defp log_refused(command, kind, entity, {:invalid_area_id, nil}) do
    Logger.warning(
      "HA export #{command} command ignored kind=#{kind} id=#{entity.id} reason=no_light_in_an_area"
    )
  end

  defp log_refused(command, _kind, _entity, reason) do
    Logger.warning("HA export #{command} command failed: #{inspect(reason)}")
  end

  # The row a light or group command may act on: one that is exported, in the command's form.
  defp exported_entity(kind, id, mode) do
    entity = Entities.fetch_entity(kind, id)

    if Entities.exportable?(entity) and Messages.entity_export_mode(entity) == mode,
      do: entity,
      else: nil
  end

  # A command can succeed without changing intent, as when a failed circadian
  # calculation holds a light off or a forced member keeps a group on. Home
  # Assistant is told only what the members' desired state adds up to.
  defp publish_optimistic_power_state(kind, entity, light_ids, power, publish_fun)
       when kind in [:light, :group] and is_map(entity) do
    if desired_power(light_ids) == power do
      kind
      |> Commands.optimistic_power_state(entity, power)
      |> then(&Publisher.publish_optimistic_entity_state(publish_fun, kind, entity, &1))
    end
  end

  defp desired_power(light_ids) do
    light_ids
    |> Enum.map(&DesiredState.get(:light, &1))
    |> Enum.reject(&is_nil/1)
    |> GroupState.derive_from_states(length(light_ids))
    |> Map.get(:power)
  end

  # A light command asks for on. Home Assistant is told what was committed (the scene's
  # levels, the manual baseline, a Force Off that kept the light off), and nothing when the
  # committed power is not on, the rule the power path follows.
  defp publish_optimistic_light_state(kind, entity, light_ids, publish_fun)
       when kind in [:light, :group] and is_map(entity) do
    state = ManualControl.committed_state(light_ids)

    if Map.get(state, :power) == :on do
      Publisher.publish_optimistic_entity_state(publish_fun, kind, entity, state)
    end
  end
end
