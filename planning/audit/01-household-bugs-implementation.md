# Household Bugs Implementation Notes

Temporary reconciliation note for [01-household-bugs.md](01-household-bugs.md).
Delete after reconciling the findings. Base: `50fb7fa`.

## Implemented

The pre-fix run `mix test --only bug_hunt --seed 0` reproduced 23 failures
across 20 findings. The probes now run by default, without the exclusion tag.
Their names carry the IDs. Repeat with
`mix test test/hueworks/household*_test.exs test/hueworks_web/household*_test.exs`.

- **HH-API-2:** Two writable groups named Lamps counted as one; conversely, an
  empty or all-unplaced group could count as writable. Search joins placed
  members before limiting results. REST and HomeKit use the loaded membership
  for placement. Check mixed membership, disabled members, exclusions and a
  one-row search limit in the control probes.
- **HH-API-1:** A dim request could wake a relay. API reads expose dimming;
  API, MQTT, HomeKit and the web UI respect it. The probes cover the rejected
  write and unchanged intent, compiled HAP tree, MQTT normalization and both
  LiveViews. Additional red checks caught a stale HAP write and an empty
  Control dialog. Explicit power and mixed-group projection remain separate.
- **HH-SCENE-1:** A paused poll restored Day's 90% over Evening's 25%.
  `ActiveScenes.with_current/2` reads the current activation under an
  Area-keyed lock. Activation, deactivation, deletion, refresh, presence,
  polling and manual control order reads through enqueue, not hardware I/O.
  The same SELECT barrier covers clear followed by manual dim, a manual off,
  and same-scene reactivation with a new deferral.
- **HH-SCENE-2:** Two overrides lost a key. Persist the merged map from the
  locked row and use the returned row exactly once. The competing API call
  now waits while the first reader is paused. Both lights survive the poll;
  a failed persist cannot change intent. Also see
  `control_state_active_scene_test.exs` and `homekit_regression_test.exs`.
- **HH-AREA-1**, **HH-AREA-2:** All Off followed a moved light and missed a
  disabled member covered from another Area. Control refreshes membership and
  counts at click time using the scene eligibility query. Test arrivals,
  departures, deletion, empty remainder and a spanning group in the web probes.
- **HH-WEB-2:** A Force On lamp looked off. Area display updates come from
  per-light outcomes, not a flattened result. Aggregate only fully targeted
  groups. The inverse test also failed before correction: a group stayed
  visibly off when one lamp switched on beside a Force Off member.
- **HH-AREA-3:** Renaming from an older tab reversed a group move. The editor
  casts against the original values; the transaction compares only edited
  fields with the current row. Concurrent changes to those fields ask for a
  fresh review. See the two-tab tests and the profile/clear cases in
  `lights_live_pipeline_test.exs`.
- **HH-HUE-1:** Verify a red Hue v1 light snapshot with remembered white
  still needs a white command. Check the active mode, missing mode and
  planner counts 0/1/1. Ignore a group's remembered `action` entirely.
- **HH-Z2M-1:** A nested HS report kept 2500 K. Decode the numeric pair on
  the Z2M path when valid XY is absent. Keep native white and profile handling.
- **HH-EXEC-1:** The next batch sent after 40 ms on a 100 ms budget. Keep
  the last actual attempt through an empty queue. Check the synthetic clock,
  independent bridge and group clocks, backoff and convergence.
- **HH-OBS-1:** Verify direct group readings win per field on Hue, HA and
  Z2M in either arrival order, including HomeKit and MQTT. Check one
  publication per group frame, and that empty or delayed refreshes cannot
  refresh cached data or reverse a newer live report.
- **HH-OBS-2:** Check that member disagreement retires only inferred
  color, that a later consensus can supply it again, and that direct
  XY and Kelvin are mutually exclusive. Check snapshots and live frames.
- **HH-OBS-3:** Verify `bridge_reported_state` and `bridge_reported_at` stay
  null until a direct group report and do not change on member updates or a
  superseded snapshot. Compare `member_derived_state` and `physical_state`
  separately, including an HA frame that disagrees with its members.
- **HH-IMPORT-1:** Membership gained color but the running HAP graph did not.
  Both export consumers now handle the committed import event. Check gain,
  loss, restored characteristic IDs and an unrelated non-exported lamp with
  the same HAP PID. The MQTT recorder checks bridge-scoped rediscovery.
- **HH-IMPORT-2:** Removal casts appeared between the two review writes.
  `Materialize.commit/2` owns the outer transaction for both entry points,
  then issues removals and the import event. The test checks SQL/cast order,
  a separate subscriber reading the applied review, and no effects after a
  rollback. The import runtime suite also covers nested callers.
- **HH-IMPORT-3:** A moved HA group assigned a hidden copy and rescued it
  from native cleanup. Link filtering follows containment and precedes both
  placement and notification. The real template moves; the copy stays
  unassigned and disappears on native removal.
- **HH-IMPORT-4:** Inference undid a deliberate Unassigned selection. Keep
  that choice distinct from an untouched destination through materialization.
  Check the Hue Zone probe and the matching Z2M group / light reset in
  `bridge_setup_live_test.exs`.
- **HH-WEB-1:** Reload blocked on bootstrap. Lights and Control read a local
  snapshot; physical refresh remains an explicit async operation.
- **HH-BOOT-1:** Empty hosts crashed the mDNS table builder. Offline mode uses
  an inert hostname, no UDP and no DNS bridge, even with an override. In a
  cold test application with runtime I/O disabled, the responder had no UDP
  socket, the executor was absent and the endpoint returned 200 / ok. The
  normal-mode control builds the real table; no live advertisement was tested.

## Not Implemented

No finding deferred for a product decision. No schema change, deployment,
hardware interaction, pairing change or visual calibration. Test adapters and
the test database do not establish real hardware behavior.

## Auditor Notes

For the follow-up review, check these scenarios against the focused regressions:

- `import_normalize_bug_hunt_test.exs` and `bridge_setup_live_test.exs`: a
  missing or reused group address cannot dispatch, including queued plans.
  A confirmed match can restore the group without losing settings.
- `household_import_bug_hunt_test.exs`: an inherited Floor places a required
  bulb without inventing an Area mapping. Mixed HA groups follow native
  observations across link edits, removals and imports without invalidating
  an unrelated snapshot.
- `household_observation_bug_hunt_test.exs`: race the live group and member
  streams against snapshots in both directions. An on/off-only member must
  not mask conflicting colors.
- `homekit_regression_test.exs`: change group membership between acceptance
  and flush. A stale write must neither reach a bulb nor consume a newer write.

The focused control/API/HomeKit run passed 209 checks. The combined stream,
snapshot, scene, reimport and MQTT run passed 184. After consolidating the
transaction boundary the import run passed 117. See also the [cleanup
receipt](02-household-cleanup-implementation.md) for the shared verification
and publisher counts. Verify the operational distinctions above, not simply
the absence of the old failure tags.
