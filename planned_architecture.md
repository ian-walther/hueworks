# Planned Architecture

This document is a set of guiding principles for future agents and maintainers. It is not a backlog and should not be used to track completed work.

When this document and a planning backlog disagree, treat this document as the higher-level architectural rulebook and update the backlog to match.

## Product Direction

- HueWorks' core value is turning intuitive per-light intent into efficient physical commands, especially for overlapping Zigbee groups. Preserve the planner's freedom to choose those commands. The hardware catalog and editing tools exist to give it accurate inputs.
- External ecosystems such as Home Assistant and HomeKit are optional integration layers.
- Integrations should enter HueWorks through normal control paths rather than bypassing HueWorks scene, desired-state, planner, or executor semantics.
- For users who operate from Home Assistant or HomeKit, the integrated experience should preserve HueWorks' advantages: optimization, predictability, and explainability.

## Core Control Model

### Desired State Is Intent

Desired state represents what HueWorks wants to be true.

Rules:
- Higher-level features should compile down into desired-state transactions.
- Do not introduce a second long-lived target-state plane.
- Do not let UI, Home Assistant, HomeKit, Pico, or scene code dispatch hardware actions directly when an existing desired-state path can represent the intent.
- Manual-control exceptions should be explicit scene semantics, not hidden alternate state ownership.
- Order scene activation, clearing, automatic updates and manual overrides per Area. Read the current owner inside that boundary and keep it through intent commit and enqueue, never through bridge I/O. Do not hold two Areas at once.
- A meta scene is a shortcut, not an owner. For each selected Area, check the current scene inside that same boundary. Skip a match to preserve manual overrides; otherwise use normal scene activation. There is no house-wide active scene or cross-Area transaction.

### Physical State Is Observation

Physical state represents what bridges report right now.

Rules:
- Treat observed state as delayed, incomplete, and sometimes stale.
- Use observed state for comparison, convergence, UI display, and debugging.
- Do not let observed state silently rewrite scene intent or become a second source of truth.
- When observations conflict with desired state, prefer explicit convergence or deactivation policy over implicit mutation.

### Planner Owns Optimization

The planner turns desired-vs-physical diffs and Area topology into bridge actions. Its job is to reduce traffic without changing which physical lights receive which intent.

For example, suppose the bridge offers groups **A+B**, **B+C**, and **A+B+C**. A scene wants A and B at 20% and C off. The planner can use **A+B** even if the author selected A and B separately. It cannot dim **B+C** or **A+B+C** and then try to correct C. If all three later need the same command, **A+B+C** can replace three individual calls. None of these decisions belongs in the saved scene.

Rules:
- Keep group-vs-light optimization below the desired-state boundary.
- Plan across scene components. Two lights with the same effective target may share a command even if they were selected separately. Selecting a group in the editor neither forces that group at dispatch nor restricts the planner to it.
- Rank compatible groups by how many **remaining** targets they cover, then by least overlap with commands already planned. Prefer a single-light command to repeating a group fade for just one remaining bulb. This is a greedy optimization, not an exhaustive search.
- Keep bridge partitioning and capability-aware action selection below the desired-state boundary.
- Do not push Zigbee, Hue, Caseta, Home Assistant, or HomeKit transport quirks into scene or UI code.
- Favor pure planner inputs where practical: snapshot + desired diff + options -> actions.

### Executor Owns Dispatch And Convergence

The executor runs planned actions and handles downstream timing.

Rules:
- Keep queueing, retries, convergence checks, and partial-failure behavior in the executor/control layer.
- Dispatches run outside the executor process, in tasks under the executor's own supervisor, with at most one request in flight per bridge. Accepting a command never waits on a bridge, and one slow or unreachable bridge delays only its own commands.
- Wake for the earliest eligible queued command, accounting for actual dispatch start times, group pacing and retry backoff. An in-flight bridge waits on its worker rather than polling. A persistent transport can reconnect but must never replay a lighting command independently of the executor.
- Upstream callers may choose intent and enqueue policy, but should not own bridge dispatch sequencing.
- Cross-bridge timing and no-popcorning behavior belongs here, not in scene builders or LiveViews.
- Runtime traces should survive crossing queue/executor boundaries.
- Commit each desired-state transaction atomically. Planned actions must carry the desired-state revisions of the snapshot that produced them.
- Never dispatch an action whose covered desired-state revisions are stale. Replan its covered lights from current desired and physical state so group optimization cannot strand an unchanged member or overwrite a newer intent.
- Track expected bridge settlement only as executor-local, per-light dispatch metadata. It must expire or be superseded, never become persisted desired state or a second target-state model.
- A matching observation is not proof that a changed target needs no dispatch while an older write is in flight, waiting to retry, or settling. A lost reply does not mean the bridge ignored the write. Supersede it even on a quick return to the previous scene. An unsent command can simply be discarded. Do not force unchanged intent just because a fade is in progress.
- Do not enqueue a verification retry for a light already covered by a current queued or in-flight action. An acknowledged final retry still owns its fade window, but cannot start another retry.
- Base convergence eligibility on the effective duration actually encoded by the dispatch boundary, not only the caller's requested transition. Recovery must preserve its original operation policy and avoid groups that include lights owned by newer settlements.
- Deliver an explicit Off even when the last observation is already off. After dispatch, a reported Off satisfies the target regardless of remembered level or color. Missing or disagreeing feedback still requires verification and bounded recovery.

## Agent Rules

### Preserve The Pipeline

Future changes should reinforce this flow:

1. upstream input decides intent
2. intent is committed to `DesiredState`
3. planner computes actions from desired state, physical state, and topology
4. executor dispatches actions and checks convergence
5. bridge event streams update physical state

If a feature feels hard to fit into this pipeline, pause and document the tension before creating a parallel path.

### Normalize At Boundaries

Rules:
- Accept loose maps at external boundaries: HTTP params, MQTT payloads, bridge payloads, JSON columns, and imported blobs.
- Convert bounded internal concepts into structs, embedded schemas, or typed domain helpers as early as practical.
- Do not spread mixed atom/string key handling through downstream domain code.
- If multiple modules parse the same vocabulary, extract a boundary module before adding more branches.

### Context APIs Own Persistence Invariants

Rules:
- Treat UI validation and filtered selectors as affordances, not enforcement.
- Enforce topology and persistence invariants in the owning context path so every caller receives the same validation.
- Route specialized update functions through the same validated mutation path instead of maintaining parallel rule copies.
- Commit multi-row topology changes in one database transaction, then run external integration effects only after a successful commit.

### Areas Own Lighting Coordination

HueWorks Areas are authored lighting coordination boundaries. An Area may represent one physical room, several rooms in an open floor plan, or a larger zone whose lights and scenes should behave together.

Rules:
- Keep Areas flat unless recursive composition is separately designed; do not infer hierarchy from names or source topology.
- Treat source-reported rooms, zones, Floors, and Areas as `ExternalSpace` evidence rather than HueWorks ownership.
- Persist each user-reviewed source-space decision separately from source facts: an `ExternalSpaceMapping` selects one HueWorks Area, while an `ExternalSpaceIgnore` records an intentional non-mapping. Many external spaces may map to one Area, while one external space has at most one active decision.
- Use mapped decisions only as placement defaults for newly imported entities. Ignored and unresolved source spaces provide no placement evidence. A source rename, hierarchy change, decision edit, import, or reimport must not silently move existing lights or groups.
- Keep bridge group membership as bridge-owned topology even when it diverges from HueWorks Area placement.

### Keep The Hardware Catalog Complete

Rules:
- Importing a group requires all of its member lights, including members added later. A required new bulb not otherwise selected is included with individual controls hidden. Show its placement and let the user enable it. Preserve settings on existing lights. Unrelated entities remain optional.
- Resolve each physical light once. A linked Home Assistant copy describes the source relationship; it must not become a second control target or make its native light disappear from group controls.
- Never substitute the previous membership or a known subset for the bridge's current group. If a member is unsupported or ambiguous, skip a new group. For an existing group, retain its identity and settings but exclude it from control and optimization until repaired. Explain why, without blocking the rest of the import. An offline bulb is not a membership change.
- Keeping a missing or conflicting group preserves the user's configuration, not permission to use its old bridge address. Retire its membership and ignore reports at that address until reimport confirms the group's identity.

### Keep Scene Assignments Explicit

Rules:
- A scene assigns each relevant light in its Area to exactly one component, with its own power policy and optional Presence Input. A group in the editor is a selection shortcut, not a live subscription to its membership. A group chosen by the planner is never evidence of the author's selection.
- Derive missing assignments from the same eligible lights used for scene application and the scene's saved assignments. Include individually disabled lights in enabled groups. A change in inventory, placement or eligibility can create gaps without a scene edit.
- Guide the user through those gaps after import and from the Area. Catalog accuracy must not depend on finishing scene edits. Do not persist a second checklist, silently edit scenes on reimport, or make the runtime guess what a missing assignment means.
- Let users review and apply assignments for a light across scenes. Copying another light's assignments produces ordinary independent component memberships, policies and Presence Input references, never ongoing inheritance. Preserve unrelated assignments and manual overrides.

### Persist Published Identity

Externally published identity is durable data, not a formatting function.

Rules:
- Generate an external identity once, store the final published value, and reuse it for the life of the record.
- Renames, terminology changes, source-space remaps, and display-name changes must not regenerate published identity.
- Existing identity strings may retain historical vocabulary as opaque data; do not preserve deprecated routes, APIs, topics, or domain models merely because an old identity contains that vocabulary.
- Missing or duplicate persisted identities are integrity errors. Do not silently repair them during ordinary reads or exports.

### Keep Onboarding State-Derived

Guided setup is an orchestration surface over normal HueWorks configuration, not a second configuration model.

Rules:
- Derive setup progress from committed Areas, bridges, imports, scenes, and integration state wherever possible.
- Persist only the selected setup path and explicit completion or dismissal state.
- Home Assistant-assisted setup may use HA inventory to propose native sources and spatial mappings, but HueWorks remains the owner of Areas, placement, scenes, desired state, and control behavior.
- Inventory Home Assistant before native setup when helpful, but materialize native entities before selected HA-only entities so duplicate linking retains its supported direction.
- Keep direct setup fully supported and allow either path to leave for normal configuration without losing completed work.

### Fan Out Integration Effects After Commit

Rules:
- When one committed domain change has multiple optional integration consumers, publish a domain event instead of making the domain mutation depend directly on every integration.
- Broadcast only after persistence succeeds. Subscriber failure must not turn a committed domain mutation into an apparent rollback.
- Keep subscribers independently restartable and safe to refresh from current domain state.
- Synchronous integration effects are acceptable when ordering is part of the domain contract; keep those exceptions explicit and tested.

### Preserve The Runtime And Domain File Split

Rules:
- Keep supervised runtime processes and infrastructure under `lib/hueworks_app`; keep domain/application APIs and pure transformations under `lib/hueworks`.
- Runtime modules may retain the `Hueworks.*` namespace when they implement domain runtime behavior. Reserve `HueworksApp.*` for infrastructure such as the runtime cache.
- Do not move a module based on namespace alone; placement follows whether it owns supervised runtime state or domain behavior.

### Keep Semantics Above Hardware, Hardware Below Semantics

Rules:
- Scene policy, manual power retention, circadian target selection, and presence-input behavior are semantic concerns.
- Bridge command encoding, retry timing, grouped dispatch, convergence, and device capability quirks are hardware/control concerns.
- Refactors should make this boundary clearer, not simply move complexity around.

### Preserve Manual Control Semantics

Rules:
- While a scene is active, manual `power` changes are allowed, but manual brightness and temperature changes are blocked. An `on` that carries a level, sent to a target with a light that is not already on, is applied as a power-on through the scene and its level is dropped; sent only to lights that are already on, it is refused.
- While a scene is active, manual `on` restores the light to the current scene-component state.
- While a scene is active, manual `off` stays sticky within that active scene until a scene is activated. Activating a scene clears manual power overrides, and that includes activating the scene that is already active.
- Scene changes and scene deactivation clear old manual power retention.
- When no scene is active, manual `on` brings a light that is off to the centralized fallback baseline and leaves a light that is already on alone, and manual brightness/temperature/color changes are allowed. A level or color sent to a light that is off switches it on, taking what was not sent from the baseline; sent to a light that is already on, it changes only what was sent. "Already on" means the desired state says `power: :on`, or it says nothing about power and the observed state says on.
- Area power controls select the Area's current drivable lights. Group commands follow each member's own Area and active scene, regardless of the group's placement.
- A scene drives the real lights in its Area that are enabled individually or through at least one usable, enabled, unlinked group. Hiding an individual control must not take that light out of the scene.
- A newly placed, drivable light with no assignment yet follows no-scene rules. Offer the missing assignment for review rather than guessing from group membership.
- Do not confuse a missing assignment with an ineligible light. Linked copies and disabled lights in no usable, enabled group do not receive scene intent and must not unlock manual adjustments for an otherwise scene-owned group.
- UI controls, Pico controls, Home Assistant, HomeKit, and future manual entry points should share the same semantic path even when their target-selection UX differs.

### Separate Group Control From Observation

Rules:
- A group command selects lights; an optimized group dispatch is one possible way to reach them. Neither defines a scene.
- A buffered group write belongs to the members selected when it was accepted. Do not combine writes across a membership change or apply an old write to the replacement group.
- A group may stand in for its members only where it would send each member the same command. Compare temperature commands at the transport’s wire precision, not just desired state, so per-entity extended-warm profiles and calibrations cannot be bypassed; keep using groups wherever the commands match. Before dispatch, check the original membership, completeness, and effective intent against the same snapshot used to send. Never expand stale recovery to newly joined members.
- Verify convergence per light. Never copy a group observation onto members or sibling groups, or overwrite a bridge report with a calculation from members.
- Present one group state across the UI, REST, HomeKit and MQTT. For every bridge, the last direct group reading wins for each field it supplies, regardless of whether a member reports before or after it. Use members only to fill gaps. Treat white temperature and XY as alternative representations of one color, not independent fields.
- Keep the direct report and its timestamp separate from the member calculation for diagnostics. A member update must not refresh that timestamp. A last command (such as Hue v1 `action`) or an optimistic control response is not a reading. Do not infer a shared color when the members disagree.
- Check snapshot freshness independently for each light and the direct group report. Project from canonical lights even across bridges. A member without a color reading cannot resolve a disagreement between those with readings.
- Recover missed observations after a live feed resumes. Share the per-bridge refresh worker with imports and manual reads; a reconnect must not replace its own stream, replay an import or send a lighting command.
- Do not let group records become a second independent light-state model.
- Do not model trigger-only bridge resources, such as Caseta programmed buttons, as controllable groups. Represent external scene triggers through their integration mapping instead.

### Keep Device Profiles Below Product Semantics

Rules:
- Source/device-specific behavior belongs behind a profile or lower-level control boundary.
- Device profiles may project logical intent into controllable intent, encode bridge commands, decode raw events, and decide practical desired-vs-observed equivalence.
- An entity's extended-warm profile and normal-white calibration decide forward encoding, effective range, and readback together. Load the profile with the entity wherever those are computed; do not mistake an unloaded association for an unassigned profile. Suspend simulation if color or temperature capability is lost, keeping the assignment.
- Hue floor clamping, brightness tolerance, non-temperature light behavior, low-end Z2M warm-white behavior, and Z2M crossover interpretation should not leak upward into scene or UI code.

### Debug At The Control Boundary

Rules:
- Control tracing should be generic, environment-gated, and planner/executor-centric.
- For mixed-bridge reliability bugs, first capture the desired-state diff, planner output, dispatch timing, observed updates, and convergence retries before adding new upstream control concepts.
- Apply lineage or revision tracking is acceptable if it improves causality and convergence decisions, but it must not become a second target-state model.

### Keep The Deployment Boundary Private

HueWorks is a trusted-LAN appliance, not a public web service. Network reachability is deliberately the authorization boundary.

Rules:
- Do not expose HueWorks to the public Internet under any circumstances. Do not port-forward it, publish it through a public tunnel, or place it on a network reachable by untrusted clients.
- Application authentication is intentionally absent. Every client that can reach the web endpoint is trusted to inspect configuration, control devices, upload credentials, and perform confirmed destructive operations.
- Plain HTTP is supported inside the isolated trusted LAN. `PHX_SCHEME=https` describes a private TLS-terminating reverse proxy when one is used; it does not make HueWorks' listener serve TLS.
- CSRF protection, secure browser headers, and WebSocket origin checks remain required defense in depth, but they are not authentication or substitutes for network isolation.
- Any future remote or public-access use case requires a new, system-wide security design before exposure, including authentication, authorization, TLS, session/cookie policy, secret handling, and abuse controls. Do not evolve into that posture incrementally while the private-appliance assumptions remain active.

### Planning Docs Are Forward-Looking

Rules:
- Use `planning/` docs and `hueworks_todo.md` for future work, open decisions, and remaining risks.
- Remove completed items instead of marking them done.
- Keep progress narratives out of planning docs.
- Keep this file stable as an architecture rulebook rather than an implementation checklist.

### Test The Right Boundary

Rules:
- Prefer changing internals beneath stable public surfaces where that keeps the existing suite valuable.
- If a test breaks for an expected architectural reason, first ask whether the assertion belongs higher, lower, or on a different public surface.
- Prefer narrow, evidence-backed structural changes over broad speculative layers.
- Production behavior should continue informing architecture decisions because the app controls real areas, not just fixtures.

## Relationship To Other Docs

- `/Users/ianwalther/code/hueworks/planning/import-resync.md` contains the reimport ownership, safety, and future-extension rules.
- `/Users/ianwalther/code/hueworks/planning/ui-product-quality.md` contains the reusable UI design and verification method.
- `/Users/ianwalther/code/hueworks/docs/ui-style-guide.md` documents the shared CSS vocabulary and form-spacing rules.
- `/Users/ianwalther/code/hueworks/docs/refactoring-guardrails.md` preserves boundary and simplification rules for future refactoring.
- `/Users/ianwalther/code/hueworks/docs/circadian-timing.md` documents effective circadian timing, global bounds, and their Home Assistant contract.
- `/Users/ianwalther/code/hueworks/planning/audit/` contains the reusable auditor/implementer workflow for future bounded audits.
- `/Users/ianwalther/code/hueworks/hueworks_todo.md` contains prioritized future work.

If those docs drift from these principles, update the more specific doc first unless the principle itself is intentionally changing.
