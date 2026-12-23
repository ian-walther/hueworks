# Extended-Warm Profiles

Some Home Assistant and Zigbee2MQTT lights can render whites warmer than their native color-temperature channels reach by mixing color instead. HueWorks simulates that band by sending a CIE xy color below a crossover Kelvin and the light's native color temperature at and above it. An extended-warm profile is the named, reusable description of that simulation.

Profiles are configured at `/config/warm-profiles` and assigned from a light's or group's edit dialog on `/lights`. Assignment requires both color and temperature support. If a reimport removes either capability, the assignment stays saved but inactive until support returns. A group assignment sets the group's range; it does not assign a profile to the member lights.

## Parameters

| Parameter | Meaning |
| --- | --- |
| Warmest Kelvin | The start of the simulated band. A device with an even lower native minimum keeps that native range below the band. |
| Crossover Kelvin | Where native white takes over. If the fixture's native minimum is higher, the curve extends to that minimum for this fixture. |
| Warm-end x, y | Color sent at the warmest Kelvin. |
| Crossover x, y | Color the curve reaches just below the crossover. |
| Bend | Added to y at the middle of the band, tapering to zero at both ends. Positive leans green, negative leans magenta/pink. |

With `u` the position of the Kelvin within the band (0 at the warmest end, 1 at the crossover):

```text
x = warm_x + (crossover_x - warm_x) * u
y = warm_y + (crossover_y - warm_y) * u + 4 * bend * u * (1 - u)
```

Both are rounded to six decimals. Validation keeps the band at least 100K wide, the bend within ±0.05, and the warm-end x at least 0.01 above the crossover x. The x drop makes the continuous curve one-to-one. Rounded reports can still represent several temperatures. Every color along the curve, not only the endpoints, must satisfy 0 < x, 0 < y, and x + y < 1 after that rounding; a bend that would carry the middle of the band outside those bounds is rejected rather than clamped. These are bounds on the xy coordinates, not a check against any light's gamut or a color calibration.

Because the crossover color is an independent endpoint, the upper band can be tuned without moving the warm end. The editor compares the edited and saved curves before fitting them to a device. It flags higher native floors, warmer native settings below a band, and inactive assignments. Raising the crossover y moves the upper band away from pink and toward green; the bend reshapes the middle. These are only directions: how a fixture renders a given xy can be judged only by eye on the fixture.

## Starting Values And Migration

New profiles start at 2000K with a 2700K crossover, warm end (0.50625, 0.42875), crossover (0.459, 0.41), and bend 0.016875. These are editable starting points, not a measured calibration. Every profile uses the same equation.

The migration assigns one shared profile per distinct nonempty band already enabled on Home Assistant or Zigbee2MQTT lights and groups. It preserves the configured minimum (default 2000K) and uses the calibrated native minimum as the crossover, or the higher of 2700K and the reported minimum when there is no calibration. Rounding ties can differ by one unit in the sixth decimal of an xy coordinate. Two complete calibration bounds retain their native mapping. A single override now uses the other reported endpoint for both encoding and decoding.

When the lights in a band share one unambiguous manufacturer and model, the profile takes that name (for example, `GLEDOPTO GL-C-008P`). Otherwise it uses the range (for example, `Warm 2000-2700K`). The name has no effect on rendering. Other entities remain unassigned. A fresh installation starts with no profiles.

### Deploying The Migration

- Keep a database snapshot from before the migration. Docker startup takes one automatically in `./data/backups` before applying pending migrations; on a Mix install run `mix backup_db` first.
- Before any schema changes, the migration checks that each nonempty band fits within 1000-6500K and spans at least 100K. If not, it stops with the table, IDs and ranges. Correct the calibration or turn off the extension on those rows before retrying. No values are silently clipped. Check color and temperature capabilities before upgrading; unsupported assignments will be inactive.
- The migration removes `extended_kelvin_range` and `extended_min_kelvin` from lights and groups, so code from before this change cannot run against the migrated schema, and this code cannot run against the old one. Stop the old release before migrating and start this one only after the migration succeeds. Replacing the Docker container does this in order.
- To go back, either restore the pre-migration snapshot, which discards any changes made since, or roll the migration back before starting the older release. The down migration restores the flag and minimum from each assignment, but the old schema cannot store a tuned curve or independent crossover.

## Sharing, Duplicating, And Deleting

A profile edit intentionally applies to every light and group using it; the editor lists them before saving. To tune one fixture separately, duplicate the profile and assign the copy. A profile in use cannot be deleted, in the UI or the database; reassign its lights and groups first. Renaming a profile changes nothing that is sent or read. Save refuses a draft if the profile, assigned devices, or their displayed ranges changed while editing. Reload to review the new values. Duplicate copies the saved version, not unsaved edits.

## Control Semantics

- Scenes, circadian states, manual controls, Home Assistant, and HomeKit continue to author logical Kelvin. Profiles never appear in desired state.
- `Hueworks.Kelvin.temperature_command/2` is the single decision of how an entity is told a Kelvin: `{:xy, x, y}` inside its band, otherwise `{:kelvin, k}` mapped from its actual to its reported range. Home Assistant sends the mapped Kelvin; Zigbee2MQTT uses the whole-mired command returned by `Hueworks.Kelvin.wire_command/3`. Planning and recalibration compare the transmitted representation.
- The planner clamps desired Kelvin to each light's effective range, which includes its profile band.
- A group stands in for its members only when its temperature command for the desired Kelvin equals every member's. Different profiles can still share a command, for example above both crossovers. When commands differ the planner looks for other matching groups or uses individual lights. On/off, brightness, and xy color are unaffected. Skipped groups appear in control traces as `planner_group_skipped`.
- Before every attempt, the bridge worker checks the group's membership and completeness, the Area and bridge, current desired revisions, and the current per-light projection. It sends the checked snapshot, not a later reload. Changed projections return to the planner without consuming an attempt. Recovery is restricted to uncovered original targets; a newly added member cannot receive the old action. An unsent forced refresh survives replanning for the same intent. Verification after an actual send is based on observations, not a forced retry.
- Each observation uses the reporting entity's own calibration. A direct group color reading takes precedence over the members' calculated color and never updates the bulbs. The same raw temperature can therefore display differently on a group and a bulb with different calibrations.
- For both integrations, explicit color-temperature mode uses the native reading, not any derived xy. In color mode, stale temperature attributes are ignored. On a profiled device, an xy within 0.01 of the curve is read as the nearest simulated white; a point farther away is a color, even if the report also contains a temperature. A real color very close to the curve cannot be distinguished from simulated white.
- Without an explicit mode, a reported temperature at or above the crossover normally takes precedence over xy. Zigbee2MQTT also accounts for synced temperature estimates near the crossover.
- Code that reads a profile requires it to be loaded with the entity. `Hueworks.Kelvin.extended_warm_profile/1` raises for missing or wrong-ID associations. That check cannot detect an older copy of the same ID.

## After A Change

Saving a profile edit that changes what is sent, or assigning or reassigning a profile or actual range:

1. Invalidates affected observation indexes before enqueueing. The existing HA and Z2M subscriptions reload their local indexes before decoding the next report. No reconnect, whole-bridge state request, or fabricated reading. The last observation stays in place until another report arrives. Open Lights and Control pages refresh device metadata.
2. Re-sends only where the actual wire command changed. The light must have ON intent, an Area, no canonical link, and be enabled or in an enabled, unlinked group. A reported OFF suppresses the resend, including while queued. With no observation, ON intent is used. An explicit ON already queued still runs under the new calibration.
3. Refreshes Home Assistant discovery for exported lights and groups whose advertised range changed. A curve change alone does not require rebuilding HomeKit.

Only committed edits publish work. If the executor is unavailable, the edit stands, a warning is logged, and the next command uses the saved configuration.

## Normal-White Calibration

`actual_min_kelvin` and `actual_max_kelvin` are per-entity normal-temperature calibration: which logical Kelvin the light's reported range actually renders. If the calibrated minimum (or reported minimum when uncalibrated) is higher than the profile crossover, HueWorks stretches the curve to that minimum for this entity only. The edit dialog shows the effective range. The shared profile and its endpoint colors do not change.

## Known Limits

- Native Hue lights cannot be assigned profiles yet. The curve math is transport-independent, so supporting them is a transport change.
- HomeKit color temperature spans 140–500 mireds. A profile warmer than 2000K remains reachable from the web UI, API, scenes, and Home Assistant, but not from HomeKit.
- Readback displays the nearest whole Kelvin. A coarse xy report (three or four decimal places) or integer HA hue/saturation pair also remembers which values can produce that same rounded report for convergence. Precision is inferred from the numbers received; omitted trailing zeros can make a reading look coarser. This does not increase the global tolerance.
- A Zigbee2MQTT report in `color_temp` mode with only a direct Kelvin value inside the band is ambiguous: it can be Z2M's estimate of an xy command or the reported value of a native command. HueWorks reads it as the logical Kelvin, as it did before profiles; an explicit native mired reading takes precedence when both units are present. `test/hueworks/kelvin_round_trip_test.exs` pins this behavior.
- Profile support has been exercised against simulated transports and reports only. No profile has been tuned or visually confirmed on hardware.
