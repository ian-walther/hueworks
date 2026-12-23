# Reimport Safety And Future Work

## Goal
Make repeated manual bridge imports safe, predictable, and easy to scan.

Manual reimport uses a bridge-refresh and diff-resolution model. The current UI separates removed, existing, and new entities; discloses automatic bridge-fact refreshes; and requires explicit resolutions for user-facing or destructive changes. Future work may extend that model without weakening its ownership and safety rules.

## Contract To Preserve
Initial import and manual reimport have different jobs:
- Initial import materializes selected upstream bridge state into new HueWorks configuration.
- Manual reimport compares the latest bridge observation to current HueWorks configuration.
- Manual reimport auto-refreshes bridge-owned facts for confidently matched entities.
- Manual reimport presents only differences that require operator intent or safety review.
- Manual reimport applies only safe bridge-owned refreshes, safe duplicate bookkeeping, and explicit operator resolutions.

"No-op reimport" means no unselected change to user-facing behavior or authored configuration. It does not mean no database writes; bridge-owned caches, retained import observations, review blobs, and audit metadata may change.

## Source Of Truth
Bridge imports are observations. HueWorks entity tables contain current app configuration plus cached bridge facts. Diffs are comparisons between the latest observation and current configuration. Resolutions are explicit mutations to HueWorks-authored intent or safe bookkeeping.

Preserve this model:
- Latest normalized import plus current HueWorks configuration equals planned bridge fact refreshes and review items.
- Current HueWorks configuration plus planned bridge fact refreshes and selected resolutions equals updated HueWorks configuration.
- Stored import observations, review blobs, and resolution history are audit/debug context, not a durable recipe for current entities.
- `lights.normalized_json` and `groups.normalized_json` are cached bridge observations on live rows, not the source of truth for user-managed fields.

## Field Ownership
HueWorks-authored intent must be protected by default:
- `display_name`
- `area_id`
- `enabled`
- `ha_export_mode`
- `homekit_export_mode`
- actual Kelvin overrides and extended-warm profile assignments
- canonical link fields on existing rows
- `parent_group_id`
- scene/component references
- Pico device configuration and button bindings
- destructive lifecycle choices such as disable and delete

Bridge-owned facts may refresh automatically for confidently matched entities:
- `name`
- `supports_brightness`
- `supports_color`
- `supports_temp`
- `reported_min_kelvin`
- `reported_max_kelvin`
- bridge identifiers in `metadata`
- capabilities and raw bridge metadata
- `normalized_json`
- imported bridge group membership/topology when every referenced member resolves unambiguously

Technical identity and control fields such as `source_id`, `external_id`, and stable identity metadata may refresh automatically only after confident identity matching.

`bridge_id` and `source` define the import scope for an entity and should not move during reimport. If the same physical hardware appears under a different bridge or source, classify it through new, missing, duplicate, or ambiguous-identity review items instead of moving the existing row without an explicit resolution.

Light and group `metadata` is bridge-owned. Do not store HueWorks-authored user intent there.

## Labels
`name` is the bridge-owned name cache. `display_name` is the HueWorks-owned user label.

Reimport keeps bridge renames inspectable without automatically changing HueWorks UI labels, Home Assistant entity names, or HomeKit accessory names. This feature intentionally does not need an "adopt bridge name" review action; if a user wants a bridge-side rename to become the HueWorks label, they should rename the entity in HueWorks.

## Stable Identity Keys
Identity matching must run before new/missing classification.

Use the strongest stable key available for each bridge type:
- Hue lights: prefer Hue `uniqueid`, then MAC, then source ID only as a fallback.
- Hue groups: use source ID unless a stronger stable group key is available.
- Home Assistant lights and groups: prefer entity registry `unique_id`; fall back to stable device identifiers; use `entity_id` only when no stronger key exists.
- Caseta lights and groups: prefer Lutron device ID, then serial, then source ID.
- Zigbee2MQTT lights: prefer IEEE address, then source ID.
- Zigbee2MQTT groups: prefer numeric Z2M group ID when available, then source ID or friendly name.

If exactly one existing HueWorks entity and one upstream entity share a stable identity key, reimport may refresh technical identity and bridge facts automatically. If no stable key matches, classify as new/missing. If multiple matches are possible, or if an identity refresh would move an entity to a `source_id` already owned by another row on the same bridge, classify as `ambiguous_identity` and preserve the existing identity and user settings unless explicitly resolved.

A row that holds the upstream entity's `source_id` is a confident match only when its stored `external_id` is empty, equals its own `source_id` (the fallback identity, which then adopts the new stable key), or equals the upstream stable key. A different stored key means the source ID was reused, which is `ambiguous_identity`. `Import.EntityMatch` owns this rule for plan, review, and apply. The review offers `Keep separate` (the default; do not adopt the new identity), `Same light`/`Same group`, which refreshes that row in place: it keeps its user-owned fields and takes the upstream identity and bridge facts, and `Delete old light`/`Delete old group`, which deletes that row through the same checked, confirmed delete as a removed entity. The next reimport then offers the upstream entity as new. `Delete old` is offered only when no other upstream entity matches that row. A stored row whose source ID or stable key an upstream entity holds is not listed as removed; the review's Removed list is the plan's missing rows.

Home Assistant group import must preserve entity registry `unique_id` in normalized group metadata when HA provides one. When a HA group has no `unique_id`, the fallback identity is `entity_id`; rename protection for that group is not available until HA provides a stable identity.

## Review Item Types
The review builder produces composable review items, not a single status enum:
- `new_entity`: upstream entity has no matching HueWorks entity.
- `duplicate`: upstream Home Assistant wrapper entity is new to this bridge import but uniquely matches an existing native HueWorks entity strongly enough to be treated as the same physical control target.
- `missing_entity`: existing HueWorks entity from this bridge has no matching upstream entity.
- `ambiguous_identity`: stable matching found multiple plausible matches, conflicting identifiers, or a source ID collision.
- `membership_warning`: imported bridge group membership cannot be safely refreshed because one or more members are missing, unimported, or ambiguous.

Auto-refresh records are visible as collapsed details or audit information, but they are not review items unless they require operator judgment.

Manual reimport should not produce `returned_entity`, `area_drift`, `label_drift`, or `link_suggested` review items.

## Duplicate And Dedup Behavior
Canonical linking's reimport role is deduplication.

A duplicate is directional. It exists when a new Home Assistant wrapper entity mirrors an already-imported native HueWorks entity from Hue, Caseta, or Zigbee2MQTT. The reverse is not a duplicate: if a native bridge is imported after a Home Assistant bridge, native entities import as real entities by default and any pre-existing HA mirror remains a visible twin until handled by manual link editing or a future dedup tool.

Rules to preserve:
- Only Home Assistant wrapper entities can be classified as duplicates in this feature.
- Only native Hue, Caseta, or Zigbee2MQTT entities can be duplicate targets.
- Light duplicates require a unique cross-source physical-identifier match, using identifiers such as MAC, serial, or IEEE from normalized metadata.
- Non-unique cross-source matches classify as `new_entity`, not `duplicate` and not `ambiguous_identity`.
- Group duplicates require a unique native group whose non-empty member set equals the HA group's canonicalized member set after member-light matching/linking is known.
- HA group duplicates should not be inferred when member canonicalization is incomplete, missing, or non-unique.
- Reimport never mutates canonical links on existing rows.
- The only link-bearing operation in reimport is the explicit duplicate resolution that creates a new row born linked.
- Hidden duplicate rows must be `enabled: false`, canonical-linked, export-disabled, and `area_id: nil`.
- Hidden duplicate rows are excluded from areas, control planning, exports, and normal UI target lists.
- Hidden duplicate rows may still participate in imported bridge group topology as bridge-owned bookkeeping.
- A missing hidden duplicate row should be auto-deleted instead of surfaced as a recurring `missing_entity` decision.
- Deleting a native entity should also delete hidden duplicate rows whose canonical links target that entity.

Scanning existing entities for dedup opportunities, unlinking, relinking, or replacing canonical links belongs in a standalone dedup tool, not in manual reimport.

## Default Resolution Rules
Defaults should make "Apply" safe even when the user changes nothing.

| Situation | Default behavior | Explicit resolutions |
| --- | --- | --- |
| Existing matched entity with only bridge-owned fact changes | Auto-refresh bridge facts | None, details only |
| Confident technical identity drift | Auto-refresh identity/control fields | None, details only |
| New upstream light or group with no dependents | Do not import | Import, with area destination |
| New light required by a selected or existing group | Import with individual controls hidden | Choose placement and optionally enable individual controls |
| Duplicate upstream entity | Import hidden duplicate | Import as real entity, do not import |
| Missing upstream light or group | Keep existing entity; a missing group becomes unavailable | Disable, delete |
| Missing hidden duplicate row | Auto-delete bookkeeping row | None, details only |
| Missing entity referenced by scenes or Pico config | Keep existing entity | Disable or delete with dependency warning |
| Ambiguous identity match | Keep separate; an unconfirmed group becomes unavailable | Same light or Same group, when a row holds the source ID; Delete old light or Delete old group, when a row holds the source ID and no other upstream entity matches it |
| Bridge group membership changes and all members resolve | Auto-refresh imported bridge group membership | None, details only |
| Bridge group membership cannot be resolved | Skip a new group; retain an existing group but make it unavailable | Resolve the identity or correct the source data and reimport. Never target the old membership. |
| Destructive action selected | Require dependency disclosure and confirmation | Confirm or cancel |

HueWorks-managed entities that appear through a Home Assistant bridge import should be filtered before matching so HueWorks exports do not re-enter HueWorks as new upstream entities. Recognition should use the HA entity registry `unique_id` convention for exported HueWorks entities, especially `hueworks_light_*`, `hueworks_group_*`, `hueworks_scene_*`, `hueworks_area_*`, and `hueworks_presence_input_*`.

## Area Mapping
Upstream areas are used only for placing new entities during manual reimport.

During a reimport review:
- For a new real entity, show an Area destination control.
- Preselect saved placements for new entities, including required lights. Prefer a direct Area mapping to its Floor, and a mapped Floor to a matching name. Do not turn an inherited default into a direct mapping. Ignoring the child Area blocks both inheritance and a name match. Honor an explicit Unassigned choice.
- If no clear match exists, default the new real entity to unassigned and offer `Create area` or `Choose area`.
- Upstream areas with no imported entities should not create areas or require decisions.
- Existing entities never receive area suggestions from manual reimport.
- Hidden duplicate rows are always arealess.

Initial import can additionally preselect destinations from confident Home Assistant inventory evidence. Do not assume a manual reimport runs that fresh suggestion pass; its saved mapping defaults must still preserve existing entity placement.

Initial import likewise creates an Area only for an upstream area that ends up holding something imported: a selected light, or a selected group that keeps at least one selected member light. A Hue room's own group does not count by itself.

Hue-specific rule: Hue rooms arrive as both normalized areas and groups whose bridge-reported type is `Room`. If a light moves rooms in the Hue app, the imported room-group membership refreshes as a bridge-owned fact while the light's HueWorks `area_id` stays put as authored intent. That divergence is correct. Reimport must not infer or update HueWorks `area_id` from Hue group membership.

## Imported Group Membership
Imported bridge group membership is bridge-owned and auto-refreshes when every referenced member resolves unambiguously.

Invariant:
- Imported group membership is not user-editable in HueWorks.
- Users who want custom topology should create HueWorks-side structures or edit topology on the bridge.
- Membership refreshes are scoped to the matched imported group.
- If an applied review cannot confirm an existing group's identity, retain its settings and references but clear its usable membership. Do not accept direct readings or use the old address for manual control or optimization. A later positive match with complete membership restores availability without changing the user's visibility settings.
- A bridge-reported empty member list is a complete, resolved membership and should clear the matched group's current membership.
- Required lights are reviewed with the groups that need them, including on initial import. Hiding individual controls is not the same as skipping import. Existing placements, visibility and export settings remain user-owned.
- If a member cannot be resolved, surface a `membership_warning`. Neither a stale member list nor a partial list is a usable group. A temporary loss of connectivity is not a removal.

After the catalog commits, guide the user to any missing per-light scene assignments. Derive this review from current Area and scene data so it can also be resumed from Areas. Never infer scene intent from matching group membership.

## Future Work
Automatic reimport can build on this feature by adding a persistent inbox. That future inbox should treat stored diffs as derived cache, not queued commands or source-of-truth state.

Potential future enhancements:
- Add richer ambiguous-identity resolutions such as choosing an explicit match among several candidates, or importing the upstream entity as new in the same apply that deletes the old row. The current feature ships `Keep separate` and, when a row holds the source ID, `Same light`/`Same group` and `Delete old light`/`Delete old group`.
- Add a future full export reconciliation primitive that can compare retained MQTT/HomeKit publication state with committed DB state.
- Add a standalone dedup tool for scanning existing entities, unlinking, relinking, replacing canonical links, or converting visible twins into hidden duplicates.

## Guardrails
Future changes must not:
- Bypass the confirmed bridge Maintenance action for deleting imported entities and reopening initial import. The normal setup route must not silently materialize over already-imported bridge data.
- Reintroduce global `Hueworks.Import.Link.apply/0` into initial import or manual reimport.
- Call `Hueworks.Bridges.delete_unchecked_entities/3` from manual reimport.
- Infer existing HueWorks `area_id` from upstream area/group membership.
- Mutate canonical links on existing rows during reimport.
- Store HueWorks-authored intent in light/group `metadata`.
- Allow a default reimport to delete or disable visible entities.
- Allow a default reimport to remove scene component rows or Pico configuration.
- Import HueWorks-exported HA entities back into HueWorks.
- Make a native bridge entity a hidden duplicate of a Home Assistant wrapper.
- Remove the five-import retention rule for `bridge_imports`; retained rows are debugging/audit context, not source-of-truth event history.
