# Household Cleanup Implementation Notes

Temporary reconciliation note for [02-household-cleanup.md](02-household-cleanup.md).
Delete after reconciling the findings. See the [behavior receipt](01-household-bugs-implementation.md)
for reproductions and changes to observable behavior.

## Implemented

- **CUT-1:** Removed the unused topology upserts, bridge accessor and
  secondary lookup builders from `Control.Indexes`. Keep source-specific
  selection before the shared preload and indexing step.
- **CUT-2:** Manual commands take IDs, intent and options. The caller chooses
  targets; each partition supplies its own current Area and trace. REST,
  HomeKit and HA reuse loaded membership. Removed the redundant placement
  query and HA light-command config argument. Classify levels after key
  normalization; zero brightness is not an ordinary wake.
- **CUT-3:** Removed the flat scene group and power label facades, unused
  range/space getters, time field accessor, presence list and unused HAP
  status. The recursive topology and Kelvin intersection remain.
- **CUT-4:** Removed unchecked-row deletion and its private query helpers.
  `contexts_test.exs` exercises an unchecked Caseta row with a Pico. The
  intentional full-bridge deletion paths and explicit missing-row choices remain.
- **CUT-5:** Require integer Area IDs before committing. Match the sole success
  shape for the internal planning path. The boundary test uses an unplaced
  lamp, not an invalid internal argument after commit. Real persistence,
  manual refusal and executor unavailability still have distinct behavior.
- **CUT-6:** Build both directions of group membership once per index version.
  Hue uses join rows; HA and Z2M resolve upstream members or use local rows
  when absent. Stream and snapshot projections use the state writer. Missing
  members cannot establish all-off. Check the scoped, Z2M, observation,
  calibration and reconnect suites.
- **CUT-7:** Removed both write-only seen sets and hidden-result flags.
  Reimport collects actual and canonical light IDs separately and just one
  group map. Keep all-incoming evidence for unchecked duplicates. Identifier
  reads share the atom/JSON boundary; see `import_identifiers_test.exs` and
  the reimport and materialization suites.
- **CUT-8:** Group moves compare membership to one parent rather than walking
  an all-pairs graph. Destination and export IDs use the same eligible
  members. See `groups_topology_test.exs` and the moved export test for
  nested subsets, overlaps, equal sets and ordinary disabled lights.
- **CUT-9:** Share web action names, decoding, dispatch, and result formatting.
  Removed obsolete power/display-name events and impossible conversion
  errors; retained input validation and Control's modal and scene guard.
  Check both LiveViews, edit flow, API parity and the per-member probes.
- **CUT-10:** Read the persisted Pico action directly. Union selected targets
  before current-Area expansion. Only toggle checks current power. Keep the
  old light list only when no current target is set. Check Pico rebind,
  moved targets and the supported five-button preset.
- **CUT-11:** Observations publish state only. One Hue member in two exported
  groups went from 25 attempted publications to exactly 3 retained state
  messages in the recorder. No config or attributes on this event. Keep
  observation versions and full refresh for connect and config changes.
- **CUT-12:** Deleted the unused circadian-only route and reducer branches,
  plus a recompute wrapper left with no production caller. Mixed scenes
  still poll normally. See circadian integration, deferral, presence,
  manual latch and persistence failure tests.
- **CUT-13:** Status reads two flags, broker prefill uses the export config
  defaults independently of enablement. Deleted the global settings map.
  Guarded by API and bridge setup tests.
- **CUT-14:** Removed synchronous bootstrap, waiters and replies. The async
  worker is still coalesced, monitored and stopped with its owner. See
  control state, runtime diagnostics, disabled I/O and web reload tests.
- **CUT-15:** Removed whole-bridge replacement. Target replacement leaves
  unrelated lights queued; append remains for convergence. Check executor
  queue, dispatch, convergence and calibration tests.
- **CUT-16:** Scene save/delete updates just the scene and the surviving Area
  select. With both enabled the recorder sees five retained topics once
  each, or just three select topics with scene publication off. Keep
  cascade tombstones, full Area refresh and reconnect. Removed unused
  refresh wrappers and the dead presence request.
- **CUT-17:** Bootstrap and the Caseta stream share
  `CasetaLeap.zone_statuses/1` in message mode. Cover all three response
  shapes, malformed replies and interleaving. Preserve timeout and disconnect
  handling.
- **CUT-18:** Removed the impossible canonical-temperature branch, the
  unreachable Z2M transition case and the HAP empty-list bypass. Input aliases,
  ignored actions, real on/off transitions, the bridge shell and persisted
  identity rules remain.

## Not Implemented

No cleanup ID deferred. This is not a general Credo baseline rewrite or
a hardware acceptance run. No data migration or deploy.

## Auditor Notes

- Repeat the publisher checks with `mix test test/hueworks/home_assistant_export_test.exs`.
  Counts are calls to the publisher, not measurements of broker or radio traffic.
- Recheck the lifecycle boundary with `mix test test/hueworks/control_bootstrap_scoped_test.exs test/hueworks/import_runtime_refresh_test.exs test/hueworks/control_state_active_scene_test.exs`.
- Recheck the six household suites alongside the older manual, authoring,
  snapshot and MQTT tests. Use local fixtures for the hook and MCP checks.
- Run the full suite and check formatting. Compare Credo findings to the
  branch diff and include untracked files; the repository has pre-existing
  findings and the local compiler warns in HAP 0.6.0.
