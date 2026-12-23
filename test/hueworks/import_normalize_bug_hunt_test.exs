defmodule Hueworks.Import.NormalizeBugHuntFixtures do
  @moduledoc false

  alias Hueworks.Import.Fetch.HomeAssistant, as: FetchHomeAssistant
  alias Hueworks.Import.Normalize

  # Answers the Home Assistant websocket commands Fetch.HomeAssistant issues from an
  # inventory the test keeps in its own process dictionary (the fetch runs in the caller).
  defmodule HAClientStub do
    @moduledoc false

    def connect(_host, _token), do: {:ok, self()}

    def request(_pid, type, _params) do
      :bug_hunt_ha_inventory
      |> Process.get(%{})
      |> Map.get(type, {:error, :unsupported})
    end
  end

  def install_ha_client_stub do
    original = Application.get_env(:hueworks, :ha_import_client)
    Application.put_env(:hueworks, :ha_import_client, HAClientStub)
    original
  end

  def restore_ha_client(nil), do: Application.delete_env(:hueworks, :ha_import_client)
  def restore_ha_client(original), do: Application.put_env(:hueworks, :ha_import_client, original)

  # The same two steps Import.Pipeline.create_import/1 runs: fetch, then normalize.
  def fetch_and_normalize_ha(bridge, inventory) do
    Process.put(:bug_hunt_ha_inventory, inventory)
    raw = FetchHomeAssistant.fetch_for_bridge(bridge)
    Normalize.normalize(bridge, raw)
  end

  def ha_inventory(parts) do
    %{
      "config/entity_registry/list" => {:ok, Map.get(parts, :entities, [])},
      "config/device_registry/list" => {:ok, Map.get(parts, :devices, [])},
      "config/area_registry/list" => {:ok, Map.get(parts, :areas, [])},
      "config/floor_registry/list" => {:ok, []},
      "config_entries/get" => {:ok, []},
      "get_states" => {:ok, Map.get(parts, :states, [])},
      "zha/groups" => Map.get(parts, :zha_groups, {:error, :unsupported})
    }
  end

  # One config/entity_registry/list entry, as Home Assistant returns it.
  def registry_entry(entity_id, attrs \\ %{}) do
    Map.merge(
      %{
        "entity_id" => entity_id,
        "unique_id" => "uid-" <> entity_id,
        "platform" => "hue",
        "device_id" => nil,
        "area_id" => nil,
        "config_entry_id" => "entry-1",
        "name" => nil,
        "original_name" => nil,
        "has_entity_name" => true,
        "disabled_by" => nil,
        "hidden_by" => nil
      },
      attrs
    )
  end

  # One get_states entry, as Home Assistant returns it.
  def light_state(entity_id, friendly_name, attrs \\ %{}) do
    %{
      "entity_id" => entity_id,
      "state" => "on",
      "attributes" =>
        Map.merge(
          %{"friendly_name" => friendly_name, "supported_color_modes" => ["brightness"]},
          attrs
        )
    }
  end

  # One retained zigbee2mqtt/bridge/devices entry for a dimmable bulb.
  def z2m_bulb(friendly_name, ieee) do
    z2m_device(friendly_name, ieee, %{
      "type" => "light",
      "features" => [
        z2m_state_feature(),
        %{
          "type" => "numeric",
          "name" => "brightness",
          "property" => "brightness",
          "value_min" => 0,
          "value_max" => 254,
          "access" => 7
        }
      ]
    })
  end

  # One retained zigbee2mqtt/bridge/devices entry for an on/off smart plug.
  def z2m_plug(friendly_name, ieee) do
    z2m_device(friendly_name, ieee, %{"type" => "switch", "features" => [z2m_state_feature()]})
  end

  def z2m_raw(devices, member_ieees) do
    %{
      broker_host: "10.0.0.40",
      broker_port: 1883,
      base_topic: "zigbee2mqtt",
      bridge_info: %{},
      devices: devices,
      groups: [
        %{
          "id" => 1,
          "friendly_name" => "living_room",
          "scenes" => [],
          "members" => Enum.map(member_ieees, &%{"ieee_address" => &1, "endpoint" => 1})
        }
      ]
    }
  end

  defp z2m_device(friendly_name, ieee, expose) do
    %{
      "ieee_address" => ieee,
      "type" => "Router",
      "friendly_name" => friendly_name,
      "supported" => true,
      "disabled" => false,
      "interview_completed" => true,
      "definition" => %{
        "model" => "TEST-1",
        "vendor" => "Test",
        "description" => "Synthetic device",
        "exposes" => [
          expose,
          %{"type" => "numeric", "name" => "linkquality", "property" => "linkquality"}
        ]
      }
    }
  end

  defp z2m_state_feature do
    %{
      "type" => "binary",
      "name" => "state",
      "property" => "state",
      "value_on" => "ON",
      "value_off" => "OFF",
      "access" => 7
    }
  end
end

defmodule Hueworks.Import.NormalizeBugHuntTest do
  # Not database-backed, but synchronous: these tests swap the :ha_import_client app env.
  use ExUnit.Case, async: false

  import Hueworks.Import.NormalizeBugHuntFixtures

  alias Hueworks.Schemas.Bridge

  setup do
    original = install_ha_client_stub()
    on_exit(fn -> restore_ha_client(original) end)

    bridge = %Bridge{
      id: 61,
      type: :ha,
      name: "Home Assistant",
      host: "ha.test:8123",
      credentials: %Bridge.Credentials{token: "token"}
    }

    {:ok, bridge: bridge}
  end

  # Ian, 2026-11-29: a Zigbee2MQTT device with more than one light channel is not supported.
  # Zigbee2MQTT suffixes each channel's properties (`state_l1`, `brightness_l1`), and HueWorks
  # reads and writes the plain names, so the device is left out and listed with the reason.
  test "a multi-channel Zigbee2MQTT device is skipped and listed with a reason" do
    features = fn suffix ->
      [
        %{"name" => "state", "property" => "state#{suffix}", "type" => "binary"},
        %{
          "name" => "brightness",
          "property" => "brightness#{suffix}",
          "type" => "numeric",
          "value_min" => 0,
          "value_max" => 254
        }
      ]
    end

    channel = fn endpoint ->
      %{"type" => "light", "endpoint" => endpoint, "features" => features.("_#{endpoint}")}
    end

    device = fn name, ieee, exposes ->
      %{
        "friendly_name" => name,
        "ieee_address" => ieee,
        "type" => "Router",
        "definition" => %{
          "vendor" => "Test",
          "model" => "T-1",
          "description" => "Test device",
          "exposes" => exposes
        }
      }
    end

    raw = %{
      "broker_host" => "mqtt.invalid",
      "devices" => [
        device.("desk_lamp", "0x00124b0000000001", [
          %{"type" => "light", "features" => features.("")}
        ]),
        device.("dual_dimmer", "0x00124b0000000002", [channel.("l1"), channel.("l2")])
      ],
      "groups" => []
    }

    z2m = %Bridge{id: 4, type: :z2m, name: "Z2M", host: "10.0.0.4"}
    normalized = Hueworks.Import.Normalize.normalize(z2m, raw)

    # Control: the ordinary lamp is imported with its brightness.
    assert %{capabilities: %{brightness: true}} =
             Enum.find(normalized.lights, &(&1.source_id == "desk_lamp"))

    assert Enum.map(normalized.lights, & &1.source_id) == ["desk_lamp"]

    assert [%{source_id: "dual_dimmer", name: "dual_dimmer", reason: reason}] =
             Map.get(normalized, :skipped, [])

    assert reason =~ "channel"
  end

  # Ian, 2026-11-29: Caseta fans and shades are not lights and are not imported. The device
  # type names are from knowledge of Lutron's LEAP API, not from a bridge capture.
  test "Caseta fan controllers and window coverings are not imported as lights" do
    zone = fn id, name, type ->
      %{
        "name" => name,
        "serial" => 1000 + id,
        "type" => type,
        "device_id" => "#{10 + id}",
        "zone_id" => "#{id}",
        "model" => "MODEL-#{id}",
        "area_id" => "area_#{id}"
      }
    end

    raw = %{
      "lights" => [
        zone.(1, "Living Room / Lamp", "WallDimmer"),
        zone.(2, "Hall / Sconce", "WallSwitch"),
        zone.(3, "Bedroom / Ceiling Fan", "CasetaFanSpeedController"),
        zone.(4, "Den / Fan", "MaestroFanSpeedController"),
        zone.(5, "Office / Left Shade", "SerenaHoneycombShade"),
        zone.(6, "Study / Shade", "QsWirelessShade"),
        zone.(7, "Porch / Blind", "SerenaTiltOnlyWoodBlind")
      ],
      "groups" => []
    }

    caseta = %Bridge{id: 3, type: :caseta, name: "Caseta", host: "10.0.0.3"}
    normalized = Hueworks.Import.Normalize.normalize(caseta, raw)

    # Control: the dimmer and the switch are imported.
    imported = Map.new(normalized.lights, &{&1.source_id, &1.metadata["type"]})
    assert %{"1" => "WallDimmer", "2" => "WallSwitch"} = imported

    assert imported == %{"1" => "WallDimmer", "2" => "WallSwitch"}

    # A room that holds only a fan or a shade gets no Area either.
    assert normalized.areas |> Enum.map(& &1.source_id) |> Enum.sort() == ["area_1", "area_2"]
  end

  test "a ZHA group imported through Home Assistant keeps the member lights zha/groups reports",
       %{bridge: bridge} do
    sconce_a_ieee = "00:11:22:33:44:55:66:01"
    sconce_b_ieee = "00:11:22:33:44:55:66:02"
    coordinator_ieee = "00:12:4b:00:00:00:00:00"

    zha_device = fn id, name, ieee, via ->
      %{
        "id" => id,
        "name" => name,
        "manufacturer" => "Test",
        "model" => "Bulb",
        "area_id" => nil,
        "identifiers" => [["zha", ieee]],
        "connections" => [["zigbee", ieee]],
        "via_device_id" => via
      }
    end

    # A zha/groups member: endpoint_id, the nested ZHA device info, and associated entities.
    zha_member = fn ieee, device_id, entity_id ->
      %{
        "endpoint_id" => 1,
        "device" => %{
          "ieee" => ieee,
          "nwk" => "0x1a2b",
          "manufacturer" => "Test",
          "model" => "Bulb",
          "device_reg_id" => device_id,
          "available" => true
        },
        "entities" => [%{"entity_id" => entity_id, "name" => entity_id}]
      }
    end

    inventory =
      ha_inventory(%{
        devices: [
          zha_device.("dev-sconce-a", "Sconce A", sconce_a_ieee, "zha-coordinator"),
          zha_device.("dev-sconce-b", "Sconce B", sconce_b_ieee, "zha-coordinator"),
          zha_device.("zha-coordinator", "Zigbee Coordinator", coordinator_ieee, nil)
        ],
        entities: [
          registry_entry("light.sconce_a", %{
            "platform" => "zha",
            "unique_id" => sconce_a_ieee <> "-1",
            "device_id" => "dev-sconce-a"
          }),
          registry_entry("light.sconce_b", %{
            "platform" => "zha",
            "unique_id" => sconce_b_ieee <> "-1",
            "device_id" => "dev-sconce-b"
          }),
          # ZHA exposes a Zigbee group as a light entity with this unique_id convention.
          registry_entry("light.kitchen_sconces", %{
            "platform" => "zha",
            "unique_id" => "light_zha_group_0x0002",
            "device_id" => "zha-coordinator",
            "original_name" => "Kitchen Sconces",
            "has_entity_name" => false
          })
        ],
        states: [
          light_state("light.sconce_a", "Sconce A"),
          light_state("light.sconce_b", "Sconce B"),
          light_state("light.kitchen_sconces", "Kitchen Sconces", %{
            "off_with_transition" => false,
            "off_brightness" => nil
          })
        ],
        zha_groups:
          {:ok,
           [
             %{
               "group_id" => 2,
               "name" => "Kitchen Sconces",
               "members" => [
                 zha_member.(sconce_a_ieee, "dev-sconce-a", "light.sconce_a"),
                 zha_member.(sconce_b_ieee, "dev-sconce-b", "light.sconce_b")
               ]
             }
           ]}
      })

    normalized = fetch_and_normalize_ha(bridge, inventory)

    # Control: both member bulbs import as lights carrying the IEEE the group refers to,
    # and the group entity is recognized as a ZHA group.
    assert normalized.lights |> Enum.map(&{&1.source_id, &1.identifiers["ieee"]}) |> Enum.sort() ==
             [{"light.sconce_a", sconce_a_ieee}, {"light.sconce_b", sconce_b_ieee}]

    assert [%{source_id: "light.kitchen_sconces", classification: "zha_group"} = group] =
             normalized.groups

    assert Enum.sort(group.metadata["members"]) == ["light.sconce_a", "light.sconce_b"]
  end

  # Ian, 2026-11-29: an entity that is disabled in Home Assistant is left out of the import
  # and listed with the reason. A disabled entity stays in the registry and has no state.
  test "a light that is disabled in Home Assistant is skipped and listed with a reason",
       %{bridge: bridge} do
    inventory =
      ha_inventory(%{
        entities: [
          registry_entry("light.reading_lamp", %{"name" => "Reading Lamp"}),
          registry_entry("light.old_strip", %{"name" => "Old Strip", "disabled_by" => "user"})
        ],
        states: [light_state("light.reading_lamp", "Reading Lamp")]
      })

    normalized = fetch_and_normalize_ha(bridge, inventory)

    # Control: the enabled light is imported.
    assert Enum.any?(normalized.lights, &(&1.source_id == "light.reading_lamp"))

    assert Enum.map(normalized.lights, & &1.source_id) == ["light.reading_lamp"]

    assert [%{source_id: "light.old_strip", name: "Old Strip", reason: reason}] =
             Map.get(normalized, :skipped, [])

    assert reason =~ ~r/disabled/i
  end

  test "Home Assistant lights are named with the friendly name Home Assistant shows",
       %{bridge: bridge} do
    # For has_entity_name integrations the registry original_name holds only the entity
    # suffix ("Light") or null; the name Home Assistant displays is the state's friendly_name.
    inventory =
      ha_inventory(%{
        entities: [
          registry_entry("light.hallway_sconce_light", %{
            "platform" => "zha",
            "original_name" => "Light"
          }),
          registry_entry("light.porch_sconce_light", %{
            "platform" => "zha",
            "original_name" => "Light"
          }),
          registry_entry("light.kitchen_ceiling", %{"platform" => "hue"}),
          registry_entry("light.reading_lamp", %{"name" => "Reading Lamp"})
        ],
        states: [
          light_state("light.hallway_sconce_light", "Hallway Sconce Light"),
          light_state("light.porch_sconce_light", "Porch Sconce Light"),
          light_state("light.kitchen_ceiling", "Kitchen Ceiling"),
          light_state("light.reading_lamp", "Reading Lamp")
        ]
      })

    names =
      bridge
      |> fetch_and_normalize_ha(inventory)
      |> Map.fetch!(:lights)
      |> Map.new(&{&1.source_id, &1.name})

    # Control: a name the user set in the entity registry is used as is.
    assert names["light.reading_lamp"] == "Reading Lamp"

    assert names["light.hallway_sconce_light"] == "Hallway Sconce Light"
    assert names["light.porch_sconce_light"] == "Porch Sconce Light"
    assert names["light.kitchen_ceiling"] == "Kitchen Ceiling"
  end
end

defmodule Hueworks.Import.NormalizeMaterializeBugHuntTest do
  use Hueworks.DataCase, async: false

  import Hueworks.Import.NormalizeBugHuntFixtures

  alias Hueworks.Control.{DesiredState, DispatchTarget, Planner, State}
  alias Hueworks.Import.{Materialize, Normalize, NormalizeFromDb, ReimportPlan}
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  setup do
    original = install_ha_client_stub()
    on_exit(fn -> restore_ha_client(original) end)
    :ok
  end

  defp insert_import_bridge(type, host, credentials) do
    insert_bridge!(%{
      type: type,
      name: "Bridge #{host}",
      host: host,
      credentials: credentials,
      import_complete: false,
      enabled: true
    })
  end

  defp group_member_source_ids(bridge, group_source_id) do
    Repo.all(
      from(gl in GroupLight,
        join: g in Group,
        on: g.id == gl.group_id,
        join: l in Light,
        on: l.id == gl.light_id,
        where: g.bridge_id == ^bridge.id and g.source_id == ^group_source_id,
        select: l.source_id
      )
    )
    |> Enum.sort()
  end

  # A light group helper ("Downstairs All") whose members are another light group
  # ("Kitchen Pair") plus one bulb. All three bulbs sit in one Home Assistant area.
  defp import_nested_ha_groups(host) do
    light = fn entity_id -> registry_entry(entity_id, %{"area_id" => "downstairs"}) end

    group = fn entity_id, name ->
      registry_entry(entity_id, %{
        "platform" => "group",
        "unique_id" => "helper-" <> entity_id,
        "original_name" => name,
        "has_entity_name" => false
      })
    end

    inventory =
      ha_inventory(%{
        areas: [%{"area_id" => "downstairs", "name" => "Downstairs", "floor_id" => nil}],
        entities: [
          light.("light.kitchen_left"),
          light.("light.kitchen_right"),
          light.("light.hall_lamp"),
          group.("light.kitchen_pair", "Kitchen Pair"),
          group.("light.downstairs_all", "Downstairs All")
        ],
        states: [
          light_state("light.kitchen_left", "Kitchen Left"),
          light_state("light.kitchen_right", "Kitchen Right"),
          light_state("light.hall_lamp", "Hall Lamp"),
          light_state("light.kitchen_pair", "Kitchen Pair", %{
            "entity_id" => ["light.kitchen_left", "light.kitchen_right"]
          }),
          light_state("light.downstairs_all", "Downstairs All", %{
            "entity_id" => ["light.kitchen_pair", "light.hall_lamp"]
          })
        ]
      })

    bridge = insert_import_bridge(:ha, host, %{"token" => "token"})
    normalized = fetch_and_normalize_ha(bridge, inventory)
    assert :ok = Materialize.materialize(bridge, blob_shaped(normalized))
    bridge
  end

  test "a Home Assistant light group that contains another light group is imported with every leaf light as a member" do
    bridge = import_nested_ha_groups("ha-nested-1.test:8123")

    # Control: the flat inner group gets both of its bulbs.
    assert group_member_source_ids(bridge, "light.kitchen_pair") ==
             ["light.kitchen_left", "light.kitchen_right"]

    # light.turn_on on light.downstairs_all reaches all three bulbs in Home Assistant.
    assert group_member_source_ids(bridge, "light.downstairs_all") ==
             ["light.hall_lamp", "light.kitchen_left", "light.kitchen_right"]
  end

  test "changing only the bulb a nested Home Assistant group holds directly is not dispatched through that group" do
    bridge = import_nested_ha_groups("ha-nested-2.test:8123")

    area = Repo.get_by!(Area, name: "Downstairs")
    lights = Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id))
    hall_lamp = Enum.find(lights, &(&1.source_id == "light.hall_lamp"))
    outer_group = Repo.get_by!(Group, bridge_id: bridge.id, source_id: "light.downstairs_all")

    # Control: all three bulbs and the outer group landed in the same HueWorks Area.
    assert Enum.map(lights, & &1.area_id) == [area.id, area.id, area.id]
    assert outer_group.area_id == area.id

    for light <- lights, light.id != hall_lamp.id do
      DesiredState.put(:light, light.id, %{power: :off})
    end

    DesiredState.put(:light, hall_lamp.id, %{power: :on})

    actions = Planner.plan_area(area.id, %{{:light, hall_lamp.id} => %{power: :on}})

    # A group action for the outer group is sent to entity light.downstairs_all, which
    # also turns on the two kitchen bulbs whose desired state is off.
    refute {:group, outer_group.id} in Enum.map(actions, &{&1.type, &1.id})
    assert Enum.map(actions, &{&1.type, &1.id}) == [{:light, hall_lamp.id}]
  end

  test "Zigbee2MQTT reimport includes required bulbs and retires unusable membership" do
    lamp_a = "0x00124b0000000a01"
    lamp_b = "0x00124b0000000a02"
    other = "0x00124b0000000a03"
    bulbs = [z2m_bulb("lamp_a", lamp_a), z2m_bulb("lamp_b", lamp_b)]

    bridge = insert_import_bridge(:z2m, "10.0.0.40", %{})
    initial = Normalize.normalize(bridge, z2m_raw(bulbs, [lamp_a, lamp_b]))
    assert :ok = Materialize.materialize(bridge, blob_shaped(initial))
    assert group_member_source_ids(bridge, "living_room") == ["lamp_a", "lamp_b"]

    # Applies a later bridge observation with the default reimport plan, as the reimport
    # view does when the operator changes nothing.
    reimport_with_defaults = fn raw ->
      normalized = blob_shaped(Normalize.normalize(bridge, raw))
      reimport = ReimportPlan.build(normalized, NormalizeFromDb.normalize(bridge), Repo.all(Area))
      assert :ok = Materialize.materialize(bridge, normalized, reimport.plan)
    end

    reimport_with_defaults.(z2m_raw(bulbs ++ [z2m_bulb("lamp_c", other)], [lamp_a, other]))
    assert group_member_source_ids(bridge, "living_room") == ["lamp_a", "lamp_c"]
    refute Repo.get_by!(Light, bridge_id: bridge.id, source_id: "lamp_c").enabled

    # Same change, but the device that replaced lamp_b in the Zigbee group is a smart plug.
    # Zigbee2MQTT switches it with every command published to zigbee2mqtt/living_room/set.
    reimport_with_defaults.(z2m_raw(bulbs ++ [z2m_plug("lamp_plug", other)], [lamp_a, other]))
    assert group_member_source_ids(bridge, "living_room") == []
  end

  for change <- [:replaced, :missing, :disabled] do
    test "a #{change} Z2M group cannot stand in for its former members" do
      [a, b, c] = addresses = ~w(0x00124b0000000a01 0x00124b0000000a02 0x00124b0000000a03)
      bulbs = Enum.zip_with(~w(a b c), addresses, &z2m_bulb/2)
      bridge = insert_import_bridge(:z2m, "mqtt.test", %{})
      original = Normalize.normalize(bridge, z2m_raw(bulbs, [a, b]))
      assert :ok = Materialize.materialize(bridge, blob_shaped(original))
      area = Repo.insert!(%Area{name: "Living room"})
      group = Repo.get_by!(Group, bridge_id: bridge.id, source_id: "living_room")
      group |> Ecto.Changeset.change(area_id: area.id, display_name: "Lamps") |> Repo.update!()
      Repo.update_all(from(l in Light, where: l.bridge_id == ^bridge.id), set: [area_id: area.id])

      [left, right, other] =
        Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, order_by: l.source_id))

      DesiredState.put(:light, other.id, %{power: :off})

      diff =
        for light <- [left, right], into: %{} do
          State.put(:light, light.id, %{power: :off})
          DesiredState.put(:light, light.id, %{power: :on})
          {{:light, light.id}, %{power: :on}}
        end

      assert [%{type: :group} = queued] = Planner.plan_area(area.id, diff)
      changed = changed_group(unquote(change), z2m_raw(bulbs, [b, c]))
      incoming = Normalize.normalize(bridge, changed) |> blob_shaped()
      review = ReimportPlan.build(incoming, NormalizeFromDb.normalize(bridge), [area])
      plan = group_choice(unquote(change), review.plan)
      assert :ok = Materialize.materialize(bridge, incoming, plan)
      assert :replan = DispatchTarget.prepare(queued)
      assert [%{type: :light}, %{type: :light}] = Planner.plan_area(area.id, diff)
      assert Hueworks.Groups.member_light_ids(group.id) == []
      assert Repo.reload!(group).display_name == "Lamps"

      # A positive match restores the optimization, even for a hidden control.
      restored = ReimportPlan.build(original, NormalizeFromDb.normalize(bridge), [area])
      assert :ok = Materialize.materialize(bridge, blob_shaped(original), restored.plan)
      assert [%{type: :group, id: id}] = Planner.plan_area(area.id, diff)
      assert id == group.id
      assert Repo.reload!(group).enabled == (unquote(change) != :disabled)
    end
  end

  defp changed_group(:replaced, raw), do: put_in(raw, [:groups, Access.at(0), "id"], 22)
  defp changed_group(_, raw), do: %{raw | groups: []}

  defp group_choice(:disabled, plan),
    do: Hueworks.Import.ReviewPlan.put_entity_resolution(plan, :groups, "living_room", "disable")

  defp group_choice(_, plan), do: plan

  test "a Home Assistant light whose registry unique_id is a JSON number can be imported" do
    inventory = fn unique_id ->
      ha_inventory(%{
        entities: [
          registry_entry("light.shop_lights", %{
            "platform" => "legacy_dimmers",
            "unique_id" => unique_id,
            "original_name" => "Shop Lights",
            "has_entity_name" => false
          })
        ],
        states: [light_state("light.shop_lights", "Shop Lights")]
      })
    end

    # Control: the same entity with a string unique_id imports.
    string_bridge = insert_import_bridge(:ha, "ha-uid-1.test:8123", %{"token" => "token"})
    string_normalized = fetch_and_normalize_ha(string_bridge, inventory.("4217"))
    assert :ok = Materialize.materialize(string_bridge, blob_shaped(string_normalized))

    assert %Light{external_id: "4217"} =
             Repo.get_by(Light, bridge_id: string_bridge.id, source_id: "light.shop_lights")

    number_bridge = insert_import_bridge(:ha, "ha-uid-2.test:8123", %{"token" => "token"})
    number_normalized = fetch_and_normalize_ha(number_bridge, inventory.(4217))
    assert :ok = Materialize.materialize(number_bridge, blob_shaped(number_normalized))

    assert %Light{} =
             Repo.get_by(Light, bridge_id: number_bridge.id, source_id: "light.shop_lights")
  end

  test "an on/off-only Hue plug that is already on is not re-commanded for a brightness it cannot hold" do
    bridge = insert_import_bridge(:hue, "10.0.0.20", %{"api_key" => "key"})

    # The shape Fetch.Hue produces: capabilities.brightness mirrors whether the light's
    # /lights state object has a "bri" field, which an "On/Off plug-in unit" does not.
    hue_light = fn id, name, type, brightness? ->
      %{
        id: id,
        name: name,
        uniqueid: "00:17:88:01:0a:0b:0c:0#{id}-0b",
        mac: "00:17:88:01:0a:0b:0c:0#{id}",
        modelid: "TEST00#{id}",
        productname: name,
        type: type,
        capabilities: %{
          brightness: brightness?,
          color: false,
          color_temp: false,
          control: %{ct: %{min: nil, max: nil}}
        }
      }
    end

    raw = %{
      name: "Hue",
      host: "10.0.0.20",
      lights: %{
        "1" => hue_light.("1", "Floor Lamp Plug", "On/Off plug-in unit", false),
        "2" => hue_light.("2", "Desk Bulb", "Dimmable light", true)
      },
      groups: %{"1" => %{id: "1", name: "Den", type: "Room", lights: ["1", "2"]}}
    }

    normalized = Normalize.normalize(bridge, raw)

    # Control: normalization knows the plug has no brightness.
    assert Map.new(normalized.lights, &{&1.source_id, &1.capabilities.brightness}) ==
             %{"1" => false, "2" => true}

    assert :ok = Materialize.materialize(bridge, blob_shaped(normalized))

    area = Repo.get_by!(Area, name: "Den")
    plug = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "1")
    bulb = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2")
    desired = %{power: :on, brightness: 40}

    DesiredState.put(:light, plug.id, desired)
    DesiredState.put(:light, bulb.id, desired)

    # What the bridge reports once both are on: the plug's state carries no brightness.
    State.put(:light, plug.id, %{power: :on})
    State.put(:light, bulb.id, %{power: :on, brightness: 40})

    # Control: the dimmable bulb is satisfied and needs no command.
    assert Planner.plan_area(area.id, %{{:light, bulb.id} => desired}) == []

    assert Planner.plan_area(area.id, %{{:light, plug.id} => desired}) == []
  end
end
