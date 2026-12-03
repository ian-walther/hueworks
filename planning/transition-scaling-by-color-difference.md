# Transition Scaling By Color Difference

## Goal

Scale a transition by how far the color moves, the way it is scaled by how far the brightness moves. Ian set this direction on 2026-11-29.

## What It Replaces

With "Scale transition by brightness" on, which is the default, `Planner.action_apply_opts/4` multiplies the transition time by the largest brightness difference among the target lights. Color temperature and color play no part. Two cases follow from that:

- A change that does not move brightness has a difference of zero. That case gets the full, unscaled time as an interim rule (the fix of bug-hunt finding BH-CTL-3, in `Planner.action_apply_opts/4`).
- A change that moves brightness a little and color a lot, such as 60% to 62% together with 2700 K to 5000 K, is scaled by the 2% and snaps. This case is left as it is until this feature is built.

The scaling applies to manual changes and to scene activations that have no activation transition of their own (`TransitionPolicy.manual/0`). Circadian ticks and scenes with their own activation transition use no scaling and are out of scope.

## Intended Behavior

- Each target light gets a brightness fraction and a color fraction, both from 0 to 1.
- The transition time is multiplied by the largest of those fractions across the target lights.
- A small brightness step with a large color step fades for most of the configured time. A small step in both stays short.

## Open Decisions

- **Measuring a color temperature step.** Mired distance tracks what the eye sees better than Kelvin distance. Decide what a fraction of 1 means: the light's own range, or one fixed span for every light.
- **Measuring a color step.** Distance in xy is simple and uneven to the eye; CIE 1976 u′v′ is more even. Decide the space and the distance that counts as 1.
- **Crossing between temperature and color.** A light going from a white to a saturated color, or back, has one side in Kelvin and the other in xy. Decide whether both are converted to one space or the crossing always counts as 1.
- **A change in color only.** Decide whether it scales by its size under this feature, replacing the full time the interim rule gives it.
- **A floor.** Decide whether a very small change keeps a minimum fade or may round to none.
- **The setting.** It is stored as `scale_transition_by_brightness` and labelled "Scale transition by brightness". Decide whether one switch covers both kinds of scaling and what it is called.

## Where It Lives

- `lib/hueworks/control/planner.ex`, `action_apply_opts/4`: the scaling decision.
- `lib/hueworks/control/transition.ex`: `brightness_delta_percent/2` and `brightness_scalable?/1`; the color fraction belongs beside them.
- `lib/hueworks/control/transition_policy.ex`: the `:brightness_delta` scaling type.
- The General configuration page and `README.md`, for the setting's label and description.

## Constraints

- The planner stays the only place that decides a transition time. Bridge encoders receive a finished duration.
- A light with no known current color contributes no color fraction, as a light with no known brightness contributes no brightness fraction today.
- Device limits stay below this: Caseta's one-second minimum and Hue's transition field are applied after scaling.
