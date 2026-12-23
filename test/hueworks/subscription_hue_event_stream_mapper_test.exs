defmodule Hueworks.Subscription.HueEventStream.MapperTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.State
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, GroupLight, Light, Area}
  alias Hueworks.Subscription.HueEventStream.Mapper

  setup do
    if :ets.whereis(:hueworks_control_state) != :undefined do
      :ets.delete_all_objects(:hueworks_control_state)
    end

    :ok
  end

  test "grouped_light aggregate state cannot satisfy member-light convergence" do
    area = Repo.insert!(%Area{name: "Hue Area"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "10.0.0.40",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    light_a =
      Repo.insert!(%Light{
        name: "A",
        source: :hue,
        source_id: "11",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light_b =
      Repo.insert!(%Light{
        name: "B",
        source: :hue,
        source_id: "12",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "All",
        source: :hue,
        source_id: "21",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    _ = State.put(:light, light_a.id, %{power: :off, brightness: 1, kelvin: 2700})
    _ = State.put(:light, light_b.id, %{power: :off, brightness: 1, kelvin: 2700})

    state = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "id_v1" => "/groups/#{group.source_id}",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 64.0},
        "color_temperature" => %{"mirek" => 400}
      },
      state
    )

    assert State.get(:group, group.id) == %{power: :on, brightness: 64, kelvin: 2500}
    assert State.get(:light, light_a.id) == %{power: :off, brightness: 1, kelvin: 2700}
    assert State.get(:light, light_b.id) == %{power: :off, brightness: 1, kelvin: 2700}
  end

  test "grouped_light event does not fabricate state for overlapping child groups" do
    area = Repo.insert!(%Area{name: "Hue Area"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "10.0.0.43",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    light_a =
      Repo.insert!(%Light{
        name: "A",
        source: :hue,
        source_id: "11",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light_b =
      Repo.insert!(%Light{
        name: "B",
        source: :hue,
        source_id: "12",
        bridge_id: bridge.id,
        area_id: area.id
      })

    parent =
      Repo.insert!(%Group{
        name: "Main Floor Hue",
        source: :hue,
        source_id: "21",
        bridge_id: bridge.id,
        area_id: area.id
      })

    child =
      Repo.insert!(%Group{
        name: "Living area Lamps",
        source: :hue,
        source_id: "22",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: parent.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: parent.id, light_id: light_b.id})
    Repo.insert!(%GroupLight{group_id: child.id, light_id: light_a.id})

    _ = State.put(:group, child.id, %{power: :on, brightness: 97, kelvin: 2793})

    state = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "id_v1" => "/groups/#{parent.source_id}",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 85.0},
        "color_temperature" => %{"mirek" => 485}
      },
      state
    )

    assert State.get(:group, parent.id) == %{power: :on, brightness: 85, kelvin: 2062}
    assert State.get(:light, light_a.id) == nil
    assert State.get(:light, light_b.id) == nil
    assert State.get(:group, child.id) == %{power: :on, brightness: 97, kelvin: 2793}
  end

  test "grouped_light aggregate does not rewrite member power observations" do
    area = Repo.insert!(%Area{name: "Master Bedroom"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "10.0.0.44",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    bedroom_light =
      Repo.insert!(%Light{
        name: "Bedroom Lamp",
        source: :hue,
        source_id: "11",
        bridge_id: bridge.id,
        area_id: area.id
      })

    sitting_light =
      Repo.insert!(%Light{
        name: "Sitting Area Lamp",
        source: :hue,
        source_id: "12",
        bridge_id: bridge.id,
        area_id: area.id
      })

    parent =
      Repo.insert!(%Group{
        name: "Master Bedroom",
        source: :hue,
        source_id: "21",
        bridge_id: bridge.id,
        area_id: area.id
      })

    sitting_area =
      Repo.insert!(%Group{
        name: "Master Bedroom Sitting Area",
        source: :hue,
        source_id: "22",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: parent.id, light_id: bedroom_light.id})
    Repo.insert!(%GroupLight{group_id: parent.id, light_id: sitting_light.id})
    Repo.insert!(%GroupLight{group_id: sitting_area.id, light_id: sitting_light.id})

    _ = State.put(:light, bedroom_light.id, %{power: :on})
    _ = State.put(:light, sitting_light.id, %{power: :on})

    state = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "id_v1" => "/groups/#{parent.source_id}",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 60.0}
      },
      state
    )

    assert State.get(:group, parent.id) == %{power: :on, brightness: 60}
    assert State.get(:light, bedroom_light.id).power == :on
    assert State.get(:light, sitting_light.id).power == :on
    assert State.get(:group, sitting_area.id) == nil
  end

  test "grouped_light owner fallback resolves group id without updating members" do
    area = Repo.insert!(%Area{name: "Hue Area"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "10.0.0.41",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    light =
      Repo.insert!(%Light{
        name: "A",
        source: :hue,
        source_id: "11",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "All",
        source: :hue,
        source_id: "21",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})

    state = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "owner" => %{"id_v1" => "/groups/#{group.source_id}"},
        "on" => %{"on" => false}
      },
      state
    )

    assert State.get(:group, group.id) == %{power: :off}
    assert State.get(:light, light.id) == nil
  end

  test "light event updates group kelvin average when member kelvins stay within tolerance" do
    area = Repo.insert!(%Area{name: "Hue Area"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "10.0.0.42",
        credentials: %{"api_key" => "key"},
        enabled: true
      })

    light_a =
      Repo.insert!(%Light{
        name: "A",
        source: :hue,
        source_id: "11",
        bridge_id: bridge.id,
        area_id: area.id
      })

    light_b =
      Repo.insert!(%Light{
        name: "B",
        source: :hue,
        source_id: "12",
        bridge_id: bridge.id,
        area_id: area.id
      })

    group =
      Repo.insert!(%Group{
        name: "All",
        source: :hue,
        source_id: "21",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_a.id})
    Repo.insert!(%GroupLight{group_id: group.id, light_id: light_b.id})

    _ = State.put(:light, light_b.id, %{power: :on, kelvin: 2500})

    state = Hueworks.Control.Indexes.observation_indexes(bridge.id, :hue)

    Mapper.handle_resource(
      %{
        "type" => "light",
        "id_v1" => "/lights/#{light_a.source_id}",
        "on" => %{"on" => true},
        "color_temperature" => %{"mirek" => 400}
      },
      state
    )

    assert State.get(:light, light_a.id) == %{power: :on, kelvin: 2500}
    assert State.get(:group, group.id) == %{power: :on, kelvin: 2500}
  end

  test "needs_refresh detects unknown light and group resources" do
    state = %{
      lights: %{"11" => %{id: 1}},
      groups: %{"21" => %{id: 2}},
      group_light_ids: %{},
      group_lights: %{}
    }

    assert Mapper.needs_refresh?(
             [
               %{"type" => "light", "id_v1" => "/lights/99"}
             ],
             state
           )

    assert Mapper.needs_refresh?(
             [
               %{"type" => "grouped_light", "id_v1" => "/groups/77"}
             ],
             state
           )

    refute Mapper.needs_refresh?(
             [
               %{"type" => "light", "id_v1" => "/lights/11"},
               %{"type" => "grouped_light", "id_v1" => "/groups/21"}
             ],
             state
           )
  end
end
