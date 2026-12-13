defmodule Hueworks.Kelvin do
  @moduledoc """
  Kelvin helpers for an entity's effective range, its normal-white calibration
  (actual versus reported range), and the extended-warm band its profile adds
  below native white.

  Entities carry their profile as the `extended_warm_profile` association or key.
  """

  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Util

  def mapping_supported?(entity) do
    source = get_field(entity, :source)
    source in [:ha, "ha", :z2m, "z2m"]
  end

  def profile_supported?(entity) do
    mapping_supported?(entity) and profile_capabilities?(entity)
  end

  defp profile_capabilities?(entity) do
    get_field(entity, :supports_color, true) == true and
      get_field(entity, :supports_temp, true) == true
  end

  @doc """
  The entity's effective profile, or nil. A light cannot switch to native
  white below its own minimum. Stretch its curve to that minimum without
  changing the profile shared with other devices.

  Raises when the assigned profile is unloaded or has a different ID.
  Falling back to native white would silently send the wrong command.
  """
  def extended_warm_profile(entity) when is_map(entity) do
    case assigned_profile(entity) do
      nil ->
        nil

      profile ->
        # Capability loss suspends a saved assignment; it must not erase it.
        if profile_capabilities?(entity) and
             (is_nil(get_field(entity, :source)) or mapping_supported?(entity)) do
          fit_profile(profile, entity)
        end
    end
  end

  def extended_warm_profile(_entity), do: nil

  def fit_profile(profile, entity) do
    {floor, _} = native_range(entity)

    profile
    |> Map.take([:name, :id | Map.keys(ExtendedWarm.defaults())])
    |> Map.put(:crossover_kelvin, max(floor, profile.crossover_kelvin))
  end

  defp assigned_profile(entity) do
    profile = loaded_profile(get_field(entity, :extended_warm_profile))

    case get_field(entity, :extended_warm_profile_id, :unbound) do
      :unbound ->
        profile

      nil ->
        nil

      id ->
        case profile do
          %{id: ^id} ->
            profile

          _ ->
            raise ArgumentError,
                  "extended-warm profile #{id} is not loaded for entity #{inspect(get_field(entity, :id))}"
        end
    end
  end

  defp loaded_profile(%{min_kelvin: _, crossover_kelvin: _} = profile), do: profile
  defp loaded_profile(_value), do: nil

  @doc "Temperature settings relevant to encoding and decoding, independent of profile identity."
  def calibration(entity) do
    profile = extended_warm_profile(entity)

    {native_range(entity), reported_range(entity),
     profile && Map.take(profile, Map.keys(ExtendedWarm.defaults()))}
  end

  @doc "The effective range: native white extended down to the profile's warmest Kelvin."
  def derive_range(entity) do
    {min_kelvin, max_kelvin} = native_range(entity)

    case extended_warm_profile(entity) do
      %{min_kelvin: extended_min} -> {min(extended_min, min_kelvin), max_kelvin}
      nil -> {min_kelvin, max_kelvin}
    end
  end

  @doc "The calibrated native-white range: actual over reported, then capabilities."
  def native_range(entity) do
    case calibrated_range(entity) do
      {low, high} when low < high -> {low, high}
      _ -> reported_range(entity)
    end
  end

  @doc "An omitted calibration endpoint inherits the same endpoint used by the encoder."
  def calibrated_range(entity) do
    {low, high} = reported_range(entity)
    {endpoint(entity, :actual_min_kelvin, low), endpoint(entity, :actual_max_kelvin, high)}
  end

  @doc "The `{warmest, crossover}` Kelvin band simulated with xy, or nil."
  def extended_range(entity) do
    case extended_warm_profile(entity) do
      %{min_kelvin: min_kelvin, crossover_kelvin: crossover_kelvin}
      when crossover_kelvin > min_kelvin ->
        {min_kelvin, crossover_kelvin}

      _ ->
        nil
    end
  end

  def extended_low_kelvin?(entity, kelvin) when is_number(kelvin) do
    case extended_range(entity) do
      {min_kelvin, max_kelvin} -> kelvin >= min_kelvin and kelvin < max_kelvin
      _ -> false
    end
  end

  def extended_low_kelvin?(_entity, _kelvin), do: false

  def extended_xy(entity, kelvin) when is_number(kelvin) do
    with %{} = profile <- extended_warm_profile(entity), do: ExtendedWarm.xy(profile, kelvin)
  end

  def extended_xy(_entity, _kelvin), do: nil

  def inverse_extended_xy(entity, x, y) when is_number(x) and is_number(y) do
    with %{} = profile <- extended_warm_profile(entity), do: ExtendedWarm.kelvin(profile, x, y)
  end

  def inverse_extended_xy(_entity, _x, _y), do: nil

  # How far, in xy, a reported point may lie from the extended-white curve and still be
  # read as one of its whites. The default curve is about 0.05 long, adjacent Kelvin values sit
  # about 0.0001 apart, Zigbee2MQTT rounds to 4 decimals, and saturated colors lie 0.1 or
  # more away. A warm color within this distance of the curve (an amber near the extended
  # minimum) still reads as a white; that is inherent to sending whites as xy.
  @extended_xy_tolerance 0.01

  @doc """
  The Kelvin of an xy that lies on the light's extended-white curve (the whites HueWorks
  sends below the extended boundary), or nil when the point is further than
  #{@extended_xy_tolerance} from that curve, which makes it a color.
  """
  def extended_xy_kelvin(entity, x, y) when is_number(x) and is_number(y) do
    with kelvin when is_integer(kelvin) <- inverse_extended_xy(entity, x, y),
         {px, py} <- extended_xy(entity, kelvin),
         true <- :math.sqrt(:math.pow(px - x, 2) + :math.pow(py - y, 2)) <= @extended_xy_tolerance do
      kelvin
    else
      _other -> nil
    end
  end

  def extended_xy_kelvin(_entity, _x, _y), do: nil

  @doc """
  How `kelvin` is commanded on this entity, independent of transport: `{:xy, x, y}`
  inside its extended-warm band, otherwise `{:kelvin, k}` mapped from the actual to
  the reported range. Entities with equal commands receive identical temperature
  commands, so one may stand in for another; how each fixture renders it is not implied.
  """
  def temperature_command(entity, kelvin) when is_number(kelvin) do
    case extended_low_kelvin?(entity, kelvin) && extended_xy(entity, kelvin) do
      {x, y} -> {:xy, x, y}
      _ -> {:kelvin, map_for_control(entity, kelvin)}
    end
  end

  @doc "Compare the value actually transmitted. Z2M quantizes native white to whole mireds."
  def wire_command(entity, kelvin, source \\ nil) do
    case {source || get_field(entity, :source), temperature_command(entity, kelvin)} do
      {z2m, {:kelvin, k}} when z2m in [:z2m, "z2m"] -> {:mired, mired_step(k)}
      {_, command} -> command
    end
  end

  def map_extended_reported_floor(entity, kelvin) when is_number(kelvin) do
    reported_min = get_field(entity, :reported_min_kelvin)

    case extended_range(entity) do
      {logical_min, logical_max}
      when is_number(reported_min) and reported_min > logical_min and
             reported_min < logical_max and kelvin <= reported_min + 25 ->
        ratio = (kelvin - reported_min) / (logical_max - reported_min)
        mapped = logical_min + ratio * (logical_max - logical_min)
        round(Util.clamp(mapped, logical_min, logical_max))

      _ ->
        nil
    end
  end

  def map_extended_reported_floor(_entity, _kelvin), do: nil

  def map_for_control(entity, kelvin) when is_number(kelvin) do
    convert(entity, kelvin, :control)
  end

  def map_for_control(_entity, kelvin), do: kelvin

  def map_from_event(entity, kelvin) when is_number(kelvin) do
    convert(entity, kelvin, :event)
  end

  def map_from_event(_entity, kelvin), do: kelvin

  def same_temperature_step?(left, right) do
    equivalent_temperature?(left, right, mired_tolerance: 0)
  end

  def equivalent_temperature?(left, right, opts \\ []) do
    tolerance = Keyword.get(opts, :mired_tolerance, 0)

    case {mired_step(left), mired_step(right)} do
      {nil, _} -> left == right
      {_, nil} -> left == right
      {a, b} -> abs(a - b) <= tolerance
    end
  end

  defp mired_step(value) do
    case Util.to_number(value) do
      kelvin when is_number(kelvin) and kelvin > 0 ->
        kelvin
        |> then(&(1_000_000 / &1))
        |> round()

      _ ->
        nil
    end
  end

  defp convert(entity, value, direction) do
    reported = reported_range(entity)
    actual = calibrated_range(entity)

    case {direction, actual} do
      {_, ^reported} -> value
      {:control, _} -> map_between_ranges_mired(value, actual, reported)
      {:event, _} -> map_between_ranges_mired(value, reported, actual)
    end
  end

  defp map_between_ranges_mired(value, {from_min, from_max}, {to_min, to_max})
       when is_number(from_min) and is_number(from_max) and is_number(to_min) and
              is_number(to_max) and from_min > 0 and to_min > 0 and from_max > from_min and
              to_max > to_min do
    from_min_mired = kelvin_to_mired(from_max)
    from_max_mired = kelvin_to_mired(from_min)
    to_min_mired = kelvin_to_mired(to_max)
    to_max_mired = kelvin_to_mired(to_min)
    value_mired = value |> Util.clamp(from_min, from_max) |> kelvin_to_mired()

    ratio = (value_mired - from_min_mired) / (from_max_mired - from_min_mired)
    mapped_mired = to_min_mired + ratio * (to_max_mired - to_min_mired)

    mapped_kelvin =
      mapped_mired
      |> then(&round(1_000_000 / &1))
      |> Util.clamp(to_min, to_max)

    round(mapped_kelvin)
  end

  defp map_between_ranges_mired(value, _from_range, _to_range), do: value

  defp reported_range(entity) do
    {low, high} =
      case mired_range(entity) do
        {min_mired, max_mired} when min_mired > 0 and max_mired > 0 ->
          {round(1_000_000 / max_mired), round(1_000_000 / min_mired)}

        _ ->
          {2000, 6500}
      end

    {endpoint(entity, :reported_min_kelvin, low), endpoint(entity, :reported_max_kelvin, high)}
  end

  defp endpoint(entity, key, fallback) do
    case get_field(entity, key) do
      value when is_number(value) and value >= 1 -> round(value)
      _ -> fallback
    end
  end

  defp mired_range(%{metadata: metadata}) when is_map(metadata) do
    capabilities = get_nested(metadata, "capabilities") || %{}
    control = get_nested(capabilities, "control") || %{}
    ct = get_nested(control, "ct") || %{}
    min_mired = get_nested(ct, "min")
    max_mired = get_nested(ct, "max")

    if is_number(min_mired) and is_number(max_mired) do
      {min_mired, max_mired}
    else
      nil
    end
  end

  defp mired_range(_entity), do: nil

  defp get_nested(map, key) when is_map(map) and is_binary(key) do
    Map.get(map, key) || Map.get(map, Util.existing_atom(key))
  end

  defp get_nested(_map, _key), do: nil

  defp get_field(entity, key, default \\ nil)

  defp get_field(entity, key, default) when is_map(entity) do
    case entity do
      %{^key => value} -> value
      _ -> Map.get(entity, Atom.to_string(key), default)
    end
  end

  defp get_field(_entity, _key, default), do: default

  defp kelvin_to_mired(kelvin) when is_number(kelvin) and kelvin > 0 do
    1_000_000 / kelvin
  end
end
