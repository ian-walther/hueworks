# Solar Bounds Follow-Up Validation

Current household configuration, HA scheduling behavior, verification evidence,
and rollback procedure are in [Household Solar Timing](../docs/household-solar-rollout.md).
The application/MQTT contract is in [Circadian Timing](../docs/circadian-timing.md).

## Ordinary Household Observation

- Observe a natural evening transition while Main Floor is All Auto: Main Floor
  should enter Evening Auto and Foyer Evening at the bounded sunset.
- Confirm the inherited ramps feel right during ordinary use. Tune through
  global bounds or explicit local overrides without changing unrelated profiles.

## Controlled Recovery Tests

These tests temporarily interrupt the export connection. Schedule them separately
from normal lighting use; do not restart the broker or HA just to clear this list.

- Verify reconnect rotates the command session while preserving entity IDs and
  unique IDs.
- Verify the broker publishes the export's offline last will after an unclean
  disconnect and online after recovery, including a duplicate-client takeover.
- Verify a retained old-session command cannot overwrite newer accepted settings.
  Remove any test retained payload afterward.
- During a planned HA restart, observe same-day missed-transition recovery and
  confirm it does not overwrite deliberate Bright, Manual, Off, or other scenes.

The set/clear/restore path and configuration rollout do not require repeating
these disruptive tests during routine time-bound adjustments.
