# Simplification targets

These are not additional bug counts. High/Medium/Low rank simplification leverage, not defect severity. S/M/L estimate effort. Each proposal names the behavior to preserve, the cut to make, and the proof required. Use [the guardrails](../../docs/refactoring-guardrails.md); changes are separate from [the hunt](00-household.md).

## CUT-1 | Medium | Retire the second topology writer | S

`lib/hueworks/control/indexes.ex:16-89,117-151`. The tracked repo has no caller of `get_bridge!/2`, `upsert_light/1`, `upsert_group/1`, `upsert_group_light/2` or `light_indexes/0` (including tests and Mix tasks). The unused writer would replace curated display names, enablement, links and actual ranges from a fresh changeset. Leaving it visible invites a future import to bypass review.

Delete all five together. This strands `index_by_metadata`, `metadata_value`, `index_by_source_id` and two schema aliases. Keep the version/invalidation and source-ID queries only. Share the final Repo/preload/Map.new step, not the source-specific eligibility filters. Guard with `control_bootstrap_z2m_test.exs`, `subscription_z2m_handler_test.exs`, `subscription_home_assistant_event_stream_connection_test.exs`, and `control_calibration_dispatch_test.exs`. Do not revive per-event upserts.

## CUT-2 | Medium | Stop sending two routing stories down the control stack | M

`lights/manual_control.ex:45-63,146-167,323-333,419-423,482-496`. Both public operations discard the Area argument. The real partition comes from each light, and the trace Area is rewritten for each partition. Calling code still fetches and passes the nominal Area as if it could constrain a command. See HH-AREA-1. Changing that argument to a filter would break intentional spanning groups.

Make the manual command API accept light IDs, intent and options. Resolve *Area actions* at that boundary's caller, separately from group expansion. Follow through `ControlTargets.control_target/2`, HA's `Entities` delegate and `Router.EntityCommands`, `Api.Control`, Pico, HomeKit writer, Lights and Control. Drop the Area from the HA target tuple and the config argument threaded through both light dispatcher clauses only to be ignored. Keep the config needed to republish presence and the Area needed for target validation, scene lookup or diagnostics. Preserve per-Area traces. Do not keep an unused arity as a compatibility wrapper.

Also classify a level on the already normalized `update` using the existing `@level_keys` used for wake-up. Delete the second hand-maintained atom/string/temperature alias list, not the distinction between a zero level and a wake. Guard with `lights_manual_control_test.exs`, `parity_roundtrip_bug_hunt_test.exs`, `disabled_group_members_bug_hunt_test.exs`, `control_core_bug_hunt_test.exs`, and the two Area probes.

## CUT-3 | Low | Remove abandoned presentation and import accessors | S

A tracked-code, template and test symbol scan finds definitions only for the following. Check each again at implementation time and delete the stranded facade, not the live data source.

- `scene_builder_component/state.ex:122-148`: the template uses the recursive `component_group_topology` and `PowerPolicy.label` directly via the component. Remove the old flat `component_groups` sort/filter, its State-only group-light forwarding helper if still unused, `power_policy_label` and the unused alias. Keep the actual Policy member calculation. Guard `scene_builder_component_test.exs` and `areas_scene_builder_flow_test.exs`.
- `import/normalize.ex:144-158`: remove the two public min/max wrappers, not `shared_reported_kelvin_range` at 108/160. It computes a range intersection, not the limits of any one device. `import/review_plan.ex:61-68`: remove the old mapping action getter; keep the target and update functions. Guard `import_normalize_bug_hunt_test.exs` and the import LiveView tests.
- `light_state_editor_live/form_state.ex:112` (`circadian_time_value`), `presence_inputs.ex:21` (`list_for_area`) and `homekit/status.ex:10` (`write_only`) have no tracked consumers. Do not replace them with new abstractions. Guard `light_state_editor_live_test.exs`, `presence_inputs_test.exs` and `homekit_test.exs`.

## CUT-4 | Medium | Retire unchecked-import deletion | S

`bridges.ex:191-240,466-493`: `delete_unchecked_entities/3` has no application caller. Its only caller is the dedicated example in `contexts_test.exs:517-583`. It repeats a whole destructive transaction, including a rule to delete **every** Caseta Pico for a subset operation. That is not how the review/apply workflow works. This is a dormant hazard, not a claim about today's reimport.

Remove the entry point, `normalize_ids`, `fetch_light_ids`, `fetch_group_ids` and the obsolete contract test. Keep the actual delete-all and bridge-delete paths, their shared hidden-duplicate and incomplete-group handling, and explicit missing-entity resolutions. Preserve meaningful coverage on those paths: clearing a bridge really clears its Picos; opting out of an import row does not. Guard `contexts_test.exs` and `import_reimport_apply_test.exs`. Do not merge the two live deletion flows: deleting the bridge also owns credentials and runtime shutdown.

## CUT-5 | Medium | Validate Area before intent, not after it | M

The only explicit failure in `control/apply.ex:44-58,82-114` is a non-integer Area (the spec even types the offending value as an integer). `lights/manual_control.ex:146-167` partitions by integer IDs; `control/recalibration.ex:90-98` guards them; `scenes/apply.ex:131` takes a persisted scene with a required, non-null Area. The only `:bad_area` caller is `control_apply_test.exs:43-51`. It tests an impossible internal input *after* committing desired state. An empty diff with the same input would instead succeed.

Guard the internal contract at entry. Make commit and plan results plain data or match the single successful shape. Remove forwarding branches in `Apply.commit_and_enqueue` and `Scenes.Apply.apply_scene`, and simplify callers handling only that result. Move the test to the real boundary (an unassigned light cannot mutate intent). Retain manual `{:invalid_area_id, nil}`, active-scene lookup failures, changeset errors, and `Executor.enqueue`'s **real** unavailability handling. Do not turn the accepted best-effort enqueue policy (BH-EXE-2) into a different success contract in a cleanup.

## CUT-6 | Medium | Compute group membership indexes once | M

Compare `control/z2m_topology.ex:10-45,91-97` to `subscription/home_assistant_event_stream/connection.ex:263-291`. Same enabled, unlinked filter, same profile preload and source-ID resolution. One builds a reverse index, the other doesn't (HH-OBS-1). Z2M stores full member structs; both `control/bootstrap/z2m.ex:221-231` and `subscription/z2m_event_stream/connection.ex:205-213` immediately convert those to IDs on every projection.

Build forward member IDs and reverse lookups in one pass when loading indexes. Use the same projection operation on bootstrap and subsequent member frames. Keep protocol-specific decoding, topic rules and fallback order at the edge. Hue already gets actual membership rows in `subscription/hue_event_stream/mapper.ex:84-104`; share only the projection semantics unless equivalence with stored source membership is demonstrated. Never let a partial inventory imply all physical members are off. Guard the three observation probes, incomplete groups, profile reloads, disabled-but-covered members and reconnects.

## CUT-7 | High | Remove write-only accounting from both reimport loops | S

`import/reimport_apply.ex:169-289,290-393` builds two `seen_existing_ids` sets. All reads are solely to populate those same sets. Missing hidden rows are actually determined by `present_hidden_duplicate_ids` at 571 using **all incoming rows**, including unchecked ones. Reusing the sets there would change behavior.

Delete the sets. The `hidden_duplicate?` booleans returned alongside each insert now have no purpose. Return just the record for each choice, derive `record.canonical_light_id || record.id` once, share the insert/update accumulator step, and reduce the group result to a source-ID map. Keep both light maps: one for actual membership, one for finding a native group. Guard `import_reimport_apply_test.exs`, `import_reimport_plan_test.exs` and `materialize_test.exs`, especially the present-but-unchecked duplicate. Preserve rollback of changed duplicate classification.

In the same path `import/identifiers.ex:6-74` repeats atom and string lookups on every source. `Normalize.fetch/2` already accepts an atom and then its string key (`import/normalize.ex:238-252`). Read each field once; retain the distinct source-ID fallback, normalize the real JSON boundary and pin atom-keyed and JSON round trips in `import_identifiers_test.exs`. No change to stored IDs.

## CUT-8 | High | A group move doesn't need a graph traversal | M

`groups.ex:83-108` is the only production consumer of `Topology.member_sets`, `derive_subgroups` and `all_subgroups`. `groups/topology.ex:47-70` already lists **all** strict, nonempty subsets for every group. Traversing those sets again (`84-90,106-115`) cannot discover another member or subgroup. `derive_supergroups` has only a test caller. Requerying and unioning the children’s light IDs cannot add a light to the parent either.

Compute the one parent's member set once. Filter other unlinked groups by the existing proper-subset predicate against this parent only, then move the eligible parent members and those groups. Use the same IDs for fan-out (HH-IMPORT-3). Drop the all-pairs build, closure walker, unused inverse and redundant memberships query. Keep the separate presentation tree, disabled members, exclusion of equal/empty/partial-overlap groups, and the identical-membership diagnostic if needed outside this operation. Move synthetic graph tests to `Groups.update_settings` on a nested, overlapping fixture; assert destinations and affected exports, not traversal order.

## CUT-9 | High | Delete the second web command vocabulary | M

`lights_live.ex:16,88` and `lights_live/action_flow.ex:7-73` repeat the event list. No template, JS, test or other production code emits `toggle_on` or `toggle_off`. `control_live.ex:94-109,153-188,726-744` parses the same three sliders and applies the same result separately. The command parser is not where the pages differ. `lights_live/actions.ex:17-215,231-251` fetches the entity twice on toggle and repeats nearly the same errors across eight dispatch clauses. Its errors are strings, making the second non-string error branch in Control unreachable for a valid type.

Remove the dead events, use one event decoder, resolve the target once, and run one per-action parse and one result/error formatter for both kinds. Keep the Control modal's visibility and lock guard, stale target handling, unassigned and empty-group errors, zero-level handling and per-page notices. A valid normalized integer hue/saturation pair always produces numeric xy (`color.ex:21-32`); drop the second impossible conversion-error path in `api/control.ex:220-237` and the same check in `lights_live/actions.ex:267-273`, not validation of external input. Fix capability checks once (HH-API-1). Guard `lights_live_pipeline_test.exs`, `control_live_test.exs` and API parity tests.

The edit form has a similar orphan (`lights_live.ex:77-78`, `lights_live/edit_flow.ex:36-46`). Only `update_edit_fields` / `save_edit_fields` are emitted. Delete the old display-name-only events; move `lights_live/edit_flow_test.exs:92` to the real event. `lights_live/editor.ex:180` is unreachable after `Entities.fetch` rejects unknown types. Keep that boundary error. The similarly named **Pico** operation is live and independent.

## CUT-10 | Medium | Pico button presses need only one typed binding | S

`schemas/pico_button.ex:13,45-52` already supplies a typed `PicoButton.ActionConfig`. `picos/actions.ex:17-39` loads it again into a different struct of the same name, duplicates the target-kind enum, invents `:none` for nil, normalizes IDs again and copies an Area that the press handler never reads. Only the press handler and its dedicated tests use this second type.

Use the embedded config directly. Pattern-match `scene_id` and `target_ids` on the stored kinds. Leave the input adapter at the JSON boundary; retain the supported light-list case *only* when no current target is set. Combine on/off/toggle's identical selection and dispatch; only toggle needs to read current power. Resolve all selected group and light IDs as a union before `Targets.expand_area_targets`, not three queries for every control group. Drop the duplicate allowed-light filter (`picos/targets.ex:29-47`). Keep filtering against the Pico's **current** Area on every press. Guard `picos_test.exs`, `picos_targets_test.exs` and `picos_bug_hunt_test.exs`, especially rebind and moved-target cases.

## CUT-11 | High | Separate MQTT state updates from configuration sync | M

A test-database probe with an in-memory publisher: one Hue lamp, two containing groups, all exported as lights. Feed a single on/30% member resource through `HueEventStream.Mapper`. Forward its three PubSub events (light, group, group) through `Export.Lifecycle.handle_control_state`. **25 publish calls**, only 15 distinct topic/payload pairs: 10 config, 5 attributes, 10 state (including inactive-mode placeholders). These count attempted retained MQTT writes, not packets observed on a broker and not Zigbee calls.

`home_assistant/export/lifecycle/sync_dispatch.ex:135-150` republishes both groups directly as well as on the projection events. `sync/entities.ex:48-75` and `publisher.ex:37-51,219-292` then sync the entire discovery, attributes, actual state, opposite-mode tombstone and placeholder every time. The attributes at `messages/discovery.ex:130-142` do not depend on a member's brightness.

Send just state on observations. Keep full sync at connect, mode/capability/metadata/Area changes, import (HH-IMPORT-1), explicit refresh and removal. Do not suppress identical physical reports at the state store; version, settlement and optimistic-state correction still matter. Only remove the secondary group fan-out once every transport and fallback emits the right group update (HH-OBS-1/2); HA light-mode and switch-mode reads currently differ. Guard `home_assistant_export_test.exs:875,955,1004,1054,1256`. Count actual publisher calls before/after the same fixture and check discovery on reconnect.

## CUT-12 | Medium | Delete the unused circadian-only scene path | S

`Scenes.recompute_active_circadian_lights` (`scenes.ex:164-169`) has no consumer. Its forwarding helper in `scenes/active.ex:121-128` is the only production code setting `circadian_only: true`. The minute poll calls `Scenes.apply_active_scene` **without** this option (`control/circadian_poller.ex:135-158`). Skipping manual components on that poll would change behavior and is not this proposal.

Remove both entry points and the forwarded flag at `scenes/active.ex:105`. Drop the option from `Scenes.Intent.BuildOptions`, the outer conditional in the reducer and all three `skip_component?` clauses (`scenes/intent.ex:16-42,75-113,221-223`). Keep real targeting by light ID, policy and the deferral path. The only test uses of the flag assert struct shape in `scenes_intent_test.exs`. Pin a mixed manual/circadian scene on ordinary poll, rehydration, targeted presence change and manual off. With CUT-5, also remove the impossible catch-all result log at `control/circadian_poller.ex:125-130`, not isolation of a real Area failure.

## CUT-13 | Low | Stop manufacturing a second global settings shape | S

`AppSettings.global_map/0` (`app_settings.ex:62-85`) builds an everything-map including broker credentials, API status, location and transitions. Its only consumers are `api.ex:24-38` (two booleans) and `config/bridge_live.ex:999-1014` (broker prefill). The latter duplicates `HomeAssistant.Export.Config.from_settings/1` defaulting. The API does **not** return the credentials.

Have status project its two flags from `get_global/0`, and the prefill request only the connection fields through the existing config boundary. Preserve boolean defaults and a configured broker usable for Z2M even when HA export is disabled. Delete the map constructor and its local transition-scaling fallback, not the General page's form normalization. Guard `api_test.exs` and the MQTT reuse tests in `bridge_live_test.exs`.

## CUT-14 | Medium | Retire the bootstrap waiter protocol with the blocking caller | S

`lights_live/message_flow.ex:9` is the only production caller of `State.bootstrap/0`. After HH-WEB-1, verify no outside operational caller, then remove the synchronous API, `bootstrap_waiters` state, call handler, waiter helper and reply fan-out in `control/state.ex:42,89-92,133-155,186-188`. Keep worker coalescing, the monitor/termination path, crash visibility, I/O-disable guard and asynchronous `State.refresh` used by REST/MCP. Preserve diagnostic coverage by awaiting a probe/monitor rather than keeping a blocking production API as a test fence. Update `control_state_test.exs`, `control_runtime_diagnostics_test.exs` and `runtime_io_test.exs`.

## CUT-15 | Medium | Drop whole-bridge queue replacement, not convergence append | S

`control/executor.ex:246-261` has three queue modes. No production caller uses `:replace`, which discards every queued action on a bridge. Its callers are in `control_executor_queue_test.exs` and `control_executor_convergence_test.exs`. The application uses `:replace_targets`; `:append` is real for settlement verification at 184-190 and is used to stage calibration tests. Do not conflate them.

Remove the unused mode and the reset branch along with HH-EXEC-1. Retire the test for obsolete whole-bridge semantics. Move retry and convergence cases to the real replacement policy and assert unrelated lights stay queued; do not blindly rename modes in fixtures that depended on clearing the queue. Keep the test clock and deterministic dispatch barrier. Verify with `control_calibration_dispatch_test.exs` too.

## CUT-16 | High | Stop republishing an entire Area on a scene edit | M

`home_assistant/export.ex:265-285` chains `:refresh_scene` and `:refresh_area` on save. `home_assistant/export/sync.ex:48-71` publishes the scene and its Area select, then publishes the Area's scenes (including that scene), select, presence inputs and entities. On delete, `unpublish_scene` at 73-90 tries to rediscover the Area by fetching a now-deleted scene, even though the event already supplies the Area, and the full Area is synced again. Different route from the live report fan-out in CUT-11.

For save, publish just the affected scene and select once. For deletion, clear the retained scene topics and refresh only the surviving select using the event's Area ID. Keep the ID-only tombstone path for the Area cascade (`areas.ex:76`), not a select publication for a deleted Area. Preserve full sync for actual Area changes and reconnect, and independent scene/select export flags. Do not assume publishing a disabled scene will tell you which select changed.

`Export.refresh_area_select/1` and `refresh_presence_inputs_for_area/1` have no callers. Remove the wrappers and follow the unused presence request through `export/lifecycle/sync_dispatch.ex:47-55` to `sync.ex:129-132`. Keep the internal select event for active scene changes and `PresenceInputSync.publish_area` for full sync. Guard with a recording publisher: count topics and retain flags on save/delete, rename, Area deletion, reconnect and select-only export. See `home_assistant_export_test.exs` and `ha_export_lifecycle_bug_hunt_test.exs`.

## CUT-17 | Medium | Decode Caseta's initial zone response once | S

`subscription/caseta_event_stream/connection.ex:225-244,287-289,359-368` duplicates `control/bootstrap/caseta.ex:39-44`. Both consume the same three response shapes (singular object, singular list, plural list). The stream's second warning for `other` is unreachable: `control/caseta_leap.ex:44-58,72-107` returns `:ok` or a tagged error for send and a decoded tuple or tagged error in `:message` mode. A successful status-only reply belongs to a different mode.

Share one pure zone-list decoder, pass `:message` explicitly and remove the local forwarding function and impossible branch. Keep the real timeout, disconnect, malformed and unexpected-frame policies; bootstrap must still report an invalid response while the stream can ignore an unusable body. Do not broaden zone ID matching. Guard all three good shapes plus malformed input and interleaved notifications in `control_caseta_leap_test.exs`, `subscription_caseta_event_stream_connection_test.exs` and the scoped bootstrap suite.

## CUT-18 | Low | Remove internal branches downstream of proven invariants | S

- `control/light_state_semantics.ex:10,60-75,248-257`: the only call to `key_aliases` iterates canonical keys, never `:temperature`. Remove that clause, **not** the accepted `temperature` input aliases under `:kelvin`. Pin canonical precedence with both names present.
- `control/z2m_payload.ex:9-35,74-81`: both calls to `with_transition` pass a map. `:ignore` exits the outer function without visiting it. Delete that private branch only. Guard ignored actions and transitions on both on and off payloads.
- `homekit/bridge.ex:167-198`: an empty topology takes the disabled branch. Successful builds already guarantee a primary accessory (`homekit/accessory_graph.ex:17-41,98-115`). Remove the empty-list pairing bypass, not the bridge-only shell. Keep the tests for no exports, existing pairings, AID 1 going missing and an unreadable pairing store. Do not change IDs or assume that unavailability means unpaired.
