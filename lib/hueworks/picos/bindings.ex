defmodule Hueworks.Picos.Bindings do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Picos
  alias Hueworks.Picos.Targets
  alias Hueworks.Repo
  alias Hueworks.Schemas.PicoButton.ActionConfig, as: StoredActionConfig
  alias Hueworks.Schemas.{PicoButton, PicoDevice}
  alias Hueworks.Util

  @five_button_preset "overhead_lamps_all_toggle"

  def assign_button_binding(%PicoDevice{id: device_id}, button_source_id, attrs)
      when is_binary(button_source_id) and is_map(attrs) do
    with %PicoDevice{} = device <- Repo.get(PicoDevice, device_id) || {:error, :device_not_found},
         area_id when is_integer(area_id) <- device.area_id,
         {:ok, action_type} <- binding_action_type(attrs["action"]),
         {:ok, action_config} <- binding_action_config(device, attrs) do
      case Repo.one(
             from(pb in PicoButton,
               where: pb.pico_device_id == ^device.id and pb.source_id == ^button_source_id
             )
           ) do
        nil ->
          {:error, :button_not_found}

        button ->
          button
          |> PicoButton.changeset(%{
            action_type: action_type,
            action_config: Map.put(action_config, "area_id", area_id),
            enabled: true
          })
          |> Repo.update()
      end
    else
      nil -> {:error, :missing_area}
      {:error, _} = error -> error
    end
  end

  def clear_button_binding(%PicoButton{} = button) do
    case Repo.get(PicoButton, button.id) do
      nil ->
        {:error, missing_button_reason(button)}

      stored ->
        stored
        |> Ecto.Changeset.change(%{
          action_type: nil,
          enabled: true
        })
        |> Ecto.Changeset.put_embed(:action_config, nil)
        |> Repo.update()
    end
  end

  def save_five_button_preset(%PicoDevice{id: device_id}, attrs) when is_map(attrs) do
    with %PicoDevice{} = device <- Repo.get(PicoDevice, device_id) || {:error, :device_not_found},
         device =
           Repo.preload(device, buttons: from(pb in PicoButton, order_by: [asc: pb.slot_index])),
         :ok <- validate_five_button_device(device),
         area_id when is_integer(area_id) <- device.area_id do
      primary =
        Targets.expand_area_targets(
          area_id,
          attrs["primary_group_ids"],
          attrs["primary_light_ids"]
        )

      secondary =
        Targets.expand_area_targets(
          area_id,
          attrs["secondary_group_ids"],
          attrs["secondary_light_ids"]
        )

      all_target = Enum.uniq(primary ++ secondary)
      buttons_by_slot = buttons_by_slot(device)

      button_updates = [
        {0, "turn_on", primary},
        {1, "turn_on", secondary},
        {2, "toggle_any_on", all_target},
        {3, "turn_off", secondary},
        {4, "turn_off", primary}
      ]

      Repo.transaction(fn ->
        Enum.each(button_updates, fn {slot_index, action_type, light_ids} ->
          button = Map.get(buttons_by_slot, slot_index)

          if button do
            button
            |> PicoButton.changeset(%{
              slot_index: slot_index,
              action_type: action_type,
              action_config: %{"light_ids" => light_ids},
              enabled: true,
              metadata: Map.put(button.metadata || %{}, "preset", @five_button_preset)
            })
            |> Repo.update!()
          end
        end)

        device
        |> PicoDevice.changeset(%{
          metadata:
            (device.metadata || %{})
            |> Map.put("preset", @five_button_preset)
            |> Map.put(
              "primary",
              normalize_saved_target(attrs["primary_group_ids"], attrs["primary_light_ids"])
            )
            |> Map.put(
              "secondary",
              normalize_saved_target(attrs["secondary_group_ids"], attrs["secondary_light_ids"])
            )
        })
        |> Repo.update!()
      end)

      {:ok, Picos.get_device(device.id)}
    else
      nil -> {:error, :missing_area}
      {:error, _} = error -> error
    end
  end

  def save_five_button_preset(_device, _attrs), do: {:error, :invalid_device}

  def clone_action_config(
        %StoredActionConfig{target_kind: :control_groups, target_ids: target_ids},
        group_id_map,
        area_id
      ) do
    %{
      "target_kind" => "control_groups",
      "target_ids" =>
        target_ids
        |> Enum.map(&Map.get(group_id_map, &1))
        |> Enum.reject(&is_nil/1),
      "area_id" => area_id
    }
  end

  def clone_action_config(
        %StoredActionConfig{target_kind: :scene} = config,
        _group_id_map,
        area_id
      ) do
    target_id = StoredActionConfig.target_id(config)

    %{
      "target_kind" => "scene",
      "target_id" => target_id,
      "area_id" => area_id
    }
  end

  def clone_action_config(%StoredActionConfig{light_ids: light_ids}, _group_id_map, area_id)
      when light_ids != [] do
    %{
      "light_ids" => Targets.normalize_integer_ids(light_ids),
      "area_id" => area_id
    }
  end

  def clone_action_config(_config, _group_id_map, _area_id), do: %{}

  defp binding_action_type("on"), do: {:ok, "turn_on"}
  defp binding_action_type("off"), do: {:ok, "turn_off"}
  defp binding_action_type("toggle"), do: {:ok, "toggle_any_on"}
  defp binding_action_type("activate_scene"), do: {:ok, "activate_scene"}
  defp binding_action_type(_), do: {:error, :invalid_action}

  defp binding_action_config(device, %{
         "target_kind" => "control_groups",
         "target_ids" => target_ids
       }) do
    group_ids =
      target_ids
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    available_group_ids = MapSet.new(Enum.map(Picos.control_groups(device), & &1["id"]))

    if group_ids != [] and Enum.all?(group_ids, &MapSet.member?(available_group_ids, &1)) do
      StoredActionConfig.normalize(%{
        "target_kind" => "control_groups",
        "target_ids" => group_ids
      })
    else
      {:error, :missing_target}
    end
  end

  defp binding_action_config(device, %{"target_kind" => "scene", "target_id" => target_id}) do
    scene_id = Util.parse_optional_integer(target_id)

    if is_integer(device.area_id) and Targets.scene_exists_in_area?(device.area_id, scene_id) do
      StoredActionConfig.normalize(%{"target_kind" => "scene", "target_id" => scene_id})
    else
      {:error, :missing_target}
    end
  end

  defp binding_action_config(_device, _attrs), do: {:error, :missing_target}

  # A button row is removed with its Pico (a sync, "Delete entities", "Delete bridge").
  defp missing_button_reason(%PicoButton{pico_device_id: device_id}) do
    if is_integer(device_id) and Repo.exists?(from(pd in PicoDevice, where: pd.id == ^device_id)),
      do: :button_not_found,
      else: :device_not_found
  end

  defp validate_five_button_device(%PicoDevice{hardware_profile: "5_button", buttons: buttons}) do
    if length(buttons) == 5, do: :ok, else: {:error, :invalid_button_layout}
  end

  defp validate_five_button_device(_device), do: {:error, :unsupported_hardware_profile}

  defp buttons_by_slot(%PicoDevice{} = device) do
    device.buttons
    |> Enum.sort_by(& &1.slot_index)
    |> Map.new(&{&1.slot_index, &1})
  end

  defp normalize_saved_target(group_ids, light_ids) do
    %{
      "group_ids" => Targets.normalize_integer_ids(group_ids),
      "light_ids" => Targets.normalize_integer_ids(light_ids)
    }
  end
end
