defmodule Hueworks.Control.StateParserTest do
  use ExUnit.Case, async: true

  alias Hueworks.Control.StateParser
  alias Hueworks.Kelvin
  alias Hueworks.Kelvin.ExtendedWarm

  import Hueworks.ExtendedWarmFixtures

  defp ha_state(attrs, entity \\ %{}),
    do: StateParser.home_assistant_state(%{"attributes" => attrs}, entity)

  defp sample_xy(kelvin),
    do: Kelvin.extended_xy(%{extended_warm_profile: warm_profile()}, kelvin)

  test "power_map handles z2m uppercase values" do
    assert StateParser.power_map("ON") == %{power: :on}
    assert StateParser.power_map("OFF") == %{power: :off}
  end

  test "brightness_from_z2m treats brightness values as 0-254 scale" do
    assert StateParser.brightness_from_z2m(127) == %{brightness: 50}
    assert StateParser.brightness_from_z2m(78) == %{brightness: 31}
  end

  test "brightness_from_z2m_attrs prefers explicit brightness_percent when present" do
    attrs = %{"brightness" => 78, "brightness_percent" => 31}
    assert StateParser.brightness_from_z2m_attrs(attrs) == %{brightness: 31}
  end

  test "HA returns xy color when HA reports color mode" do
    assert ha_state(%{
             "color_mode" => "xy",
             "xy_color" => [0.1234, 0.5678]
           }) == %{x: 0.1234, y: 0.5678}
  end

  test "HA can derive xy from hs_color payloads" do
    color = ha_state(%{"color_mode" => "hs", "hs_color" => [210, 60]})
    assert is_float(color.x)
    assert is_float(color.y)
  end

  test "HA ignores xy when HA is in color_temp mode" do
    assert ha_state(%{
             "color_mode" => "color_temp",
             "xy_color" => [0.1234, 0.5678],
             "color_temp_kelvin" => 3000
           }) == %{kelvin: 3000}
  end

  test "Z2M returns xy color when z2m reports xy mode" do
    assert StateParser.z2m_state(
             %{
               "color_mode" => "xy",
               "color" => %{"x" => 0.2222, "y" => 0.3333}
             },
             %{}
           ) == %{x: 0.2222, y: 0.3333}
  end

  test "z2m_state decodes an xy or hs report as its color, beside a synced color_temp" do
    entity = %{supports_color: true, supports_temp: true}
    color = %{"hue" => 0, "saturation" => 100, "x" => 0.6942, "y" => 0.2963}

    for mode <- ["xy", "hs"] do
      attrs = %{"state" => "ON", "color_mode" => mode, "color" => color, "color_temp" => 500}
      assert StateParser.z2m_state(attrs, entity) == %{power: :on, x: 0.6942, y: 0.2963}
    end

    white = %{"color_mode" => "color_temp", "color" => color, "color_temp" => 250}
    assert StateParser.z2m_state(white, entity) == %{kelvin: 4000}
  end

  test "color_from_hue_event extracts xy color from Hue v2 light payloads" do
    assert StateParser.color_from_hue_event(%{
             "color" => %{"xy" => %{"x" => 0.4112, "y" => 0.321}}
           }) == %{x: 0.4112, y: 0.321}
  end

  test "home_assistant_state includes color when attributes report color mode" do
    state = %{
      "state" => "on",
      "attributes" => %{
        "brightness" => 128,
        "color_mode" => "xy",
        "xy_color" => [0.1234, 0.5678]
      }
    }

    assert StateParser.home_assistant_state(state, nil) == %{
             power: :on,
             brightness: 50,
             x: 0.1234,
             y: 0.5678
           }
  end

  test "Hue v1 lights ignore inactive temperature in color modes" do
    for mode <- ["xy", "hs"] do
      attrs = %{"ct" => 333, "xy" => [0.4, 0.2], "colormode" => mode}
      assert StateParser.hue_v1_light_state(%{"state" => attrs}) == %{x: 0.4, y: 0.2}
    end
  end

  test "Z2M keeps XY precedence and does not infer HS when native white is active" do
    attrs = %{
      "color_mode" => "hs",
      "color" => %{"x" => 0.4, "y" => 0.2, "hue" => 240, "saturation" => 100}
    }

    assert %{x: 0.4, y: 0.2} = StateParser.z2m_state(attrs, %{})
    white = Map.merge(attrs, %{"color_mode" => "color_temp", "color_temp" => 400})
    assert %{kelvin: 2500} = StateParser.z2m_state(white, %{})
    refute Map.has_key?(StateParser.z2m_state(white, %{}), :x)
  end

  test "hue_v1_light_state includes color when colormode is xy" do
    light = %{
      "state" => %{
        "on" => true,
        "bri" => 127,
        "xy" => [0.4112, 0.321],
        "colormode" => "xy"
      }
    }

    assert StateParser.hue_v1_light_state(light) == %{
             power: :on,
             brightness: 50,
             x: 0.4112,
             y: 0.321
           }
  end

  test "hue_v1_light_state ignores xy when colormode is ct" do
    light = %{
      "state" => %{
        "on" => true,
        "ct" => 400,
        "xy" => [0.4112, 0.321],
        "colormode" => "ct"
      }
    }

    assert StateParser.hue_v1_light_state(light) == %{
             power: :on,
             kelvin: 2500
           }
  end

  test "hue_v1_light_state preserves explicit off values and ignores remembered actions" do
    assert StateParser.hue_v1_light_state(%{"state" => %{"on" => false, "bri" => 127}}) == %{
             power: :off,
             brightness: 50
           }

    assert StateParser.hue_v1_light_state(%{"action" => %{"on" => false}}) == %{}
    assert StateParser.hue_v1_light_state(%{state: %{on: false}}) == %{power: :off}
    assert StateParser.hue_v1_light_state(%{"state" => %{}}) == %{}
  end

  test "z2m_state includes color from payload" do
    assert StateParser.z2m_state(
             %{
               "state" => "ON",
               "brightness_percent" => 31,
               "color_mode" => "xy",
               "color" => %{"x" => 0.2222, "y" => 0.3333}
             },
             nil
           ) == %{power: :on, brightness: 31, x: 0.2222, y: 0.3333}
  end

  test "Z2M handles mired and kelvin payloads" do
    assert StateParser.z2m_state(%{"color_temp" => 250}, nil) == %{kelvin: 4000}

    assert StateParser.z2m_state(%{"color_temp_kelvin" => 2200}, nil) == %{
             kelvin: 2200
           }

    assert StateParser.z2m_state(%{"color_temp" => 2200}, nil) == %{kelvin: 2200}
  end

  test "Z2M prefers extended color payload mapping below 2700K" do
    {x, y} = sample_xy(2000)

    attrs = %{
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 437
    }

    entity = %{extended_warm_profile: warm_profile()}

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2000}
  end

  test "Z2M ignores xy payload when color_temp indicates normal white above 2700K" do
    {x, y} = sample_xy(2200)

    attrs = %{
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 3119
    }

    entity = %{extended_warm_profile: warm_profile()}

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 3119}
  end

  test "Z2M keeps midrange whites out of extended low-end band" do
    {x, y} = sample_xy(2200)

    attrs = %{
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 348
    }

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 3648}
  end

  test "Z2M prefers color_temp when color_mode says color_temp even if xy is present" do
    {x, y} = sample_xy(2000)

    attrs = %{
      "color_mode" => "color_temp",
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 434
    }

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 3043}
  end

  test "Z2M prefers xy when color_mode says xy even if color_temp is present" do
    {x, y} = sample_xy(2493)

    attrs = %{
      "color_mode" => "xy",
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 375
    }

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2493}
  end

  test "Z2M reads an xy-mode report in the 2600-2700 crossover band from its xy" do
    {x, y} = sample_xy(2681)

    attrs = %{
      "color_mode" => "xy",
      "color" => %{"x" => x, "y" => y},
      "color_temp_kelvin" => 3479
    }

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2681}
  end

  test "Z2M preserves direct sub-2700 kelvin reports for extended range lights" do
    {x, y} = sample_xy(2688)

    attrs = %{
      "color_mode" => "color_temp",
      "color" => %{"x" => x, "y" => y},
      "color_temp" => 2688
    }

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2688}
  end

  test "Z2M remaps reported low-end floor when extended range is enabled" do
    attrs = %{"color_temp" => 437}

    entity = %{
      extended_warm_profile: warm_profile(),
      reported_min_kelvin: 2288,
      reported_max_kelvin: 6500
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2000}
  end

  test "HA prefers extended xy payload mapping below 2700K" do
    {x, y} = sample_xy(2000)

    attrs = %{
      "xy_color" => [x, y],
      "color_temp" => 437
    }

    entity = %{extended_warm_profile: warm_profile()}

    assert ha_state(attrs, entity) == %{kelvin: 2000}
  end

  test "HA ignores xy payload when color_temp indicates normal white above 2700K" do
    {x, y} = sample_xy(2200)

    attrs = %{
      "xy_color" => [x, y],
      "color_temp_kelvin" => 3119
    }

    entity = %{extended_warm_profile: warm_profile()}

    assert ha_state(attrs, entity) == %{kelvin: 3119}
  end

  test "HA remaps reported low-end floor when extended range is enabled" do
    attrs = %{"color_temp_kelvin" => 2288}

    entity = %{
      extended_warm_profile: warm_profile(),
      reported_min_kelvin: 2288,
      reported_max_kelvin: 6500
    }

    assert ha_state(attrs, entity) == %{kelvin: 2000}
  end

  test "HA reads hs-mode reports through the extended-warm curve" do
    entity = %{extended_warm_profile: warm_profile()}
    {x, y} = sample_xy(2500)
    {hue, saturation} = Hueworks.Color.xy_to_hs(x, y)

    attrs = %{"color_mode" => "hs", "hs_color" => [hue, saturation], "color_temp_kelvin" => 4000}
    %{kelvin: kelvin} = ha_state(attrs, entity)

    assert Kelvin.equivalent_temperature?(kelvin, 2500, mired_tolerance: 1)
  end

  test "HA xy-mode readback uses the assigned curve rather than stale native temperature" do
    profile = warm_profile_attrs() |> Map.put(:crossover_y, 0.418)
    entity = %{source: :ha, extended_warm_profile: profile}
    {x, y} = ExtendedWarm.xy(profile, 2500)

    report = %{"color_mode" => "xy", "xy_color" => [x, y], "color_temp_kelvin" => 4000}

    assert ha_state(report, entity) == %{kelvin: 2500}
  end

  test "profiled reports resolve to either the simulated white or the actual color" do
    profile = %{warm_profile_attrs() | crossover_y: 0.418}
    {x, y} = ExtendedWarm.xy(profile, 2500)

    for source <- [:ha, :z2m], mode <- ["xy", "hs"] do
      entity = %{source: source, extended_warm_profile: profile}

      report = fn x, y ->
        case source do
          :ha ->
            attrs = %{"color_mode" => mode, "xy_color" => [x, y], "color_temp_kelvin" => 4000}
            StateParser.home_assistant_state(%{"attributes" => attrs}, entity)

          :z2m ->
            attrs = %{"color_mode" => mode, "color" => %{"x" => x, "y" => y}}
            StateParser.z2m_state(attrs, entity)
        end
      end

      assert report.(x, y) == %{kelvin: 2500}
      assert report.(0.6942, 0.2963) == %{x: 0.6942, y: 0.2963}
    end
  end

  test "HA native-temperature readback ignores stale extended xy coordinates" do
    profile = warm_profile_attrs()

    entity = %{
      source: :ha,
      extended_warm_profile: profile,
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500
    }

    {x, y} = ExtendedWarm.xy(profile, 2400)
    report = %{"color_mode" => "color_temp", "xy_color" => [x, y], "color_temp_kelvin" => 2000}

    assert ha_state(report, entity) == %{kelvin: 2700}
  end

  test "HA reads an explicit color_temp report natively despite HA's derived xy" do
    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500
    }

    # HA derives xy from the temperature in color_temp mode; 2000K reads near the warm end.
    attrs = %{
      "color_mode" => "color_temp",
      "color_temp_kelvin" => 2000,
      "xy_color" => [0.527, 0.413]
    }

    assert ha_state(attrs, entity) == %{kelvin: 2700}
  end

  test "explicit HA color replaces stale temperature even without a profile" do
    attrs = %{"color_mode" => "xy", "xy_color" => [0.3, 0.3], "color_temp_kelvin" => 4000}

    assert StateParser.home_assistant_state(%{"attributes" => attrs}, %{}) == %{x: 0.3, y: 0.3}
  end

  test "Z2M matches mired-space remap for normal whites on extended-range entities" do
    attrs = %{"color_temp_kelvin" => 3125}

    entity = %{
      extended_warm_profile: warm_profile(2000, 2700),
      actual_min_kelvin: 2700,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6329
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 3900}
  end

  test "Z2M uses configured extended low-end range for xy round-trips" do
    entity = %{
      extended_warm_profile: warm_profile(1800, 3000),
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    {x, y} = Kelvin.extended_xy(entity, 1850)

    attrs = %{
      "color_mode" => "xy",
      "color" => %{"x" => x, "y" => y},
      "color_temp_kelvin" => 2200
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 1850}
  end

  test "Z2M preserves direct low kelvin below configured boundary" do
    entity = %{
      extended_warm_profile: warm_profile(1800, 3000),
      actual_min_kelvin: 3000,
      actual_max_kelvin: 6500,
      reported_min_kelvin: 2200,
      reported_max_kelvin: 6500
    }

    attrs = %{
      "color_mode" => "color_temp",
      "color_temp_kelvin" => 2900
    }

    assert StateParser.z2m_state(attrs, entity) == %{kelvin: 2900}
  end
end
