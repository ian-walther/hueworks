defmodule Hueworks.Control.StateParser do
  @moduledoc false

  alias Hueworks.Color
  alias Hueworks.Kelvin
  alias Hueworks.Util

  @type state_map :: map()
  @type entity_map :: map()

  @spec home_assistant_state(state_map(), entity_map()) :: state_map()
  def home_assistant_state(state, entity) when is_map(state) do
    attrs = state["attributes"] || state[:attributes] || %{}
    raw_state = state["state"] || state[:state]

    %{}
    |> Map.merge(power_map(raw_state))
    |> Map.merge(brightness_from_0_255(attrs["brightness"] || attrs[:brightness]))
    |> Map.merge(kelvin_from_ha_attrs(attrs, entity))
    |> Map.merge(color_from_ha_attrs(attrs))
  end

  def home_assistant_state(_state, _entity), do: %{}

  @spec hue_event_state(state_map()) :: state_map()
  def hue_event_state(event) when is_map(event) do
    %{}
    |> Map.merge(power_map(get_in(event, ["on", "on"])))
    |> Map.merge(brightness_from_0_100(get_in(event, ["dimming", "brightness"])))
    |> Map.merge(kelvin_from_hue_event(event))
    |> Map.merge(color_from_hue_event(event))
  end

  def hue_event_state(_event), do: %{}

  @spec hue_v1_state(state_map(), atom() | String.t()) :: state_map()
  def hue_v1_state(resource, state_key) when is_map(resource) do
    attrs = resource[state_key] || resource[to_string(state_key)] || %{}

    %{}
    |> Map.merge(power_map(Map.get(attrs, "on", attrs[:on])))
    |> Map.merge(brightness_from_0_255(attrs["bri"] || attrs[:bri]))
    |> Map.merge(kelvin_from_mired(attrs["ct"] || attrs[:ct]))
    |> Map.merge(color_from_hue_v1_attrs(attrs))
  end

  def hue_v1_state(_resource, _state_key), do: %{}

  @spec z2m_state(state_map(), entity_map()) :: state_map()
  def z2m_state(payload, entity) when is_map(payload) do
    %{}
    |> Map.merge(
      power_map(payload["state"] || payload[:state] || payload["power"] || payload[:power])
    )
    |> Map.merge(brightness_from_z2m_attrs(payload))
    |> Map.merge(kelvin_from_z2m_attrs(payload, entity))
    |> Map.merge(color_from_z2m_attrs(payload, entity))
  end

  def z2m_state(_payload, _entity), do: %{}

  @spec power_map(term()) :: state_map()
  def power_map(true), do: %{power: :on}
  def power_map(false), do: %{power: :off}
  def power_map("on"), do: %{power: :on}
  def power_map("off"), do: %{power: :off}
  def power_map("ON"), do: %{power: :on}
  def power_map("OFF"), do: %{power: :off}
  def power_map(_), do: %{}

  @spec power_from_level(number() | term()) :: state_map()
  def power_from_level(level) when is_number(level) do
    %{power: if(level > 0, do: :on, else: :off)}
  end

  def power_from_level(_level), do: %{}

  # Caseta reports off as level 0. An off light keeps the level it had, so level 0 carries
  # power only; brightness_from_0_100/1 would raise it to the 1% floor.
  @spec caseta_level_state(number() | term()) :: state_map()
  def caseta_level_state(level) when is_number(level) and level <= 0,
    do: power_from_level(level)

  def caseta_level_state(level),
    do: Map.merge(brightness_from_0_100(level), power_from_level(level))

  @spec brightness_from_0_255(number() | term()) :: state_map()
  def brightness_from_0_255(value) when is_number(value) do
    percent = round(value / 255 * 100)
    %{brightness: Util.normalize_percent(percent)}
  end

  def brightness_from_0_255(_value), do: %{}

  @spec brightness_from_0_100(number() | term()) :: state_map()
  def brightness_from_0_100(value) when is_number(value) do
    %{brightness: Util.normalize_percent(value)}
  end

  def brightness_from_0_100(_value), do: %{}

  @spec brightness_from_z2m(number() | term()) :: state_map()
  # Raw 1 to 254 onto a percent. Raw 1 rounds to 0, so a positive raw reads at least 1%;
  # raw 0 stays 0.
  def brightness_from_z2m(value) when is_number(value) do
    percent = Util.normalize_percent(value / 254 * 100, 0, 100)
    %{brightness: if(value > 0, do: max(percent, 1), else: percent)}
  end

  def brightness_from_z2m(_value), do: %{}

  @spec brightness_from_z2m_attrs(state_map()) :: state_map()
  def brightness_from_z2m_attrs(attrs) when is_map(attrs) do
    cond do
      is_number(attrs["brightness_percent"]) ->
        brightness_from_0_100(attrs["brightness_percent"])

      is_number(attrs["brightness"]) ->
        brightness_from_z2m(attrs["brightness"])

      true ->
        %{}
    end
  end

  def brightness_from_z2m_attrs(_attrs), do: %{}

  @spec color_from_ha_attrs(state_map()) :: state_map()
  def color_from_ha_attrs(attrs) when is_map(attrs) do
    xy = xy_from_attrs(attrs)
    color_mode = color_mode(attrs)

    cond do
      is_tuple(xy) and color_mode in ["xy", "hs", "rgb", "rgbw", "rgbww"] ->
        xy_map(xy)

      is_tuple(xy) and has_any_temp_attrs?(attrs) ->
        %{}

      is_tuple(xy) ->
        xy_map(xy)

      true ->
        %{}
    end
  end

  def color_from_ha_attrs(_attrs), do: %{}

  @spec color_from_z2m_attrs(state_map(), entity_map()) :: state_map()
  def color_from_z2m_attrs(attrs, entity \\ nil)

  def color_from_z2m_attrs(attrs, entity) when is_map(attrs) do
    xy = xy_from_attrs(attrs)

    cond do
      not is_tuple(xy) ->
        %{}

      z2m_color_report?(attrs, entity) ->
        xy_map(xy)

      color_mode(attrs) == "color_temp" ->
        %{}

      has_any_temp_attrs?(attrs) ->
        %{}

      true ->
        xy_map(xy)
    end
  end

  def color_from_z2m_attrs(_attrs, _entity), do: %{}

  @spec color_from_hue_event(state_map()) :: state_map()
  def color_from_hue_event(event) when is_map(event) do
    case hue_xy_from_event(event) do
      {x, y} -> xy_map({x, y})
      _ -> %{}
    end
  end

  def color_from_hue_event(_event), do: %{}

  @spec color_from_hue_v1_attrs(state_map()) :: state_map()
  def color_from_hue_v1_attrs(attrs) when is_map(attrs) do
    xy = hue_xy_from_v1_attrs(attrs)
    color_mode = attrs["colormode"] || attrs[:colormode]

    cond do
      not is_tuple(xy) ->
        %{}

      color_mode in ["ct", :ct] ->
        %{}

      true ->
        xy_map(xy)
    end
  end

  def color_from_hue_v1_attrs(_attrs), do: %{}

  @spec kelvin_from_mired(number() | term()) :: state_map()
  def kelvin_from_mired(mired) when is_number(mired) and mired > 0 do
    %{kelvin: round(1_000_000 / mired)}
  end

  def kelvin_from_mired(_mired), do: %{}

  @spec kelvin_from_hue_event(state_map()) :: state_map()
  def kelvin_from_hue_event(event) when is_map(event) do
    mired =
      case event["color_temperature"] do
        %{"mirek" => value} -> Util.to_number(value)
        %{:mirek => value} -> Util.to_number(value)
        value -> Util.to_number(value)
      end

    kelvin_from_mired(mired)
  end

  def kelvin_from_hue_event(_event), do: %{}

  @spec kelvin_from_ha_attrs(state_map(), entity_map()) :: state_map()
  def kelvin_from_ha_attrs(attrs, entity) when is_map(attrs) do
    extended_xy_kelvin = extended_xy_kelvin(attrs, entity)

    cond do
      # Trust the mode the light reports: a light in color_temp mode also carries the
      # xy of that white, which must not be read as an extended-band color.
      color_mode(attrs) == "color_temp" and is_number(attrs["color_temp_kelvin"]) ->
        parse_ha_color_temp(round(attrs["color_temp_kelvin"]), attrs, entity)

      is_number(extended_xy_kelvin) ->
        %{kelvin: round(extended_xy_kelvin)}

      is_number(attrs["color_temp_kelvin"]) ->
        parse_ha_color_temp(round(attrs["color_temp_kelvin"]), attrs, entity)

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 0 ->
        kelvin = round(1_000_000 / attrs["color_temp"])
        parse_ha_color_temp(kelvin, attrs, entity)

      true ->
        %{}
    end
  end

  def kelvin_from_ha_attrs(_attrs, _entity), do: %{}

  @spec kelvin_from_z2m_attrs(state_map(), entity_map()) :: state_map()
  def kelvin_from_z2m_attrs(attrs, entity) when is_map(attrs) do
    # Next to a color, Zigbee2MQTT publishes a color_temp synced from it. The light is
    # showing the color, not that white.
    if z2m_color_report?(attrs, entity) and is_tuple(xy_from_attrs(attrs)) do
      %{}
    else
      kelvin_from_z2m_mode(attrs, entity)
    end
  end

  def kelvin_from_z2m_attrs(_attrs, _entity), do: %{}

  defp kelvin_from_z2m_mode(attrs, entity) do
    case color_mode(attrs) do
      mode when mode in ["xy", "hs"] ->
        parse_xy_preferred_z2m(attrs, entity)

      "color_temp" ->
        parse_z2m_color_temp(attrs, entity)

      _other ->
        extended_xy_kelvin = raw_extended_xy_kelvin(attrs, entity)
        crossover_xy? = prefer_z2m_extended_xy_crossover?(attrs, entity, extended_xy_kelvin)

        cond do
          is_number(extended_xy_kelvin) ->
            if extended_xy_applicable?(attrs, entity) or crossover_xy? do
              %{kelvin: round(extended_xy_kelvin)}
            else
              parse_z2m_color_temp(attrs, entity)
            end

          true ->
            parse_z2m_color_temp(attrs, entity)
        end
    end
  end

  defp parse_xy_preferred_z2m(attrs, entity) do
    case raw_extended_xy_kelvin(attrs, entity) do
      kelvin when is_number(kelvin) ->
        %{kelvin: round(kelvin)}

      _ ->
        parse_z2m_color_temp(attrs, entity)
    end
  end

  defp parse_z2m_color_temp(attrs, entity) when is_map(attrs) do
    cond do
      is_number(attrs["color_temp_kelvin"]) ->
        parse_z2m_direct_kelvin(round(attrs["color_temp_kelvin"]), attrs, entity)

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 0 and attrs["color_temp"] <= 1000 ->
        kelvin = round(1_000_000 / attrs["color_temp"])
        parse_z2m_mired_color_temp(kelvin, attrs, entity)

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 1000 ->
        parse_z2m_direct_kelvin(round(attrs["color_temp"]), attrs, entity)

      true ->
        %{}
    end
  end

  defp parse_z2m_direct_kelvin(kelvin, attrs, entity) when is_number(kelvin) do
    if explicit_z2m_reported_floor?(attrs, entity, kelvin) do
      %{kelvin: Kelvin.map_from_event(entity, kelvin)}
    else
      case Kelvin.map_extended_reported_floor(entity, kelvin) do
        mapped when is_number(mapped) ->
          %{kelvin: mapped}

        _ ->
          parse_z2m_direct_kelvin_without_floor_mapping(kelvin, attrs, entity)
      end
    end
  end

  defp parse_z2m_direct_kelvin_without_floor_mapping(kelvin, attrs, entity) do
    if preserve_z2m_direct_low_kelvin?(attrs, entity, kelvin) do
      %{kelvin: kelvin}
    else
      %{kelvin: Kelvin.map_from_event(entity, kelvin)}
    end
  end

  defp parse_ha_color_temp(kelvin, attrs, entity) when is_number(kelvin) do
    if color_mode(attrs) == "color_temp" do
      %{kelvin: Kelvin.map_from_event(entity, kelvin)}
    else
      parse_low_extended_kelvin(kelvin, entity)
    end
  end

  defp parse_z2m_mired_color_temp(kelvin, attrs, entity) when is_number(kelvin) do
    if color_mode(attrs) == "color_temp" do
      %{kelvin: Kelvin.map_from_event(entity, kelvin)}
    else
      parse_low_extended_kelvin(kelvin, entity)
    end
  end

  defp explicit_z2m_reported_floor?(attrs, entity, kelvin) do
    reported_min = entity_field(entity, :reported_min_kelvin)

    color_mode(attrs) == "color_temp" and is_number(reported_min) and
      abs(kelvin - reported_min) <= 25
  end

  defp preserve_z2m_direct_low_kelvin?(attrs, entity, kelvin) when is_number(kelvin) do
    Kelvin.extended_low_kelvin?(entity, kelvin) and
      (color_mode(attrs) == "color_temp" or is_tuple(xy_from_attrs(attrs)))
  end

  defp prefer_z2m_extended_xy_crossover?(attrs, entity, extended_xy_kelvin)
       when is_number(extended_xy_kelvin) do
    direct_kelvin = z2m_direct_kelvin(attrs)
    extended_max = Kelvin.extended_boundary_kelvin(entity)
    extended_min = Kelvin.extended_min_kelvin(entity)
    crossover_floor = max(extended_min, extended_max - 100)
    mapped_direct = if is_number(direct_kelvin), do: Kelvin.map_from_event(entity, direct_kelvin)

    is_number(direct_kelvin) and is_number(mapped_direct) and mapped_direct > extended_max and
      extended_xy_kelvin >= crossover_floor and extended_xy_kelvin < extended_max
  end

  defp prefer_z2m_extended_xy_crossover?(_attrs, _entity, _extended_xy_kelvin), do: false

  defp extended_xy_kelvin(attrs, entity) do
    if extended_kelvin_range_enabled?(entity) and extended_xy_applicable?(attrs, entity) do
      raw_extended_xy_kelvin(attrs, entity)
    else
      nil
    end
  end

  defp raw_extended_xy_kelvin(attrs, entity) do
    if extended_kelvin_range_enabled?(entity) do
      case xy_from_attrs(attrs) do
        {x, y} when is_number(x) and is_number(y) -> Kelvin.extended_xy_kelvin(entity, x, y)
        _ -> nil
      end
    else
      nil
    end
  end

  defp xy_from_attrs(attrs) when is_map(attrs) do
    xy_color = attrs["xy_color"] || attrs[:xy_color]
    hs_color = attrs["hs_color"] || attrs[:hs_color]
    color = attrs["color"] || attrs[:color]

    cond do
      is_list(xy_color) and length(xy_color) == 2 ->
        [x, y] = xy_color

        if is_number(x) and is_number(y) do
          {x, y}
        else
          nil
        end

      is_list(hs_color) and length(hs_color) == 2 ->
        [hue, saturation] = hs_color
        Color.hs_to_xy(hue, saturation)

      true ->
        case color do
          %{"x" => x, "y" => y} when is_number(x) and is_number(y) -> {x, y}
          %{x: x, y: y} when is_number(x) and is_number(y) -> {x, y}
          _ -> nil
        end
    end
  end

  defp hue_xy_from_event(event) when is_map(event) do
    case event["color"] || event[:color] do
      %{"xy" => %{"x" => x, "y" => y}} when is_number(x) and is_number(y) -> {x, y}
      %{xy: %{x: x, y: y}} when is_number(x) and is_number(y) -> {x, y}
      %{"x" => x, "y" => y} when is_number(x) and is_number(y) -> {x, y}
      %{x: x, y: y} when is_number(x) and is_number(y) -> {x, y}
      _ -> nil
    end
  end

  defp hue_xy_from_v1_attrs(attrs) when is_map(attrs) do
    case attrs["xy"] || attrs[:xy] do
      [x, y] when is_number(x) and is_number(y) -> {x, y}
      _ -> nil
    end
  end

  # Some integrations include xy color coordinates alongside ordinary
  # white-temperature reports. Only treat xy as the source of truth when the
  # event is clearly in the extended low-end band; otherwise we'd incorrectly
  # remap normal whites back into the logical extended band.
  defp extended_xy_applicable?(attrs, entity) when is_map(attrs) do
    boundary = Kelvin.extended_boundary_kelvin(entity)

    cond do
      is_number(attrs["color_temp_kelvin"]) ->
        attrs["color_temp_kelvin"] < boundary

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 0 and attrs["color_temp"] <= 1000 ->
        round(1_000_000 / attrs["color_temp"]) < boundary

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 1000 ->
        attrs["color_temp"] < boundary

      true ->
        true
    end
  end

  defp parse_low_extended_kelvin(kelvin, entity) when is_number(kelvin) do
    case Kelvin.map_extended_reported_floor(entity, kelvin) do
      mapped when is_number(mapped) -> %{kelvin: mapped}
      nil -> %{kelvin: Kelvin.map_from_event(entity, kelvin)}
    end
  end

  defp extended_kelvin_range_enabled?(entity) when is_map(entity) do
    Map.get(entity, :extended_kelvin_range) == true or
      Map.get(entity, "extended_kelvin_range") == true
  end

  defp extended_kelvin_range_enabled?(_entity), do: false

  # Zigbee2MQTT names the mode the light is in. An `hs` or `xy` report is a color, except
  # that an extended-range light is sent xy for whites below its boundary: a report whose
  # xy lies on that extended-white curve, in either mode, is read back as its Kelvin.
  defp z2m_color_report?(attrs, entity) do
    case color_mode(attrs) do
      mode when mode in ["hs", "xy"] -> not is_number(raw_extended_xy_kelvin(attrs, entity))
      _mode -> false
    end
  end

  defp color_mode(attrs) when is_map(attrs) do
    mode = attrs["color_mode"] || attrs[:color_mode]
    if is_binary(mode), do: mode, else: nil
  end

  defp entity_field(entity, key) when is_map(entity) do
    Map.get(entity, key) || Map.get(entity, Atom.to_string(key))
  end

  defp entity_field(_entity, _key), do: nil

  defp z2m_direct_kelvin(attrs) when is_map(attrs) do
    cond do
      is_number(attrs["color_temp_kelvin"]) ->
        round(attrs["color_temp_kelvin"])

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 0 and attrs["color_temp"] <= 1000 ->
        round(1_000_000 / attrs["color_temp"])

      is_number(attrs["color_temp"]) and attrs["color_temp"] > 1000 ->
        round(attrs["color_temp"])

      true ->
        nil
    end
  end

  defp has_any_temp_attrs?(attrs) when is_map(attrs) do
    is_number(attrs["color_temp"]) or is_number(attrs[:color_temp]) or
      is_number(attrs["color_temp_kelvin"]) or is_number(attrs[:color_temp_kelvin])
  end

  defp xy_map({x, y}) do
    %{x: round_xy(x), y: round_xy(y)}
  end

  defp round_xy(value) when is_float(value), do: Float.round(value, 4)
  defp round_xy(value) when is_integer(value), do: (value * 1.0) |> Float.round(4)
  defp round_xy(value), do: value
end
