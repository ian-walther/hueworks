# Household audit

Use the [bug ledger](01-household-bugs.md) for behavior and the [cleanup ledger](02-household-cleanup.md) for changes that must not change behavior. Scope starts at `50fb7fa`. The previous hunt's [accepted choices](../bug-hunt/00-plan.md) and the [guardrails](../../docs/refactoring-guardrails.md) apply unless superseded by [the rulebook](../../planned_architecture.md).

**Status:** First cross-repository pass, not a line-by-line signoff. Follow the routes below for remaining depth, particularly reconnect behavior, mobile UI and release operations. Transport and parser review is targeted at the specific messages implicated by the findings. Reproductions are local, not a claim that these incidents happened in the house.

## Where to start

Order by the consequence of getting the wrong answer. Each row is a separate change boundary; the two scene races need one design. The rule names refer to [Planned Architecture](../../planned_architecture.md). Keep behavioral fixes separate from deletions unless the obsolete path itself causes the bug.

| Order | Findings | Decision and boundary |
| --- | --- | --- |
| 1 | HH-API-2, then HH-API-1 | Make lookup tell the truth about which group a command can reach. Refuse unsupported direct levels before they can power on a device. Preserve Manual Control Semantics. |
| 2 | HH-SCENE-1, HH-SCENE-2 | Give one Area one ordering rule for activation, polling and overrides. Desired State Is Intent. Do not add more executor retries for stale intent. |
| 3 | HH-AREA-1/2, HH-WEB-2; then HH-AREA-3, HH-IMPORT-3 | Separate the members a button controls from the rows the page shows. Preserve placement on unrelated edits and keep linked duplicates out of cascades. Areas Own Lighting Coordination. CUT-2 and CUT-8 follow. |
| 4 | HH-HUE-1, HH-Z2M-1; HH-EXEC-1 separately | Respect active color mode at the boundary. Preserve dispatch budgets across bursts. These are independent small fixes, not a profile or convergence rewrite. |
| 5 | HH-OBS-1/2/3, CUT-6 before CUT-11 | Establish which state came from members, what disagreement clears and when to recompute. Then separate MQTT state from configuration. Physical State Is Observation. |
| 6 | HH-IMPORT-1/2, then HH-IMPORT-4 | Fan Out Integration Effects After Commit. Refresh exports from committed membership. Separately, carry a deliberate Unassigned decision to the final insert. |
| 7 | HH-BOOT-1; HH-WEB-1 with CUT-14 | Restore the isolated release check before another rehearsal. Keep page reload independent of bridge I/O. |

For a low-risk cleanup in parallel, start with CUT-7 (bookkeeping), CUT-12 (unused scene option) or CUT-18 (impossible branches). CUT-5 belongs **after** the scene ownership change: keep genuine conflict handling distinct from impossible invalid-Area errors. Measure CUT-11 and CUT-16 at the publisher, not by counting lines removed.

## Evidence bar

- Start with a normal operator action, device capability or service lifecycle. Include the shortest sequence, expected result, observed result and user consequence. A forced interleaving must pause real work at a point where the other operation can actually run. No faked database failures, outlandish inputs, live bridges, household data, or counts of lint warnings masquerading as bugs.
- A behavior finding needs a reproducible failing check. `mix test --only bug_hunt` selects the open ExUnit probes; use `mix test --only bug_hunt:HH-AREA-1` for one ID. Keep a passing control nearby. No fixes in the hunt. In the fix pass remove the tag, not the regression, and run the full suite. Use the [auditor](auditor-instructions.md) and [implementer](codex-instructions.md) handoff. Remove resolved items; never recycle IDs.
- A removal needs a call graph or return contract, not an unused-code score. Trace the simplification back up to event handlers, adapters, docs and fixtures. Preserve real failure handling, protocol fallbacks and the ability to inject test transports.
- No product questions disguised as defects. Do not count the intentional trusted-LAN model, explicit limitations, or unrun hardware checks. Do not merge, deploy or adjust a live light as part of this audit.

## Explicitly leave alone

- Disabled individual controls are not a blanket ban on driving members of enabled groups. Likewise, an unplaced group can have placed, controllable members. Do not fix either by globally filtering on `enabled` or the group's Area.
- Sparse reports, full member projections, desired targets and last seen device values are different things. Never fake a fresh observation to settle a UI, and never suppress observation versions to reduce MQTT chatter.
- Keep internal IDs, persisted export IDs, HomeKit pairing and the bridge-only shell. Do not "clean up" pairing by rebuilding identities. Retain malformed-message handling, disconnect recovery, presence deferrals and actual dispatch barriers.
- Keep profile mapping below scene intent. Grouping must still account for different encodings of one Kelvin target. A round trip through the payload and parser is **not** a visual comparison of fixtures; leave physical calibration for the separate observation period.

## Review routes

| Surface | Follow an ordinary operation across these boundaries |
| --- | --- |
| Setup and config | First boot, authorizing a bridge, changing one setting, credential retention, optional integrations, duplicate tabs |
| Import | Discover, choose placement, apply, change membership, rename or replace a bulb, reimport, remove, refresh running indexes |
| Intent | Scene edit, manual and presence overrides, activation vs tick, solar bounds and inheritance, deletion |
| Control | Area vs group, capability projection, queue replacement, overlapping transactions, settlement and convergence |
| Physical devices | Hue, Caseta and Pico, HA and Z2M payloads, bootstrap vs stream reports, disconnect and reconnect |
| Export | MQTT command/echo, HomeKit delayed writes, identity, capability, scene locks and retained publications |
| UI and API | LiveView forms and stale cards, hooks, shared controls, REST and MCP lookup/read/write parity |
| Operations | Release, backup/restore, container, environment, application recovery, maintenance tasks and test contracts |

Use these routes for the next pass, not as coverage claims. Prioritize paths without a tagged probe: reconnect during a home-hub write, a second import with a Pico already configured, presence during a long fade, and a clean restore using the release image. Read each finding's evidence literally. A repository-wide search or passing tests are not an assertion that every path or device was exercised. Only hand-maintained HAP changes and the application interfaces to dependencies are in scope, not an upstream dependency audit.
