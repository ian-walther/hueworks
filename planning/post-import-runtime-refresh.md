# Post-Import Runtime Refresh: Hardware Acceptance

Remaining validation requires real bridges and a production-shaped database. The
implementation contract and diagnostics are in
[the runtime refresh guide](../docs/post-import-runtime-refresh.md).

Do not deploy or change household lighting just to complete this checklist while
the operator is away. No database migration is required for this feature.

## Hue Acceptance

- Take the normal pre-deploy database backup and record the deployed revision.
- Import a new light into an existing bridge group while an area scene is active.
- Confirm the new light, existing members, and bridge group report current physical
  brightness and color temperature without restarting the container. A refresh
  reads the bridge; it does not apply the scene to a newly added light by itself.
- Confirm Home Assistant and HueWorks agree on brightness and color temperature.
- Observe at least two circadian ticks and confirm no convergence retries or
  duplicate group dispatches occur when the hardware already matches intent.
- Confirm individual light changes still update member and derived group state.
- During a controlled SSE interruption, change a group with a known brightness.
  After reconnect, compare its direct and member-derived levels in the group
  API. Check whether Hue emits a new grouped level without another command,
  and how long the previous level remains visible if it does not.
- Reimport an existing bridge and confirm no desired state, scene, Pico config,
  area placement, or export identity changes merely because runtime refresh ran.

## Other Transports And Recovery

- Verify HA, Caseta, and Z2M imports update live observations without an application
  restart. For Caseta, also verify newly imported Pico buttons receive events.
- Verify a Z2M import reconnects only the affected client, sends one `/get` per
  entity, and leaves no temporary clients behind. Test both a broker restart
  and a network interruption that lets the broker resume a session.
- Interrupt each live feed, change a light outside HueWorks, then restore the
  feed without touching that light again. Check that physical state catches up
  across Control, REST, MQTT and HomeKit without a new scene command. Check a
  group with native members and a partial Home Assistant report.
- Switch between two fixed scenes and back before the first fade completes.
  Confirm the last selection wins, including when the original level still
  appears on screen. Check dispatch traces for overlapping group commands and
  retries during the replacement fade.
- With a bridge temporarily unavailable, verify the import remains applied,
  diagnostics report retries, and observations recover once it is available.
- Verify an off light stays reported off, with its last known levels preserved.
- If rollback is needed, redeploy the prior code revision without reverting the
  database. Imports already applied remain durable configuration; rolling back
  this feature does not undo them.
