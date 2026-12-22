# WinShot motion and interaction

The shipped Windows sources under `src/WinShot/` define the reference
behavior. Times are elapsed milliseconds. Distances are logical pixels
unless a rule calls for device pixels.

## Curves and frame rules

| Curve | Formula for normalized time `t` |
| --- | --- |
| Linear | `clamp(t, 0, 1)` |
| Sine in/out | `(1 - cos(pi * t)) / 2` |
| Cubic out | `1 - (1 - t)^3` |
| Cubic in | `1 - CubicOut(1 - t)` |
| Back out | `1 + (s + 1) * (t - 1)^3 + s * (t - 1)^2`, `s = 1.70158` |
| Target rectangle | `t + 0.5 * t^2 * (1 - t)` |
| Editor row out | Cubic Bézier `(0.32, 0, 0.67, 0)` |
| Editor row in | Cubic Bézier `(0.33, 1, 0.68, 1)` |

Clamp time before applying the shared curves. Allow Back out to exceed 1.
Evaluate Bézier curves by solving the x coordinate and then evaluating y.
Use 24 bisection steps to match the reference. Land on exact final values.
Time continues across missed frames. Canceling a tween discards its completion
callback. Retarget reversible transitions from their last displayed value.

The shipped frame clock uses display refresh with an 8 ms fallback. An
animation owns its clock only while it runs. Keep timed messages and other
dwells on a separate one-shot clock. Respect the OS client-area animation
setting. Tracking between capture targets and card dismissal remain available
as spatial feedback under the default policy.

For a rectangle, interpolate left, top, right, and bottom in device pixels
and round each edge independently, ties to even. Clamp right to at least left
and bottom to at least top. A mid-flight target uses the displayed rectangle
when both dimensions exceed two pixels. Otherwise use the caller's origin.
A caller supplying an eased amount can use values up to 1.2. An exact 1
completes the transition.

## Quick Access

| Interaction | Timing and behavior |
| --- | --- |
| New card | 100 ms Back out. Start one stack gutter (12 px at 96 DPI) toward the anchor, inside the work area. Left and right side docks travel horizontally, top travels down from above, and bottom and corner docks travel up from below. The full card accepts input on the first frame. |
| Pointer enters or leaves | 140 ms Cubic out from the current amount to 1 or 0. Cross-fade the sharp thumbnail into the blurred and tinted face with corner controls and the center Copy pill. |
| Dismiss | 360 ms Sine in/out, starting on the first frame. Keep Y fixed. With `overshoot = max(16, width / 6)` in device pixels, land at `work.right + overshoot` on the right or `work.left - width - overshoot` on the left. Side and bottom-corner docks choose their own side. Centered docks choose the side by card center, including right at the midpoint. Opacity is `1 - easedProgress`. |
| Stack reflow | 280 ms Cubic out, from each remaining card's visible position. |
| Step aside and return | 140 ms Cubic in on departure and Cubic out on return. Fade toward zero with a 0.02 floor before hiding. Pause the close countdown while away. Restore the saved resting opacity and reflow the vacant stack slot. Returning cards skip entrance travel. |
| Status and shortcuts | Hold status for 1,300 ms, extended for longer messages at 300 ms per word up to 5,200 ms, then fade for 420 ms with opacity `1 - CubicOut(t)`. Pointer movement clears a status after 3 device px of slop where the status allows it. The keyboard shortcut arm lasts 4,000 ms. |

## Selectors

| Interaction | Timing and behavior |
| --- | --- |
| Freeze | 90 ms Sine in/out after the first frame. Paint the frozen image before starting the ramp. Apply one shared alpha to coordinator and display panes, rounded in byte steps. Use target 255 for frozen and 115 for live dim. Use alpha 1 on the first tick for a nonzero target. Focus wait is capped at 400 ms. |
| Window and element hover | 200 ms target-rectangle easing between targets. Retarget from the last painted rectangle. Enter and leave wash and border in 140 ms, Cubic out and Cubic in respectively. Capture the actual target even if the visual rectangle is mid-flight. |
| Instructions | 140 ms Cubic out on reveal and Cubic in on dismissal. Place the pill above the cursor with rise `clamp(loupeFlipY - 2 - pillHeight, 8, 26)` device px before subtracting pill height. Dismiss on first press. |
| Controls and edges | Button fills and selection-edge highlight use 140 ms Cubic out. Only the edge under the pointer thickens, from 1 to 3 device px. |
| All-in-One mode chip | 220 ms Cubic out to the selected mode's inset rectangle. Start at the currently shown chip on retarget. |
| Staged boxes and handles | 140 ms Cubic out for staged rectangle moves. Handle entrance uses 140 ms Back out. Aspect change uses 200 ms Cubic out. |
| Selector HUD and menu | HUD uses 280 ms, Cubic out on reveal and Cubic in on hide. Its menu uses the same pair over 140 ms. |

## Pins, editor, and settings

| Interaction | Timing and behavior |
| --- | --- |
| Pin hover toolbar | 140 ms Cubic out to reveal, Cubic in to hide. |
| Locked pin hover | Image fades to 85% of full alpha with Cubic out in 140 ms. It returns with Cubic in at the same duration. Leave the chips opaque at full reveal. Lock controls that appear or depart on lock changes use 220 ms Cubic out. |
| Toggle all pins | 140 ms Cubic in toward zero, then hide. On return show at the current alpha and use 140 ms Cubic out to the opacity saved for each pin. Keep the pin and its image state alive. |
| Pin grows | Move and resize from the origin rectangle over 280 ms Cubic out. Round the four edges. Pin size readout dwell is 800 ms. |
| Editor row 2 | When the visible control set changes, a still copy sinks 7 px and fades out over 120 ms using row-out Bézier. The new row waits 35 ms at −6 px and alpha 0, then drops into place and fades in over 150 ms using row-in Bézier. Clip both to the 34 px band. A departing row uses only the still copy. Update hit targets immediately. A value change, freshly opened row, or open row popover skips the swap. |
| Switch and local fills | 140 ms Cubic out from the current position or fill value. The native Settings thumb travels 18 px inside its 40 px track. |
| Tabs and sections | The shipped segmented pill uses 200 ms Cubic out. Shipped Settings page and section content fades in over 220 ms and fades out over 140 ms. The native Settings v2 tab highlight uses 140 ms Cubic out. |
| Window shell | Enter in 280 ms Cubic out with opacity 0 to 1 and scale 0.92 to 1. Dialogs start at 0.98. Exit in 220 ms Cubic in to scale 0.96 and opacity zero. Waiting opacity pulses from 1 to 0.55 and back using Sine in/out at 650 ms per leg, restoring opacity 1 when done. |
| Toast | Rise 8 px in 280 ms Cubic out, then move back down in 280 ms Cubic in. Hover cancels a pending dismissal and reverses an in-flight exit from its current position. Dwell 1,700 ms for short messages, 4,500 ms for long messages, or up to the 30,000 ms sticky backstop. |

## Recording cues

| Interaction | Timing and behavior |
| --- | --- |
| Mouse-ring overlay | Keep at most 24 rings. Each lasts 450 ms. For normalized time `t`, diameter is `S(44) * (0.25 + 0.75 * (1 - (1 - t)^2))`, alpha is `round(242 * (1 - t))`, and stroke is `max(3, S(3))` device px. Release the frame clock when the last ring expires. |
| Keystroke overlay | Hold for 1,500 ms after the latest key, then fade the whole pill linearly over 350 ms. Limit a text run to 18 characters. Each frame, advance pill width by 18% of the remaining distance rounded to a pixel, with a minimum one-pixel step and a snap within one pixel. Hide and stop ticking when the pill is empty. |
| Dim overlay | Fade to opacity 0.36 over 140 ms Cubic out and fade to zero over 140 ms Cubic in. The 10 px region marker pulses during recording. Sample every 50 ms with a 1,600 ms sine period and byte alpha `round((150 + 105 * wave) * fade)`. The first two edge pixels use this alpha. The rest use the 0.55 multiplier and quadratic falloff away from the region. |
