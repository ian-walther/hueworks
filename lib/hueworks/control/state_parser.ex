defmodule Hueworks.Control.StateParser do
  @moduledoc false

  alias Hueworks.Color
  alias Hueworks.Kelvin
  alias Hueworks.Util

  @type state_map :: map()
  @type entity_map :: map()

  @ha_color_modes ["xy", "hs", "rgb", "rgbw", "rgbww"]

  @spec home_assistant_state(state_map(), entity_map()) :: state_map()
  def home_assistant_state(state, entity) when is_map(state) do
    attrs = state["attributes"] || state[:attributes] || %{}
    raw_state = state["state"] || state[:state]

    %{}
    |> Map.merge(power_map(raw_state))
    |> Map.merge(brightness_from_0_255(attrs["brightness"] || attrs[:brightness]))
    |> Map.merge(ha_color_state(attrs, entity))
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

  @spec hue_v1_light_state(state_map()) :: state_map()
  def hue_v1_light_state(resource) when is_map(resource) do
    attrs = resource["state"] || resource[:state] || %{}

    %{}
    |> Map.merge(power_map(Map.get(attrs, "on", attrs[:on])))
    |> Map.merge(brightness_from_0_255(attrs["bri"] || attrs[:bri]))
    |> Map.merge(hue_v1_color(attrs))
  end

  def hue_v1_light_state(_resource), do: %{}

  @spec z2m_state(state_map(), entity_map()) :: state_map()
  def z2m_state(payload, entity) when is_map(payload) do
    %{}
    |> Map.merge(
      power_map(payload["state"] || payload[:state] || payload["power"] || payload[:power])
    )
    |> Map.merge(brightness_from_z2m_attrs(payload))
    |> Map.merge(z2m_color_state(payload, entity))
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

  @spec color_from_hue_event(state_map()) :: state_map()
  def color_from_hue_event(event) when is_map(event) do
    case hue_xy_from_event(event) do
      {x, y} -> xy_map({x, y})
      _ -> %{}
    end
  end

  def color_from_hue_event(_event), do: %{}

  # A v1 snapshot retains both commands. Only the active mode describes output.
  defp hue_v1_color(attrs) do
    color =
      case hue_xy_from_v1_attrs(attrs) do
        nil -> %{}
        xy -> xy_map(xy)
      end

    white = kelvin_from_mired(attrs["ct"] || attrs[:ct])

    case attrs["colormode"] || attrs[:colormode] do
      mode when mode in ["ct", :ct] -> white
      mode when mode in ["xy", "hs", :xy, :hs] -> color
      _ -> Map.merge(white, color)
    end
  end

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

  defp ha_color_state(attrs, entity) do
    mode = color_mode(attrs)
    reading = temperature(attrs, :ha)

    case mode do
      # HA can include derived xy for native white and stale Kelvin for a color.
      "color_temp" -> native_white(reading, entity)
      mode when mode in @ha_color_modes -> color_state(attrs, entity, :ha)
      _ -> inferred_color(attrs, entity, reading, :ha)
    end
  end

  defp z2m_color_state(attrs, entity) do
    mode = color_mode(attrs)
    reading = temperature(attrs, :z2m)

    case mode do
      "color_temp" -> z2m_white(reading, entity, :native)
      mode when mode in ["xy", "hs"] -> color_state(attrs, entity, :z2m)
      _ -> inferred_color(attrs, entity, reading, :z2m)
    end
  end

  # Preserve the units: Z2M's direct Kelvin inside a simulated band can
  # already be logical, whereas an explicit native mired reading never is.
  defp temperature(attrs, source) do
    kelvin = attrs["color_temp_kelvin"] || attrs[:color_temp_kelvin]
    temp = attrs["color_temp"] || attrs[:color_temp]
    reading = temperature_value(temp, source)

    case {reading, source, color_mode(attrs)} do
      {{:mired, _}, :z2m, "color_temp"} -> reading
      _ when is_number(kelvin) and kelvin > 0 -> {:direct, round(kelvin)}
      _ -> reading
    end
  end

  defp temperature_value(k, :z2m) when is_number(k) and k > 1000, do: {:direct, round(k)}
  defp temperature_value(m, _) when is_number(m) and m > 0, do: {:mired, round(1_000_000 / m)}
  defp temperature_value(_, _), do: nil

  defp native_white(nil, _entity), do: %{}
  defp native_white({_, k}, entity), do: %{kelvin: Kelvin.map_from_event(entity, k)}

  defp z2m_white({:direct, k} = reading, entity, mode) do
    floor = entity_field(entity, :reported_min_kelvin)

    cond do
      mode == :native and is_number(floor) and abs(k - floor) <= 25 ->
        native_white(reading, entity)

      mapped = Kelvin.map_extended_reported_floor(entity, k) ->
        %{kelvin: mapped}

      mode in [:native, :with_color] and Kelvin.extended_low_kelvin?(entity, k) ->
        %{kelvin: k}

      true ->
        native_white(reading, entity)
    end
  end

  defp z2m_white(reading, entity, :native), do: native_white(reading, entity)
  defp z2m_white(reading, entity, _mode), do: inferred_white(reading, entity)

  defp inferred_white(nil, _entity), do: %{}

  defp inferred_white({_, k}, entity) do
    %{kelvin: Kelvin.map_extended_reported_floor(entity, k) || Kelvin.map_from_event(entity, k)}
  end

  defp inferred_color(attrs, entity, nil, source), do: color_state(attrs, entity, source)

  # With no mode, ordinary white can include a color approximation. Trust a
  # simulated white only below the crossover or in Z2M's boundary overlap.
  defp inferred_color(attrs, entity, {_, k} = reading, source) do
    color = color_state(attrs, entity, source)

    cond do
      simulated?(color, entity, k, source) -> color
      source == :ha -> inferred_white(reading, entity)
      true -> z2m_white(reading, entity, if(color == %{}, do: :unknown, else: :with_color))
    end
  end

  defp simulated?(%{kelvin: white}, entity, k, source) do
    {_, crossover} = Kelvin.extended_range(entity)

    k < crossover or
      (source == :z2m and white >= crossover - 100 and white < crossover and
         Kelvin.map_from_event(entity, k) > crossover)
  end

  defp simulated?(_color, _entity, _k, _source), do: false

  defp color_state(attrs, entity, source) do
    case reported_color(attrs, source) do
      {:xy, x, y} = report -> interpret_color({x, y}, entity, report)
      {:hs, h, s} = report -> interpret_color(Color.hs_to_xy(h, s), entity, report)
      nil -> %{}
    end
  end

  defp interpret_color(nil, _entity, _report), do: %{}

  defp interpret_color({x, y} = xy, entity, report) do
    case Kelvin.extended_xy_kelvin(entity, x, y) do
      nil -> xy_map(xy)
      k -> Kelvin.WhiteEcho.observation(Kelvin.extended_warm_profile(entity), k, report)
    end
  end

  defp reported_color(attrs, source) do
    color = attrs["color"] || attrs[:color]

    pair(:xy, attrs["xy_color"] || attrs[:xy_color]) ||
      pair(:hs, attrs["hs_color"] || attrs[:hs_color]) ||
      nested_xy(color) || nested_hs(source, color)
  end

  defp nested_hs(:z2m, %{"hue" => hue, "saturation" => sat}), do: pair(:hs, [hue, sat])
  defp nested_hs(:z2m, %{hue: hue, saturation: sat}), do: pair(:hs, [hue, sat])
  defp nested_hs(_, _), do: nil

  defp pair(kind, [a, b]) when is_number(a) and is_number(b), do: {kind, a, b}
  defp pair(_, _), do: nil

  defp nested_xy(%{"x" => x, "y" => y}), do: pair(:xy, [x, y])
  defp nested_xy(%{x: x, y: y}), do: pair(:xy, [x, y])
  defp nested_xy(_), do: nil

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

  defp color_mode(attrs) when is_map(attrs) do
    mode = attrs["color_mode"] || attrs[:color_mode]
    if is_binary(mode), do: mode, else: nil
  end

  defp entity_field(entity, key) when is_map(entity) do
    Map.get(entity, key) || Map.get(entity, Atom.to_string(key))
  end

  defp entity_field(_entity, _key), do: nil

  defp xy_map({x, y}) do
    %{x: round_xy(x), y: round_xy(y)}
  end

  defp round_xy(value) when is_float(value), do: Float.round(value, 4)
  defp round_xy(value) when is_integer(value), do: (value * 1.0) |> Float.round(4)
  defp round_xy(value), do: value
end
