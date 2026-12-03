defmodule HueworksWeb.LightsLive.DisplayStateTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.State
  alias HueworksWeb.LightsLive.DisplayState

  test "build_light_state supplies display defaults without fabricating physical observations" do
    light = %{
      id: 42,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 4000,
      extended_kelvin_range: false
    }

    assert DisplayState.build_light_state([light]) == %{
             42 => %{power: :off, brightness: 75, kelvin: 3000}
           }

    assert State.get(:light, 42) == nil
  end

  test "build_group_state uses a group's stored state and falls back to its members only without one" do
    area = Repo.insert!(%Hueworks.Schemas.Area{name: "Den", metadata: %{}})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue Bridge",
        host: "10.0.0.231",
        credentials: %{"api_key" => "key"}
      })

    light =
      Repo.insert!(%Hueworks.Schemas.Light{
        name: "Lamp",
        source: :hue,
        source_id: "lamp-display-state",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Hueworks.Schemas.Group{
        name: "Lamps",
        source: :hue,
        source_id: "group-display-state",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%Hueworks.Schemas.GroupLight{group_id: group.id, light_id: light.id})
    State.put(:light, light.id, %{power: :on, brightness: 40})

    # The Lights page passes groups without member IDs; the Control page attaches them.
    assert %{power: :on, brightness: 40} = DisplayState.build_group_state([group])[group.id]

    assert %{power: :on} =
             DisplayState.build_group_state([%{id: group.id, light_ids: [light.id]}])[group.id]

    State.put(:group, group.id, %{power: :off})
    assert %{power: :off} = DisplayState.build_group_state([group])[group.id]
  end
end
