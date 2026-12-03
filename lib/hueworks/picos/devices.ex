defmodule Hueworks.Picos.Devices do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.ForeignKeys
  alias Hueworks.Picos.Config
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, PicoButton, PicoDevice}
  alias Hueworks.Util

  def list_for_bridge(bridge_id) when is_integer(bridge_id) do
    Repo.all(
      from(pd in PicoDevice,
        where: pd.bridge_id == ^bridge_id
      )
    )
    |> Repo.preload([:area, buttons: from(pb in PicoButton, order_by: [asc: pb.button_number])])
    |> Enum.sort_by(fn device ->
      {Util.display_name(device) |> String.downcase(), device.id}
    end)
  end

  def get(id) when is_integer(id) do
    PicoDevice
    |> Repo.get(id)
    |> case do
      nil ->
        nil

      device ->
        Repo.preload(device, [
          :area,
          buttons: from(pb in PicoButton, order_by: [asc: pb.button_number])
        ])
    end
  end

  # The stored row decides: a configured Pico keeps its Area, whichever page asks (its
  # control groups and bindings are held to that Area). Only `area_id` and the
  # `"area_override"` metadata key change. `Clone` moves a destination's Area with its own
  # changeset and does not go through this rule.
  def set_area(%PicoDevice{id: device_id}, area_id) do
    area_id = Util.parse_optional_integer(area_id)

    in_device_transaction(device_id, fn device ->
      if Config.configured?(device) and area_id != device.area_id do
        Repo.rollback(:config_present)
      else
        device
        |> PicoDevice.changeset(area_attrs(device, area_id))
        |> ForeignKeys.write([{:area_id, Area}], &Repo.update/1)
      end
    end)
  end

  def update_display_name(%PicoDevice{id: device_id}, attrs) when is_map(attrs) do
    attrs =
      attrs
      |> Map.update(:display_name, nil, &Util.normalize_display_name/1)

    in_device_transaction(device_id, fn device ->
      device
      |> PicoDevice.changeset(attrs)
      |> ForeignKeys.write([{:area_id, Area}], &Repo.update/1)
    end)
  end

  def update_display_name(%PicoDevice{} = device, display_name) do
    update_display_name(device, %{display_name: display_name})
  end

  defp area_attrs(device, nil) do
    %{
      area_id: auto_detected_area_id(device),
      metadata: Map.put(device.metadata || %{}, "area_override", false)
    }
  end

  defp area_attrs(device, area_id) do
    %{area_id: area_id, metadata: Map.put(device.metadata || %{}, "area_override", true)}
  end

  # Re-reads the device row inside one immediate transaction and hands it to `fun`, which
  # answers `{:ok, updated}` or `{:error, reason}`. A row that is gone is
  # `{:error, :device_not_found}`.
  defp in_device_transaction(device_id, fun) do
    fn ->
      with %PicoDevice{} = device <- get(device_id) || {:error, :device_not_found},
           {:ok, updated} <- fun.(device) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction(mode: :immediate)
    |> case do
      {:ok, updated} -> {:ok, get(updated.id)}
      {:error, reason} -> {:error, reason}
    end
  end

  def area_override?(%PicoDevice{} = device) do
    Map.get(device.metadata || %{}, "area_override") == true
  end

  # The detected Area as long as it still exists; deleting an Area does not revisit the
  # Pico metadata that remembers it.
  def auto_detected_area_id(%PicoDevice{} = device) do
    (device.metadata || %{})
    |> Map.get("detected_area_id")
    |> Util.parse_optional_integer()
    |> existing_area_id()
  end

  defp existing_area_id(nil), do: nil

  defp existing_area_id(area_id) do
    if Repo.exists?(from(a in Area, where: a.id == ^area_id)), do: area_id
  end
end
