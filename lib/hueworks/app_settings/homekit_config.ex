defmodule Hueworks.AppSettings.HomeKitConfig do
  @moduledoc """
  Boundary module for HomeKit bridge settings.

  HomeKit entity exposure lives on lights/groups. This module owns only the
  global scene accessory toggle and bridge display name.
  """

  alias Hueworks.AppSettings.FieldParser
  alias Hueworks.Util

  @default_bridge_name "HueWorks"

  @bool_fields [:homekit_scenes_enabled]
  @string_fields [:homekit_bridge_name]

  def normalize(attrs) when is_map(attrs) do
    {attrs, errors} =
      Enum.reduce(@bool_fields, {%{}, []}, fn field, acc ->
        key = Atom.to_string(field)

        FieldParser.parse_present_field(
          acc,
          field,
          FieldParser.get_field_value(attrs, field, key),
          &FieldParser.parse_bool/1
        )
      end)
      |> then(fn {parsed_attrs, parse_errors} ->
        Enum.reduce(@string_fields, {parsed_attrs, parse_errors}, fn field, acc ->
          key = Atom.to_string(field)

          FieldParser.parse_present_field(
            acc,
            field,
            FieldParser.get_field_value(attrs, field, key),
            &FieldParser.parse_string/1
          )
        end)
      end)

    case errors do
      [] -> {:ok, attrs}
      _ -> {:error, Enum.reverse(errors)}
    end
  end

  def normalize(_), do: {:error, [{"homekit_config", "must be a map"}]}

  def fallback_attrs do
    config = Application.get_env(:hueworks, :homekit, %{})

    %{
      homekit_scenes_enabled:
        Util.parse_optional_bool(config[:scenes_enabled] || config["scenes_enabled"]) == true,
      homekit_bridge_name:
        fallback_value(FieldParser.parse_string(config[:bridge_name] || config["bridge_name"])) ||
          @default_bridge_name
    }
  end

  def default_bridge_name, do: @default_bridge_name

  @doc """
  Why a bridge name cannot be advertised over mDNS, or `:ok` when it can.

  The name is the DNS-SD instance label: one DNS label of at most 63 bytes. mdns_lite
  encodes it one codepoint per byte, so only ASCII survives, and a `.` would split it.
  """
  def bridge_name_problem(name) when is_binary(name) do
    cond do
      not ascii?(name) -> {:error, "must use only ASCII characters"}
      String.contains?(name, ".") -> {:error, "must not contain a period"}
      byte_size(name) > 63 -> {:error, "should be at most 63 characters"}
      true -> :ok
    end
  end

  @doc """
  The name to advertise for a stored bridge name: the stored one when it can be advertised,
  else the default (a name saved before the save-time check may not be).
  """
  def advertised_bridge_name(name) when is_binary(name) do
    case bridge_name_problem(name) do
      :ok -> name
      {:error, _message} -> @default_bridge_name
    end
  end

  def advertised_bridge_name(_name), do: @default_bridge_name

  defp ascii?(name), do: name |> :binary.bin_to_list() |> Enum.all?(&(&1 < 128))

  defp fallback_value({:ok, value}), do: value
end
