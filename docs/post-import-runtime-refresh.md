# Post-Import Runtime Refresh

## Boundary And Ownership

`Hueworks.Import.apply_review/4` owns the transaction for both initial import and
manual reimport. After commit it emits `{:bridge_import_applied, bridge_id}` on
the domain-events topic. A failed or rolled-back review emits no refresh event.
Calling this workflow inside another transaction returns
`{:error, :nested_import_transaction}` rather than publishing before that caller
has committed. The standalone materialization path owns its own transaction
and uses the same post-commit boundary.

After commit, removed exports are cleared before the import event is sent.
Home Assistant refreshes discovery for the affected bridge. HomeKit checks
the exposed graph and keeps existing sessions when the graph is unchanged.

`Hueworks.Control.ImportRefresh` handles the event independently of the importing
LiveView. Navigating away does not cancel refresh, and an unavailable bridge does
not make a committed import fail. `BridgeRefresh` reloads the bridge from the
database, refreshes its connection indexes, then reads physical observations.

An HA group can include lights controlled through other bridges. Member
readings come from those native lights, not their hidden HA copies. Catalog
changes invalidate the observation indexes of the affected bridge and the
bridges sharing its groups, using both the old and new memberships. This
only happens on commit. Unrelated snapshots remain valid.

Calibration edits are not imports. They invalidate the affected bridge's local
observation index before sending any changed colors. HA and Z2M decoders check
that index version before handling a report. Open control pages use the
`{:bridge_calibration_changed, bridge_id}` notification to refresh slider bounds.
See [Extended-Warm Profiles](extended-warm-profiles.md).

The refresh does not alter desired state, issue lighting control commands,
reactivate scenes, or claim a light has converged without an observation. Group
reports do not become invented individual-light readings. Ordinary `control_state`
notifications update existing UI and export consumers; API readers see the same
state store. A newly imported light's **actual** state may differ from the active
scene until the normal control pipeline applies intent.

## Transport Behavior

- Hue reloads source-ID and group-membership maps in the existing SSE connection,
  then reads individual `/lights` and aggregate `/groups` snapshots.
- Home Assistant acknowledges an in-place websocket index refresh, preserving its
  authentication and subscription state, then reads `/api/states`.
- Caseta reloads zone and Pico indexes, subscribes newly discovered buttons, and
  reads `/zone/status` over a short-lived LEAP connection.
- Z2M replaces only the affected supervised MQTT client, retaining its client ID.
  Replacement waits for Tortoise's old handler subtree to stop so the library
  cannot reuse stale indexes. A task-owned temporary MQTT supervisor handles
  read-only `/get` hydration and is torn down on completion, error, or task exit.

Snapshot requests capture opaque observation versions before I/O. State accepts
their results only if no newer observation has arrived for that entity. The
compare-and-write is serialized in the State server and does not depend on wall
clock precision. Superseded snapshots publish nothing and do not overwrite live
stream updates. Empty/unrecognized payloads do not count as physical observations.
A direct group reading has its own version, independent of the members.
A live bulb event cannot discard a pending direct group reading. Conversely,
a live group event supersedes the snapshot's group report but does not
prevent accepted bulbs from filling gaps. Recalculate each affected group
once from current members, giving direct readings precedence field by field.
Even a snapshot containing only a group report fills gaps from already observed
members on other bridges. If a newer group report wins and the snapshot supplied
no new member readings, it publishes nothing.

For Hue v1, `state.any_on` reports group power. The `action` object remembers
a command, not an observation. If a brightness change was missed during a
disconnect, the last direct group level can therefore disagree with every
bulb even after a successful refresh. Members fill absent fields, not fields
the group has reported previously. A new `grouped_light` level corrects it.
When diagnosing this, compare `bridge_reported_state` and `member_derived_state`
in the group API. The timestamp `bridge_reported_at` describes the latest
group report, not the age of every field in it.

## Scheduling And Recovery

One refresh task runs per bridge; different bridges can refresh concurrently.
Imports arriving during a refresh coalesce into a follow-up pass over the newest
database model. A new import cancels a pending retry and requests a fresh pass.

Manual physical refresh and stream recovery use the same coordinator but only
read observations. They do not refresh subscription indexes or replace connections.
Hue requests a snapshot on successful SSE connection and HA when the server
accepts `state_changed`. Caseta already reads zone status on its live connection.

Z2M's first subscription can join the import that created it: the import's
temporary reader waits for its own subscription before publishing any `/get`
requests. After a disconnect, trigger catch-up on connection rather than on
subscription. Tortoise restores the subscription if necessary, but a broker
that remembers the session sends no new subscription acknowledgment.

A manual request joins a read in progress. If a stream reconnects during
a read, the coordinator schedules one follow-up read to cover the gap before
subscription. A pending import takes priority, including when waiting to retry.
If the physical-state store restarts alone, it requests fresh observations rather
than relying on reads that might have already written to the lost tables.

Tasks have a 30-second deadline. Failures retry with exponential delays from one
second up to 30 seconds, with no change to the applied import status. A task crash
does not crash the coordinator. The coordinator and its task supervisor share a
`one_for_all` subtree so a coordinator restart cannot leave competing orphan tasks.
At startup or coordinator restart, enabled imported bridges are refreshed
from the committed database, recovering missed notifications without an outbox or
replaying configuration changes. The coordinator owns startup reads; the state
store does not run a separate bootstrap loop.

Deleted or disabled bridges are skipped. `HUEWORKS_RUNTIME_IO_DISABLED` omits the
automatic worker and prevents ad hoc refresh and hydration from contacting bridges.
Tests disable automatic startup with `:import_refresh_enabled` and explicitly
start supervised workers against controlled transports when needed.

## Diagnostics

From an attached release console:

```elixir
Hueworks.Control.ImportRefresh.status(bridge_id)
```

The status is `nil` before a bridge has been processed, or a map with `state`,
`attempt`, `error`, and `updated_at`. States are `:refreshing`, `:ready`, `:retrying`,
`:skipped`, and `:disabled`. This status is ephemeral, not an import audit record.
`:ready` means the requested pass completed. It is not a continuous connection
health check or proof that all hardware matches desired intent or supplied readings.

Subscribers to `"bridge_runtime_refresh"` receive
`{:bridge_runtime_refresh, bridge_id, status}`. Retry warnings include the bridge
ID, attempt, bounded error category, and delay, never credentials or response bodies.
An explicit retry can use the same domain event:

```elixir
Hueworks.DomainEvents.bridge_import_applied(bridge_id)
```

## Validation

Regression coverage exercises the public initial-import/reimport boundary,
rollback, identity changes, live group membership, API/state publication, preserved
intent, planner no-op after hydration, all four transports, stale snapshot races,
I/O-disabled mode, coalescing, retry, task timeout, shutdown, and restart recovery.
A loopback MQTT broker exercises real Tortoise connection replacement and event
delivery, including a deliberately slow old handler subtree.

Real-house acceptance remains in the
[hardware checklist](../planning/post-import-runtime-refresh.md). It is not
substituted by mocked snapshots or the loopback broker.
