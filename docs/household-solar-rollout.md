# Household Solar Timing

Verified live on 2026-11-07. These are installation choices, not HueWorks product defaults.
See [Circadian Timing](circadian-timing.md) for the application and MQTT contract.

## Current Configuration

- Timezone: `America/New_York`.
- Global sunset minimum: `18:00:00`.
- Sunrise minimum, sunrise maximum, sunset maximum: blank/unconstrained.
- Both timing override flags are false on these profiles:

| ID | Profile |
| --- | --- |
| 1 | Default Circadian |
| 6 | Default Circadian Very Dim |
| 10 | Warm Circadian |
| 11 | Default Circadian Dim |
| 13 | Default Circadian Extra Warm |
| 14 | 2700K Circadian |

All other stored profile values and scene assignments were preserved. Inherited
timing ignores local fixed times and offsets and uses the default ramp durations.
The older values remain stored for a future return to Override. The shared
profiles intentionally affect rooms across the house, not just Main Floor.

Edit `text.hueworks_sunset_minimum` in HA, or the corresponding setting in
HueWorks General Configuration. `18:30` reads back as `18:30:00`; an empty string
clears a bound. HueWorks remains the authoritative store.

## HA Evening Schedule

Existing automation, ID and actions retained:

- `automation.main_floor_hueworks_evening_auto_at_sunset`
- Unique ID `1780620688779`
- Only while Main Floor is `All Auto`: select `Evening Auto`, then Foyer `Evening`.

New UI-configured Template Helper:

- `binary_sensor.hueworks_evening_due`
- Config entry `01M6V2Q1M9VAXQT1KSKRW9DHX1`
- Hidden, not disabled; no default-dashboard clutter.

The helper evaluates whether today's astronomical sunset, clamped by the global
sunset minimum and maximum, has passed. It uses `sun.sun.next_setting` plus the
local calendar date, so early morning is not mistaken for the preceding evening.
It reads only the two global sunset bounds, not individual profile timing.

Scheduling behavior:

- Bound and sun-state changes recompute immediately; clock reevaluation is once
  per minute. Second-level bounds can therefore run up to a minute late.
- An `on` transition triggers the automation. HA startup, automation reload, and
  Main Floor recovering from `unknown`/`unavailable` to `All Auto` also check it.
- The helper must be `on` and Main Floor must still be `All Auto` at execution.
- Persisted automation `last_triggered` permits at most one scheduled run per
  local date. This date comparison is intentionally templated: it compares
  execution history, not a fixed weekday or one-shot date.
- Moving a bound earlier can immediately perform an unperformed evening transition.
  Moving it later never reverses a scene. Edits/reloads do not repeat today's run.
- Selecting `All Auto` manually is not itself a trigger.
- A restart after today's target can catch up, subject to all guards. Midnight
  resets the due calculation; there is no previous-day catch-up in the morning.
- Blank bounds are unconstrained. Unavailable, unknown, malformed, inverted, or
  missing inputs make the helper unavailable and suppress scheduling.
- There are no long delays, additional scheduling timers, or location changes.

Front/outdoor lights and Office shades remain on actual astronomical events.
Sunrise bounds affect HueWorks inheritance only, not HA scene scheduling.

HA's astronomical sunset and HueWorks' calculation differ slightly (about 31
seconds on the verification date). With the 18:00 minimum binding, both effective
sunsets agree exactly; when unbounded, the original HA sun schedule is retained.

## Verification And Evidence

- MQTT set, accepted-value readback, empty-string clear, and restore passed before
  enabling profile inheritance.
- All six profiles resolve today's sunset to 18:00; a July sample retains natural
  sunset at approximately 20:34.
- Runtime matched preview across 588 half-hour samples: six profiles, two dates,
  49 samples each.
- Twenty schedule-template cases passed in HA's live renderer: summer/winter,
  min/max/equal/blank bounds, unavailable/malformed inputs, midnight, stale sun
  dates, and DST dates. Four daily-run guard cases passed.
- Persisted helper state and availability templates were read back through the
  options-flow API and matched the requested configuration.
- Scene/component digests and active HA scene selections were unchanged.
  Automation ID, actions, and original Main Floor guard were preserved.
- Live automation reload and a manual invocation with conditions enabled both
  stopped at the daytime guard: no scene actions or last_triggered changes.
- HA configuration validation passed. Normal circadian ticks applied all seven
  active scenes with zero failures during the observation window.
- Full local `mix test`: 1455 passed (including one doctest), five skipped.

No forced evening transition, HA restart, broker outage, or retained-command replay
was performed. Those cases are not claimed as live-tested. Remaining observations
are in [the follow-up plan](../planning/global-solar-bounds.md).

Scoped backups and executable verification artifacts on Ian's Mac:
`/Users/ianwalther/Documents/Codex/2026-11-07/solar-bounds-rollout/`.
`before.json` holds pre-rollout configuration/curves; `verified.json` is the final
readback. `helper.json` holds the templates, and the test JSON files hold schedule
and runtime/preview results. These artifacts contain no API credentials.

## Configuration Rollback

1. Restore the original automation from `before.json` through HA's automation API,
   preserving unique ID `1780620688779`.
2. Restore backed-up profile configs through `Hueworks.Scenes.update_light_state/2`.
   Both override flags were true before rollout. Do not raw-write the database.
3. Clear sunset minimum through HA `text.set_value` with an empty value; the other
   three bounds were already blank.
4. Once no automation consumes it, remove the Evening Due helper through HA.
5. Verify readback and ordinary adaptation. No scene activation is required.

Rollback needs neither an application-image reversal nor a database migration
reversal. Preserve newer unrelated edits if rolling back after further changes.
