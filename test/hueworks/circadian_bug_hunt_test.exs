defmodule Hueworks.CircadianBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md.
  Excluded from the default run; use `mix test --only bug_hunt`.
  """

  use ExUnit.Case, async: true

  alias Hueworks.Circadian
  alias Hueworks.CircadianPreview

  @london %{latitude: 51.5074, longitude: -0.1278, timezone: "Europe/London"}
  @gisborne %{latitude: -38.6623, longitude: 178.0176, timezone: "Pacific/Auckland"}
  @new_york %{latitude: 40.7128, longitude: -74.0060, timezone: "America/New_York"}

  @inherited %{"override_sunrise_timing" => false, "override_sunset_timing" => false}
  @quadratic Map.put(@inherited, "brightness_mode", "quadratic")
  @fixed_quadratic %{
    "sunrise_time" => "06:30",
    "sunset_time" => "19:00",
    "brightness_mode" => "quadratic"
  }

  @following %{sunrise: :noon, noon: :sunset, sunset: :midnight, midnight: :sunrise}

  describe "BH-CIR-3: a profile whose brightness ramps are both zero is refused when saved" do
    # Ian, 2026-11-29. The linear and tanh curves need a ramp on at least one side of the
    # event; with none, every calculation fails and a scene using the profile does nothing.
    test "both ramps at zero is a validation error on the ramp fields" do
      profile = fn mode, dark, light ->
        %{
          "sunrise_time" => "06:00:00",
          "sunset_time" => "18:00:00",
          "brightness_mode" => mode,
          "brightness_mode_time_dark" => dark,
          "brightness_mode_time_light" => light
        }
      end

      # Controls: a ramp on one side only is accepted, and so is a quadratic profile, which
      # does not use the ramps.
      for attrs <- [
            profile.("linear", 0, 1800),
            profile.("tanh", 1800, 0),
            profile.("quadratic", 0, 0)
          ] do
        assert {:ok, _normalized} = Circadian.Config.normalize(attrs)
      end

      for mode <- ["linear", "tanh"] do
        assert {:error, errors} = Circadian.Config.normalize(profile.(mode, 0, 0))

        assert Enum.any?(errors, fn {field, _message} ->
                 to_string(field) in ["brightness_mode_time_dark", "brightness_mode_time_light"]
               end)
      end
    end
  end

  describe "BH-CIR-4: a day with no sunrise or sunset falls back to the configured bounds" do
    # Ian, 2026-11-29. Tromso is above the polar circle: the sun does not set around
    # midsummer and does not rise around midwinter.
    test "midsummer takes the longest day the bounds allow and midwinter the shortest" do
      tromso = %{latitude: 69.6492, longitude: 18.9553, timezone: "Europe/Oslo"}

      bounds = %{
        min_sunrise_time: "05:00",
        max_sunrise_time: "08:00",
        min_sunset_time: "18:00",
        max_sunset_time: "22:00"
      }

      bounded = Map.merge(tromso, bounds)

      local = fn events, name ->
        events[name]
        |> DateTime.shift_zone!("Europe/Oslo")
        |> DateTime.to_time()
        |> Time.truncate(:second)
      end

      # Control: on an ordinary day the astronomical events are used, inside the bounds.
      assert {:ok, equinox} = Circadian.day_events_for_date(@inherited, bounded, ~D[2026-03-20])
      assert Time.compare(local.(equinox, :sunrise), ~T[05:00:00]) == :gt
      assert Time.compare(local.(equinox, :sunrise), ~T[08:00:00]) == :lt
      assert Time.compare(local.(equinox, :sunset), ~T[18:00:00]) == :gt
      assert Time.compare(local.(equinox, :sunset), ~T[22:00:00]) == :lt

      # Control: with no bounds such a day cannot be calculated, as documented.
      for date <- [~D[2026-06-21], ~D[2026-12-21]] do
        assert {:error, {:sun_event_unavailable, _event, _date}} =
                 Circadian.day_events_for_date(@inherited, tromso, date)
      end

      # The sun does not set: the earliest sunrise and the latest sunset allowed.
      assert {:ok, midsummer} = Circadian.day_events_for_date(@inherited, bounded, ~D[2026-06-21])
      assert local.(midsummer, :sunrise) == ~T[05:00:00]
      assert local.(midsummer, :sunset) == ~T[22:00:00]

      # The sun does not rise: the latest sunrise and the earliest sunset allowed.
      assert {:ok, midwinter} = Circadian.day_events_for_date(@inherited, bounded, ~D[2026-12-21])
      assert local.(midwinter, :sunrise) == ~T[08:00:00]
      assert local.(midwinter, :sunset) == ~T[18:00:00]
    end
  end

  describe "BH-CIR-1: solar midnight stays on one side of noon from day to day" do
    test "near the prime meridian, every three-day window is one unbroken sun-event cycle" do
      assert broken_windows(@inherited, @new_york) == []

      assert broken_windows(@inherited, @london) == []
    end

    test "near the antimeridian, every three-day window is one unbroken sun-event cycle" do
      assert broken_windows(@inherited, @gisborne) == []
    end

    test "the default curve keeps ramping down after sunset on every evening" do
      {:ok, inputs} = Circadian.prepare(@inherited, @london)

      assert drop_across_sunset(inputs, ~D[2026-04-15]) in 1..4

      assert drop_across_sunset(inputs, ~D[2026-04-16]) in 1..4
    end

    test "a quadratic night dims toward solar midnight on every night" do
      {:ok, inputs} = Circadian.prepare(@quadratic, @london)

      assert {:ok, %{brightness: normal}} = Circadian.evaluate(inputs, ~U[2026-04-15 21:00:00Z])
      assert {:ok, %{brightness: next}} = Circadian.evaluate(inputs, ~U[2026-04-16 21:00:00Z])

      assert normal in 30..40
      assert_in_delta next, normal, 5
    end

    test "the middle of the night always evaluates, and evaluates dark" do
      now = ~U[2026-06-09 23:59:56Z]

      {:ok, default} = Circadian.prepare(@inherited, @london)
      {:ok, quadratic} = Circadian.prepare(@quadratic, @london)

      assert {:ok, %{brightness: 1}} = Circadian.evaluate(default, DateTime.add(now, -60))
      assert {:ok, %{brightness: 1}} = Circadian.evaluate(quadratic, DateTime.add(now, -60))

      assert {:ok, %{brightness: 1}} = Circadian.evaluate(default, now)
      assert {:ok, %{brightness: 1}} = Circadian.evaluate(quadratic, now)
    end

    test "the editor preview renders for every date" do
      assert {:ok, _preview} = CircadianPreview.sample_day(@inherited, @london, ~D[2026-06-09])

      assert {:ok, _preview} = CircadianPreview.sample_day(@inherited, @london, ~D[2026-06-10])
    end

    test "fixed sunrise and sunset times keep one midnight across the end of daylight saving" do
      {:ok, inputs} = Circadian.prepare(@fixed_quadratic, @london)

      assert broken_windows(@fixed_quadratic, @new_york) == []

      assert {:ok, %{brightness: normal}} = Circadian.evaluate(inputs, ~U[2026-10-24 00:15:00Z])
      assert {:ok, %{brightness: dst_end}} = Circadian.evaluate(inputs, ~U[2026-10-25 00:15:00Z])

      assert normal <= 3
      assert dst_end <= 3
    end
  end

  # Dates in 2026 whose previous/current/next day events, sorted by time as the
  # runtime schedule sorts them, do not follow sunrise -> noon -> sunset -> midnight.
  defp broken_windows(config, solar_config) do
    {:ok, inputs} = Circadian.prepare(config, solar_config)

    ~D[2026-01-02]
    |> Date.range(~D[2026-12-30])
    |> Enum.filter(fn date ->
      -1..1
      |> Enum.flat_map(fn offset ->
        {:ok, events} = Circadian.day_events(inputs, Date.add(date, offset))
        events
      end)
      |> Enum.sort_by(fn {_event, datetime} -> DateTime.to_unix(datetime, :microsecond) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.any?(fn [event, next] -> @following[event] != next end)
    end)
  end

  # Brightness lost between one minute before sunset and one minute after it.
  defp drop_across_sunset(inputs, date) do
    {:ok, events} = Circadian.day_events(inputs, date)
    sunset = Keyword.fetch!(events, :sunset)

    {:ok, %{brightness: before}} = Circadian.evaluate(inputs, DateTime.add(sunset, -60))
    {:ok, %{brightness: later}} = Circadian.evaluate(inputs, DateTime.add(sunset, 60))

    before - later
  end
end
