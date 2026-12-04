# Quiet Desk

A glass desk planner built with [Gooey](https://github.com/duanebester/gooey). It shows the
local time on a live clock, a week strip, and a task list for each day.

<p>
  <img src="docs/screenshot.png" alt="Quiet Desk on macOS" height="420">
  <img src="docs/screenshot-ios.png" alt="Quiet Desk on the iPhone Simulator" height="420">
</p>

On macOS the clock and the icon rail use a Metal glass shader whose light follows the pointer;
the toolbar's Light button turns it off. Linux Wayland draws the same layout with static fills.

## Run

Requires Zig 0.17.

```bash
zig build run
```

On a Mac with Xcode, `zig build ios-sim` builds the app and launches it on the booted iOS
Simulator. `zig build ios-device -Dios-profile=<path>` installs it on a connected iPhone with a
provisioning profile for `dev.gooey.quiet-desk`. On iOS, drag a finger across the clock to
steer the light.
