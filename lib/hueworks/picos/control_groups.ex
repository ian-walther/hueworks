defmodule Hueworks.Picos.ControlGroups do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Picos.Devices
  alias Hueworks.Picos.Targets
  alias Hueworks.Repo
  alias Hueworks.Schemas.PicoButton.ActionConfig, as: StoredActionConfig
  alias Hueworks.Schemas.{PicoButton, PicoDevice}

  def normalize(groups) when is_list(groups) do
    groups
    |> Enum.flat_map(fn
      %{} = group ->
        id = Map.get(group, "id") || Map.get(group, :id)
        name = Map.get(group, "name") || Map.get(group, :name)

        if is_binary(id) and is_binary(name) and String.trim(name) != "" do
          [
            %{
              "id" => id,
              "name" => String.trim(name),
              "group_ids" =>
                group
                |> Map.get("group_ids", Map.get(group, :group_ids))
                |> Targets.normalize_integer_ids(),
              "light_ids" =>
                group
                |> Map.get("light_ids", Map.get(group, :light_ids))
                |> Targets.normalize_integer_ids()
            }
          ]
        else
          []
        end

      _ ->
        []
    end)
  end

  def normalize(_groups), do: []

  def list_for_device(%PicoDevice{} = device) do
    device
    |> Map.get(:metadata, %{})
    |> Map.get("control_groups", [])
    |> normalize()
  end

  # Both writers re-read the device row inside one immediate transaction and change the
  # stored control-group list, never the caller's struct, so a page that loaded earlier
  # changes only the group it names. Two pages editing the same group stay last-write-wins.
  def save(%PicoDevice{id: device_id}, attrs) when is_map(attrs) do
    in_device_transaction(device_id, fn device ->
      case saved_groups(device, attrs) do
        {:ok, groups} -> put_control_groups(device, groups)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def delete(%PicoDevice{id: device_id}, group_id) when is_binary(group_id) do
    in_device_transaction(device_id, fn device ->
      device
      |> list_for_device()
      |> Enum.reject(&(&1["id"] == group_id))
      |> then(&put_control_groups(device, &1))

      device_id
      |> buttons_for_group(group_id)
      |> Enum.each(&remove_group_target!(&1, group_id))
    end)
  end

  defp in_device_transaction(device_id, fun) do
    fn ->
      case Repo.get(PicoDevice, device_id) do
        nil -> Repo.rollback(:device_not_found)
        device -> fun.(device)
      end
    end
    |> Repo.transaction(mode: :immediate)
    |> case do
      {:ok, _result} -> {:ok, Devices.get(device_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp saved_groups(device, attrs) do
    with area_id when is_integer(area_id) <- device.area_id,
         name when is_binary(name) and name != "" <- String.trim(attrs["name"] || ""),
         group_id <- attrs["id"] || Ecto.UUID.generate() do
      group_ids = Targets.normalize_integer_ids(attrs["group_ids"])
      light_ids = Targets.normalize_integer_ids(attrs["light_ids"])

      if Targets.valid_area_targets?(area_id, group_ids, light_ids) do
        groups =
          device
          |> list_for_device()
          |> Enum.reject(&(&1["id"] == group_id))
          |> Kernel.++([
            %{
              "id" => group_id,
              "name" => name,
              "group_ids" => group_ids,
              "light_ids" => light_ids
            }
          ])
          |> Enum.sort_by(&String.downcase(&1["name"]))

        {:ok, groups}
      else
        {:error, :invalid_targets}
      end
    else
      nil -> {:error, :missing_area}
      _ -> {:error, :invalid_name}
    end
  end

  # `device` is the row just read inside the transaction; only its `"control_groups"` key
  # changes.
  defp put_control_groups(%PicoDevice{} = device, groups) do
    device
    |> PicoDevice.changeset(%{
      metadata: Map.put(device.metadata || %{}, "control_groups", groups)
    })
    |> Repo.update()
    |> case do
      {:ok, updated} -> updated
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  # The deleted group leaves the button's targets; a button with no target left is unbound.
  defp remove_group_target!(%PicoButton{} = button, group_id) do
    case PicoButton.action_config_struct(button).target_ids -- [group_id] do
      [] ->
        button
        |> Ecto.Changeset.change(%{action_type: nil, enabled: true})
        |> Ecto.Changeset.put_embed(:action_config, nil)
        |> Repo.update!()

      remaining ->
        # `on_replace: :update` takes the fields to change as a map.
        button
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.put_embed(:action_config, %{target_ids: remaining})
        |> Repo.update!()
    end
  end

  def clone_for_copy(%PicoDevice{} = device) do
    device
    |> list_for_device()
    |> Enum.map(fn group ->
      %{
        "id" => Ecto.UUID.generate(),
        "source_id" => group["id"],
        "name" => group["name"],
        "group_ids" => group["group_ids"],
        "light_ids" => group["light_ids"]
      }
    end)
  end

  defp buttons_for_group(device_id, group_id) do
    Repo.all(from(pb in PicoButton, where: pb.pico_device_id == ^device_id))
    |> Enum.filter(fn button ->
      case PicoButton.action_config_struct(button) do
        %StoredActionConfig{target_kind: :control_groups, target_ids: target_ids} ->
          group_id in target_ids

        _ ->
          false
      end
    end)
  end
end
