# HueWorks TODO

Forward-looking backlog only. Completed work has been removed.

This file should stay short. If a future idea is not likely to be acted on soon, leave it out until it becomes real planning work.

## Now

### Solar Bounds Follow-Up Validation

- [ ] Observe a natural bounded evening transition and the inherited ramps.
- [ ] Verify MQTT reconnect/session/last-will behavior during a controlled recovery window.

### Public Release Readiness
Reference: `planning/pre-release_refinement.md`

- [ ] Complete the remaining source-specific setup paths for Caseta and Zigbee2MQTT.
- [ ] Run the clean-install, Docker discovery, hardware, accessibility, and recovery rehearsal.

### Transition Hardware Validation

- [ ] Smoke-test a multi-minute scene activation on both Hue and Zigbee2MQTT, verifying that neither convergence nor circadian adaptation interrupts the fade.

### HomeKit Control Quality
Reference: `planning/homekit-control-quality.md`

- [ ] Smoke-test HomeKit brightness, color, temperature, and identity survival against Apple Home on hardware (steps in `docs/homekit-internals.md`).

### Extended-Warm Profiles
Reference: `docs/extended-warm-profiles.md`

- [ ] Tune the kitchen GLEDOPTO strips' crossover region on hardware against nearby Hue lights, confirm the result by eye, and confirm profile edits converge on Z2M without repeated retries.
- [ ] Decide how to read Z2M direct-Kelvin reports inside the extended band once hardware shows which report shapes occur.
- [ ] Add native Hue transport support for extended-warm profiles.
