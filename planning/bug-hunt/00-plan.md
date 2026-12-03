# Bug Hunt Plan

Pre-release bug hunt. Output is failing tests plus a findings ledger; fixes are implemented separately by another agent. This plan follows the conventions of the earlier audits ([auditor instructions](../audit/auditor-instructions.md)): stable IDs, decisions not options, forward-facing docs, atomic flushes so a cold session can resume.

This file is the auditor's. An implementer starts at "For The Implementer" in [the findings](01-findings.md): the Ground Rules below, "No fixes" among them, bind the hunt and not the fix run.

## Thesis

Six months of household use validated every path through **one** topology, **one** location and timezone, **one** set of device models, **one** install history, and **one** operator who knows what not to click. A public release changes all five at once. The hunt therefore does not re-walk the daily-driver paths; it walks the complement:

| Axis | The house | Everyone else |
| --- | --- | --- |
| Devices | A fixed set of Hue, Caseta, Z2M, and HA-wrapped lights | On/off-only relays, color-only bulbs, temp-only bulbs, RGBW strips, multi-endpoint Z2M devices, Caseta fans and shades, devices with missing or inverted Kelvin ranges, bulbs behind dumb wall switches that stay unreachable |
| Topology | Several bridges, known groups, curated Areas | Zero bridges, one bridge, two bridges of a "single-instance" type, empty Areas, arealess lights, groups spanning Areas or bridges, nested and cyclic groups, duplicate names, hundreds of lights |
| Place and time | One latitude, one timezone, US DST rules | Southern hemisphere, polar day and night, UTC+13 and UTC-12, half-hour offsets, no DST, unset location on first run |
| Install history | A database migrated incrementally through 52 migrations | Fresh empty database, every query returning zero rows, every setting nil |
| Operator | Knows the product | Blank, huge, negative, non-numeric, and Unicode form input; double submits; stale tabs; deleting things that are in use |

A sixth axis cuts across all of them: **failure diversity** (bridge unreachable at boot, revoked auth, half-open sockets, malformed or out-of-order payloads, broker restarts, process crashes and restart ordering).

## Ground Rules

- **No fixes.** Do not edit anything under `lib/`, `config/`, `priv/`, `assets/`, `mcp/src/`, `docker/`, or `vendor/`. The hunt writes tests and these planning docs only. The single permitted non-test edit is the `:bug_hunt` exclusion in `test/test_helper.exs`.
- **A bug is not confirmed until a test fails for the stated reason.** Read the failure output; a test that fails from a setup error, a wrong fixture shape, or a misread API is not evidence. Each failing test keeps a passing control assertion nearby where practical, so a later reader can see the fixture is sound.
- **No live systems.** Never call household Home Assistant, bridges, MQTT, Omada, or OPNsense. Never read `secrets.env`, credential files, or production data. Fixtures are synthetic; no real names, addresses, tokens, or certificates (per `CONTRIBUTING.md`).
- **Ambiguous behavior is a question, not a finding.** If behavior could be intentional, record it in `02-questions.md` and keep hunting. Questions are asked in batches at checkpoints.
- **Docs stay forward-facing.** A fixed finding is deleted from `01-findings.md` by whoever reconciles it. IDs are never renumbered; gaps mean fixed.
- **No worktree isolation** for subagents (AGENTS.md rule 5). Subagents write only their own new `*_bug_hunt_test.exs` file and never touch `test/support`.
- **Deterministic tests only.** Randomized exploration happens in scratch scripts with fixed seeds; anything it finds is minimized into a deterministic test before it counts.

## Oracles: What Makes Something A Bug

In descending authority. A candidate that no oracle settles goes to `02-questions.md`.

1. **Architecture rulebook.** A violation of a rule in `planned_architecture.md` (manual-control semantics, desired-state revisions, group projection, published identity, post-commit fan-out, boundary normalization).
2. **Documented contract.** Behavior that contradicts `README.md`, `docs/*.md`, or the contracts in `planning/import-resync.md` and `docs/post-import-runtime-refresh.md`. Every documented claim is a test oracle.
3. **Crash or hang at an external boundary.** An exception, GenServer crash, LiveView crash, 500 response, or unbounded retry caused by input the outside world can legitimately or plausibly produce (bridge payloads, MQTT messages, HTTP params, form input, JSON columns, env vars).
4. **Parity break.** The same intent through two entry points (UI, API, HA export, HomeKit, Pico) or two transports producing different semantic results where the rulebook says they share a path.
5. **Self-inconsistency.** A round trip that does not return (encode then decode, import then reimport, save then load), an invariant the code itself asserts elsewhere, or persisted state the app cannot read back.
6. **Silent data loss or divergence.** A write reported as success that did not persist, or persisted state that diverges from in-memory state without an error.

### Known And Accepted (do not re-report)

- Caseta explicit-off convergence retries when off is already observed (`planning/caseta-transitions.md`).
- One enabled Caseta, Home Assistant, and Z2M bridge each is a documented limitation. A **crash or silent misrouting** when a user violates it is still reportable; the limitation itself is not.
- Importing HA before native bridges leaves visible twins (`docs/compatibility.md`).
- MQTT-over-TLS unsupported; no browser authentication; HomeKit color and temperature are beta.
- Hardware-only validation items in `hueworks_todo.md` and the `planning/*` hardware checklists.
- Durable judgments in `docs/refactoring-guardrails.md` (dual-key access in the import plane, fail-loud atom conversion on internal vocabulary, safe cache misses before startup).

## Severity

- **High**: wrong lights change, lights fail to change with reported success, data loss or corruption, silent state divergence, first-run crash on a clean install, violation of manual-control or observation semantics, unbounded retry or publish loops against real hardware.
- **Medium**: crash on plausible external input that a restart or retry recovers from, blocked workflow with a workaround, wrong value published to an integration, misleading status.
- **Low**: crash only on implausible or hostile input inside the trusted LAN, cosmetic wrong output, robustness nits.

## Method

Each chunk runs the same loop.

1. **Read line by line.** Domain and control code gets a full read. Templates and transport glue get a structural read unless a lens below targets them.
2. **Write down the invariants** the code relies on (key shapes, non-empty lists, ordering, value ranges, "exactly one" lookups, process liveness).
3. **Attack each invariant** with the lenses below. For every `Map.fetch!`, `Repo.get!`, pattern-match-or-crash, `Enum.max`, division, and `Integer.parse` result, trace whether an outside actor can reach it with a violating value.
4. **Probe before asserting.** For pure modules, drive the function from a scratch script (`MIX_ENV=test mix run`) across grids and seeded random inputs, looking for crashes, out-of-range values, discontinuities, and non-returning round trips.
5. **Distill** each confirmed defect into the smallest deterministic ExUnit test through the most public surface that reproduces it.
6. **Verify the red.** Run the single test; confirm it fails for the stated reason. Confirm default `mix test` is still green.
7. **Flush.** Append the finding to `01-findings.md` and update the ledger below before starting the next file group.
8. **Queue questions** in `02-questions.md` with the code location, both readings, and what each reading implies.

### Techniques

- **Grid sweeps** for time and numerics: every minute of a day, across latitudes -89..89, across the year, across a set of timezones including DST transition days.
- **Round-trip checks**: brightness and Kelvin encode→decode per transport against the convergence tolerance; import→normalize→materialize→normalize-from-DB; settings save→load; JSON column write→read with atom versus string keys.
- **Metamorphic checks**: import twice equals import once; reimport of an unchanged bridge changes nothing user-visible; applying planned actions to a simulated physical state yields the desired state for every targeted light and changes no untargeted light.
- **Differential checks**: one intent through UI, API, HA export, HomeKit, and Pico; one logical command through Hue, HA, Z2M, and Caseta payload encoders.
- **Empty-world walk**: every route, every API endpoint, every runtime process started against a database with zero rows and nil settings.
- **Stale-reference walk**: every LiveView event and API route invoked with an ID deleted after mount.
- **Deletion matrix**: each entity type deleted or disabled while referenced by each feature that can reference it.
- **Pattern census follow-up**: 50 `Map.fetch!`/`Keyword.fetch!`, 37 bang Repo writes, 6 bang Repo reads, 29 `Integer.parse`, 6 `Float.parse`, 5 `String.to_integer`, 1 `String.to_atom`, 18 `Enum.min/max` family, 67 float divisions, 93 `round/trunc`, 19 `GenServer.call`, 16 `Process.send_after`, 53 ETS calls, 28 `File.*`. Every site is traced to its callers once.

## Lenses

Each lens is applied to every chunk where it can bite. The chunk tables name the ones expected to pay most.

- **L-SHAPE** Payload shape: missing keys, `null`, wrong types, numbers as strings, empty lists and maps, extra keys, duplicate IDs, atom versus string keys after a JSON round trip.
- **L-NUM** Numerics: scale conversions (Hue 1–254, Z2M 0–254, HA 0–255, Caseta 0–100, HomeKit 0–100), 0 and 1 and max, off-by-one at clamps, rounding that never converges, Kelvin↔mired rounding, hue wrap at 360, min equal to max, min greater than max, division by zero, nil arithmetic, float versus integer.
- **L-TIME** Time: DST gaps and overlaps, midnight and year crossings, UTC date versus local date, polar day and night, unset location, invalid timezone, clock jumps, zero-length and inverted windows, monotonic versus wall-clock misuse.
- **L-EMPTY** Emptiness: zero bridges, lights, groups, Areas, scenes, components, members; nil settings; first boot.
- **L-MULTI** Multiplicity: two of something assumed unique; duplicate names; one light in many groups; one light reachable through native and HA-wrapper rows.
- **L-TOPO** Topology: groups spanning Areas or bridges, nested and cyclic parents, canonical-link chains, disabled or hidden members inside an enabled group, lights moved between Areas after a scene was authored.
- **L-NAME** Hostile strings: MQTT wildcards and separators (`/`, `+`, `#`), leading or trailing whitespace, empty, very long, Unicode and emoji, HTML, quotes, names that collide after slugging, names equal to reserved option labels.
- **L-STALE** Stale references: IDs deleted in another tab, saved plans applied after the world changed, events for unknown or deleted entities, queued actions for deleted lights or bridges.
- **L-ORDER** Ordering and races: out-of-order and duplicate events, events before bootstrap, concurrent desired-state commits, activation during a transition, tick during activation, presence flip during activation, import apply during control.
- **L-FAIL** Failure handling: timeouts, refused connections, 4xx and 5xx, 200-with-error-body, partial reads and chunk splits, auth revoked mid-session, broker restart, process crash and supervisor restart, ETS owner death.
- **L-LIFE** Lifecycle: boot with existing active scenes and empty in-memory state, restart recovery, enable and disable toggles at runtime, timers and subscriptions that outlive their owner, retained MQTT state for deleted or un-exported entities, unbounded growth.
- **L-IDENT** Published identity: regenerated on rename, collisions, persistence across un-expose and re-expose, uniqueness across entity types.
- **L-PERSIST** Persistence: constraint versus changeset parity, `on_delete` behavior versus code assumptions, partial writes outside a transaction, side effects before commit, nil versus empty string.
- **L-PARITY** Entry-point parity: UI, API, HA export, HomeKit, Pico.
- **L-INPUT** Operator input: blank, whitespace, negative, huge, non-numeric, tampered `phx-value`, double submit, wrong file type, hostile upload filename.

## Chunk Map

Every first-party file belongs to exactly one chunk. Order is by expected yield for a public release, not by directory.

### CIR — Circadian and solar time (≈1,900 LOC)

Files: `lib/hueworks/circadian.ex`, `circadian/{config,inputs,timing}.ex`, `circadian_preview.ex`, `app_settings/solar_config.ex`, `schemas/light_state.ex`, `schemas/light_state/{config,manual_config}.ex`, `hueworks_app/control/circadian_poller.ex`.

Oracle docs: `docs/circadian-timing.md`.

Hypotheses:
- Polar day and night: the solar library returns no sunrise or sunset. Does a circadian scene crash, freeze, or fall back as documented?
- Unset latitude, longitude, or timezone on a fresh install; invalid timezone string; longitude and timezone that disagree.
- Local date taken from UTC. East of UTC the local morning is the previous UTC day; west of UTC the local evening is the next. Check which day's sunrise and sunset are used at UTC+13 and UTC-10.
- DST transition days: local times inside the spring gap and fall overlap used as bounds or fixed windows; 23- and 25-hour days in progress calculations.
- Bounds that invert or collapse the day: min greater than max, a sunrise bound later than the sunset bound, bounds that cross midnight, sunset after midnight at high latitude in summer.
- Zero-length ramps and windows (division by zero), offsets of ±24 hours, evaluation exactly on a boundary.
- Continuity: sample every minute for a full day across latitudes and dates; flag crashes, values outside the configured min and max, and jumps larger than the curve can justify, especially across midnight.
- Brightness or temperature curve with min greater than max, equal min and max, or values outside device range.
- Config parsing: string-keyed versus atom-keyed config, missing keys in rows written by older versions, numeric strings, `HH:MM` versus `HH:MM:SS`, empty string versus nil.
- Preview and runtime agree for the same inputs.
- Poller: tick while a scene transition is running, tick with no active scenes, tick after settings change, `circadian_resume_at` across midnight and across a restart.

Lenses: L-TIME, L-NUM, L-SHAPE, L-EMPTY.

### OBS — Observation: event streams and bootstrap (≈2,300 LOC)

Files: `lib/hueworks/subscription/**`, `lib/hueworks_app/subscription/**`, `lib/hueworks/control/bootstrap/**`, `lib/hueworks_app/z2m/snapshot.ex`, `lib/hueworks_app/control/{state,bridge_refresh}.ex`.

Oracle docs: `docs/post-import-runtime-refresh.md`, rulebook "Physical State Is Observation".

Hypotheses:
- Hue SSE: a JSON line split across chunks, several events in one chunk, CRLF, keepalive comments, multi-line `data:`, non-JSON data, resources without `id_v1`, `mirek: null` with `mirek_valid: false`, brightness `0.0` while on, grouped-light events, `on` without `dimming` and the reverse.
- Z2M: friendly names containing `/`, custom base topics containing `/`, empty payload (retained delete), non-JSON payload, availability as plain string and as JSON, brightness present while `state` is `OFF`, `color` as `{x,y}` versus `{hue,saturation}`, multi-endpoint keys such as `state_l1`, devices with `definition: null`, the coordinator entry, groups with zero members, a rename changing the topic mid-session.
- HA websocket: `new_state: null`, states `unavailable` and `unknown`, `brightness: null`, absence of the deprecated mired attributes, every `color_mode` including `onoff`, `white`, `rgbw`, `rgbww`, `auth_invalid` mid-session, result frames with `success: false`, out-of-order result IDs, unknown commands on older HA.
- Caseta LEAP: partial lines, several messages per read, zones that are fans or shades, switch zones reporting only 0 and 100, button events for unknown buttons, `204 NoContent`, unsolicited frames, reconnect with stale subscriptions.
- All streams: an event for an unknown, disabled, or deleted light; an event before bootstrap completes; duplicate and reordered events; an event that should not rewrite desired state; observed-at timestamps going backwards.
- Bootstrap: bridge unreachable at boot, partial bootstrap, bootstrap for a bridge with zero lights, bootstrap racing an import.
- Reconnect: duplicate subscriptions or clients after reconnect, backoff that never resets, a crash loop tripping the supervisor's restart intensity and taking siblings down.
- `Control.State`: merge semantics for nil versus missing keys, "off preserves last levels", state for deleted lights lingering, readers when the ETS table is absent.

Lenses: L-SHAPE, L-FAIL, L-ORDER, L-STALE, L-LIFE.

### BRG — Bridge command encoding and clients (≈1,500 LOC)

Files: `lib/hueworks/control/{hue,home_assistant,z2m,caseta}_{payload,client,bridge}.ex`, `caseta_leap.ex`, `z2m_config.ex`, `z2m_topology.ex`, `lib/hueworks/kelvin.ex`, `color.ex`, `mqtt/options.ex`, `hueworks_app/control/bridge_credentials_cache.ex`.

Oracle docs: `docs/compatibility.md` (Caseta fade rounding), `docs/hue-command-pacing.md`.

Hypotheses:
- Brightness edges per transport: 0, 1, 99, 100 mapped to each native scale and back; Hue `bri: 0`; HA `brightness: 0` turning the light off; Z2M brightness 0 with `state: ON`.
- Kelvin: device range missing, zero, or inverted; requested value outside range; extended-range overrides; mired rounding that lands outside the device range; Kelvin sent to a light with `supports_temp: false`; color sent to a light with `supports_color: false`.
- Round trip: encode a desired state, decode the echo a real bridge would send, and compare with the planner's equivalence check. Any state that can never compare equal is a retry storm.
- Transitions: 0, sub-unit values that round to 0, negative, huge, float versus integer, Hue deciseconds overflow, Caseta rounding exactly as documented, transition on an off command.
- Power-only, brightness-only, and color-only updates; combined power-off with brightness; `:ignore` payloads stop before I/O for every transport.
- Clients: non-2xx, Hue's 200-with-error-array, timeout, non-JSON body, missing credentials, host with scheme, port, trailing slash, or IPv6 literal.
- Z2M topics: friendly name or base topic needing no escaping versus ones containing wildcards.
- Color: hue 360, saturation 0, xy outside gamut, black, hs↔xy round trip.

Lenses: L-NUM, L-SHAPE, L-FAIL, L-NAME.

### CTL — Control core, pure (≈2,300 LOC)

Files: `lib/hueworks/control/{state_parser,light_state_semantics,planner,area_snapshot,group_state,indexes,operation,transition,transition_policy,manual_baseline,apply,light,group,dispatch_receipt}.ex`, `control/planner/{action,context}.ex`, `control_targets.ex`.

Oracle docs: rulebook "Planner Owns Optimization", "Treat Groups As Optimization Projections", "Keep Device Profiles Below Product Semantics".

Hypotheses:
- Group promotion that touches a light it should not: a disabled or hidden member, a member outside the desired set, a member in another Area, a member holding a sticky manual off, a member with a newer desired revision.
- Group promotion across mixed capability: color and non-color members, members with different Kelvin ranges, an on/off-only member in a dimming group.
- Simulated-dispatch invariant: applying the plan to the physical snapshot satisfies desired state for every targeted light and changes nothing else. Sweep small generated topologies.
- Unknown physical state (nil) always dispatches; equal physical state does not; tolerance edges.
- Canonical links: HA wrapper to native, chains, a link to a disabled or deleted row, a link across bridges.
- Nested groups, overlapping groups, a group of one, ties between candidate groups, an empty group, a group whose members sit on two bridges.
- `StateParser`: every loose payload shape from every transport; unknown keys; wrong types; values out of range; the atom-key invariant on output.
- `LightStateSemantics`: merges with nil versus absent keys, power-off preserving levels, key normalization.
- `GroupState`: averaging with zero members, with unknown members, with mixed power.
- Transition policy: brightness-delta scaling with zero delta, unknown current brightness, and minimums.

Lenses: L-TOPO, L-NUM, L-SHAPE, L-EMPTY, L-MULTI.

### EXE — Control runtime (≈2,300 LOC)

Files: `lib/hueworks_app/control/{desired_state,executor,trace_buffer,import_refresh}.ex`, `executor/{convergence,settlement,trace}.ex`, `import_refresh/supervisor.ex`, `lib/hueworks_app/{cache,health}.ex`, `cache/store.ex`.

Oracle docs: rulebook "Executor Owns Dispatch And Convergence", `docs/hue-command-pacing.md`.

Hypotheses:
- A light that can never converge (unreachable behind a wall switch, target outside device range, rounding mismatch): are retries bounded, and does recovery avoid groups containing newer settlements?
- Stale-revision replan: an action whose covered revisions moved is replanned, never dispatched as-is, and never strands an unchanged group member.
- Queue semantics: replace-targets with overlapping and partially overlapping targets, a light or bridge deleted while queued, dispatch raising or exiting, a bridge with no credentials.
- Pacing: every request counted, separate clocks per bridge, busy-refusal retry only, a slow bridge not starving a healthy one.
- Settlement metadata expires and is superseded; it never leaks into desired state.
- `DesiredState`: transaction atomicity, revision monotonicity, concurrent commits, entries for deleted lights, behavior when the table is missing.
- Callers blocking on `GenServer.call` with the default 5-second timeout while the executor is busy (the baseline suite logs one such timeout from the HomeKit writer).
- Executor disabled (`control_executor_enabled: false`, runtime I/O disabled): callers no-op cleanly.
- `TraceBuffer`: bounded, tolerant of both trace shapes, safe under concurrent writes.
- Import refresh: retries bounded, refresh during control, refresh for a deleted bridge.

Lenses: L-ORDER, L-FAIL, L-STALE, L-LIFE.

### SCN — Scenes and manual-control semantics (≈2,600 LOC)

Files: `lib/hueworks/scenes.ex`, `scenes/**`, `active_scenes.ex`, `lights.ex`, `lights/manual_control.ex`, `groups.ex`, `groups/topology.ex`, `areas.ex`, `presence_inputs.ex`, `domain_events.ex`, `schemas/{scene,scene_component,scene_component_light,active_scene,area,light,group,group_light,presence_input}.ex`.

Oracle docs: rulebook "Preserve Manual Control Semantics", README Home Assistant export section (activation transitions, Follow Presence).

Hypotheses:
- The six manual-control rules, each tested through each target shape (single light, group, mixed group with members inside and outside the scene, light in two Areas' groups).
- Sticky off: survives circadian ticks, presence recomputes, and re-activation of the same scene; cleared by scene change and deactivation.
- Manual on with an active scene restores the current component state, including for a circadian component and for a component whose light state was edited after activation.
- Scene referencing a light that was since disabled, deleted, hidden as a duplicate, or moved to another Area; a component whose light state was deleted; a Follow Presence component whose Presence Input was deleted.
- Scene with zero components, components with zero lights, one light in two components.
- Activation transition: default versus custom, zero, huge, and that it does not leak into later circadian adjustments.
- Restart: active scenes persist in SQLite while desired state lives in ETS. After boot, do manual on, circadian ticks, and presence changes behave as before the restart?
- Deleting an Area with an active scene; deleting a scene that is active; deactivating twice; activating in two Areas that share a light through a group.
- Group topology validation: cycles, self-parent, parent in another Area, parent on another bridge, depth.
- Context functions enforce invariants themselves (rulebook "Context APIs Own Persistence Invariants"); call them directly with what the UI would have filtered out.
- Presence Inputs: a change recomputes only followers of that input; duplicate names; delete while followed.

Lenses: L-PARITY, L-TOPO, L-STALE, L-LIFE, L-PERSIST.

### IMP-N — Import normalization (≈1,700 LOC)

Files: `lib/hueworks/import/normalize.ex`, `normalize/{hue,home_assistant,z2m,caseta}.ex`, `normalize_json.ex`, `normalize_from_db.ex`, `identifiers.ex`, `identifier_index.ex`, `source.ex`, `space_identity.ex`, `entity_attrs.ex`, `entity_match.ex`.

Fixtures: `test/fixtures/normalize`. Oracle docs: `planning/import-resync.md` identity keys.

Hypotheses:
- Each normalizer against a synthetic inventory of device shapes the house lacks: on/off plugs exposed as lights, color-only, temp-only, RGBW, multi-endpoint, unsupported and un-interviewed Z2M devices, Hue `Entertainment`, `Zone`, `LightGroup`, and `Luminaire` groups, lights in no room, HA entities with no device, with `disabled_by`, with an Area on the entity versus the device, HA light groups nested in groups, Caseta fans, shades, and switches.
- Missing, null, and wrong-typed fields; numbers as strings; empty and whitespace names; duplicate source IDs; duplicate names; Kelvin range missing, zero, or inverted; mireds only; Kelvin only.
- Identity key precedence per source exactly as documented; absent stable keys; two entities sharing a "unique" key.
- JSON round trip: normalize → encode → decode → consume, with no atom-key shadowing (the rule in the retired release audit).
- HueWorks-exported HA entities are filtered for every exported entity type.

Lenses: L-SHAPE, L-NUM, L-MULTI, L-NAME.

### IMP-F — Import fetch, bridge onboarding, and connection tests (≈2,400 LOC)

Files: `lib/hueworks/import/fetch/**`, `home_assistant/{inventory,host,connection_validator,authorization}.ex`, `hueworks_app/home_assistant/token_provider.ex`, `connection_test/**`, `bridge_onboarding/**`, `hueworks_app/bridge_onboarding/**`, `hueworks_app/location/postal_code_lookup.ex`, `web/controllers/home_assistant_auth_controller.ex`.

Hypotheses:
- Host input: scheme present or absent, port, trailing slash, path, whitespace, IPv6 literal, uppercase, `.local` names.
- HA: registry commands missing on older versions (`floor_registry/list`), `success: false`, auth invalid, pagination or large inventories, token refresh failure and expiry mid-fetch, clock skew on expiry.
- HA OAuth: state reuse, expiry, pending-state bounds, callback without or with wrong state, error callback, callback host mismatch with `PHX_HOST`, a second authorization while one is pending.
- Hue pairing: link button not pressed, timeout, error-array response, duplicate bridge identity, bridge without `bridgeid`.
- mDNS: malformed advertisements, duplicates, IPv6-only answers, missing TXT keys.
- Z2M fetch: missing retained topics, malformed JSON, timeout, wrong base topic, broker auth failure.
- Caseta fetch: certificate path missing or unreadable, TLS failure, LEAP error bodies, non-light zones.
- Postal lookup: non-200, malformed body, no places, non-numeric coordinates, country and code needing URL encoding.
- Connection-test messages never surface raw `inspect/1` or secrets.

Lenses: L-INPUT, L-FAIL, L-SHAPE.

### IMP-A — Import plan, review, materialize, reimport, spaces (≈5,000 LOC)

Files: `lib/hueworks/import.ex`, `import/{pipeline,plan,review_plan,materialize,link,duplicates,areas,apply_error,destructive_review,reimport_plan,reimport_review,reimport_apply,space_mappings,space_suggestions}.ex`, `external_spaces.ex`, `external_scenes.ex`, `onboarding.ex`, `onboarding/area_design.ex`, `bridges.ex`, `bridge_seeds.ex`, `credentials.ex`, `schemas/{bridge,bridge_import,external_scene,external_scene_mapping,external_space,external_space_ignore,external_space_mapping}.ex`, `schemas/bridge/credentials.ex`.

Oracle docs: `planning/import-resync.md` (the whole contract, especially the default-resolution table and guardrails).

Hypotheses:
- Default reimport apply with every review-item type present: nothing visible is deleted, disabled, moved, renamed, or relinked.
- Idempotence: import twice; reimport unchanged; reimport after a bridge-side rename, room move, membership change, and capability change.
- Identity: `source_id` swap between two entities, identity refresh colliding with another row, two existing rows sharing a stable key, a stable key appearing where none existed.
- Duplicates: directional rule, non-unique matches, HA group duplicate with incomplete member canonicalization, hidden duplicate invariants (`enabled: false`, linked, export-disabled, arealess), missing hidden duplicate auto-delete, native delete cascading to hidden duplicates.
- Membership: empty member list clears membership; unresolvable member keeps membership and warns.
- Stale review: apply a saved plan after the entity was deleted, re-identified, or moved; resolution-target staleness checks.
- Destructive resolutions with dependencies: scenes, Pico bindings, HomeKit IDs, HA export identity, active scenes, group parents.
- Atomicity: a failure midway leaves no partial materialization; integration effects fire only after commit.
- Bridge lifecycle: delete, disable, re-enable; delete with active scenes and queued actions; second bridge of a single-instance type; credential files removed from disk.
- Bridge-import retention keeps five.
- External spaces: many-to-one mappings, source rename, stale mapping to a deleted Area, ignore versus map conflict, decisions never moving existing entities.
- Seeds: missing file, malformed JSON, unknown type, duplicate seed, partial credentials.

Lenses: L-STALE, L-PERSIST, L-MULTI, L-TOPO, L-SHAPE.

### HAX — Home Assistant MQTT export (≈3,000 LOC)

Files: `lib/hueworks/home_assistant/export.ex`, `export/**`, `app_settings/ha_export_config.ex`, `published_identity.ex`.

Oracle docs: `docs/circadian-timing.md` (text entities), README export section, rulebook "Persist Published Identity" and "Fan Out Integration Effects After Commit".

Hypotheses:
- Area scene selector: two scenes with the same name, names differing only by case or whitespace, a scene named like the "no scene" option, renaming the active scene, option strings with Unicode.
- Command parsing: `ON`, JSON, JSON with extra keys, `transition_ms` negative, huge, float, string, or null; unknown option; empty payload; non-UTF-8 bytes; retained commands replayed on reconnect; commands for deleted or disabled entities; commands arriving before sync completes.
- Light and group commands follow manual-control rules exactly as the UI does; brightness and color scales; color-temperature units.
- Text entities for solar bounds: `HH:MM`, `HH:MM:SS`, empty clears, invalid values rejected without corrupting state, whitespace.
- Discovery: unique IDs stable across rename and Area move; removal publishes empty retained config when an entity is deleted, un-exported, disabled, or its Area is deleted; no orphan retained state topics.
- Topics built from persisted identity, never from display names.
- Config transitions: enable, disable, change broker, change prefix; old topics cleaned; reconnect storms.
- Presence Inputs: `ON`/`OFF` mapping, republish after write, a write for a deleted input.
- Domain events: subscriber crash does not roll back a commit; event before the export is ready.

Lenses: L-NAME, L-IDENT, L-SHAPE, L-LIFE, L-PARITY.

### HK — HomeKit (≈2,700 LOC plus fork delta)

Files: `lib/hueworks/homekit.ex`, `homekit/**`, `lib/hueworks_app/homekit/**`, `schemas/homekit_accessory_id.ex`, `app_settings/homekit_config.ex`, and only the forked lines of `vendor/hap` listed in `vendor/hap/FORK.md`.

Oracle docs: `docs/homekit-internals.md`, README HomeKit section.

Hypotheses:
- Identity: accessory and characteristic IDs survive expose, un-expose, re-expose, rename, capability gain and loss, deletion and re-import; no reuse of a retired ID for a different entity; behavior at the 150-accessory bridge limit.
- Writes: hue and saturation arriving separately, together, or only one; brightness 0; brightness write while off; temperature at 140 and 500 mired and outside the entity's range; refusal while a scene is active returns `-70404` for each attribute; power always allowed.
- Value types HAP expects (integer versus float, boolean versus 0/1).
- Coalescing: last write wins per characteristic; a write for an entity deleted during the coalesce window; writer crash recovery.
- Value cache: TTL expiry, stale values after a refused write, cache for unknown entities.
- Notifications: once per changed value, none for echoes, none for un-exposed entities.
- Pairing state: reset, corrupted or missing data directory, restart mid-pairing.
- Names: empty, long, Unicode, duplicates.
- Group accessories: power and brightness projection from members with unknown or mixed state.

Lenses: L-IDENT, L-NUM, L-ORDER, L-LIFE, L-PARITY.

### PIC — Picos (≈1,700 LOC)

Files: `lib/hueworks/picos.ex`, `picos/**`, `schemas/{pico_device,pico_button}.ex`, `schemas/pico_button/action_config.ex`.

Hypotheses:
- Bindings referencing deleted or disabled lights, groups, scenes, or Areas; a Pico moved to another Area; control groups left empty.
- Toggle semantics with mixed, unknown, and all-off targets; multiple target groups; a target in an Area with an active scene.
- Action config stored by older versions (both backfill migrations); string versus atom keys; unknown action types.
- Clone across Picos with different button counts; clone onto itself.
- Sync: Pico removed upstream, button count changed, duplicate device IDs, sync failure midway.
- Button events: unknown button, press without release, rapid repeats, event during sync.

Lenses: L-STALE, L-SHAPE, L-PARITY, L-EMPTY.

### API — JSON API and MCP adapter (≈1,700 LOC plus 500 TS)

Files: `lib/hueworks/api.ex`, `api/control.ex`, `lib/hueworks_web/controllers/api/**`, `plugs/api_auth.ex`, `web/api/response.ex`, `mcp/src/**`.

Oracle docs: README "AI API And MCP".

Hypotheses:
- Auth: missing header, wrong scheme, empty token, API disabled with an empty stored token, token rotation, case of `Bearer`.
- IDs: non-integer, negative, huge, unknown, disabled, hidden duplicate.
- Control body: zero commands, two commands, wrong types, strings for numbers, out-of-range values, null, color with missing parts, a group with no controllable members, a scene active (refusal matches the UI).
- Search: missing or empty `query`, SQL `LIKE` wildcards in the query, case, Unicode, exact-match counts with duplicates and with disabled entities.
- Traces: limit parsing, empty buffer.
- Null physical state reported as null, never as off.
- Every endpoint on an empty database.
- MCP adapter: URL joining with and without trailing slash, ID and query encoding, non-JSON and error responses, the exact-single-match rule before control.

Lenses: L-INPUT, L-EMPTY, L-PARITY, L-SHAPE.

### WEB — LiveViews, components, client hooks (≈11,700 LOC plus 400 JS)

Split into four passes:

- **WEB-1 Daily use**: `control_live.ex`, `lights_live.ex`, `lights_live/**`, `areas_live.*`, `components/**`, `filter_prefs.ex`, `notices.ex`.
- **WEB-2 Authoring**: `scene_editor_live.*`, `scene_builder_component.ex`, `scene_builder_component/**`, `light_state_editor_live.*`, `light_state_editor_live/**`, `config/light_states_config_live.*`.
- **WEB-3 Setup and import**: `setup_live.*`, `setup_areas_live.*`, `setup_helpers.ex`, `config/{bridge_live,bridge_setup_live,bridge_reimport_live,bridges_config_live}.*`.
- **WEB-4 Configuration**: `config/{config_live,general_config_live,integrations_config_live,config_components,config_helpers}.*`, `pico_config_live.*`, `pico_config_live/**`, `external_scene_config_live.*`, `assets/js/app.js`.

Hypotheses (all passes):
- Every `handle_event` clause with missing, extra, and wrong-typed params, and with IDs deleted after mount. 144 clauses; each is enumerated.
- Every `handle_info` with messages for entities no longer in assigns.
- Every route mounted on an empty database and with a nonexistent ID.
- Forms: blank submit, whitespace, non-numeric, negative, huge, Unicode; error display without losing other field values; double submit.
- Sliders and pickers at their extremes; debounced events arriving after navigation.
- Scene builder: no available lights, unassigned lights, moving a light between components, removing the last component, embedded custom state versus saved state, deleting a light state in use.
- Light-state editor: switching type or mode never silently discards values; preview with unset location.
- Import and reimport views: review opened twice, apply after stale, cancel midway, async task crash, zero-entity import.
- Bridge setup: duplicate bridge, credential upload with wrong type, oversize, and hostile filename; delete with dependents.
- Pico config: binding to a target deleted during editing.
- Hooks in `app.js`: covered only where `assets/test/app_hooks_test.mjs` can express the failure.

Lenses: L-INPUT, L-STALE, L-EMPTY, L-ORDER.

### CFG — Settings, boot, release, tooling (≈3,000 LOC)

Files: `lib/hueworks/app_settings.ex`, `app_settings/field_parser.ex`, `schemas/app_setting.ex`, `application.ex`, `runtime_io.ex`, `instance.ex`, `release.ex`, `database_maintenance.ex`, `util.ex`, `debug_logging.ex`, `hardware_smoke.ex`, `hueworks.ex`, `repo.ex`, `lib/mix/tasks/**`, `config/*.exs`, `lib/hueworks_web/{endpoint,router}.ex`, `plugs/session_id.ex`, `controllers/{health_controller,redirect_controller,error_html}.ex`, `components/layouts.ex`, `docker/start.sh`, `Dockerfile`, `docker-compose*.yml`.

Hypotheses:
- `runtime.exs`: every env var unset, empty, whitespace, non-numeric, or out of range; `PHX_URL_PORT` and `PHX_SCHEME` combinations; `DATABASE_BACKUP_RETENTION` zero and negative.
- Settings: nil versus empty string; partial updates; concurrent updates; nested-transaction refusal; cache coherence after write; first read with no row.
- Backup and restore: two backups in one second, retention ordering, pruning never touching manual or pre-restore snapshots, restore from a missing, empty, corrupt, or non-SQLite file, restore over a path with spaces, WAL and SHM handling.
- `start.sh`: migration failure, backup failure, seed overlay marker, re-run idempotence.
- Boot order: each supervised child tolerating its dependencies being absent or restarting; runtime I/O disabled mode starting clean.
- Health: reports honestly with executor disabled, database unreachable, or a core process down.
- Redirect: empty installation routes to setup; completed setup does not.
- `Util`: every helper at nil, empty, and wrong type.

Lenses: L-INPUT, L-EMPTY, L-FAIL, L-LIFE.

### MIG — Migrations and schema constraints (52 migrations)

Files: `priv/repo/migrations/**`, all of `lib/hueworks/schemas/**` for constraint parity.

Hypotheses:
- Fresh migrate from zero yields the same schema as the incrementally migrated database.
- Each data-moving migration against rows shaped as they were at that point in history: empty tables, nulls, legacy enum values, orphaned foreign keys, duplicate keys. Priority: pico backfills, room→area rename, persisted export identities, display-name backfill, occupancy moves, scene-component power renames, global solar timing.
- Every unique index and foreign key has a matching changeset constraint, so a violation returns `{:error, changeset}`, not a raise.
- `on_delete` behavior matches what context code assumes; SQLite foreign keys are actually enforced.
- Down migrations are out of scope unless documented as supported.

Lenses: L-PERSIST, L-EMPTY, L-SHAPE.

## Cross-Cutting Sweeps

Run after the chunk passes, when the whole model is loaded. Each sweep is one lens driven end to end across chunks.

| Sweep | Scenario |
| --- | --- |
| X-EMPTY | Clean install: mount every route, call every API endpoint, start every runtime process, activate nothing, on zero rows and nil settings. |
| X-FIRST | The documented first-run journey in order, including doing the steps out of order and abandoning midway. |
| X-MULTI | Second bridge of each type through import, control, event streams, export, and deletion. |
| X-TIME | The same circadian scene at six locations across a year, including DST days, through poller and preview. |
| X-NAME | One hostile-name set pushed through every publisher: MQTT topics and payloads, HA discovery, HomeKit, API search, HTML. |
| X-DELETE | Deletion and disable matrix: light, group, Area, scene, light state, Presence Input, bridge, Pico × every referencing feature. |
| X-STALE | Deleted-ID walk across all LiveView events and API routes. |
| X-NUM | Brightness and Kelvin round trip per transport against the convergence check. |
| X-RACE | Activation versus manual control versus circadian tick versus presence flip versus import apply, in each order. |
| X-BOOT | Restart with active scenes, with bridges unreachable, with partial bootstrap; crash and restart of each stateful process. |
| X-PARITY | One intent through UI, API, HA export, HomeKit, and Pico. |
| X-DOC | Every behavioral sentence in `README.md` and `docs/*.md` checked against behavior. |
| X-TEST | Existing tests that assert less than their name claims, or that pin a behavior the docs contradict. Reported as findings against the test, not fixed. |

## Conventions

### IDs

- Findings: `BH-<CHUNK>-<n>`, for example `BH-CIR-1`. Sweep findings use the chunk that owns the defective code.
- Questions: `Q-<CHUNK>-<n>`.

### Failing tests

- One file per chunk beside the existing suite: `test/hueworks/<area>_bug_hunt_test.exs` or `test/hueworks_web/**/<area>_bug_hunt_test.exs`.
- Each test is tagged `@tag bug_hunt: "BH-CIR-1"` and named for the correct behavior, not the bug.
- `test/test_helper.exs` excludes `:bug_hunt`, so default `mix test` stays green and remains a regression gate for the implementer.
- Run the open bug list with `mix test --only bug_hunt`; run one with `mix test --only bug_hunt:BH-CIR-1`.
- The implementer fixes the bug, removes the `@tag bug_hunt` line so the test joins the normal suite, and may move it into the subsystem's main test file.
- Defects that cannot be expressed as an ExUnit test (JavaScript, TypeScript, shell, hardware-only) get a finding with an exact reproduction recipe and, where a runner exists (`npm --prefix mcp test`, `assets/test`, `test/docker_start_test.sh`), a failing test there marked as pending.

### Finding format (`01-findings.md`)

```md
### BH-CIR-1 — <correct behavior that is violated>
- Severity: high | medium | low
- Oracle: <rulebook rule, doc sentence, or oracle number>
- Location: `path:line`
- Failing test: `path:line` (`mix test --only bug_hunt:BH-CIR-1`)
- What happens: <observed>
- What should happen: <expected>
- Who hits it: <the real-world setup or action that triggers it>
- Fix direction: <one decision, not options; name the boundary that should own it>
- Guardrails: <existing test files that must stay green>
```

### Question format (`02-questions.md`)

```md
### Q-CIR-1 — <one-line question>
- Location: `path:line`
- Observed: <behavior>
- If intentional: <what that implies; nothing to do>
- If a bug: <the finding it becomes, and its severity>
- Evidence either way: <docs, tests, or code that lean one direction>
```

## Resume Protocol

A cold session resumes with no other context:

1. Read `AGENTS.md`, `planned_architecture.md`, `docs/refactoring-guardrails.md`, then this file.
2. Run `mix test` (expect green) and `mix test --only bug_hunt` (expect every listed finding red). A bug-hunt test that passes means its finding was fixed: verify the fix, delete the finding, sweep for dangling references.
3. Read `02-questions.md` for answers from Ian; convert each answered question into a finding or a Leave-Alone note.
4. Continue at the first chunk in the ledger that is not complete. Within a chunk, the sub-area tracker in the ledger names the next file.

### Usage windows

Check plan usage at every chunk boundary. At roughly 90% of the five-hour window: flush findings and the ledger, schedule a one-shot wake-up for shortly after the reset time, and stop. On wake, run the resume protocol.

Delegated agents: Ian's rule since 2026-11-30 is one Fable thread at a time and parallel work on Opus only. Eight Fable reviewers launched together used a fresh five-hour window in minutes. Keep a ledger file of delegated results as they arrive, and prefer a fresh agent pointed at what is on disk over resuming a cold one. The second audit (2026-12-01) ran one Opus reviewer at a time while the lead reviewed a fourth area itself. The lead's probes, and every trial of a fix direction, ran in a scratch copy of the tracked tree (`git archive HEAD` into the scratchpad, with `deps` and `_build/test` copied in), which has its own test database, so nothing collided with the reviewer and nothing under `lib/` in the repository was touched. The third audit (2026-12-01, twelve fixes) was done by the lead alone, with no delegated reviewer, using the same scratch copy for probes and for the one fix trial.

## Ledger

**Status, 2026-12-03: 233 findings are closed, 230 by three fix runs (commits `ccad8db..6c48083`, `ba01d08..349b031`, and `4024117..d53467b`) and BH-SCN-12, BH-EXE-2, and BH-SCN-13 each in a change of its own, and every fix has been audited.** BH-SCN-13 was found in production on 2026-12-03, the day the branch was deployed, and was caused by two of the hunt's own fixes (ledger row 27). `01-findings.md` holds no open finding and `02-questions.md` no open question. No test carries the `bug_hunt` tag. The branch was squashed on 2026-12-02: `bug-hunt` now holds one commit, with the hunt and every fix. Every commit hash in the bug-hunt docs, each fix run's range, and "the commit whose message names the ID" belong to the history before that, which is the local branch `bug-hunt-unsquashed`. A clone that was not given that branch cannot resolve them. Checks that need a browser, hardware, or a release are listed in `03-manual-checks.md`. The unproven leads under "Pending Adjudication", "Parked Leads", and "Audit Notes Without Tests" are not findings.

Status values: `pending`, `in progress`, `complete`. A complete chunk keeps its row until the hunt closes so coverage stays auditable; the whole ledger is retired with the hunt.

| Order | Chunk | Status | Next file or note |
| --- | --- | --- | --- |
| 1 | CIR | complete | BH-CIR-1..4. Poller/deferral interplay is covered under SCN, the editor under WEB-2. |
| 2 | OBS | complete | BH-OBS-1..7, 9..17. Nothing here was exercised on hardware. |
| 3 | BRG | complete | BH-BRG-1..7. Live HTTP, MQTT, and TLS behavior was read, not exercised. |
| 4 | CTL | complete | BH-CTL-1..3. `state_parser.ex`, `group_state.ex`, and `indexes.ex` are read under OBS. |
| 5 | EXE | complete | BH-EXE-1..3. `trace_buffer.ex` and `executor/trace.ex` are read under API; `import_refresh*.ex`, `cache*.ex`, and `health.ex` were read by the OBS and CFG hunters. |
| 6 | SCN | complete | BH-SCN-1..8. `domain_events.ex` is read under HAX and the schemas under MIG. |
| 7 | IMP-N | complete | BH-IMPN-1..8 (the plug case folded into BH-BRG-2). The shared incomplete-group root is still pending. |
| 8 | IMP-F | complete | BH-IMPF-1..13. OAuth was read and found sound, with its six existing tests relied on. Not covered: Caseta fetch over a TLS listener (paging, LEAP error bodies, zones), Zigbee2MQTT against a loopback broker, names that resolve to nothing, page-level Hue pairing. |
| 9 | IMP-A | complete | BH-IMPI-1..7, BH-IMPR-1..7, BH-IMPB-1..8. Not covered: credential-file deletion under test, Caseta files missing at dispatch, stopping real connection processes on delete, the guarantee that Area-design decisions never move existing entities. |
| 10 | HAX | complete | BH-HAX-1..7, 9..16 (8 was folded into BH-OBS-1). Not covered: group and Presence Input variants under test, broker and credential changes against the real client, anything on the Home Assistant side. |
| 11 | HK | complete | BH-HK-1..8. Unproven leads are under Pending Adjudication. Not covered: session transport and handler internals, most fork lines, the pairing watchdog and a restart mid-pairing, partial color writes, anything on Apple hardware. |
| 12 | PIC | complete | BH-PIC-1..6. The Caseta empty-snapshot lead is confirmed as BH-PIC-1. Not covered: `pico_config_live*` (WEB-4), real LEAP paging and keypads, disabled lights as Pico targets, two Caseta bridges. |
| 13 | API | complete | BH-API-2..7 (4 and 5 are in `mcp/test/bug_hunt.test.ts`). Not covered: tool-level MCP behavior and timeouts, concurrent trace-buffer writers, anything against a live listener. |
| 14 | CFG | complete | BH-CFG-1..7; the start paths, tzdata, and health were covered by the X-BOOT sweep (BH-BOOT-2..4). Not covered: `release.ex:120-186`, `test/docker_start_test.sh`, any release or container run. |
| 15 | MIG | complete | BH-MIG-1, BH-MIG-2. Migrating from zero and the legacy-row conversions were verified by the hunter's probes. |
| 16 | WEB-1 | complete | BH-WEB1-1, 2, 3, 5, 6, 7 (4 was a question and became 7). Not covered: client hooks, toggling disabled or linked lights, downstream effects of editor changes, group Kelvin calibration, Area rename versus import matching. |
| 17 | WEB-2 | complete | BH-WEB2-1..7, plus a scene-editor test for BH-HAX-10. Not covered: the light-state chart markup, inherit and override switching beyond reading, builder group shortcuts, zero-light Areas, true concurrency, Follow Presence at runtime. |
| 18 | WEB-3 | complete | BH-WEB3-1..11. Not covered: Hue pairing and Home Assistant OAuth under test, `auth_invalid` during import, the Zigbee2MQTT Test as a BH-OBS-1 entry, reviews with hundreds of entities, oversize uploads, two Home Assistant bridges in setup. |
| 19 | WEB-4 | complete | BH-WEB4-1..3 and 5..9 (4 was folded into 9), plus page-level tests for BH-HK-4 and BH-IMPF-4. Not covered: Reset Pairing against a real HAP server, the AI API token flows under test, client hooks in a browser, `picos/actions.ex` for a binding whose control group was erased. |
| 20 | Sweeps X-* | complete | X-BOOT (BH-BOOT-2..4); X-DOC with X-TEST (BH-DOC-1..5, documentation corrections, three test findings); X-NUM with X-PARITY (BH-PAR-1..3); X-DELETE with X-RACE and X-NAME (BH-SWP-1..3; the hostile-name set produced no new finding). X-EMPTY, X-FIRST, X-STALE, X-MULTI, and X-TIME were covered inside the chunk hunts and have no separate pass. Not covered anywhere: real concurrency, real hardware, a browser, a release or container run. |
| 21 | Audit of the first fix run | complete | 2026-11-30. All 170 fixes reviewed in eight areas; every reported defect was reproduced by the auditor before it was recorded. New: BH-SCN-9, BH-CTL-4, BH-EXE-4, BH-BRG-8..10, BH-OBS-18..24, BH-IMPI-8..10, BH-IMPR-8..10, BH-IMPB-9..11, BH-HAX-17..20, BH-IMPF-14..15, BH-CFG-8..9, BH-MIG-3, BH-HK-9..10, BH-PIC-7..8, BH-WEB1-8, BH-WEB2-8..12, BH-WEB3-12, BH-WEB4-10..11, BH-PAR-4..5. Nothing was checked in a browser, on hardware, or in a release. |
| 22 | Audit of the second fix run | complete | 2026-12-01. All 48 fixes reviewed in four areas, three by a reviewer each and the event-stream and export fixes by the lead; every reported defect was reproduced by the lead before it was recorded, and each fix direction marked "tried" was run in a copy of the repository. New: BH-SCN-10, BH-SCN-11, BH-HK-11, BH-HK-12, BH-WEB1-9, BH-WEB2-13, BH-OBS-25, BH-IMPR-11, BH-IMPR-12, BH-IMPI-11. Nothing was checked in a browser, on hardware, against a real broker, or in a release. |
| 23 | Audit of the third fix run | complete | 2026-12-01. All 12 fixes read against their entries by the lead, and the existing tests the run changed checked against the lists the entries gave; all 12 hold. Probes in a copy of the repository: a group with a disabled member under an active scene (the new finding), "Delete old group" on an ambiguous group item (works), and a disabled light commanded with no scene active (Q-SCN-1). New: BH-SCN-12, with its fix direction tried in the copy. Nothing was checked in a browser, on hardware, against a real broker, or in a release. |
| 24 | Checks of the whole branch | complete | 2026-12-02, with both open findings held. `mix test` passed three times (default seed, `--seed 1`, `--seed 424242`): 1837 passed each time, with none of the three intermittent tests failing. `mix test --only bug_hunt`: 5 failed, the four of BH-SCN-12 and the one of BH-EXE-2. The test build compiles with `--warnings-as-errors`. `mix format --check-formatted` passes for every tracked file, after two test files that were unformatted on `master` were formatted. Credo and Dialyzer were compared with `master`; neither was clean there, and what the branch added is under "Audit Notes Without Tests". The MCP adapter's six tests pass (test build only; `mcp/dist` was not rebuilt). Every relative link in the tracked Markdown files resolves. The branch's diff against `master` has no debug call, no focused or skipped test, and no change under `vendor/` or to `mix.lock`. The development database's file times are unchanged since 2026-11-29. Not checked: a browser, hardware, a real broker, a release. |
| 25 | BH-SCN-12 fixed and reviewed | complete | 2026-12-02, at Ian's request. An Opus implementer run from the auditor's session made the fix the entry proposed; the auditor read the diff against the entry and reran the suite (1845 passed after one rerun of the intermittent `control_runtime_diagnostics_test.exs:105`; `--only bug_hunt` selects BH-EXE-2's test alone). Four tests were added beside the four of the finding: power to the group, the disabled light's own card, a linked duplicate, and the no-scene case. Not checked in a browser. |
| 26 | BH-EXE-2 fixed and reviewed | complete | 2026-12-02, at Ian's request. The auditor wrote the specification as a design note (`git show aaf5c19:planning/bug-hunt/04-executor-design.md`; the file is deleted with the fix), and an Opus implementer run from the auditor's session built it: each bridge request runs in a task under the executor's own supervisor, one in flight per bridge. The auditor read `executor.ex` against each decision of the note and found no difference, and looked through the senders for Hue, Home Assistant, Caseta, and Zigbee2MQTT for anything tied to the calling process (none found). Twelve tests were added in `test/hueworks/control_executor_dispatch_test.exs`; ten of them fail on the executor as it was (the implementer's saved run). The auditor corrected two existing tests in `control_executor_queue_test.exs` that raced the executor's own tick (see "Audit Notes Without Tests"). After that: the design note's control guardrail suites with the new file (80 tests) passed 25 runs in a row, `homekit_regression_test.exs` and `homekit_test.exs` 5, and `mix test` 4 of 5 at 1858 passed, 5 skipped; the fifth failed once in the intermittent `control_runtime_diagnostics_test.exs:105`, which passed when rerun. `mix test --only bug_hunt` selects no test. The test build compiles with `--warnings-as-errors`. Not checked on hardware; the checks are in `03-manual-checks.md`. |
| 27 | BH-SCN-13 found, fixed and reviewed | complete | 2026-12-03, reported by Ian from production the day the squashed branch was deployed: HomeKit commands mostly did nothing. Cause: BH-WEB2-6 made a scene skip every disabled light and BH-SCN-12 taught manual control the same, and Ian's rooms are disabled bulbs in enabled groups, so scenes sent nothing to them and, under an active scene, power to their group did nothing from any entry point. BH-WEB2-6's entry had misread `Scenes.Builder`, which leaves out only a disabled light in no enabled group. The rule now, stated once in `Scenes.Membership`: a scene applies to a light in its Area that is not a linked duplicate and is in use, and a light is in use when it is enabled or is a member of at least one enabled group that is not a linked duplicate, whatever Area the group is in. Five reproductions and three controls were written first (`test/hueworks/disabled_group_members_bug_hunt_test.exs`, one test in `audit_web_bug_hunt_test.exs`), the direction was tried in a copy against the whole suite, and the BH-SCN-12 block of `audit3_pages_bug_hunt_test.exs` was updated to the rule (its disabled light is in an enabled group); no other test changed. An Opus implementer run from the auditor's session made the fix; the auditor read the diff against the entry and reran the suite (1866 passed and 5 skipped; `--only bug_hunt` selects no test). Not checked on hardware or in a browser. |

### Pending Adjudication

Candidates a delegated hunter reported with a failing test. None is a finding until the auditor has re-run the test, read it, and checked the cited code. Each line is deleted when it becomes a finding, a question, or a Leave-Alone note.

The five hunters below were checkpointed early for budget, so each chunk is partly covered. Every candidate with a failing test has been adjudicated into `01-findings.md`; what remains under each heading is unproven leads and uncovered ground to resume from.

HAX (`ha_export_bug_hunt_test.exs` and `ha_export_lifecycle_bug_hunt_test.exs`, 21 tests, all adjudicated):
- Unproven: a discovery prefix containing `#` may loop connect, resync, disconnect forever, since each successful connect resets the backoff (`lifecycle/sync_dispatch.ex:101-118`); a light that becomes a linked duplicate publishes nothing at all, so BH-HAX-3's fix must tombstone by ID when the entity fetch returns nil (`publisher.ex:34-35`); the Integrations page's republish and every domain-event refresh publish with no liveness check (`sync_dispatch.ex:11-95`), another entry to BH-HAX-7; `Config.from_settings/1` reads `:ha_export_configuration_url`, which nothing provides; a scene name over 255 characters as a select option (`schemas/scene.ex` has no length validation).

IMP-A1 (`import_initial_bug_hunt_test.exs`, 10 tests):
- Hunter's questions: "Skip area" still places by a saved mapping (pinned); initial import creates Areas with no lights; "Merge into" a deleted target silently skips; SQLite `lower()` is ASCII-only for Area name matching.
- Unproven: two Home Assistant lights sharing one identifier both become hidden duplicates; a disabled native light is still a duplicate target; `areas_created` counts plan entries; two enabled Home Assistant bridges silently drop suggestions.
- Not covered: `duplicates.ex` and `space_suggestions.ex` under test, `Onboarding.status`, `Pipeline.create_import` failure shapes, plans after a JSON round trip.

IMP-A2 and lifecycle (`import_reimport_bug_hunt_test.exs`, `bridge_lifecycle_bug_hunt_test.exs`, all adjudicated):
- Unproven: `ExternalSpaces.normalize_text/1` turns a nil name into the string "nil" (`external_spaces.ex:243`), though no normalizer was found that produces one; a seed's `"enabled": "false"` string is read as true (`bridge_seeds.ex:119-121`); Home Assistant scenes turned on through `homeassistant.turn_on` or by area would not match the event handler (`home_assistant_event_stream/connection.ex:151,218-226`); `Credentials.delete_paths/1` removes any path it is given with no check that it lies under the credentials root, which is why BH-IMPB-7 keeps only paths under the credentials root before it calls it.
- Not covered: the full default-resolution table in one fixture; group variants of BH-IMPR-2..4; destructive resolutions against active scenes, HomeKit IDs, and export topics.

IMP-F (`import_fetch_bug_hunt_test.exs` and `onboarding_fetch_bug_hunt_test.exs`, 14 tests, all adjudicated):
- Unproven: Caseta paging never ends when a reply has `Limit: 0` or repeats its `Start` (`import/fetch/caseta.ex:96-108`); a reauthorization can be overwritten by a token refresh that was in flight (`token_provider.ex:100-102,119-124`); a `bridge/devices` payload that is JSON but not a list imports as an empty bridge while the connection test rejects it (`fetch/z2m.ex:39-45`); a Caseta device with several zones imports only the first (`fetch/caseta.ex:163`); discovery offers an HTTPS-only Home Assistant as plain HTTP (`bridge_onboarding/home_assistant/mdns.ex:20-25`); a Hue pairing whose follow-up config read fails discards the key the bridge just created, so a retry needs the link button again (`bridge_onboarding/hue/pairing.ex:14-15,70-81`); a Hue address typed as an unbracketed IPv6 literal makes the URL parser raise.
- Noted, not filed: Caseta connects with `verify: :verify_none`, so the bridge's certificate is never checked and any TLS server at that address is accepted; self-signed LAN certificates are the documented design. Request parameters are logged at debug level only, and `filter_parameters` is not configured, so a debug-level deployment would log OAuth codes.

CFG and MIG (`config_boot_bug_hunt_test.exs`, 8 tests):
- Unproven: tzdata autoupdate in the release; which supervised children can raise at start; `homekit_bridge_name` length versus the mDNS label limit; NOT NULL parity on other schemas; restore under a running service through `docker compose exec`; retention counting `-wal`/`-shm` sidecars; the first settings write persisting fallback values.
- Verified fine: migrating from zero matches the test schema; every unique index has a changeset constraint; foreign keys are enforced; the room-to-Area, occupancy, power-rename, and Pico scene migrations convert legacy rows.
- Not covered: `hardware_smoke.ex`, `onboarding.ex`, `layouts.ex`, every supervised child's start path, health and redirect edge cases, shell-level `start.sh` cases.

HK (`homekit_bug_hunt_test.exs`, 11 tests, all adjudicated):
- Unproven: a write is accepted for a disabled or un-exposed light when a stale accessory sends it, because `enabled` and `homekit_export_mode` are not checked (`homekit/value_store.ex:192-211`, `control_targets.ex:10-17`); a deleted light reads as off and 100 and refuses writes with `-70402` where `docs/homekit-internals.md` says `-70409`; any active-scene broadcast clears the cache entries of newer scene writes pending in other Areas (`homekit/bridge.ex:86-89`); `area_id` is in the topology hash, so moving an exposed light between Areas restarts the HAP server and drops every session (`accessory_graph.ex:218`); a BH-HK-2 name may crash mdns_lite's responder on every browse and take `hueworks.local` with it.

PIC (`picos_bug_hunt_test.exs`, 5 tests, all adjudicated):
- Unproven, for WEB-4: `ControlGroups.save/2` (`picos/control_groups.ex:120-128`) and `Devices.set_area/2` (`picos/devices.ex:40-59`) write the whole `metadata` map from the caller's struct, so a second tab or a stale `selected_pico` can erase control groups saved elsewhere. Low: a duplicate button ID in one snapshot fails the whole sync every time (`persistence.ex:98-124`); the context accepts a binding whose action and target kind disagree (`bindings.ex:17-19`), and the press is a silent no-op; a `ButtonStatus` that is not a map would crash `CasetaEventStream.Connection.handle_frame/2` (`connection.ex:142,151`).

WEB-3 (`setup_import_bug_hunt_test.exs`, 10 tests, all adjudicated):
- Unproven: a rejected duplicate Caseta bridge on the same host overwrites the working bridge's credential files (`config/bridge_live.ex:1161-1164`); switching between manual and guided Home Assistant modes during a running connection test lets its result land against an empty host (`bridge_live.ex:226-250`); the reimport and import pages load Areas once at mount, so "Review again" after an apply that created an Area may offer to create it a second time (`bridge_reimport_live.ex:43,195`); cancelling Hue pairing that then succeeds leaves an unused API key on the bridge.
- Shared with BH-API-3: an ID above the 64-bit range crashes the import and reimport routes, `/setup?refresh_ha_inventory=<id>`, and the Bridges page's delete events.
- Reachable only with hand-crafted frames, no tests: `choose_path` with no `path`; `apply_materialization` while the import is in its error state; a second `apply_reimport` after a successful one; `apply_reimport` with `confirmed=true` skipping the confirmation dialog.

WEB-4 (`configuration_bug_hunt_test.exs`, 10 tests, all adjudicated):
- Unproven, worth a two-minute manual check in a browser at `http://<LAN address>:4000` (not `localhost`): "Copy token" on the Integrations page does nothing and shows no failure, because `navigator.clipboard` is undefined outside a secure context (`assets/js/app.js:250-251`); "Use current location" on the General page is refused by the browser for the same reason (`app.js:209-245`). Plain HTTP on the LAN is the supported deployment, so both would fail for every user who is not on `localhost`.
- Unproven: `HomeKit.runtime_status/0` calls the bridge process with a five-second timeout and no catch during the Integrations page mount (`homekit.ex:12-21`); "Reveal token" after the API was turned off in another tab shows an empty token as if revealed (`integrations_config_live.ex:192-194`).
- Reachable only with hand-crafted frames, no tests: `clear_button_binding` from the Pico list page; `select_control_group_entity` with an unknown entity kind; `save_mapping` with a non-numeric ID; `lookup_postal_code` with non-string params.

WEB-2 (`authoring_bug_hunt_test.exs`, 9 tagged tests and one untagged control, all adjudicated):
- Unproven: `Scenes.Components.replace/2` accepts one light in two components, since the unique index is per component and the builder's duplicate check is the only guard; the Pico toggle prefers desired over observed power (`picos/actions.ex:194-197`), so BH-WEB2-2's polluted desired state can make the first toggle press send the wrong direction; `LightStates.delete/1` counts usages and then deletes (`scenes/light_states.ex:142-152`), so a scene save between the two hits the foreign key and raises; `LightStates.duplicate/1` skips the event-order check.
- Shared with BH-API-3: an ID above the 64-bit range crashes the scene and light-state editor routes at mount.

WEB-1 (`daily_use_bug_hunt_test.exs`, 6 tests, all adjudicated):
- Unproven: `Areas.delete_area/1` publishes neither an active-scene update nor a domain event, so open pages keep the Area's card and the HomeKit and Home Assistant subscribers are not told its scene ended (`areas.ex:42-55`); the Lights page "Reload" calls `State.bootstrap()` with an infinite timeout, so an unreachable bridge freezes the page for the bridge timeouts while the notice says "Reloaded database snapshot" (`lights_live/message_flow.ex:9`); every `/lights` request without the session cookie stores a filter entry with no expiry, so a cookie-less poller grows the cache without bound (`lights_live/loader.ex:27-32`).
- Cosmetic, no tests: error notices print Elixir terms (`ERROR light 2: :not_found`); Areas are ordered by `name` while pages show `display_name`; after a colour change the Temperature label reads "K" with no number until the next observation.
- Reachable only with hand-crafted frames, no tests: events without their expected params; slider values outside their ranges are committed to desired state as sent.

X-DOC (`docs_contract_bug_hunt_test.exs`, 4 tests, all adjudicated):
- Unproven: `docker/start.sh:7` gives `CREDENTIALS_ROOT` a shell default without exporting it and the `Dockerfile` does not set it, so a `docker run` without Compose would write uploads into the container layer; `planning/import-resync.md:137` promises "Create area or Choose area" for a new entity in a reimport review and no template contains "Choose area"; restore renames the new database into place and then removes `-wal` and `-shm`, so a crash between the two leaves a stale WAL beside the restored file (`database_maintenance.ex:36-37`); restoring a backup taken by a newer schema onto older code is neither refused nor documented.
- Verified fine and kept as a passing fixture in the scratchpad (`doc/import_resync_default_table_fixture_test.exs`): the whole default-resolution table of `planning/import-resync.md`, for lights and groups.

X-NUM and X-PARITY (`parity_roundtrip_bug_hunt_test.exs`, 7 tests, all adjudicated):
- Unproven, hardware-dependent: a Home Assistant light calibrated wider than its reported range fails to converge at scattered Kelvins if Home Assistant echoes through integer mireds (`kelvin.ex:185-203` against a one-mired tolerance); a Zigbee2MQTT calibration whose actual mired span is more than twice the reported one loses more than the tolerance in HueWorks' own integer-mired encode (`z2m_payload.ex:51-56`); Home Assistant lights whose native mode is hs or rgb echo a recomputed, rounded xy against a 0.01 tolerance.
- Unproven: the Lights page color action has no capability check (`lights_live/actions.ex:107-153`), so by reading color on a group with non-color members commits xy for them and removes their desired Kelvin.
- Verified fine: the encode, echo, decode, compare grid is clean for Hue (three bulb ranges, both event shapes), uncalibrated and calibrated Home Assistant without `xy_color`, uncalibrated Zigbee2MQTT, and Caseta dimmers; brightness is monotonic from 1 to 100 on every transport; on, off, brightness, Kelvin, and color commit the same desired state from all five entry points for a single light apart from the filed differences; the scene-active refusals match across entry points; the manual transition is the same from every entry point except HomeKit's fixed 100 ms for Kelvin-only and color-only changes.

X-DELETE, X-RACE, X-NAME (`deletes_races_names_bug_hunt_test.exs`, 6 tests, all adjudicated):
- Unproven, strongest first: a circadian tick reads every active-scene row once and applies each Area later with the row it read (`circadian_poller.ex:43,65`), so a tick can switch a light off again after a newer manual on, or write the old scene's values under a newly activated scene. The hunter emulated it with a stale row; a real test needs a hook between the read and the apply, and the fix would re-read the row per Area. A scene named "unknown", "unavailable", or "None" is published as the selector's state, which Home Assistant treats specially. `ManualControl.apply_updates/4` writes desired state for light IDs that no longer exist, and entries are never removed. A Zigbee2MQTT friendly name whose last topic level is `set`, `get`, `availability`, or `state` is never observed (`control/z2m_topology.ex:63-72`).
- Not filed: the five-button preset expands its groups to light IDs once, at save; presets are a legacy shape that nothing writes any more.
- The deletion matrix is in the scratchpad (`swp/delete-matrix.md`), with every cell marked recorded, fine, or new. Cells not probed: the trace buffer, disabled lights as group members and Pico targets, a group emptied by light deletes, external-scene deletion, and HomeKit and Home Assistant publishers after a delete.

- IMP-N leftovers for IMP-F and IMP-A: a Hue 200-with-error-array ("unauthorized user") normalizes to an empty inventory (`fetch/hue.ex:55-71`); the reimport review shows a "Group membership" update on every pass for a nested Home Assistant group (`reimport_review.ex:133,199-227`); exported scenes are recognized by the `hueworks_managed` attribute where `import-resync.md` says `unique_id`; a blank Hue name raises at insert; RGBWW-only Home Assistant lights get `supports_temp: false`.

### Parked Leads

Unverified observations that belong to a chunk not yet hunted. Each is deleted when its chunk confirms or refutes it.

- **OBS leftovers**: `GenericEventStream` retries every second with no backoff and logs each attempt (now BH-OBS-19); multi-endpoint Zigbee2MQTT devices never decode `state_l1`-style keys (BH-IMPN-7 now skips such devices at import); Zigbee2MQTT devices that publish only hue and saturation never produce xy; a failed `subscribe_events` result on the Home Assistant websocket leaves the remaining subscriptions unsent (`home_assistant_event_stream/connection.ex:94-95`).
- **Restart of single processes (from X-BOOT, unproven, all low)**: after a `DesiredState` restart, revisions restart from zero while the executor keeps pre-restart revision numbers, so stale recovery may skip a light as already dispatched (`executor/convergence.ex:155-166`); a `Control.State` restart re-reads Hue, Home Assistant, and Zigbee2MQTT but not Caseta (`control/state.ex:183-189`); boot runs every bootstrap twice, concurrently (`state.ex:47,93-95` and `import_refresh.ex:116-138`); the endpoint binds IPv6-any (`config/runtime.exs:122`), which may fail on a host with IPv6 disabled. Not walked: restarts of the HomeKit bridge, PubSub, the export, the event-stream managers, and the token provider.
- **Old light-state rows (from X-BOOT, unproven)**: light-state rows written before 2026-04-15, when `config` became a typed embed, may be unreadable if the older code ever stored a float or a value outside today's enums; such a row in an active scene is BH-CIR-2's loop. Only a database from before that date can hold one.
- **BRG (hardware only)**: a Hue on/off plug sent `bri` may answer with an error entry that `hue_client.ex:35-38` logs as a rejection although `on` succeeded; saturated colors outside a bulb's gamut may never satisfy the xy tolerance.
- **SCN / PIC**: deleting an Area nilifies `area_id` on its lights, groups, and Picos. (The HomeKit half of this lead is settled: an Area rename changes nothing HomeKit publishes, and the Area delete gap is recorded under BH-IMPR-6.)
- **API leftovers (low, unproven)**: the adapter's `fetch` has no timeout (`mcp/src/api_client.ts:171-175`); `toolResult` drops `error.details` (`mcp/src/index.ts:232-237`); the trace `entity_kind` filter accepts only `light` and `group` although the API records `scene` and `area` events (`traces_controller.ex:63-66`).

### Audit Notes Without Tests

Observations from the audits of the three fix runs (2026-11-30 and 2026-12-01) and the checks of the whole branch (2026-12-02) that have no failing test. They are not approved for fixing. Each is deleted when it becomes a finding, is fixed in passing with a note in the receipt, or is refuted.

- BH-HK-1: while the HAP server cannot start, the bridge retries from the pairing watchdog every 5 seconds forever, with no back-off (`lib/hueworks/homekit/bridge.ex:15`, `:131-140`, `:163`). For an unpaired bridge the vendored `hap` library prints the setup code and QR block on each attempt (seen in the first reviewer's probe output, 45 "Manual Setup Code" blocks in one run), which fills the log and repeats the pairing code there.
- BH-SCN-8: `PresenceInputs.delete_input/1` refuses the delete for any scene that has a follow row for the input (`lib/hueworks/presence_inputs.ex:94-107`), including a row for a light the scene no longer applies to. By reading; re-saving the scene clears the stale row and the delete then succeeds.
- Stale initial-import tab (BH-WEB3-4, 0b89429): a second initial-import tab applied after the first is now refused with "The review is out of date for light 2", which is correct, but `BridgeSetupLive` never rebuilds its review and still shows "Apply Initial Import", so every further press fails the same way until the operator leaves the page. Probe `probes/d/web3_4_liveview_probe_test.exs`; low.
- Wording after "Same light": the button reads "Apply Safe Refresh" (`bridge_reimport_live.html.heex:364-366`) when the only choice is a "Same light" identity rewrite, and the notice says "0 automatically refreshed" (`bridge_reimport_live.ex:309`) because `transaction_summary/3` counts neither; by reading.
- `ReimportReview.build/7` (`reimport_review.ex:26`) takes an `_areas` seventh argument it never uses, and both callers pass it; dead parameter left after BH-IMPR-1 (a12677a); by reading.
- BH-IMPR-7 (72daaf8) added "Pico: device / control group" lines for groups and "Pico button" lines for lights, but its test covers only a light in a control group; the group and button lines have no test. "Same group" from BH-IMPR-2 (811245f) has no test either.
- BH-IMPF-8's advice in `lib/hueworks_app/z2m/snapshot.ex:116-119` ("Check the broker host and port, then retry.") is also shown when the broker was reached and refused the login, because the snapshot only knows the connection never came up. Tortoise does not pass the connect reason to the handler; if a refused login becomes distinguishable (BH-OBS-1), the advice should mention credentials.
- A failed Home Assistant connect during import is reported as "no match of right hand side value: {:error, ...}", because `with_client/4` in `lib/hueworks/import/fetch/home_assistant.ex:141` matches `{:ok, pid} = connect_client(...)` and the pipeline rescues the `MatchError` into its message (by reading). It predates the bug-hunt fixes.
- `lib/hueworks_web/live/external_scene_config_live.ex:43` shows a failed Home Assistant scene sync with `put_notice(:error, inspect(reason))`, so a string reason is shown in quotes and a tuple reason as an Elixir term (by reading). It predates the bug-hunt fixes.
- A leftover `:connecting` status with no client makes a publish wait for ever. `Hueworks.Mqtt.Publish.connecting?/1` (`lib/hueworks/mqtt/publish.ex:22-26`) ignores the status when no process holds the name, so the call goes to `Tortoise.publish/4`, which waits with an `:infinity` timeout on a `:connecting` status (`deps/tortoise/lib/tortoise.ex:267-269`, `connection.ex:339-348`); the status is left behind when the supervisor kills a client that was still connecting. A probe shows the wait. Not reachable in normal operation: a new client with the same ID resets the status at once, and the export publishes with no client only if starting the replacement failed.
- Tombstones for scenes, Area selectors, and Presence Inputs published while the client is still connecting are dropped (`Export.Connection.publish/4` treats `:not_connected` as success), and the full sync on connect publishes only what exists, so a removal made in that window stays in Home Assistant. `README.md` already tells the user to delete such an entity by hand; by reading, the same holds for lights and groups.
- A whole-number color coordinate with more than 308 digits stops the exporter: `normalize_xy_value/1` at `lib/hueworks/home_assistant/export/messages/state.ex:198-204` divides the integer by 1, which raises `ArithmeticError` for a value too large for a float. The supervisor restarts the exporter. Seen in a probe; only a hand-written payload can carry such a number.
- The handler keeps a `subscriptions` list and a `subscribed?` flag that nothing reads since BH-HAX-15's fix stopped the handler subscribing (`lib/hueworks/home_assistant/export/handler.ex:15-26`, `:39`). Removing them changes `test/hueworks/home_assistant_export_handler_test.exs`, which pins both.
- Bridge room names longer than 120 characters: `lib/hueworks/import/areas.ex:48-50` cuts a new Area's name to 120 characters, and `existing_area/2` then reuses any Area with that cut name. Two different rooms whose names share their first 120 characters therefore merge into one Area on import (probe output: three different long names all mapped to Area 4).
- MQTT broker hosts: `lib/hueworks/schemas/app_setting.ex:132-141` refuses `/`, whitespace, and `<no colon>:<digits>` as BH-WEB4-5 specified, but still accepts forms that can never connect: `broker.test:` (trailing colon), `[::1]:1883`, `user@broker.test`, `broker.test?x=1`, and `mqtt:broker`. A bracketed IPv6 literal with a port is the one the implementer also noted.
- A rejected Home Assistant token during an import fetch: when `TokenProvider.refresh/1` answers `{:error, :reauthorization_required}`, `connect_client/3` returns it and `lib/hueworks/import/fetch/home_assistant.ex:141` (`{:ok, pid} = connect_client(...)`) raises `MatchError`. The import page shows "no match of right hand side value: {:error, :reauthorization_required}" instead of a sentence. The client is closed (BH-WEB3-9 holds). This is the Home Assistant counterpart BH-WEB3-8 notes by reading.
- Entities search `area_id`: `lib/hueworks_web/controllers/api/entities_controller.ex:63-72` keeps its own `parse_optional_id/2` without the 64-bit cap that BH-API-3 put in `HueworksWeb.Api.Id.parse/1`. So `?area_id=9223372036854775808` answers 200 with no results, while `area_id=0` answers 400. It does not crash, because the filter runs in memory.
- An out-of-range path ID is answered 400 "Light ID must be an integer." (and likewise for the other routes). The value is an integer, just too large, so "must be a positive integer that names a record" would be accurate.
- The origin check refuses `http://hueworks.local.` with a trailing dot: the host is compared with `String.ends_with?(host, ".local")` after lowercasing only (`lib/hueworks_web/origin_check.ex:26-28`). Such a page loads, but its live socket is refused.
- A `PHX_HOST` that includes a port (`hueworks.home:4000`) never equals a parsed origin host, so that configured host is never accepted. That is an operator misconfiguration, but neither the boot nor the check reports it.
- Origin check residual risk: a script running on another web app on the LAN (an XSS on a router, NAS, or Home Assistant page) now passes the live socket's origin check, where Phoenix's default check, which accepts only the configured host, refused it. To act, that script would still need a signed `phx-session` token from a HueWorks page it cannot read cross-origin, and the SameSite=Lax session cookie, which a cross-site WebSocket request does not carry. DNS rebinding stays refused, because the Origin carries the attacker's name. Requests with no Origin header are accepted, as before (Phoenix default).
- `HomeKit.ValueCache`'s writers (`put`, `reconcile`, `invalidate*`, `clear*`, `lib/hueworks/homekit/value_cache.ex:37-110`) still use bare ETS in the caller's process. BH-BOOT-3 covered readers only, so `HomeKit.Bridge` raises on the next state report while `ValueCache` is down (`homekit/bridge.ex:86`). By reading.
- `AreaSnapshot` loads each group's whole `metadata` on every plan, including Zigbee2MQTT's `"raw"` (`lib/hueworks/control/area_snapshot.ex:65`). A group imported before BH-CTL-2 has no `unresolved_members` key and counts as complete until its next reimport. By reading.
- `Lights.update_display_name/2` and `Lights.update_link/2` clear a light's Kelvin calibration when their attrs omit the Kelvin fields, because `normalize_kelvin_attrs` uses `Map.update(..., nil, ...)`. Shown by a probe (a rename left both actual bounds nil). No caller sends such attrs today; the editor sends the whole form. It predates the fix run.
- A failed space sync during a guided-setup inventory refresh is still reported as "Home Assistant inventory refreshed": `finish_refreshed_inventory/2` discards `AreaDesign.refresh/1`'s result (BH-WEB3-2's note). By reading.
- The default suite takes about 110 seconds, up from 42 before the fix runs, because the bug-hunt tests of fixed findings now run in it. Four of them take 35 seconds between them by waiting out real timeouts: the BH-IMPF-7 token test (15 s, the provider's call timeout), the BH-IMPF-8 broker test (8 s, the snapshot wait), and the two BH-HAX-9 client-replacement tests (6 s each). Each would be short if its timeout could be set from the test.
- Home Assistant rows from before `external_id` existed (a NULL column, with the registry `unique_id` in their metadata) are refreshed by their entity ID whatever the incoming entity's key. When the original device was renamed and a new device took the entity ID, a default reimport gives the row, with its name, Area, and scenes, to the new device and lists the original as New. Shown by a reviewer's probe. `materialize_test.exs` "reimport preserve action refreshes existing imported metadata" pins the refresh by entity ID, so changing it is a decision and not a fix (BH-IMPR-12's note).
- The export's `:retry_connection` message carries no token. One already queued when a reload cancels its timer clears the newer timer's reference when it is handled (`lib/hueworks/home_assistant/export.ex:238-246`); if client starts then keep failing at once, two retry chains run. By reading; it needs `Connection.start/5` to fail synchronously, which a broker being down does not cause.
- The hold BH-HAX-17's fix applies after a reconnect relies on the replay reaching the export before the result of the export's own subscription. The two come from different Tortoise processes. The fix run said so; it is a real-broker check in `03-manual-checks.md`.
- BH-PAR-4: for a group of which only some members are covered by an active scene, the API's reply reports the color it was sent, which only part of the group took. By reading.
- BH-IMPF-15: a failed `set_socket_opts` in the Caseta fetch raises `ConnectionTest.Message.transport(:caseta, host, reason)`, whose generic clause still appends `Details: <inspect(reason)>` (`lib/hueworks/import/fetch/caseta.ex:32-35`, `lib/hueworks/connection_test/message.ex:18-20`). By reading; rare.
- BH-IMPF-14: an HTTP 200 reply to the Hue connection test that is a JSON array still reads as "answered with an error". By reading.
- BH-WEB2-10: for a bridge room whose name an Area shows (under another stored name), the reimport review still says "Create area" while apply joins that Area, since `ReimportPlan.build_area_plan/2` matches on the stored name only. No light moves. By reading.
- BH-MIG-3: the foreign keys groups pass to `ForeignKeys.write/3` omit `parent_group_id` and `bridge_id`, and lights and Pico devices omit `bridge_id`. A stale one of those is answered with the `:record` error ("refers to a row that no longer exists") instead of naming the field. By reading.
- BH-CFG-8's residual (a failed upgrade, the old version run for a while, then a retry that reuses the failed run's snapshot) is closed for every version that has the marker: `Release.migrate_with_backup/1` removes the marker whenever the migrator returns, also when nothing was pending (`lib/hueworks/release.ex:25-28`), so the old version's own start clears it. It remains only for a roll-back to a build from before `bf5d256`. By reading.
- Credo (`mix credo`) reports 174 issues on the branch against 160 on `master`: 28 new and 14 gone, counted by check, file, and function. None of the new ones is a warning; the one warning (`test/hueworks/import_json_edge_cases_test.exs:61`, `length/1` compared with zero) was on `master`. New under `lib/`: 15 of nesting depth, 2 of `cond` with two branches, 2 of `Enum.filter` twice in a row, 1 of cyclomatic complexity (`HomeKit.Identity.create`), 1 of `Enum.map` into `Enum.join` (`SceneEditorLive.saved_notice`). Credo was not a gate before the hunt and is not one now.
- Dialyzer reports 45 warnings on the branch against 43 on `master`; 27 of both are the Mix tasks under `lib/mix/tasks`, because Mix is not in the PLT. New on the branch, none of which changes what runs: the `@spec` of `StateParser.color_from_z2m_attrs/2` says `entity_map()` while the default argument is `nil` (`lib/hueworks/control/state_parser.ex:150-151`; the `nil` path is handled and tested); the catch-all clause of `dispatch_light_command/6` is unreachable (`lib/hueworks/home_assistant/export/router.ex:64`); and `requested_light_ids || action_light_ids` never sees `nil` (`lib/hueworks_app/control/executor/convergence.ex:129`). Gone on the branch: two in `scene_editor_live.ex`. With Erlang/OTP 29, `mix dialyzer` in dialyxir 1.4.7 stops with `{:error, :unknown_warning, :exact_compare}` while printing; `mix dialyzer --format dialyzer` prints the list.
- Five comments under `lib/` name a finding by its ID (`homekit/identity.ex:66` BH-HK-9, `picos/actions.ex:174` BH-PIC-3, `hueworks_web/live/config/general_config_live.ex:87` BH-WEB4-7 and `:245` BH-CFG-7, `hueworks_web/live/lights_live/actions.ex:219` BH-SCN-5). Those entries now exist only in the history of `01-findings.md`. Four of the comments explain themselves without the ID; the one in `picos/actions.ex` uses it to say when ("a row bound before BH-PIC-3").
- Two default tests fail now and then and pass when rerun. `test/hueworks/control_state_test.exs:92` and `test/hueworks/control_runtime_diagnostics_test.exs:105` both wait 100 ms for a bootstrap process to report; the second fix run saw them fail three times between them in about fifty full runs, and the second failed once in the five full runs of BH-EXE-2's audit. A third is explained and corrected: `test/hueworks/control_executor_queue_test.exs`, "a rejected bridge response is dropped while a busy one is retried", failed with `FunctionClauseError ... anonymous fn([])` because the executor's own tick, which `enqueue/2` schedules, could send the second action before the test's forced tick sent it again, and the dispatch stub had two scripted results. The stub now goes on answering "busy". "tick reply reports remaining pending work for same-bridge queue" in the same file lost the same race once its fake clock had passed the pacing interval, and failed once in BH-EXE-2's fix run; it now moves the clock by less than the interval. Both races were there before BH-EXE-2. Other tests that move a fake clock past the interval and then force a tick were not gone through one by one; the control guardrail suites passed 25 runs in a row afterwards.
- BH-WEB1-9, when the pages' level lock is refreshed. The Lights page does not hear about a scene saved while it is active, and neither page hears about a light moved, disabled, or enabled in another tab or by a reimport. Until the page's Refresh, a reload, or the next active-scene change a card can show a stale lock either way; `ManualControl` still decides per light when a level is sent. By reading (the third fix run's note).
- BH-SCN-10: the HomeKit writer serializes applies by the target's own `area_id` (`Writer.mergeable_index/3`, `dispatch_ready/1`). A group with no Area carries `nil` there, so its writes are ordered among themselves and not against writes to its members' Areas. The same holds for a group whose own Area differs from its members'. By reading.
- BH-IMPR-9: "Delete old light" is withheld when another incoming entity matches the old row; no test covers that. "Delete old group" was run by the auditor's probe (offered, applied, the group deleted, its lights kept, the group New on the next reimport); no test in the suite covers a group.
- BH-IMPR-11: `Import.ApplyError.message/1` still prints `{:missing_expected_external_id, ...}` as an Elixir term. Only a stale review can produce it now.
- BH-OBS-25: the Home Assistant export's twin (`HomeAssistant.Export.reset_retry_if_proved_good/1`, reset only after `@retry_max_ms` connected) has no test; one would take about 20 seconds at the fixed delays.
- BH-HK-12: `HomeKit.Bridge.maybe_pairing_shell/2` now keeps the full accessory set when the pairing store cannot be read; no test covers that branch. `maybe_schedule_publish_after_pairing/1` still asks `paired?/1`, where a busy store only delays the deferred publish. `AccessoryGraph.count/0` (`lib/hueworks/homekit/accessory_graph.ex:65-74`) still counts the bridge accessory on a paired install with no accessory IDs stored yet, one more than the bridge publishes, before the bridge's first build only. By reading; the third fix run asked whether to fix it, and it is not worth a change of its own.
- BH-SCN-12, as BH-SCN-13 left it: under an active scene, a power command to a group one of whose members no scene can drive (a linked duplicate, or a disabled light that is in no enabled group and is reached through another route) is answered `{:ok, %{}}`, because the scene stores nothing for that light and `ManualControl.display_attrs/2` shows nothing when a member has no entry. The group's card therefore does not change until the bridge reports the new state. A disabled member of an enabled group is driven and is not such a light. `ValueStore.wakes_a_light?/1` for such a group in HomeKit was read and not tested.
- BH-EXE-2: `Executor.enqueue/2` answers `{:error, :executor_unavailable}` when the executor is not running or does not answer within five seconds, and `Apply.enqueue_plan/2` (`lib/hueworks/control/apply.ex:112`) discards the result, as the design note decided. In that case every entry point reports success for a command whose desired state was committed and which was never queued. For HomeKit this takes the place of a failure the writer could see: the call used to exit in the write's task, and the writer invalidated its cached value (`lib/hueworks_app/homekit/writer.ex`, the `:DOWN` clause); now it acknowledges the write, and the correction comes when the cached value expires (by reading). `test/hueworks/homekit_regression_test.exs`, "an executor timeout preserves other already accepted HomeKit writes", goes through this path now and prints the `executor_enqueue_failed` warning. The case is much rarer than before the fix: a bridge request no longer holds the executor, and `tick/2`, which does, is called by tests only.
- BH-EXE-2: `Executor.stats/1` is answered only when no request is in flight. A caller with the default five-second call timeout exits when a bridge takes longer than that to answer; before the fix the same call waited behind the dispatch itself. `HardwareSmoke.wait_for_executor_idle!/3` (`lib/hueworks/hardware_smoke.ex:320`) is the only caller under `lib/`. A caller that gave up stays in `stats_waiters` until the next reply, which nothing reads.
- BH-EXE-2, a bridge that does not answer: the backoff is counted from the send (250, 500, and 1000 ms by default), so a request that takes longer than that to fail is sent again as soon as it fails, and each queued command is sent four times before `executor_retry_exhausted` drops it. The same held before the fix; now it occupies that bridge's queue only. How long such a queue takes to drain was not measured. While a request is in flight and its bridge's queue is not empty, the executor's timer fires at that bridge's pacing interval and sends nothing. By reading.
- BH-EXE-2: a dispatch function that returns anything other than `:ok`, `{:ok, %DispatchReceipt{}}`, or `{:error, _}` still stops the executor, with a `FunctionClauseError` in `normalize_dispatch_result/1`, raised now where the result is handled (`finish_dispatch/4`). The Leave-Alone note on `Control.Light` and `Control.Group` says why no such return is reachable. A raise inside the dispatch function is now a retried failure and no longer stops the executor. By reading.
- BH-EXE-2: an enqueue with mode `:replace` empties a bridge's queue and leaves its request in flight alone; if that request fails it is requeued behind the replacement, unless the replacement holds an action for the same target. Nothing under `lib/` enqueues with `:replace`. By reading.
- Fourteen test files still open with a moduledoc that says "Failing reproductions for open findings ... Excluded from the default run" (`git grep -l 'Failing reproductions' -- test`). No test carries the `bug_hunt` tag any more, so every test in them runs in the default suite.
- BH-WEB2-13: a light deleted while the scene editor is open is named "Light <id>" in the save notice, which says it is "now in another Area". The editor's recomputing of the "Inactive" marks when the builder changes has no test. By reading.

### Leave-Alone

Behaviors examined and judged intentional, so they are not re-litigated.

- A sunrise or sunset that does not exist astronomically is a calculation failure and lights hold their state (`docs/circadian-timing.md`). That stands when no bound covers the missing event. When one does, the bound is used; that is BH-CIR-4.
- `Lights.update_link/2` and the binary form of `update_display_name/2` would clear calibration through `Map.update/4`'s default, but nothing in `lib/` calls them with partial attrs: the Lights editor always submits the whole form, and `save_display_name` is not wired to any template.
- `Scenes.LightStates.update/2` is only called with atom-keyed attrs, so its redundant merge cannot produce a mixed-key map.
- Caseta `%{power: :on}` without a brightness encodes level 100; pinned by `test/hueworks/control_caseta_dispatch_test.exs`.
- A Pico control group that holds a light since deleted or moved out of the Pico's Area refuses every save with "Control group targets must stay in the Pico area." The stale entry shows as an "Unknown light" chip with a Remove button, and removing it unblocks the save; presses keep working for the remaining lights.
- A Caseta device ID reused for a different Pico updates the row in place and inherits its configuration. The light form of this is BH-IMPR-2, where the reimport review asks. Pico sync has no review step, so this stays.
- Un-publishing a Home Assistant entity clears its discovery and attributes but leaves a retained placeholder ("None", "Manual", or a null state) on its state topic. `test/hueworks/home_assistant_export_test.exs:1327-1330` pins the placeholder.
- In the scene builder, switching a component from Custom to a saved light state and back resets the Custom values. The dropdown replaces the component's state; it is not a toggle.
- Turning the AI API off and on again brings the same token back, and rotation is refused while it is off (`app_settings.ex:98-118`). The README names rotation, done while enabled, as the way to revoke.
- With the executor disabled or `HUEWORKS_RUNTIME_IO_DISABLED=true`, API writes still answer 200 with a planned action count. The README documents that mode as verification-only and `/health` reports it; `api_controller_test.exs:169-198` runs that way. The Lights page shows no verification-mode warning where the Control page does; same judgment.
- `Control.Light` and `Control.Group` wrap dispatch in `with ... else` clauses that handle only `{:error, _}` and `:ignore`. Every credential, payload, and client function they call was checked and returns only its success shape, `{:error, _}`, or `:ignore`, so no `WithClauseError` is reachable.
- `Z2MClient.publish/3` calls `Tortoise.publish/4` with no timeout, the same call as BH-HAX-7, but only after `ensure_connection/2` has confirmed a live socket within 50 ms. A hang needs the broker to drop in the instant between those two calls and ends when it reconnects. The BH-HAX-7 fix should still pass a timeout here for consistency.
- Activating the scene that is already active starts clean: it clears manual power overrides, so a light switched off by hand comes back on (Ian, 2026-11-29; `lib/hueworks/active_scenes.ex:38-46`, `test/hueworks/scenes_components_test.exs:758`). A second press of a scene button is how a room is put back. An automation that re-selects the current scene undoes manual offs, and that is the automation's to avoid.
- A manual on or off for a Follow Presence light outranks its Presence Input until the scene is activated again, the same as for a Default On or Default Off light (Ian, 2026-11-29). The auditor ran both directions: after a manual off the light stays off through vacancy and the next occupancy, and after a manual on it stays on through vacancy. The override is in `active_scenes.power_overrides`; `PowerPolicy.overridable?/1` lists `:follow_presence`.
- A scene, light, group, or Presence Input that is deleted, disabled, or un-exported while the MQTT client is disconnected is never tombstoned, so Home Assistant keeps the entity and shows it as available (`home_assistant/export/connection.ex:59-70`, `lifecycle/sync_dispatch.ex:101-118`; by reading, not run). Ian accepted this for the release on 2026-11-29: the entity is removed by hand in Home Assistant. BH-HAX-16 makes such an entity inert. A sweep of HueWorks' own retained discovery messages on connect would be the fix if this is revisited.
- Large per-curve offsets can make the event order invalid on some dates only; the editor checks today's date and the runtime holds state on the others. Documented under "Validation And Failures".
- Changing the Home Assistant export's broker host or port does not remove what HueWorks published on the old broker (Ian, 2026-12-01; `lib/hueworks/home_assistant/export/lifecycle/config_transition.ex`, `maybe_unpublish_removed_entities/3`). A changed discovery prefix does, since BH-HAX-14. A new address is often the same broker under another name, and removing there would take every exported entity out of Home Assistant and add it again. On a broker that really is different, the old client's last-will marks the entities unavailable, and the operator deletes them in Home Assistant by hand, as the README says for removals made while a broker was unreachable.
- In guided setup, the "Create a matching Area" card ("Create and use") refuses a name an existing Area already has, with "HueWorks Area not created: name has already been taken.", and maps nothing (Ian, 2026-12-01; `lib/hueworks/onboarding/area_design.ex`, `create_and_map_space/4`). The two Floor buttons reuse an Area of that name since BH-WEB2-9, because they handle many Areas at once and cannot stop for each one. The card beside this one, "Use an existing Area", maps the Home Assistant Area to an Area the operator picks. A button named "Create" that quietly joined an Area which already holds lights would surprise.
- A disabled light in an enabled group is in use, with a scene active or not (BH-SCN-13; Ian, 2026-12-03: most of his bulbs are disabled and he controls them through enabled groups). With no scene active a level sent to its group is stored and dispatched for it (`lib/hueworks/lights/manual_control.ex`, `partition_by_area/1`; `lib/hueworks/control/area_snapshot.ex`, `load/1`; the auditor's probe, 2026-12-01); with a scene active the scene drives it and owns its level. This was question Q-SCN-1, which the auditor put to Ian on 2026-12-02 as a rare case; his answer then ("isn't a problem that I expect to hit") was to that framing and is withdrawn. Left as it is: a disabled light in no enabled group is driven by no scene (Ian, 2026-11-29, BH-WEB2-6) and stays locked under an active scene. Before the hunt such a light was still driven when an old scene row named it.
- A disabled light's own state is not subscribed to on three sources: the Caseta and Home Assistant event streams and the Zigbee2MQTT topology select lights with `enabled == true` (`lib/hueworks_app/subscription/caseta_event_stream/connection.ex`, `lib/hueworks_app/subscription/home_assistant_event_stream/connection.ex`, `lib/hueworks/control/z2m_topology.ex:14`). The filters are older than the hunt (present at `147c0ae`) and BH-SCN-13 did not touch them. So a disabled bulb driven through its enabled group may have no observed state of its own from those sources; what that does to the group's card and to convergence was read by the BH-SCN-13 implementer and not run. Ian's house has always run this way.
