defmodule Hueworks.Import.InitialBugHuntTest do
  @moduledoc """
  Failing tests for the IMP-A1 chunk of the pre-release bug hunt: initial import, review
  plan, materialization, external spaces, and the Home Assistant Area design.

  Every test is tagged `bug_hunt` and is excluded from the default run. Each one fails
  until its finding is fixed; see planning/bug-hunt/01-findings.md.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{ExternalSpaces, Import}
  alias Hueworks.Import.{Normalize, Plan, ReviewPlan, SpaceMappings}
  alias Hueworks.Onboarding.AreaDesign
  alias Hueworks.Schemas.{Area, BridgeImport, ExternalSpace, Group, Light}

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp ha_bridge!(host \\ "ha.test:8123") do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: host,
      credentials: %{token: "token"}
    })
  end

  defp hue_bridge!(host \\ "hue.test") do
    insert_bridge!(%{type: :hue, name: "Hue", host: host, credentials: %{api_key: "key"}})
  end

  defp z2m_bridge! do
    insert_bridge!(%{
      type: :z2m,
      name: "Zigbee2MQTT",
      host: "mqtt.test",
      credentials: %{broker_port: 1883, base_topic: "zigbee2mqtt"}
    })
  end

  # A Home Assistant inventory with two Areas and one dimmable light in each.
  defp ha_raw do
    %{
      "areas" => [
        %{"area_id" => "kitchen", "name" => "Kitchen", "floor_id" => nil},
        %{"area_id" => "garage", "name" => "Garage", "floor_id" => nil}
      ],
      "floors" => [],
      "light_entities" => [
        %{
          "entity_id" => "light.kitchen",
          "name" => "Kitchen",
          "area_id" => "kitchen",
          "platform" => "esphome",
          "unique_id" => "uid-kitchen",
          "supported_color_modes" => ["brightness"]
        },
        %{
          "entity_id" => "light.garage",
          "name" => "Garage",
          "area_id" => "garage",
          "platform" => "esphome",
          "unique_id" => "uid-garage",
          "supported_color_modes" => ["brightness"]
        }
      ],
      "group_entities" => [],
      "device_registry" => [],
      "light_states" => %{}
    }
  end

  # A Hue inventory: one Room holding light 1, one Zone spanning lights 1 and 2.
  defp hue_raw(room_name) do
    %{
      "lights" => %{
        "1" => %{
          "name" => "Sofa",
          "uniqueid" => "00:17:88:01:00:00:00:01-0b",
          "mac" => "00:17:88:01:00:00:00:01",
          "capabilities" => %{"brightness" => true}
        },
        "2" => %{
          "name" => "Shelf",
          "uniqueid" => "00:17:88:01:00:00:00:02-0b",
          "mac" => "00:17:88:01:00:00:00:02",
          "capabilities" => %{"brightness" => true}
        }
      },
      "groups" => %{
        "1" => %{"name" => room_name, "type" => "Room", "lights" => ["1"]},
        "7" => %{"name" => "Movie", "type" => "Zone", "lights" => ["1", "2"]}
      }
    }
  end

  defp insert_import!(bridge, normalized) do
    Repo.insert!(%BridgeImport{
      bridge_id: bridge.id,
      raw_blob: %{},
      normalized_blob: blob_shaped(normalized),
      review_blob: %{},
      status: :normalized,
      imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
  end

  # The default review plan exactly as BridgeSetupLive.start_import/1 builds it
  # (lib/hueworks_web/live/config/bridge_setup_live.ex:356-361), minus HA suggestions.
  defp review_plan(normalized) do
    normalized
    |> Plan.build_default()
    |> ReviewPlan.apply_area_merge_defaults(normalized, Repo.all(Area))
    |> SpaceMappings.apply_plan_defaults(normalized)
  end

  defp apply_without_raising(bridge, bridge_import, normalized, plan) do
    Import.apply_review(bridge, bridge_import, normalized, plan)
  rescue
    error -> {:raised, error.__struct__}
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-1
  # ---------------------------------------------------------------------------

  test "applying the default import review keeps a Home Assistant Area the user ignored ignored" do
    ha = ha_bridge!()
    normalized = Normalize.normalize(ha, ha_raw())
    bridge_import = insert_import!(ha, normalized)

    # Area design, as /setup/areas drives it: Kitchen gets an Area, Garage is ignored.
    {:ok, _design} = AreaDesign.refresh(ha)

    {:ok, kitchen_area} =
      AreaDesign.create_and_map_space(ha, "ha_area", "kitchen", %{name: "Kitchen"})

    :ok = AreaDesign.skip_space(ha, "ha_area", "garage")
    garage_space = ExternalSpaces.get_by_identity(ha, "ha_area", "garage")
    assert ExternalSpaces.resolution(garage_space) == :ignored

    # The user opens the import review and applies it without touching anything.
    assert {:ok, _applied} =
             Import.apply_review(ha, bridge_import, normalized, review_plan(normalized))

    # Control: the mapped Area still guides placement.
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.kitchen").area_id ==
             kitchen_area.id

    assert ExternalSpaces.resolution(Repo.get!(ExternalSpace, garage_space.id)) == :ignored
    refute Repo.get_by(Area, name: "Garage")
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.garage").area_id == nil
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-2
  # ---------------------------------------------------------------------------

  defp mapped_ha_review do
    ha = ha_bridge!()
    normalized = Normalize.normalize(ha, ha_raw())
    bridge_import = insert_import!(ha, normalized)
    {:ok, _design} = AreaDesign.refresh(ha)
    main_floor = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, _mapping} = AreaDesign.map_space(ha, "ha_area", "kitchen", main_floor.id)
    {:ok, _mapping} = AreaDesign.map_space(ha, "ha_area", "garage", main_floor.id)

    %{
      ha: ha,
      normalized: normalized,
      bridge_import: bridge_import,
      main_floor: main_floor,
      areas: Repo.all(Area),
      plan: review_plan(normalized)
    }
  end

  test "Check all keeps the merge destination a saved source-space mapping preselected" do
    %{normalized: normalized, areas: areas, plan: plan, main_floor: main_floor} =
      mapped_ha_review()

    target = Integer.to_string(main_floor.id)

    # Control: the saved mapping preselects the destination when the review opens.
    assert {ReviewPlan.area_action(plan, "kitchen"),
            ReviewPlan.area_merge_target(plan, "kitchen")} ==
             {"merge", target}

    checked = ReviewPlan.apply_bulk_toggle(plan, normalized, areas, "check")

    assert {ReviewPlan.area_action(checked, "kitchen"),
            ReviewPlan.area_merge_target(checked, "kitchen")} == {"merge", target}
  end

  test "unchecking and re-checking one bridge area restores its merge destination" do
    %{normalized: normalized, areas: areas, plan: plan, main_floor: main_floor} =
      mapped_ha_review()

    target = Integer.to_string(main_floor.id)
    unchecked = ReviewPlan.apply_area_toggle(plan, normalized, areas, "garage", "uncheck")

    # Control: unchecking skips the area.
    assert ReviewPlan.area_action(unchecked, "garage") == "skip"

    rechecked = ReviewPlan.apply_area_toggle(unchecked, normalized, areas, "garage", "check")

    assert {ReviewPlan.area_action(rechecked, "garage"),
            ReviewPlan.area_merge_target(rechecked, "garage")} == {"merge", target}
  end

  test "Check all keeps an ignored source space skipped, and re-checking restores a create" do
    ha = ha_bridge!()
    normalized = Normalize.normalize(ha, ha_raw())
    insert_import!(ha, normalized)
    {:ok, _design} = AreaDesign.refresh(ha)
    :ok = AreaDesign.skip_space(ha, "ha_area", "garage")
    areas = Repo.all(Area)
    plan = review_plan(normalized)

    assert ReviewPlan.area_action(plan, "garage") == "skip"
    assert ReviewPlan.area_action(plan, "kitchen") == "create"

    checked = ReviewPlan.apply_bulk_toggle(plan, normalized, areas, "check")
    assert ReviewPlan.area_action(checked, "garage") == "skip"

    # An explicit choice in the review still replaces the ignore.
    chosen = ReviewPlan.put_area(checked, "garage", %{"action" => "create"})
    unchecked = ReviewPlan.apply_bulk_toggle(chosen, normalized, areas, "uncheck")
    assert ReviewPlan.area_action(unchecked, "garage") == "skip"

    rechecked = ReviewPlan.apply_bulk_toggle(unchecked, normalized, areas, "check")
    assert ReviewPlan.area_action(rechecked, "garage") == "create"
    assert ReviewPlan.area_action(rechecked, "kitchen") == "create"
  end

  test "applying an import after Check all creates no Areas beside the mapped one" do
    %{
      ha: ha,
      normalized: normalized,
      bridge_import: bridge_import,
      areas: areas,
      plan: plan,
      main_floor: main_floor
    } = mapped_ha_review()

    checked = ReviewPlan.apply_bulk_toggle(plan, normalized, areas, "check")
    assert {:ok, _applied} = Import.apply_review(ha, bridge_import, normalized, checked)

    assert Repo.all(from(a in Area, select: a.name)) == ["Main Floor"]
    assert ExternalSpaces.mapped_area_id(ha, "ha_area", "kitchen") == main_floor.id

    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.kitchen").area_id ==
             main_floor.id
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-3
  # ---------------------------------------------------------------------------

  defp floor_design! do
    ha = ha_bridge!()

    insert_import!(ha, %{
      external_spaces: [
        %{kind: "ha_floor", external_id: "f1", name: "First Floor"},
        %{
          kind: "ha_area",
          external_id: "office",
          name: "Office",
          parent_kind: "ha_floor",
          parent_external_id: "f1"
        },
        %{
          kind: "ha_area",
          external_id: "den",
          name: "Den",
          parent_kind: "ha_floor",
          parent_external_id: "f1"
        }
      ],
      areas: [],
      lights: [],
      groups: []
    })

    {:ok, _design} = AreaDesign.refresh(ha)
    ha
  end

  test "keeping HA Areas separate after combining a Floor gives each HA Area its own Area" do
    ha = floor_design!()

    {:ok, combined} = AreaDesign.use_floor_as_one_area(ha, "f1", %{name: "Downstairs"})

    # Control: combining mapped both children to the one Area.
    assert ExternalSpaces.mapped_area_id(ha, "ha_area", "office") == combined.id
    assert ExternalSpaces.mapped_area_id(ha, "ha_area", "den") == combined.id

    assert {:ok, areas} = AreaDesign.use_floor_areas_separately(ha, "f1")
    assert areas |> Enum.map(& &1.name) |> Enum.sort() == ["Den", "Office"]

    office_area_id = ExternalSpaces.mapped_area_id(ha, "ha_area", "office")
    den_area_id = ExternalSpaces.mapped_area_id(ha, "ha_area", "den")
    assert office_area_id != den_area_id
    refute combined.id in [office_area_id, den_area_id]
  end

  test "creating a matching Area for an HA Area that is already mapped creates and uses it" do
    ha = floor_design!()
    main_floor = Repo.insert!(%Area{name: "Main Floor"})
    {:ok, _mapping} = AreaDesign.map_space(ha, "ha_area", "office", main_floor.id)

    # Control: the earlier decision is in place.
    assert ExternalSpaces.mapped_area_id(ha, "ha_area", "office") == main_floor.id

    assert {:ok, area} =
             AreaDesign.create_and_map_space(ha, "ha_area", "office", %{name: "Office"})

    assert area.name == "Office"
    assert ExternalSpaces.mapped_area_id(ha, "ha_area", "office") == area.id
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-4
  # ---------------------------------------------------------------------------

  test "a group keeps the Area chosen for it in the review when its lights sit in another Area" do
    z2m = z2m_bridge!()

    light_definition = %{
      "exposes" => [
        %{
          "type" => "light",
          "features" => [%{"property" => "brightness", "name" => "brightness"}]
        }
      ]
    }

    raw = %{
      "devices" => [
        %{
          "friendly_name" => "lamp_a",
          "ieee_address" => "0x0000000000000001",
          "type" => "Router",
          "definition" => light_definition
        },
        %{
          "friendly_name" => "lamp_b",
          "ieee_address" => "0x0000000000000002",
          "type" => "Router",
          "definition" => light_definition
        }
      ],
      "groups" => [
        %{
          "id" => 1,
          "friendly_name" => "both",
          "members" => [
            %{"ieee_address" => "0x0000000000000001", "endpoint" => 1},
            %{"ieee_address" => "0x0000000000000002", "endpoint" => 1}
          ]
        }
      ]
    }

    normalized = Normalize.normalize(z2m, raw)
    bridge_import = insert_import!(z2m, normalized)
    lights_area = Repo.insert!(%Area{name: "Reading Nook"})
    group_area = Repo.insert!(%Area{name: "Whole Floor"})
    group_target = Integer.to_string(group_area.id)

    # What BridgeSetupLive's "set_entity_area" event writes for each unassigned row
    # (lib/hueworks_web/live/config/bridge_setup_live.ex:119-131 and 387-402).
    plan =
      normalized
      |> review_plan()
      |> ReviewPlan.put_entity_area(:lights, "lamp_a", Integer.to_string(lights_area.id))
      |> ReviewPlan.put_entity_area(:lights, "lamp_b", Integer.to_string(lights_area.id))
      |> ReviewPlan.put_entity_area("groups", "both", group_target)
      |> ReviewPlan.put_space_mapping(SpaceMappings.key({"z2m_group", "both"}), %{
        "kind" => "z2m_group",
        "external_id" => "both",
        "action" => "map",
        "target_area_id" => group_target
      })

    assert {:ok, _applied} = Import.apply_review(z2m, bridge_import, normalized, plan)

    # Controls: the lights and the saved mapping both follow the review.
    assert Repo.get_by!(Light, bridge_id: z2m.id, source_id: "lamp_a").area_id == lights_area.id
    assert ExternalSpaces.mapped_area_id(z2m, "z2m_group", "both") == group_area.id

    assert Repo.get_by!(Group, bridge_id: z2m.id, source_id: "both").area_id == group_area.id
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-5
  # ---------------------------------------------------------------------------

  test "applying a review that places a light in an Area deleted since returns an error" do
    hue = hue_bridge!()
    normalized = Normalize.normalize(hue, hue_raw("Den"))
    bridge_import = insert_import!(hue, normalized)
    deleted = Repo.insert!(%Area{name: "Short Lived"})

    plan =
      normalized
      |> review_plan()
      |> ReviewPlan.put_entity_area(:lights, "2", Integer.to_string(deleted.id))

    Repo.delete!(deleted)

    assert {:error, _reason} = apply_without_raising(hue, bridge_import, normalized, plan)
    assert Repo.aggregate(Light, :count) == 0
    assert Repo.aggregate(Area, :count) == 0
  end

  test "applying a review that maps a source space to an Area deleted since returns an error" do
    hue = hue_bridge!()
    normalized = Normalize.normalize(hue, hue_raw("Den"))
    bridge_import = insert_import!(hue, normalized)
    deleted = Repo.insert!(%Area{name: "Short Lived"})

    plan =
      normalized
      |> review_plan()
      |> ReviewPlan.put_space_mapping(SpaceMappings.key({"hue_zone", "7"}), %{
        "kind" => "hue_zone",
        "external_id" => "7",
        "action" => "map",
        "target_area_id" => Integer.to_string(deleted.id)
      })

    Repo.delete!(deleted)

    assert {:error, _reason} = apply_without_raising(hue, bridge_import, normalized, plan)
    assert Repo.aggregate(Light, :count) == 0
    assert Repo.aggregate(Area, :count) == 0
  end

  # ---------------------------------------------------------------------------
  # BH-IMPI-6
  # ---------------------------------------------------------------------------

  # Ian, 2026-11-29: the first import creates an Area only for a bridge room that ends up
  # with at least one imported light or group, as `planning/import-resync.md` already says
  # for reimport.
  test "a bridge room that ends up with nothing imported gets no Area" do
    hue = hue_bridge!()

    light = fn name, n ->
      %{
        "name" => name,
        "uniqueid" => "00:17:88:01:00:00:00:0#{n}-0b",
        "mac" => "00:17:88:01:00:00:00:0#{n}",
        "capabilities" => %{"brightness" => true}
      }
    end

    raw = %{
      "lights" => %{"1" => light.("Sofa", 1), "2" => light.("Workbench", 2)},
      "groups" => %{
        "1" => %{"name" => "Den", "type" => "Room", "lights" => ["1"]},
        "2" => %{"name" => "Garage", "type" => "Room", "lights" => ["2"]},
        "3" => %{"name" => "Attic", "type" => "Room", "lights" => []}
      }
    }

    normalized = Normalize.normalize(hue, raw)
    bridge_import = insert_import!(hue, normalized)

    # The operator unchecks the Garage: its room group and its only light. The page
    # toggles with atom keys, as the default plan is built.
    plan =
      normalized
      |> review_plan()
      |> ReviewPlan.toggle_entity(:lights, "2")
      |> ReviewPlan.toggle_entity(:groups, "2")

    refute ReviewPlan.selected?(plan, :lights, "2")
    refute ReviewPlan.selected?(plan, :groups, "2")

    assert {:ok, _applied} = apply_without_raising(hue, bridge_import, normalized, plan)

    # Control: the room with an imported light becomes an Area and holds that light.
    sofa = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")
    assert Repo.get!(Area, sofa.area_id).name == "Den"
    assert Repo.get_by(Light, bridge_id: hue.id, source_id: "2") == nil

    assert Area |> Repo.all() |> Enum.map(& &1.name) |> Enum.sort() == ["Den"]
  end

  test "choosing Create area for a bridge room whose name two Areas already share applies" do
    Repo.insert!(%Area{name: "Kitchen"})
    Repo.insert!(%Area{name: "Kitchen"})
    hue = hue_bridge!()
    normalized = Normalize.normalize(hue, hue_raw("Kitchen"))
    bridge_import = insert_import!(hue, normalized)
    default_plan = review_plan(normalized)

    # Control: the default review merges into an existing Area and does not need the lookup.
    assert ReviewPlan.area_action(default_plan, "1") == "merge"

    plan = ReviewPlan.put_area(default_plan, "1", %{"action" => "create"})

    assert {:ok, _applied} = apply_without_raising(hue, bridge_import, normalized, plan)

    light = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")
    assert Repo.get!(Area, light.area_id).name == "Kitchen"
  end
end
