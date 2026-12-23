defmodule Hueworks.AuditImportBugHuntTest do
  @moduledoc """
  Open findings from the audit of the import fixes (first import, reimport review, and
  reimport apply). Every test here is expected to fail until its finding is fixed; see
  planning/bug-hunt/01-findings.md.

      mix test test/hueworks/audit_import_bug_hunt_test.exs --include bug_hunt

  The reimport tests drive the sequence the reimport page runs: NormalizeFromDb,
  ReimportPlan.build, ReimportReview.build, Import.apply_review. The first-import tests
  build the default review plan the way BridgeSetupLive.start_import/1 does.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{ExternalSpaces, Import}

  alias Hueworks.Import.{
    Normalize,
    NormalizeFromDb,
    Plan,
    ReimportPlan,
    ReimportReview,
    ReviewPlan,
    SpaceMappings
  }

  alias Hueworks.Onboarding.AreaDesign
  alias Hueworks.Schemas.{Area, Bridge, BridgeImport, Group, Light}
  alias HueworksWeb.BridgeReimportLive

  # -- BH-IMPR-8: "Same light" only where the identity rule allows it ----------------------

  # Today "Same light" is offered for every ambiguous item whose source ID some row holds,
  # and apply refreshes that row. Here another stored row (light.b) already holds the
  # incoming stable key, so the choice leaves two rows sharing "uid-b", the entity stays
  # ambiguous on every later reimport, and light.b is left behind. The page reads the choices
  # it offers from BridgeReimportLive.item_resolution_options/1.
  test "Same light is neither offered nor applied when a different stored row holds the incoming stable key" do
    ha = ha_bridge!("ha-impr8-other-row.test:8123")

    assert {:ok, _} =
             first_import(
               ha,
               flat([
                 ha_entity("light.a", "uid-a"),
                 ha_entity("light.b", "uid-b"),
                 ha_entity("light.c", "uid-c")
               ])
             )

    # Device A was removed in Home Assistant and device B's entity was renamed to light.a.
    # Device C was replaced under its entity ID; no stored row holds its new key.
    incoming = flat([ha_entity("light.a", "uid-b"), ha_entity("light.c", "uid-c2")])
    ctx = review(ha, incoming)

    # Controls: both are identity conflicts, and the one the rule allows is offered and works.
    assert ctx.reimport.statuses.lights["light.a"] == :ambiguous_identity
    assert ctx.reimport.statuses.lights["light.c"] == :ambiguous_identity
    assert "same_entity" in offered(ctx, :light, "light.c")

    allowed = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "light.c", "same_entity")
    assert {:ok, _} = apply_review(ctx, allowed)
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.c").external_id == "uid-c2"

    ctx = review(ha, incoming)
    refused = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "light.a", "same_entity")
    result = apply_review(ctx, refused)

    holders =
      Repo.all(
        from(l in Light,
          where: l.bridge_id == ^ha.id and l.external_id == "uid-b",
          order_by: l.source_id,
          select: l.source_id
        )
      )

    assert {"same_entity" in offered(ctx, :light, "light.a"), result, holders} ==
             {false, {:error, {:stale_resolution, :light, "light.a"}}, ["light.b"]},
           "expected Same light not offered for light.a, the apply refused as stale, and " <>
             "only light.b holding uid-b; got offered=#{"same_entity" in offered(ctx, :light, "light.a")}, " <>
             "apply=#{inspect(short(result))}, rows holding uid-b=#{inspect(holders)}"
  end

  # Today the review attaches the same stored row to two items: light.y, which matches it by
  # its stable key (a rename), and light.x, the new device that took the old entity ID. "Same
  # light" on light.x refreshes the row, and the rename then refreshes it again from the copy
  # loaded before the first write (ReimportApply loads the bridge's rows once), so the row
  # ends with one device's key and the other device's source ID and bridge facts.
  test "Same light is neither offered nor applied for a row another incoming entity already matches" do
    ha = ha_bridge!("ha-impr8-double.test:8123")
    twin = ha_bridge!("ha-impr8-double-twin.test:8123")

    for bridge <- [ha, twin] do
      assert {:ok, _} = first_import(bridge, flat([ha_entity("light.x", "uid-1")]))
    end

    # Device uid-1 was renamed to light.y, and a new device uid-2 took the entity ID light.x.
    incoming = flat([ha_entity("light.x", "uid-2"), ha_entity("light.y", "uid-1")])
    ctx = review(ha, incoming)

    # Controls: the plan sees the rename and the conflict, and a default apply (Keep
    # separate) follows the rename and keeps the row's key.
    assert ctx.reimport.statuses.lights == %{
             "light.x" => :ambiguous_identity,
             "light.y" => :existing
           }

    assert {:ok, _} = apply_review(review(twin, incoming))
    assert [%Light{source_id: "light.y", external_id: "uid-1"}] = bridge_lights(twin)

    plan = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "light.x", "same_entity")
    result = apply_review(ctx, plan)
    [row] = bridge_lights(ha)
    facts = {row.source_id, row.external_id, row.metadata["unique_id"]}

    assert {"same_entity" in offered(ctx, :light, "light.x"), result, facts} ==
             {false, {:error, {:stale_resolution, :light, "light.x"}},
              {"light.x", "uid-1", "uid-1"}},
           "expected Same light not offered for light.x, the apply refused as stale, and the " <>
             "row untouched; got offered=#{"same_entity" in offered(ctx, :light, "light.x")}, " <>
             "apply=#{inspect(short(result))}, row {source_id, external_id, metadata unique_id}=#{inspect(facts)}"
  end

  # -- BH-IMPR-9: the old light can be removed after "Keep separate" -----------------------

  # Today nothing in the app deletes one light except the review's Delete resolution, and the
  # review offers that only for rows it lists as removed. A stored row whose source ID a new
  # device took over is attached to the "Identity needs review" item instead, whose plan
  # entry carries no "expected_external_id", so a Delete for it is answered with
  # {:missing_expected_external_id, :light, _}. The (bridge_id, source_id) unique index
  # means the new device cannot be imported while the old row exists.
  test "after Keep separate the old light can be deleted in the review and the new device imported" do
    ha = ha_bridge!("ha-impr9.test:8123")

    assert {:ok, _} =
             first_import(
               ha,
               flat([ha_entity("light.lamp", "uid-old"), ha_entity("light.gone", "uid-gone")])
             )

    old = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.lamp")

    # The lamp was replaced by a new device under the same entity ID; light.gone was removed.
    incoming = flat([ha_entity("light.lamp", "uid-new")])
    ctx = review(ha, incoming)

    # Controls: the default (Keep separate) changes nothing, and a light that is really gone
    # can be deleted from the review.
    assert ctx.reimport.statuses.lights["light.lamp"] == :ambiguous_identity
    assert "delete" in offered(ctx, :light, "light.gone")

    gone = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "light.gone", "delete")
    assert {:ok, _} = apply_review(ctx, gone)
    assert Repo.get_by(Light, bridge_id: ha.id, source_id: "light.gone") == nil
    assert Repo.get!(Light, old.id).external_id == "uid-old"

    ctx = review(ha, incoming)

    delete_offered? =
      ctx
      |> items()
      |> Enum.filter(&(&1.type == :light and is_map(&1.current) and &1.current.id == old.id))
      |> Enum.flat_map(&BridgeReimportLive.item_resolution_options/1)
      |> Enum.any?(fn {_label, value} -> value == "delete" end)

    delete = ReviewPlan.put_entity_resolution(ctx.plan, "lights", "light.lamp", "delete")
    delete_result = apply_review(ctx, delete)
    old_deleted? = Repo.get(Light, old.id) == nil

    # The new device may be imported by the same apply or offered as new on the next
    # reimport; either way the operator ends with one row holding the new key.
    ctx = review(ha, incoming)
    status = ctx.reimport.statuses.lights["light.lamp"]

    import_result =
      if status == :new do
        ctx.plan
        |> ReviewPlan.put_entity_resolution("lights", "light.lamp", "import")
        |> then(&apply_review(ctx, &1))
        |> short()
      else
        {:not_offered_as_new, status}
      end

    keys = ha |> bridge_lights() |> Enum.map(& &1.external_id)

    assert {delete_offered?, short(delete_result), old_deleted?, keys} ==
             {true, :ok, true, ["uid-new"]},
           "expected Delete offered for the old light, the delete applied, and the new device " <>
             "imported; got delete offered=#{delete_offered?}, " <>
             "delete apply=#{inspect(short(delete_result))}, old row deleted=#{old_deleted?}, " <>
             "next status=#{inspect(status)}, import=#{inspect(import_result)}, " <>
             "stored keys=#{inspect(keys)}"
  end

  # -- BH-IMPR-10: rows stored before the import record had its current shape --------------

  # Today the plan decides "existing" from each row's `normalized_json`, while review and
  # apply use the row's `source_id` and `external_id` columns. A row imported before the
  # `normalized_json` and `external_id` columns existed holds NULL in both (the migration
  # has no backfill), so the plan calls its unchanged bridge entity new, the review lists
  # the row under Removed as well, and a default apply never refreshes it.
  test "an unchanged light stored without normalized_json is existing and is refreshed by a default apply" do
    hue = imported_bridge!(:hue, "hue-impr10-null.test")
    den = Repo.insert!(%Area{name: "Den"})

    legacy =
      insert_row!(hue, %{
        source: :hue,
        source_id: "1",
        name: "Hue light 1",
        display_name: "Reading Lamp",
        area_id: den.id,
        metadata: %{"uniqueid" => "uid-1"}
      })

    Repo.query!("UPDATE lights SET normalized_json = NULL, external_id = NULL WHERE id = ?", [
      legacy.id
    ])

    insert_row!(hue, %{
      source: :hue,
      source_id: "2",
      name: "Hue light 2",
      external_id: "uid-2",
      metadata: %{"uniqueid" => "uid-2"},
      normalized_json: blob_shaped(hue_entity("2", "uid-2"))
    })

    ctx = review(hue, flat([hue_entity("1", "uid-1"), hue_entity("2", "uid-2")]))

    # Controls: the legacy row really holds NULL in both columns, a row of the current shape
    # is existing, and a default apply succeeds and keeps the legacy row's own fields.
    assert %Light{normalized_json: nil, external_id: nil} = Repo.get!(Light, legacy.id)
    assert ctx.reimport.statuses.lights["2"] == :existing
    assert {:ok, _} = apply_review(ctx)

    refreshed = Repo.get!(Light, legacy.id)
    assert {refreshed.display_name, refreshed.area_id} == {"Reading Lamp", den.id}
    assert length(bridge_lights(hue)) == 2

    seen =
      {ctx.reimport.statuses.lights["1"], ctx.review.summary.new, ctx.review.summary.removed,
       refreshed.external_id}

    assert seen == {:existing, 0, 0, "uid-1"},
           "expected the legacy light existing, nothing new or removed, and its stable key " <>
             "adopted by the default apply; got {status, new, removed, external_id}=#{inspect(seen)}"
  end

  # Today a Home Assistant row that holds its entity ID in the `external_id` column and the
  # registry `unique_id` only in `normalized_json` (how rows were written before `unique_id`
  # became the stable key) is matched by the plan through `normalized_json` and by apply
  # through the column. When the entity is renamed upstream the plan says existing, apply
  # finds no row, and since BH-WEB3-4 every Apply answers {:stale_resolution, :light, _}; the
  # page rebuilds the same plan, so the bridge cannot be reimported at all.
  test "a light stored under its fallback key and renamed upstream is followed by its stable key" do
    ha = imported_bridge!(:ha, "ha-impr10-rename.test:8123")
    twin = imported_bridge!(:ha, "ha-impr10-rename-twin.test:8123")

    [row, twin_row] =
      for bridge <- [ha, twin] do
        insert_row!(bridge, %{
          source: :ha,
          source_id: "light.x",
          name: "light.x",
          display_name: "Desk",
          external_id: "light.x",
          metadata: %{"entity_id" => "light.x", "unique_id" => "uid-1"},
          normalized_json: blob_shaped(ha_entity("light.x", "uid-1"))
        })
      end

    # Controls: without a rename the row is existing and a default apply adopts the stable
    # key; with the rename the plan still calls the entity existing.
    assert {:ok, _} = apply_review(review(twin, flat([ha_entity("light.x", "uid-1")])))
    assert Repo.get!(Light, twin_row.id).external_id == "uid-1"

    ctx = review(ha, flat([ha_entity("light.y", "uid-1")]))
    assert ctx.reimport.statuses.lights == %{"light.y" => :existing}

    result = apply_review(ctx)
    after_apply = Repo.get!(Light, row.id)

    seen =
      {short(result), after_apply.source_id, after_apply.external_id, after_apply.display_name,
       length(bridge_lights(ha)), ctx.review.summary.removed}

    assert seen == {:ok, "light.y", "uid-1", "Desk", 1, 0},
           "expected the apply to rename the stored row and keep it the only row, not listed " <>
             "as removed; got {apply, source_id, external_id, display_name, rows, removed}=#{inspect(seen)}"
  end

  # Today the same legacy row (NULL `normalized_json` and `external_id`) is listed twice:
  # its bridge entity as New, offering Import, and the row as Removed, offering Keep, Disable,
  # and Delete. Both items share the plan key "1". Import is counted in the review's
  # transaction but inserts nothing, because apply finds the row by source ID and refreshes it;
  # Delete is answered with {:missing_expected_external_id, :light, "1"}. Once the row is
  # existing, neither choice is offered and this test checks nothing more.
  test "every choice the review offers for a light stored without normalized_json does what the review says" do
    den = Repo.insert!(%Area{name: "Den"})
    office = Repo.insert!(%Area{name: "Office"})
    incoming = flat([hue_entity("1", "uid-1")])

    offered_values =
      "hue-impr10-choices.test"
      |> legacy_hue_bridge!(den)
      |> review(incoming)
      |> offered(:light, "1")
      |> Enum.uniq()

    # Control: the choices the operator was shown before the fix. Once the row is existing
    # (the entry's outcome), no choice is offered and the check below has nothing to check.
    assert offered_values == [] or
             Enum.sort(offered_values) == ~w(delete disable do_not_import import keep)

    mismatches =
      offered_values
      |> Enum.with_index()
      |> Enum.flat_map(fn {value, index} ->
        hue = legacy_hue_bridge!("hue-impr10-choice-#{index}.test", den)
        before = bridge_lights(hue)

        ctx =
          review(hue, incoming, fn plan ->
            plan
            |> ReviewPlan.put_entity_resolution("lights", "1", value)
            |> ReviewPlan.put_entity_area("lights", "1", Integer.to_string(office.id))
          end)

        result = short(apply_review(ctx))
        rows = bridge_lights(hue)
        before_ids = Enum.map(before, & &1.id)
        row_ids = Enum.map(rows, & &1.id)
        inserted = Enum.count(row_ids, &(&1 not in before_ids))
        deleted = Enum.count(before_ids, &(&1 not in row_ids))

        promised = {:ok, ctx.review.transaction.import, ctx.review.transaction.delete}
        done = {result, inserted, deleted}

        if done == promised, do: [], else: [{value, [promised: promised, done: done]}]
      end)

    assert mismatches == [],
           "expected each offered choice to apply and insert and delete what the review's " <>
             "transaction counts say ({:ok, import, delete}); got #{inspect(mismatches)}"
  end

  # -- BH-IMPI-8: an ignored source space gives no placement -------------------------------

  # Today ReimportPlan fills a new entity's destination from the name-match area plan before
  # SpaceMappings.apply_plan_defaults/2 turns the ignored space's row to skip. The entity
  # entry keeps the name-matched Area, so "Import All New" places the light there.
  test "a new light in an ignored source space is imported unassigned on reimport" do
    ha = ha_bridge!("ha-impi8-reimport.test:8123")

    areas = [
      %{"area_id" => "kitchen", "name" => "Kitchen", "floor_id" => nil},
      %{"area_id" => "garage", "name" => "Garage", "floor_id" => nil}
    ]

    first =
      Normalize.normalize(
        ha,
        ha_raw(areas, [
          ha_raw_light("light.kitchen", "uid-k", "kitchen"),
          ha_raw_light("light.garage", "uid-g", "garage")
        ])
      )

    insert_import!(ha, first)
    {:ok, _design} = AreaDesign.refresh(ha)

    {:ok, kitchen_area} =
      AreaDesign.create_and_map_space(ha, "ha_area", "kitchen", %{name: "Kitchen"})

    :ok = AreaDesign.skip_space(ha, "ha_area", "garage")

    # An Area that is also called "Garage" exists, from another bridge for example.
    garage_area = Repo.insert!(%Area{name: "Garage"})

    assert {:ok, _} = first_import(ha, first, setup_plan(first))

    # Control: the first import keeps the ignored space's light unassigned (BH-IMPI-1).
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.garage").area_id == nil

    second =
      Normalize.normalize(
        ha,
        ha_raw(areas, [
          ha_raw_light("light.kitchen", "uid-k", "kitchen"),
          ha_raw_light("light.garage", "uid-g", "garage"),
          ha_raw_light("light.kitchen_new", "uid-kn", "kitchen"),
          ha_raw_light("light.garage_new", "uid-gn", "garage")
        ])
      )

    ctx = review(ha, second)

    # Controls: both lights are new, the ignored space's row defaults to skip, and a new
    # light in the mapped space is still prefilled with its Area.
    assert ctx.reimport.statuses.lights["light.garage_new"] == :new
    assert ctx.reimport.statuses.lights["light.kitchen_new"] == :new
    assert ReviewPlan.area_action(ctx.plan, "garage") == "skip"

    assert ReviewPlan.entity_target_area(ctx.plan, :lights, "light.kitchen_new") ==
             Integer.to_string(kitchen_area.id)

    # "Import All New"
    plan = ReviewPlan.apply_bulk_resolution(ctx.plan, ctx.reimport.statuses, "new", "import")
    assert {:ok, _} = apply_review(ctx, plan)

    placed = fn source_id ->
      Repo.get_by!(Light, bridge_id: ha.id, source_id: source_id).area_id
    end

    seen =
      {ReviewPlan.entity_target_area(ctx.plan, :lights, "light.garage_new"),
       placed.("light.garage_new"), placed.("light.kitchen_new")}

    assert seen == {"unassigned", nil, kitchen_area.id},
           "expected the ignored space's new light prefilled unassigned and imported without " <>
             "an Area (the name-matched \"Garage\" is #{garage_area.id}), and the mapped " <>
             "space's light in Kitchen (#{kitchen_area.id}); got " <>
             "{prefill, garage light area, kitchen light area}=#{inspect(seen)}"
  end

  # Today an entity with no explicit destination falls through to the first mapped space
  # among its `space_refs`. A light in an ignored Home Assistant Area still carries an
  # inherited reference to the Area's Floor, so when the Floor is mapped to one Area the
  # light lands there. The lead auditor decided the more specific choice (the ignore) wins;
  # Ian may overrule that, which is why this case is its own test.
  test "a light in an ignored Home Assistant Area under a mapped Floor is imported unassigned" do
    ha = ha_bridge!("ha-impi8-floor.test:8123")

    areas = [
      %{"area_id" => "kitchen", "name" => "Kitchen", "floor_id" => "main"},
      %{"area_id" => "garage", "name" => "Garage", "floor_id" => "main"}
    ]

    normalized =
      Normalize.normalize(
        ha,
        ha_raw(
          areas,
          [
            ha_raw_light("light.kitchen", "uid-k", "kitchen"),
            ha_raw_light("light.garage", "uid-g", "garage")
          ],
          [%{"floor_id" => "main", "name" => "Main"}]
        )
      )

    insert_import!(ha, normalized)
    {:ok, _design} = AreaDesign.refresh(ha)
    {:ok, floor_area} = AreaDesign.use_floor_as_one_area(ha, "main", %{name: "Main Floor"})
    :ok = AreaDesign.skip_space(ha, "ha_area", "garage")

    plan = setup_plan(normalized)

    # Controls: the Area is ignored and its row defaults to skip, and the Floor's other Area
    # still places its light in the Floor's Area.
    garage_space = ExternalSpaces.get_by_identity(ha, "ha_area", "garage")
    assert ExternalSpaces.resolution(garage_space) == :ignored
    assert ReviewPlan.area_action(plan, "garage") == "skip"

    assert {:ok, _} = first_import(ha, normalized, plan)

    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.kitchen").area_id ==
             floor_area.id

    garage_light = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.garage")

    assert garage_light.area_id == nil,
           "expected the ignored Area's light unassigned; it was placed in Area " <>
             "#{inspect(garage_light.area_id)} (the Floor's Area is #{floor_area.id})"
  end

  # -- BH-IMPI-9: no Area for a room that holds only hidden duplicates ---------------------

  # Today Materialize.used_areas/4 counts every selected light. A Home Assistant wrapper of
  # a native light is imported as a hidden duplicate, which never has an Area, so its room
  # is created and stays empty. ReimportApply.needed_area_source_ids/6 already leaves hidden
  # duplicates out.
  test "the first import creates no Area for a room that holds only hidden duplicates" do
    hue = hue_bridge!("hue-impi9.test")

    hue_normalized =
      Normalize.normalize(hue, %{
        "lights" => %{
          "1" => %{
            "name" => "Sofa",
            "uniqueid" => "00:17:88:01:00:00:00:01-0b",
            "mac" => "00:17:88:01:00:00:00:01",
            "capabilities" => %{"brightness" => true}
          }
        },
        "groups" => %{"1" => %{"name" => "Living", "type" => "Room", "lights" => ["1"]}}
      })

    assert {:ok, _} = first_import(hue, hue_normalized, setup_plan(hue_normalized))
    native = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")

    ha = ha_bridge!("ha-impi9.test:8123")

    ha_normalized =
      Normalize.normalize(
        ha,
        ha_raw(
          [
            %{"area_id" => "sunroom", "name" => "Sunroom", "floor_id" => nil},
            %{"area_id" => "workshop", "name" => "Workshop", "floor_id" => nil}
          ],
          [
            ha_raw_light("light.sofa", "ha-uid-sofa", "sunroom", "00:17:88:01:00:00:00:01"),
            ha_raw_light("light.bench", "ha-uid-bench", "workshop")
          ]
        )
      )

    assert {:ok, _} = first_import(ha, ha_normalized, setup_plan(ha_normalized))

    # Controls: the wrapper is a hidden duplicate with no Area, and the room with a light of
    # its own got its Area.
    wrapper = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.sofa")
    assert wrapper.canonical_light_id == native.id
    refute wrapper.enabled
    assert wrapper.area_id == nil

    workshop = Repo.get_by!(Area, name: "Workshop")
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.bench").area_id == workshop.id

    names = Repo.all(from(a in Area, order_by: a.name, select: a.name))

    assert names == ["Living", "Workshop"],
           "expected no Area for the room holding only a hidden duplicate; Areas are #{inspect(names)}"
  end

  # -- BH-IMPI-10: a reviewed merge for a room with nothing imported is remembered ---------

  # Today Materialize passes only the used rooms to upsert_areas/2, and
  # SpaceMappings.apply_reviewed_mappings/5 saves a mapping only for a room that has an entry
  # in that result. Since BH-IMPI-7 a room with nothing imported has none, so a "Merge into"
  # chosen for it in the review is dropped.
  test "a merge chosen in the review for a room with nothing imported is remembered" do
    hue = hue_bridge!("hue-impi10.test")

    light = fn name, key ->
      %{"name" => name, "uniqueid" => key, "capabilities" => %{"brightness" => true}}
    end

    normalized =
      Normalize.normalize(hue, %{
        "lights" => %{
          "1" => light.("Sofa", "uid-1"),
          "2" => light.("Trunk", "uid-2"),
          "3" => light.("Rake", "uid-3")
        },
        "groups" => %{
          "1" => %{"name" => "Den", "type" => "Room", "lights" => ["1"]},
          "2" => %{"name" => "Attic", "type" => "Room", "lights" => ["2"]},
          "3" => %{"name" => "Shed", "type" => "Room", "lights" => ["3"]}
        }
      })

    loft = Repo.insert!(%Area{name: "Loft"})

    # The operator unchecks the Attic and Shed lights and groups, and merges the Attic into
    # the existing Loft. The Shed keeps its default, "Create area".
    plan =
      normalized
      |> setup_plan()
      |> ReviewPlan.toggle_entity(:lights, "2")
      |> ReviewPlan.toggle_entity(:lights, "3")
      |> ReviewPlan.toggle_entity(:groups, "2")
      |> ReviewPlan.toggle_entity(:groups, "3")
      |> ReviewPlan.put_area("2", %{
        "action" => "merge",
        "target_area_id" => Integer.to_string(loft.id)
      })

    assert ReviewPlan.area_action(plan, "3") == "create"
    assert {:ok, _} = first_import(hue, normalized, plan)

    # Controls: no Area is created for either empty room (BH-IMPI-7), the room with a light
    # is mapped to its new Area, and an empty room left on "Create area" maps to nothing.
    den = Repo.get_by!(Area, name: "Den")
    assert Repo.all(from(a in Area, order_by: a.name, select: a.name)) == ["Den", "Loft"]
    assert ExternalSpaces.mapped_area_id(hue, "hue_area", "1") == den.id
    assert ExternalSpaces.mapped_area_id(hue, "hue_area", "3") == nil

    mapped = ExternalSpaces.mapped_area_id(hue, "hue_area", "2")

    assert mapped == loft.id,
           "expected the Attic mapped to the Loft (#{loft.id}) as chosen in the review; " <>
             "its saved mapping is #{inspect(mapped)}"
  end

  # -- BH-IMPR-11: the review's Removed list is the plan's -----------------------------------

  # Home Assistant stored light.a (uid-a) and light.b (uid-b); device A was removed and B's
  # entity renamed to light.a. The incoming light.a (uid-b) needs review, and the review
  # attaches the light.a row to that item. The plan gives the light.b row no status and no
  # entry, because an incoming entity holds its key (`ReimportPlan.missing_entries/3`). The
  # review lists every row no item took, so light.b appears under Removed with Keep,
  # Disable, and Delete, and Disable and Delete are answered with
  # {:missing_expected_external_id, :light, "light.b"} on every reimport. Device B is not
  # removed: it is the device that was renamed.
  test "a stored row whose key an incoming entity holds is not listed as Removed" do
    ha = ha_bridge!("ha-impr11.test:8123")

    assert {:ok, _} =
             first_import(
               ha,
               flat([ha_entity("light.a", "uid-a"), ha_entity("light.b", "uid-b")])
             )

    incoming = flat([ha_entity("light.a", "uid-b")])
    ctx = review(ha, incoming)

    # Controls: the renamed entity needs review, and the plan has nothing for light.b.
    assert ctx.reimport.statuses.lights == %{"light.a" => :ambiguous_identity}
    refute Map.has_key?(ctx.plan.lights, "light.b")

    removed = ctx.review.removed |> Enum.flat_map(& &1.items) |> Enum.map(& &1.source_id)

    results =
      for value <- Enum.uniq(offered(ctx, :light, "light.b")), value != "keep" do
        again =
          review(ha, incoming, &ReviewPlan.put_entity_resolution(&1, "lights", "light.b", value))

        {value, short(apply_review(again))}
      end

    assert {removed, ctx.review.summary.removed, results} == {[], 0, []},
           "the review lists #{inspect(removed)} as removed (summary #{ctx.review.summary.removed}) " <>
             "and its choices answer #{inspect(results)}"
  end

  # -- BH-IMPR-12: the registry unique_id of a row from before it was the key -----------------

  # BH-IMPR-10's fix follows a renamed Home Assistant row by the `unique_id` in its metadata
  # when the row's `external_id` is still its fallback (its own entity ID). Two stored shapes
  # miss that rule. Metadata keeps the registry value as Home Assistant sent it, so a numeric
  # `unique_id` is a number there, and `EntityMatch.legacy_key/1` accepts only a string.
  test "a row stored under its fallback key with a numeric unique_id is followed when renamed" do
    ha = imported_bridge!(:ha, "ha-impr12-numeric.test:8123")
    twin = imported_bridge!(:ha, "ha-impr12-numeric-twin.test:8123")

    [row, twin_row] =
      for {bridge, unique_id} <- [{ha, 4242}, {twin, "4242"}] do
        insert_row!(bridge, %{
          source: :ha,
          source_id: "light.x",
          name: "light.x",
          display_name: "Desk",
          external_id: "light.x",
          metadata: %{"entity_id" => "light.x", "unique_id" => unique_id}
        })
      end

    # Control: the same row with the unique_id stored as a string is followed (BH-IMPR-10).
    assert {:ok, _} = apply_review(review(twin, flat([ha_entity("light.y", "4242")])))
    assert %Light{source_id: "light.y", display_name: "Desk"} = Repo.get!(Light, twin_row.id)

    ctx = review(ha, flat([ha_entity("light.y", 4242)]))
    result = short(apply_review(ctx))
    after_apply = Repo.get!(Light, row.id)

    seen =
      {ctx.reimport.statuses.lights, ctx.review.summary.removed, result, after_apply.source_id,
       length(bridge_lights(ha))}

    assert seen == {%{"light.y" => :existing}, 0, :ok, "light.y", 1},
           "expected the row renamed in place and kept the only row; got " <>
             "{statuses, removed, apply, source_id, rows}=#{inspect(seen)}"
  end

  # -- BH-IMPI-11: an ignored Home Assistant Area is not evidence under a mapped Floor --------

  # BH-IMPI-8 made an ignored source space give no placement, also when its Floor is mapped.
  # The suggestion a native import (Hue, Zigbee2MQTT) draws from the Home Assistant inventory
  # still takes the first mapped space of the matching Home Assistant light
  # (`SpaceSuggestions.mapped_evidence/2`): the ignored Area is skipped and the Floor's Area
  # becomes the suggestion, preselected when every light of the room agrees.
  test "a light whose Home Assistant Area is ignored draws no suggestion from that Area's Floor" do
    ha = ha_bridge!("ha-impi11.test:8123")
    hue = hue_bridge!("hue-impi11.test")
    main_floor = Repo.insert!(%Area{name: "Main Floor"})

    {:ok, spaces} =
      ExternalSpaces.sync_bridge_spaces(ha, [
        %{kind: "ha_floor", external_id: "main", name: "Main"},
        %{
          kind: "ha_area",
          external_id: "office",
          name: "Office",
          parent_kind: "ha_floor",
          parent_external_id: "main"
        }
      ])

    floor = Enum.find(spaces, &(&1.external_id == "main"))
    office = Enum.find(spaces, &(&1.external_id == "office"))
    {:ok, _mapping} = ExternalSpaces.put_mapping(floor, main_floor)

    suggest = fn ->
      result =
        Hueworks.Import.SpaceSuggestions.build(
          hue,
          blob_shaped(%{
            external_spaces: [
              %{kind: "hue_area", external_id: "1", source_id: "1", name: "Office"}
            ],
            areas: [%{kind: "hue_area", external_id: "1", source_id: "1", name: "Office"}],
            lights: [%{source_id: "1", area_source_id: "1", identifiers: %{"mac" => "aa"}}],
            groups: []
          }),
          ha,
          blob_shaped(%{
            external_spaces: [],
            areas: [],
            groups: [],
            lights: [
              %{
                source_id: "light.one",
                identifiers: %{"mac" => "aa"},
                space_refs: [
                  %{kind: "ha_area", external_id: "office", relationship: "direct"},
                  %{kind: "ha_floor", external_id: "main", relationship: "inherited"}
                ]
              }
            ]
          })
        )

      space = result.spaces[{"hue_area", "1"}]
      {result.entities["1"].status, space.suggested_area_id, space.preselect?}
    end

    # Control: while the Area is neither mapped nor ignored, its mapped Floor is evidence.
    assert suggest.() == {:matched, main_floor.id, true}

    {:ok, _ignore} = ExternalSpaces.ignore(office)

    assert suggest.() == {:unmapped, nil, false},
           "expected no suggestion for a light whose own Home Assistant Area is ignored"
  end

  # -- fixtures ----------------------------------------------------------------------------

  defp ha_bridge!(host) do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: host,
      credentials: %{"token" => "test-token"},
      enabled: true
    })
  end

  defp hue_bridge!(host) do
    insert_bridge!(%{
      type: :hue,
      name: "Hue",
      host: host,
      credentials: %{"api_key" => "test-key"},
      enabled: true
    })
  end

  # A bridge that was imported earlier; its rows are inserted by the test in the shape an
  # older version stored.
  defp imported_bridge!(type, host) do
    credentials = if type == :ha, do: %{"token" => "test-token"}, else: %{"api_key" => "test-key"}

    insert_bridge!(%{
      type: type,
      name: "#{type} bridge",
      host: host,
      credentials: credentials,
      import_complete: true,
      enabled: true
    })
  end

  # A Hue bridge holding one light as rows imported before 2026-01-31 were stored: no
  # `normalized_json` and no `external_id` (the migrations added both without a backfill).
  defp legacy_hue_bridge!(host, area) do
    hue = imported_bridge!(:hue, host)

    row =
      insert_row!(hue, %{
        source: :hue,
        source_id: "1",
        name: "Hue light 1",
        display_name: "Reading Lamp",
        area_id: area.id,
        metadata: %{"uniqueid" => "uid-1"}
      })

    Repo.query!("UPDATE lights SET normalized_json = NULL, external_id = NULL WHERE id = ?", [
      row.id
    ])

    hue
  end

  defp insert_row!(bridge, attrs) do
    %Light{}
    |> Light.changeset(Map.put(attrs, :bridge_id, bridge.id))
    |> Repo.insert!()
  end

  # A normalized Home Assistant light, as the normalizer emits it.
  defp ha_entity(entity_id, unique_id) do
    %{
      source: :ha,
      source_id: entity_id,
      name: entity_id,
      area_source_id: nil,
      capabilities: %{brightness: true, color: false, color_temp: false},
      identifiers: %{"mac" => nil, "serial" => nil, "ieee" => nil},
      metadata: %{"entity_id" => entity_id, "unique_id" => unique_id, "members" => []}
    }
  end

  defp hue_entity(id, uniqueid) do
    %{
      source: :hue,
      source_id: id,
      name: "Hue light #{id}",
      area_source_id: nil,
      capabilities: %{brightness: true, color: false, color_temp: false},
      identifiers: %{"mac" => nil},
      metadata: %{"uniqueid" => uniqueid}
    }
  end

  defp flat(lights) do
    %{areas: [], lights: lights, groups: [], memberships: %{group_lights: []}}
  end

  # A raw Home Assistant light entity, as Fetch.HomeAssistant hands it to the normalizer.
  defp ha_raw_light(entity_id, unique_id, area_id, mac \\ nil) do
    %{
      "entity_id" => entity_id,
      "name" => entity_id,
      "area_id" => area_id,
      "platform" => "esphome",
      "unique_id" => unique_id,
      "supported_color_modes" => ["brightness"],
      "device" => %{"connections" => if(mac, do: [["mac", mac]], else: [])}
    }
  end

  defp ha_raw(areas, lights, floors \\ []) do
    %{
      "areas" => areas,
      "floors" => floors,
      "light_entities" => lights,
      "group_entities" => [],
      "device_registry" => [],
      "light_states" => %{}
    }
  end

  # -- the import and reimport pages' sequences --------------------------------------------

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

  # The default review plan as BridgeSetupLive.start_import/1 builds it, minus the Home
  # Assistant suggestions.
  defp setup_plan(normalized) do
    normalized
    |> Plan.build_default()
    |> ReviewPlan.apply_area_merge_defaults(normalized, Repo.all(Area))
    |> SpaceMappings.apply_plan_defaults(normalized)
  end

  defp first_import(bridge, normalized, plan \\ nil) do
    Import.apply_review(
      Repo.get!(Bridge, bridge.id),
      insert_import!(bridge, normalized),
      normalized,
      plan || Plan.build_default(normalized)
    )
  end

  # `choose` stands for the operator's choices; the review is rebuilt from the chosen plan,
  # as BridgeReimportLive.assign_review/2 does.
  defp review(bridge, normalized, choose \\ & &1) do
    bridge = Repo.get!(Bridge, bridge.id)
    areas = Repo.all(from(a in Area, order_by: [asc: a.name]))
    reimport = ReimportPlan.build(normalized, NormalizeFromDb.normalize(bridge), areas)
    plan = choose.(reimport.plan)

    review =
      ReimportReview.build(
        bridge,
        normalized,
        reimport,
        plan,
        Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, preload: [:area])),
        Repo.all(from(g in Group, where: g.bridge_id == ^bridge.id, preload: [:area, :lights])),
        areas
      )

    %{
      bridge: bridge,
      normalized: normalized,
      reimport: reimport,
      plan: plan,
      review: review
    }
  end

  defp apply_review(ctx, plan \\ nil) do
    Import.apply_review(
      ctx.bridge,
      insert_import!(ctx.bridge, ctx.normalized),
      ctx.normalized,
      plan || ctx.plan
    )
  end

  defp items(ctx) do
    Enum.flat_map(ctx.review.removed ++ ctx.review.existing ++ ctx.review.new, & &1.items)
  end

  # The resolution values the reimport page offers for an entity, read the way its template
  # reads them.
  defp offered(ctx, type, source_id) do
    ctx
    |> items()
    |> Enum.filter(&(&1.type == type and &1.source_id == source_id))
    |> Enum.flat_map(&BridgeReimportLive.item_resolution_options/1)
    |> Enum.map(fn {_label, value} -> value end)
  end

  defp bridge_lights(bridge) do
    Repo.all(from(l in Light, where: l.bridge_id == ^bridge.id, order_by: l.id))
  end

  defp short({:ok, _applied}), do: :ok
  defp short(other), do: other
end
