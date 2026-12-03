defmodule Hueworks.Util do
  @moduledoc false

  alias Hueworks.Schemas.{Group, Light}

  def clamp(value, min, max) when is_number(value) do
    value |> max(min) |> min(max)
  end

  def clamp(value, min, max) when is_binary(value) do
    case to_number(value) do
      nil -> value
      number -> clamp(number, min, max)
    end
  end

  def normalize_display_name(display_name) when is_binary(display_name) do
    display_name = String.trim(display_name)
    if display_name == "", do: nil, else: display_name
  end

  def normalize_display_name(_display_name), do: nil

  def display_name(%Light{display_name: display_name}), do: display_name
  def display_name(%Group{display_name: display_name}), do: display_name

  def display_name(%{display_name: display_name, name: name}) when is_binary(name) do
    display_name || name
  end

  def display_name(%{name: name}) when is_binary(name), do: name
  def display_name(_), do: "Unknown"

  def parse_optional_integer(nil), do: nil
  def parse_optional_integer(value) when is_integer(value), do: value

  def parse_optional_integer(value) when is_binary(value) do
    value = String.trim(value)

    if value == "" do
      nil
    else
      case Integer.parse(value) do
        {int, ""} -> int
        _ -> nil
      end
    end
  end

  def parse_optional_integer(_value), do: nil

  def parse_id(value), do: parse_optional_integer(value)

  def existing_atom(value) when is_atom(value), do: value

  def existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  def existing_atom(_value), do: nil

  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(_value), do: nil

  def put_unless_nil(map, _key, nil), do: map
  def put_unless_nil(map, key, value), do: Map.put(map, key, value)

  def parse_optional_bool(nil), do: nil
  def parse_optional_bool(value) when is_boolean(value), do: value

  def parse_optional_bool(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "true" -> true
      "false" -> false
      _ -> nil
    end
  end

  def parse_optional_bool(_value), do: nil

  def format_integer(nil), do: ""
  def format_integer(value) when is_integer(value), do: Integer.to_string(value)
  def format_integer(_value), do: ""

  def normalize_kelvin(value), do: parse_optional_integer(value)

  def normalize_percent(value, min \\ 1, max \\ 100) do
    case to_number(value) do
      nil -> nil
      number -> clamp(round(number), min, max)
    end
  end

  def normalize_kelvin_value(value, min \\ 1000, max \\ 6500) do
    case to_number(value) do
      nil -> nil
      number -> clamp(round(number), min, max)
    end
  end

  def normalize_hue_degrees(value, min \\ 0, max \\ 360) do
    case to_number(value) do
      nil -> nil
      number -> clamp(round(number), min, max)
    end
  end

  def normalize_saturation(value, min \\ 0, max \\ 100) do
    case to_number(value) do
      nil -> nil
      number -> clamp(round(number), min, max)
    end
  end

  def normalize_host_input(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.replace(~r/^(host:)\s*/i, "")
  end

  def normalize_host_input(value), do: value

  def host_prefix(host) do
    host
    |> to_string()
    |> String.trim()
    |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
  end

  def normalize_area_name(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.downcase()
  end

  def normalize_area_name(_name), do: nil

  def normalize_area_display(name) when is_binary(name) do
    trimmed = String.trim(name)

    case String.downcase(trimmed) do
      "" -> trimmed
      downcased -> String.capitalize(downcased)
    end
  end

  def normalize_area_display(_name), do: nil

  def parse_source_filter("hue"), do: {:ok, :hue}
  def parse_source_filter("ha"), do: {:ok, :ha}
  def parse_source_filter("caseta"), do: {:ok, :caseta}
  def parse_source_filter("z2m"), do: {:ok, :z2m}
  def parse_source_filter(_), do: :error

  def parse_filter(filter) when filter in ["hue", "ha", "caseta", "z2m"], do: filter
  def parse_filter(_filter), do: "all"

  def parse_area_filter(nil), do: "all"
  def parse_area_filter(""), do: "all"
  def parse_area_filter("all"), do: "all"
  def parse_area_filter("unassigned"), do: "unassigned"
  def parse_area_filter(value) when is_integer(value), do: value

  def parse_area_filter(value) when is_binary(value) do
    case Integer.parse(value) do
      {area_id, ""} -> area_id
      _ -> "all"
    end
  end

  def parse_area_filter(_value), do: "all"

  def normalize_area_filter("all", _areas), do: "all"
  def normalize_area_filter("unassigned", _areas), do: "unassigned"
  def normalize_area_filter(nil, _areas), do: "all"

  def normalize_area_filter(area_id, areas) when is_integer(area_id) do
    if Enum.any?(areas, &(&1.id == area_id)), do: area_id, else: "all"
  end

  def normalize_area_filter(_area_id, _areas), do: "all"

  def format_reason(%Ecto.Changeset{} = changeset) do
    changeset
    |> changeset_errors()
    |> Enum.map_join("; ", fn {field, message} ->
      "#{String.replace(field, "_", " ")} #{message}"
    end)
  end

  def format_reason(reason), do: inspect(reason)

  def default_bridge_name("hue"), do: "Hue Bridge"
  def default_bridge_name("ha"), do: "Home Assistant"
  def default_bridge_name("caseta"), do: "Caseta Bridge"
  def default_bridge_name("z2m"), do: "Zigbee2MQTT"
  def default_bridge_name(_type), do: "Bridge"

  def format_changeset_error(changeset) do
    errors = Ecto.Changeset.traverse_errors(changeset, &interpolate_error/1)

    if duplicate_bridge_error?(errors) do
      "Bridge with this type and host already exists."
    else
      inspect(errors)
    end
  end

  def changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, &interpolate_error/1)
    |> Enum.flat_map(fn {field, messages} ->
      Enum.map(List.wrap(messages), fn message -> {Atom.to_string(field), message} end)
    end)
  end

  # Only the keys the message names are interpolated. Other options can hold terms with
  # no `String.Chars` (an `Ecto.Enum` cast error carries a tuple).
  defp interpolate_error({message, opts}) do
    Regex.replace(~r"%{(\w+)}", message, fn placeholder, key ->
      case Enum.find(opts, fn {opt_key, _value} -> Atom.to_string(opt_key) == key end) do
        {_opt_key, value} -> to_string(value)
        nil -> placeholder
      end
    end)
  end

  defp duplicate_bridge_error?(errors) do
    errors
    |> error_messages()
    |> Enum.any?(&String.contains?(&1, "has already been taken"))
  end

  defp error_messages(messages) when is_binary(messages), do: [messages]

  defp error_messages(messages) when is_list(messages),
    do: Enum.flat_map(messages, &error_messages/1)

  defp error_messages(messages) when is_map(messages),
    do: messages |> Map.values() |> Enum.flat_map(&error_messages/1)

  defp error_messages(_messages), do: []

  def parse_level(level) when is_binary(level) do
    case Integer.parse(level) do
      {value, ""} -> {:ok, value}
      _ -> {:error, :invalid_level}
    end
  end

  def parse_level(level) when is_integer(level), do: {:ok, level}
  def parse_level(_level), do: {:error, :invalid_level}

  def parse_kelvin(kelvin) when is_binary(kelvin) do
    case Integer.parse(kelvin) do
      {value, ""} -> {:ok, value}
      _ -> {:error, :invalid_kelvin}
    end
  end

  def parse_kelvin(kelvin) when is_integer(kelvin), do: {:ok, kelvin}
  def parse_kelvin(_kelvin), do: {:error, :invalid_kelvin}

  def to_number(value) when is_integer(value), do: value
  def to_number(value) when is_float(value), do: value

  def to_number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  def to_number(_value), do: nil

  def to_float(value) when is_binary(value) do
    value
    |> String.trim()
    |> to_number()
  end

  def to_float(value) do
    case to_number(value) do
      number when is_number(number) -> number * 1.0
      nil -> nil
    end
  end
end
