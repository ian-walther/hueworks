defmodule Hueworks.Control.Z2MTopology do
  @moduledoc false

  # The subscription and every command topic use the base topic verbatim, so a leading or
  # trailing separator is part of the topic the broker delivers and must be matched.
  def base_levels(base_topic) when is_binary(base_topic), do: String.split(base_topic, "/")

  def entity_from_topic(topic_levels, base_levels)
      when is_list(topic_levels) and is_list(base_levels) do
    if Enum.take(topic_levels, length(base_levels)) == base_levels do
      rest = Enum.drop(topic_levels, length(base_levels))

      cond do
        rest == [] ->
          nil

        hd(rest) == "bridge" ->
          nil

        List.last(rest) in ["set", "get", "availability"] ->
          nil

        List.last(rest) == "state" and length(rest) > 1 ->
          rest
          |> Enum.drop(-1)
          |> Enum.join("/")

        true ->
          Enum.join(rest, "/")
      end
    end
  end

  def entity_from_topic(_topic_levels, _base_levels), do: nil

  # Zigbee2MQTT clears a renamed or removed entity's retained state with a zero-length
  # publish, which Tortoise delivers as nil. That is no observation.
  def decode_state_payload(payload) when payload in [nil, ""], do: :ignore

  def decode_state_payload(payload) do
    case payload |> IO.iodata_to_binary() |> Jason.decode() do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> :ignore
    end
  end
end
