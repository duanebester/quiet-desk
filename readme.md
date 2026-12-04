# Quiet Desk

A glass desk planner built with [Gooey](https://github.com/duanebester/gooey). It shows the
local time on a live clock, a week strip, and a task list for each day.

![Quiet Desk on macOS](docs/screenshot.png)

On macOS the clock and the icon rail use a Metal glass shader whose light follows the pointer;
the toolbar's Light button turns it off. Linux Wayland draws the same layout with static fills.

## Run

Requires Zig 0.17.

```bash
zig build run
```
