# Household bugs

See [method and scope](00-household.md). File locations refer to `50fb7fa`. Tests use both `test/hueworks/` and `test/hueworks_web/`; select by tag to avoid ambiguous filenames. Each ID is the value of the failing test's `bug_hunt` tag. Effort: S = local change, M = several callers, L = ownership or ordering change.

## HH-SCENE-1 | High | An old tick can undo a newer scene | L

**Trigger:** a scene change overlaps the minute poll, particularly an automation firing on the minute. `control/circadian_poller.ex:45-51,94-158` holds every active row until that Area's turn. `scenes/apply.ex:74,152` commits the stale scene as *new* intent. An executor revision check cannot reject a fresh revision from the wrong scene. Even `active_scenes.ex:84` marks by row ID, which survives switching scenes.

**Proof:** `test/hueworks/household_control_bug_hunt_test.exs` pauses the real tick after its SELECT, not inside an artificial transaction. Day has been active five minutes. Evening successfully commits 25%, the old tick resumes, Evening remains selected but desired brightness becomes 90%. The old tick can also bypass a new fade's deferral. The timing is forced, not an estimate of frequency.

**Decision:** order ownership changes and scene commits per Area. A tick must either finish before a superseding operation or lose the right to commit. Include manual overrides, deactivation and same-scene reactivation; merely checking the scene ID earlier in the loop or comparing second-precision timestamps is insufficient. Keep transport calls outside this serialization. Add the same barrier for a manual override and a clear; preserve rehydration during an actual deferred transition. Guard `circadian_poller_test.exs`, `scenes_components_test.exs` and executor settlement tests.

## HH-AREA-1 | High | All Off follows a lamp into another Area | M

**Trigger:** leave Control open on a tablet, move a light in Lights, then use All Off on its old Area. `control_live.ex:59-67` uses the IDs from mount. `lights/manual_control.ex:146-167` correctly partitions a *group* by members' current Areas, so it commands the moved lamp in its **new** Area. This is more than the known stale slider lock. The test in `test/hueworks_web/household_control_bug_hunt_test.exs` shows both the remaining strip and the moved lamp going off.

**Decision:** resolve Area targets from current membership at click time, refresh the card/count, and do not paint untargeted lights or cross-Area groups with a blanket result. Keep group commands spanning Areas. Test both directions of a move, removal and an empty remainder. Pair with HH-AREA-2.

## HH-AREA-2 | High | A hidden member falls between two All Off buttons | M

**Trigger:** a group is placed in one Area and a disabled individual member in another. The light is drivable through that group. Even on a fresh page `control_live.ex:607-633` first takes only groups placed *here*, then only lights placed *here*. Neither Area includes the member. The second LiveView probe shows the visible neighbor switching off, the foreign member correctly staying on, and the hidden local one incorrectly staying on.

**Decision:** query the Area's own lights through `Scenes.Membership.where_drivable/1`, independent of where a covering group is displayed. Reuse this for the count and HH-AREA-1. Keep the presentation tree separate; hidden lights should not gain individual controls. Do not include linked duplicates or truly unused bulbs. Guard `control_live_test.exs` and the disabled-member cases in the scene suite.

## HH-API-1 | Medium | A dim request powers on a non-dimmable plug | M

**Trigger:** API/MCP sends brightness 35 to an off Hue smart plug imported with `supports_brightness: false`. `api/control.ex:167-198` accepts the level, `lights/manual_control.ex:409` wakes it, then `control/light_state_semantics.ex:159` drops the only requested property. `test/hueworks/household_control_bug_hunt_test.exs` shows a successful 35% receipt, one planned action, and an effective ON-only command. A dimmable lamp accepts the same request.

**Other surfaces:** two more tests under the same tag show a live slider in `/lights` (`entity_control_components.ex:29-43`), brightness characteristic 8 in the compiled HomeKit accessory (`homekit/accessory_graph.ex:199-212`), and `["brightness"]` in HA discovery with a brightness-only MQTT payload normalized to power on (`home_assistant/export/messages/state.ex:206-212`, `export/commands.ex:10-49`). Explicit power still works. This is one capability gap, not four bugs.

**Decision:** reject a known unsupported direct level before touching intent, as for temperature and color; expose brightness capability in API reads. Keep ordinary scene projection and explicit power commands working. Distinguish a direct request from one for a mixed group. Hide the useless slider, model on/off-only light exports, and include brightness support in the HomeKit topology comparison. Preserve existing HomeKit IDs, switch-mode exports and legitimate on/off writes. Guard `api_test.exs`, `api_controller_test.exs` and on/off-only bridge tests.

## HH-BOOT-1 | Medium | Verification-only startup crashes | S

**Trigger:** start a cold release with the documented `HUEWORKS_RUNTIME_IO_DISABLED=true`. `config/runtime.exs:25-27,76-84` supplies an empty host list; mdns_lite 0.8.11 builds PTR records with `hd([])`. This does **not** describe ordinary production startup.

**Proof and decision:** `test/hueworks/household_startup_bug_hunt_test.exs` exercises the actual table builder, not just config parsing. Use one inert hostname plus the dependency's UDP-off switch in this mode; do not advertise the real hostname. Keep the DNS bridge disabled. Replace the contradictory empty-list assertion in `docs_contract_bug_hunt_test.exs:79` with behavior checks, including a configured host override. Verify a cold start with no mDNS socket, health ready, executor disabled and a separate normal-start control. No need to change the HomeKit identity.

## HH-OBS-1 | Medium | HomeKit keeps an HA group on after every member turns off | M

**Trigger:** imported HA pair, all on. HA reports the group off before the last member updates. `subscription/home_assistant_event_stream/connection.ex:171-180,235-245` immediately overwrites the group report with a projection of the still-on members. Member frames never recalculate it. Unlike an ordinary short lag, nothing corrects it at rest.

**Proof:** `test/hueworks/household_observation_bug_hunt_test.exs` builds the indexes from the database and sends normal frames. Both members and `GroupState` now say off; a fresh HomeKit read still says on. No cache write or mocked HomeKit value.

**Decision:** update projections on actual member reports, for every containing group (CUT-6). Verify both orders, recovery from unavailable, a light in two groups and the group-only case. Never fabricate member reports. Guard `subscription_home_assistant_event_stream_connection_test.exs`, `homekit_test.exs` and Z2M/Hue stream tests.

## HH-OBS-2 | Medium | A mixed group keeps a temperature no bulb is using | M

**Trigger:** Hue pair at 2703 K, then one bulb at roughly 3500 K and the other 4500 K. `control/group_state.ex:41-57` correctly drops Kelvin when the spread exceeds 50 K. `subscription/hue_event_stream/mapper.ex:115-121` writes that full projection as a *patch* through `control/state.ex:211-220`. Its omissions cannot invalidate old observations.

**Proof:** the Hue probe in `household_observation_bug_hunt_test.exs` drives both members through the mapper. Neither is at the original temperature. The projection is just on, the stored group is on at 2703 K. No missing member, brief sampling window or group report.

**Decision:** distinguish a complete member projection from a sparse device event at the point of storage. Clear obsolete consensus fields on known disagreement, including xy. Do not blindly clear remembered levels on off, unavailability, partial bootstrap or sparse bridge updates. Check Z2M and HA as well as Hue, and that a subsequent uniform color returns. Guard `control_group_state_test.exs`, `subscription_hue_event_stream_mapper_test.exs` and state-merge tests.

## HH-OBS-3 | Low | Diagnostics invent a direct group report | S

**Trigger and proof:** read a group via REST/MCP after only two member reports. `api.ex:228-258` returns the combined group cache twice, as both `physical_state` and `bridge_reported_state`. The third observation probe gets an apparent 2703 K/on **bridge** report from no group frame at all. This makes it impossible to tell what the device confirmed when investigating a mismatch.

**Decision:** keep the combined display value and member summary; return null in the existing field for unsupported provenance rather than relabel the same value. If a real group report is exposed, give it its own provenance/time and test a member update after it. No second control authority. Review the adjacent always-empty group desired fields against the published API before changing the wire shape. Guard `api_test.exs` and `api_controller_test.exs`.

## HH-IMPORT-1 | Medium | An exported group gains a color bulb but Apple Home never gets color controls | M

**Trigger:** add an already imported color lamp to a white-only Hue room published as a HomeKit light. Apply the ordinary reimport, no deletions. `import/normalize/hue.ex:64-99` aggregates the new capabilities; `import/reimport_apply.ex:517-521,716-725` saves them but only reloads exports for destructive choices. `homekit/bridge.ex:127-161` subscribes to domain events but ignores the successful-import event.

**Proof:** `test/hueworks/household_import_bug_hunt_test.exs` runs initial import, starts the real bridge process with a paired, socket-free HAP substitute, then uses the default reimport plan. The saved group supports color; a fresh accessory graph differs from the old hash, but the running bridge is still on the old graph.

**Decision:** use the committed import event to refresh the exposed graph. Keep the hash check to avoid dropping sessions on unchanged reimports. Test gain *and* loss, stable accessory/characteristic IDs, and no rebuild for a non-exported change. Check MQTT discovery on the same path separately. Guard `homekit_test.exs` and `import_runtime_refresh_test.exs`.

## HH-IMPORT-2 | Medium | Destructive export work runs before the review commits | M

**Trigger:** delete a missing exported bulb in review. `import.ex:23-45` owns the transaction. `import/materialize.ex:29-35` calls `ReimportApply.apply`, which opens a nested transaction and runs `run_post_commit_effects` immediately after its inner return (`import/reimport_apply.ex:22-31,716-725`). It has not actually committed. The runtime refresh event, in contrast, is sent after the outer commit.

**Proof:** the second import probe records SQL and the actual export casts in a single mailbox. Normal successful apply sends review write, remove light, review write. A consuming process can read the old topology or publish a removal too early. This proves ordering, not that an export was lost or a rollback occurred. The old destructive-effects test invokes the inner function alone.

**Decision:** return removals as data from materialization and dispatch once from the transaction owner after success. Keep direct materialization callers transactional. Do not solve with a delay. Test committed visibility from another reader, no casts on rollback, and combine the HomeKit decision with HH-IMPORT-1. Preserve tombstones while connected. Guard `import_reimport_apply_test.exs`, `import_runtime_refresh_test.exs`.

## HH-IMPORT-3 | Medium | Moving a group strands a hidden duplicate | M

**Trigger:** import Hue first, then an HA group containing an HA copy of the Hue lamp plus a template light. Move that group in Lights. `groups.ex:67-108` assigns *all* members an Area, even the hidden copy. The copy no longer satisfies the unassigned-and-disabled predicate used in `bridges.ex:323-332` and `import/reimport_apply.ex:551-559,661-667`.

**Proof:** the third import probe starts with real normalized imports, a linked, unassigned wrapper and a nonduplicate group. Its template correctly moves. Its hidden copy also gets the new Area and survives clearing the native bridge, unlike the existing native cleanup tests. The issue starts with the move; no deletion is required to corrupt the placement.

**Decision:** exclude linked copies from the move and its effect list, not all disabled lights. Keep group membership intact. Protect the native lamp's own placement. Check subgroup moves, ordinary disabled members and both native-removal paths. Do not globally delete linked rows that were intentionally visible. Guard `groups_topology_test.exs` and `import_reimport_bug_hunt_test.exs`.

## HH-IMPORT-4 | Medium | Unassigned in initial review is silently undone | M

**Trigger and proof:** `test/hueworks_web/household_import_bug_hunt_test.exs` operates the LiveView dropdowns and Apply button. Place two lamps in Bedroom, choose Bedroom for their Hue Zone, then explicitly choose Unassigned for the Zone. The page clears the selection but the database puts it back in Bedroom. Only the upstream inventory is substituted.

`bridge_setup_live.ex:119-130,323-337` sends an empty string. `import/review_plan.ex:34-52` turns it into nil. `import/space_mappings.ex:54-65,249-257` already understands an explicit unassigned token. Even preserving that alone cannot suffice: `import/materialize.ex:85,288-325` reassigns *every* unplaced nonduplicate group sharing one member Area.

**Decision:** distinguish explicit Unassigned from untouched at the form, preserve it through mapping, and exclude it from inference. Keep default inference for untouched groups. Test clearing a preselected Z2M destination and a light with a saved mapping as well as the Zone. Guard `bridge_setup_live_test.exs` and `import_initial_bug_hunt_test.exs`.

## HH-API-2 | High | Name lookup can falsely authorize one exact match | S

**Trigger:** two groups named Lamps, one in an Area, one not assigned as a group, each with a different placed bulb. `api.ex:329-351,384-387` requires a group Area and any membership. `api/control.ex:132-165` actually requires **any placed member**, not the group's Area. `mcp/src/index.ts:104-107,178-181` tells the agent to use this exact count to decide whether to act without clarification.

**Proof:** both targeted API commands in `household_control_bug_hunt_test.exs` succeed and change different lamps. Search reports two exact matches but only **one** controllable. The inverse test returns one controllable match for a placed group with no placed members, whose command returns not found.

**Decision:** use a bulk set of group IDs joined to placed members for lookup. Keep the eligibility predicate aligned with the command path, including disabled members of enabled groups. Keep the display Area for filtering only. Preserve untruncated counts before the result limit. Regression coverage should include an unplaced empty group, mixed membership, cross-Area and disabled/linked targets. Guard `api_test.exs`, controller and MCP tests.

## HH-SCENE-2 | High | Two simultaneous overrides lose one lamp on the next poll | M

**Trigger:** two independent controls turn on different default-off lamps under the same active scene at about the same time. `scenes/active.ex:130-158` delegates a read/merge/write to `active_scenes.ex:119-137`. SQLite serializes the writes, but not the preceding reads. One update can replace the other's override. This needs independent callers, not two commands already serialized on one connection.

**Proof:** `household_control_bug_hunt_test.exs` pauses one real merge just after the read via the existing override persistence seam. A second request through the API succeeds, the first finishes, both lamps are on. An ordinary poll turns the second lamp off. No failed write or bridge behavior is involved.

**Decision:** work with HH-SCENE-1. Serialize or conditionally merge against the current activation, including same-scene reactivation. An atomic map merge alone prevents lost keys but does not make an old scene current. Ensure persistence failure cannot commit the requested intent. Keep the observed-state/desired-state split, and do not serialize transport I/O. When adding serialization, replace the probe's pause inside the protected region with a competing-request barrier outside it to avoid waiting for a writer that must now block.

## HH-AREA-3 | Medium | A rename in another open tab moves a group and its bulbs back | M

**Trigger and proof:** open the same group's edit dialog on two clients. Use one to move it, then type just a display name in the other and save. `test/hueworks_web/household_control_bug_hunt_test.exs` submits the actual forms; the first move updates the group and its members. The second save puts them back, without the user touching placement.

`lights_live.html.heex:164-182` submits all fields. `lights_live/editor.ex:172-175,191-211` turns the old form into a complete update. `entity_settings.ex:39-47` reloads the current record, so `groups.ex:71-76` sees the stale Area as an intentional move and cascades it. This persists after reload; it is not the accepted stale lock display.

**Decision:** retain the original form values and send only real edits. If a field being edited has also changed on the server, refuse the conflict with a clear prompt. Compare typed values (especially checkboxes, blanks and numeric selects), not just the last changed input. Check subgroup moves, a light assigned a new profile by another tab and genuine user clears. Preserve the transactional reload and post-commit recalibration. Guard `lights_live_pipeline_test.exs`, `edit_flow_test.exs` and `contexts_test.exs`.

## HH-WEB-1 | Medium | Lights Reload waits on every bridge | S

**Trigger:** click Reload while a bridge is slow or offline. Unlike Control, `lights_live/message_flow.ex:8-13` calls `State.bootstrap/0` synchronously with an infinite call timeout (`control/state.ex:89-92,133-155,168-172`). The page's event loop waits for the sequential bootstrap work, then says it reloaded a database snapshot even if discovery failed. Transport timeouts can end the wait; this is not a claim of a permanent deadlock.

**Proof:** `test/hueworks_web/household_control_bug_hunt_test.exs` supplies a bootstrap probe instead of a network. With the same Reload interaction only Lights registers its actual page PID as a synchronous waiter. No sleep or arbitrary timing threshold.

**Decision:** make Reload a snapshot reload like Control. Use the existing async refresh only if physical refresh is explicitly desired. Guard `lights_live/message_flow_test.exs`, `control_live_test.exs` and the API physical refresh. See CUT-14.

## HH-HUE-1 | High | A colored Hue lamp can miss a white scene after a refresh | S

**Trigger:** Hue's v1 snapshot retains `ct` alongside `xy` while `colormode` is `xy`. Activate a white scene that asks for the same brightness and the last white setting. `control/state_parser.ex:38-46,138-153` suppresses xy for white mode but not the converse. Both survive the merge. `control/light_state_semantics.ex:16-24` compares only the requested keys; `control/planner.ex:213-222` therefore believes the bulb is already white. A startup or refresh is sufficient; this does not depend on the new profile algorithm.

**Proof:** `household_control_bug_hunt_test.exs` feeds v1 HTTP responses into `Bootstrap.Hue.run` and activates the same 50%, 3000 K scene via the API. Actual plan counts: white with ct 333 = 0 (correct), red with ct 222 = 1 (correct), identical red with ct 333 = **0** (wrong). Desired state is correct all three times. The fixture demonstrates the consequence for this snapshot shape, not that any specific household bulb sent it.

**Decision:** respect the active Hue mode in the v1 parser for both `state` and `action`. In xy/hs mode do not report the inactive temperature. Preserve ct mode and ambiguous/missing-mode fallbacks; test group and individual reads, planner and convergence. Keep this separate from sparse v2 events and from HA/Z2M white-echo handling. Guard `control_state_parser_test.exs:99-141` and `control_bootstrap_scoped_test.exs`.

## HH-EXEC-1 | Medium | Separate requests can bypass Hue pacing | S

**Trigger:** two brightness updates on a fast bridge, with the first sent and finished and no backlog when the second arrives. `control/executor.ex:239-267` sets `last_sent` to now minus the interval each time the existing queue is empty. This replaces the actual send time recorded at 603-606/712-717. The independent group clock does not protect ordinary light writes. See [the pacing contract](../../docs/hue-command-pacing.md).

**Proof:** real API, planner, and executor with synthetic dispatch and a 10 requests/s clock in `household_control_bug_hunt_test.exs`. The first request leaves at 1000 ms. After checking that the queue drained, the next leaves at 1040 ms, before 1100 ms. No forced tick. Repeated individual writes can burst even though a single queued batch is rate-limited correctly.

**Decision:** preserve the last actual attempt across batches. `dispatch_tick` already supplies the first-send default when no timestamp exists. Test a negative monotonic clock, idle first send, a new batch during a fast in-flight request, backoff, independent bridges and group-vs-light pacing. Check other transports using the same budget. Guard `control_executor_queue_test.exs:264,298` and `control_executor_dispatch_test.exs`.

## HH-WEB-2 | Medium | All Off paints a Force On lamp as off | M

**Trigger:** start with two lit lamps in an active scene. One is Force On, the other follows manual power. Press All Off. `lights/manual_control.ex:452-468` checks that *all* members have a result but not that the results are the *same*. It merges them in list order. `control_live.ex:674-685` then paints that single result onto every light and group. A lamp that stayed on need never send a new report.

**Proof:** `test/hueworks_web/household_control_bug_hunt_test.exs` drives the real Control button and checks desired state (on, off), then models the changed bulb reporting off. Both buttons still show off. No stale tab or delayed command required. The defect is in presentation, not an instruction to defeat Force On.

**Decision:** return or read the committed result by member, and only project affected IDs. Derive group display from its own members, not a flattened command. Preserve held, unassigned and out-of-scene members and later sparse observations. Cover both member orders and mixed group and Area commands alongside HH-AREA-1/2. Guard `control_live_test.exs` and `lights_live_pipeline_test.exs`.

## HH-Z2M-1 | Medium | A hue/saturation report leaves a strip showing its previous white | S

**Trigger:** a color controller reports hue and saturation inside `color` without redundant x/y. This is a [supported Zigbee2MQTT representation](https://www.zigbee2mqtt.io/devices/GL-C-008P.html), not evidence of what any particular strip publishes. `import/normalize/z2m.ex:6-7,265-270` recognizes `color_hs`. `control/state_parser.ex:190-198,273-301` recognizes mode `hs` and top-level HA `hs_color` but only reads x/y from the nested object. Merging the power-only update leaves the old color temperature intact.

**Proof:** `household_observation_bug_hunt_test.exs` sends two MQTT payloads through the Z2M subscription handler. The 400 mired report correctly yields 2500 K. After `color_mode: "hs"` and `color: {hue: 240, saturation: 100}`, the state is still on at 2500 K rather than blue. This is independent of the extended white curve.

**Decision:** accept the numeric nested pair on Z2M when no valid XY is present, using the existing HS interpretation. Preserve XY precedence, native white mode, HA semantics, profile inversion and white-echo matching. Guard `subscription_z2m_handler_test.exs`, `control_state_parser_test.exs`, `audit_streams_bug_hunt_test.exs:398` and `kelvin_round_trip_test.exs`.
