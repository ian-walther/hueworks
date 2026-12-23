defmodule Hueworks.HomeAssistant.Export.Commands do
  @moduledoc false

  alias Hueworks.Control.LightStateSemantics
  alias Hueworks.Control.State
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.Kelvin
  alias Hueworks.Util

  def normalize_light_command(%{} = payload, entity) when is_map(entity) do
    state = Messages.normalize_power_payload(Map.get(payload, "state"))

    brightness =
      if Map.get(entity, :supports_brightness, true),
        do: command_brightness(payload["brightness"])

    kelvin =
      if entity.supports_temp == true do
        command_kelvin(Map.get(payload, "color_temp"), entity)
      end

    {x, y} =
      if entity.supports_color == true do
        Messages.normalize_export_xy(Map.get(payload, "color"))
      else
        {nil, nil}
      end

    base_attrs =
      %{}
      |> Util.put_unless_nil(:brightness, brightness)
      |> Util.put_unless_nil(:kelvin, kelvin)
      |> Util.put_unless_nil(:x, x)
      |> Util.put_unless_nil(:y, y)

    attrs =
      base_attrs
      |> Util.put_unless_nil(:power, if(map_size(base_attrs) > 0, do: :on))

    cond do
      state == :off ->
        {:ok, {:power, :off}}

      state == :on and map_size(attrs) == 0 ->
        {:ok, {:power, :on}}

      map_size(attrs) > 0 ->
        {:ok, {:set_state, attrs}}

      true ->
        :error
    end
  end

  def normalize_light_command(_payload, _entity), do: :error

  # A command's values are held to what the JSON API accepts and discovery advertises: a
  # brightness sent with a light on is at least 1, and a Kelvin is inside the light's range.
  defp command_brightness(value) do
    case Util.to_number(value) do
      nil -> nil
      number -> Util.clamp(round(number), 1, 100)
    end
  end

  defp command_kelvin(value, entity) do
    case Util.to_number(value) do
      nil ->
        nil

      number ->
        {min_kelvin, max_kelvin} = Kelvin.derive_range(entity)
        Util.clamp(round(number), min_kelvin, max_kelvin)
    end
  end

  def decode_json_payload(payload) when is_binary(payload) do
    case Jason.decode(String.trim(payload)) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _ -> :error
    end
  end

  def decode_json_payload(payload) do
    payload
    |> IO.iodata_to_binary()
    |> decode_json_payload()
  end

  def optimistic_power_state(kind, entity, power)
      when kind in [:light, :group] and is_map(entity) and power in [:on, :off] do
    case power do
      :off -> %{power: :off}
      :on -> LightStateSemantics.merge_state(State.get(kind, entity.id) || %{}, %{power: :on})
    end
  end
end
