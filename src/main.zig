//! A live local clock and a sample planner, styled after the Quiet Desk prototype.
const std = @import("std");
const builtin = @import("builtin");
const gooey = @import("gooey");
const components = @import("gooey-components");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = gooey.Color;
const Lucide = components.Lucide;

pub const main = App.main;
pub const App = gooey.App(State, render, .{
    .title = "Quiet Desk",
    .title_bar = .hidden,
    .width = 970,
    .height = 632,
    .min_width = 790,
    .min_height = 590,
    .limits = limits,
    .theme = &midnight,
    .shaders = if (metal) &.{Glass} else &.{},
    .on_init = State.initialize,
});

const ios = builtin.os.tag == .ios;
// iOS shares the Metal renderer with macOS.
const metal = builtin.os.tag == .macos or ios;
const limits: gooey.ResourceLimits = if (ios) .iphone_standard else .small;
const midnight = blk: {
    var theme = gooey.Theme.dark;
    theme.surface = .hex(0x161c32);
    theme.accent = accent;
    theme.text = ink;
    theme.subtext = muted;
    break :blk theme;
};
const clock_key: gooey.Key = .{ .name = "clock" };
const task_count_max: u8 = 16;
const task_bytes_max: u8 = 128;

// One window, 16 task rows (2 KiB), three views and seven days. Five shader quads
// use 80 parameter bytes: one backdrop, two disjoint panels, a dock and a dial.
// At most three layers per pixel within the profile's framebuffer, no textures or
// intermediate render targets. Three reflections track at 16 ms only during hover or fade.
const Glass = gooey.Shader(.{
    .name = "quiet_desk_glass",
    .Params = extern struct {
        light_x: f32,
        light_y: f32,
        level: f32,
        surface: u32,
    },
    .source = .{ .msl = @embedFile("shaders/quiet_desk_glass.metal") },
});

const View = enum { today, upcoming, done };
const weekdays = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const months = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

// POSIX struct tm on Darwin and Linux (the native targets for this example).
const BrokenDownTime = extern struct {
    second: c_int,
    minute: c_int,
    hour: c_int,
    month_day: c_int,
    month: c_int,
    year: c_int,
    week_day: c_int,
    year_day: c_int,
    is_dst: c_int,
    utc_offset_seconds: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn tzset() void;
extern "c" fn localtime_r(*const std.c.time_t, *BrokenDownTime) ?*BrokenDownTime;
extern "c" fn gmtime_r(*const std.c.time_t, *BrokenDownTime) ?*BrokenDownTime;

const Date = struct {
    year: i64,
    month: u8,
    day: u8,

    fn from_time(time: *const BrokenDownTime) Date {
        assert(0 <= time.month and time.month < months.len);
        assert(0 < time.month_day and time.month_day <= 31);
        return .{
            .year = @as(i64, time.year) + 1900,
            .month = @intCast(time.month),
            .day = @intCast(time.month_day),
        };
    }

    fn from_day(day: i64) Date {
        const seconds: std.c.time_t = @intCast(day * std.time.s_per_day);
        var time: BrokenDownTime = undefined;
        if (gmtime_r(&seconds, &time) == null) @panic("Quiet Desk could not convert a calendar day");
        return from_time(&time);
    }

    fn label(self: Date, day: i64, buffer: *[32]u8) []const u8 {
        return format_label(buffer, "{s}, {d} {s}", .{
            weekdays[weekday_index(day)], self.day, months[self.month],
        });
    }
};

// Day keys are local civil days, not UTC timestamps. The Unix epoch was a Thursday.
fn weekday_index(day: i64) u8 {
    return @intCast(@mod(day + 3, @as(i64, weekdays.len)));
}

fn format_label(buffer: []u8, comptime format: []const u8, arguments: anytype) []const u8 {
    assert(std.fmt.count(format, arguments) <= buffer.len);
    return std.fmt.bufPrint(buffer, format, arguments) catch unreachable;
}

const LocalTime = struct {
    day: i64,
    date: Date,
    hour: u8,
    minute: u8,
    second: u8,

    fn read(epoch_seconds: i64) LocalTime {
        const seconds: std.c.time_t = @intCast(epoch_seconds);
        var time: BrokenDownTime = undefined;
        if (localtime_r(&seconds, &time) == null) @panic("Quiet Desk could not read local time");
        assert(0 <= time.hour and time.hour < 24);
        assert(0 <= time.minute and time.minute < 60);
        assert(0 <= time.second and time.second <= 60);
        const day = @divFloor(epoch_seconds + time.utc_offset_seconds, std.time.s_per_day);
        assert(weekday_index(day) == @mod(time.week_day + 6, @as(c_int, weekdays.len)));
        return .{
            .day = day,
            .date = Date.from_time(&time),
            .hour = @intCast(time.hour),
            .minute = @intCast(time.minute),
            .second = @intCast(time.second),
        };
    }
};

const Task = struct {
    bytes: [task_bytes_max]u8 = @splat(0),
    len: u8 = 0,
    day: i64 = 0,
    done: bool = false,

    fn text(self: *const Task) []const u8 {
        assert(self.len > 0);
        assert(self.len <= self.bytes.len);
        return self.bytes[0..self.len];
    }
};

pub const State = struct {
    tasks: [task_count_max]Task = @splat(.{}),
    count: u8 = 0,
    day: i64 = 0,
    view: View = .today,
    light: bool = true,
    // Touch never hovers, so on iOS the active press steers the clock light.
    touch_light: ?[2]f32 = null,
    planner: Reflection = .{},
    tasks_light: Reflection = .{},
    dock: Reflection = .{},
    draft: gooey.TextBuffer(limits.text.input.bytes_max) = .{},
    draft_too_long: bool = false,
    io: std.Io = undefined,
    local: LocalTime = undefined,
    epoch_seconds: ?i64 = null,
    week_start: ?i64 = null,
    week_dates: [weekdays.len]Date = undefined,

    fn initialize(self: *State, init: gooey.Init, _: *gooey.Effects) void {
        if (builtin.os.tag == .macos) install_backdrop();
        // Let libc load the system timezone before entering the event loop.
        tzset();
        self.io = init.io;
        _ = self.update_clock();
        self.reset();
        self.update_week();
    }

    fn reset(self: *State) void {
        assert(self.epoch_seconds != null);
        self.tasks = @splat(.{});
        self.count = 0;
        self.view = .today;
        self.draft.clear();
        self.draft_too_long = false;
        self.day = self.local.day;
        self.append("Review the dashboard layout");
        self.append("Send the design notes");
        self.append("Plan tomorrow’s priority");
        self.day += 1;
        self.append("Review the mobile layout");
        self.day = self.local.day;
        assert(self.count == 4);
    }

    fn update_clock(self: *State) u32 {
        // Read wall time on each frame, but convert it only when the second changes.
        const milliseconds = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        const seconds = @divFloor(milliseconds, std.time.ms_per_s);
        if (self.epoch_seconds != seconds) {
            const now = LocalTime.read(seconds);
            if (self.epoch_seconds != null and self.local.day != now.day) {
                // Follow midnight only if the planner was showing today.
                if (self.view == .today and self.day == self.local.day) self.day = now.day;
                if (self.view != .done) self.view = if (self.day > now.day) .upcoming else .today;
            }
            self.local = now;
            self.epoch_seconds = seconds;
        }
        return @intCast(std.time.ms_per_s - @mod(milliseconds, std.time.ms_per_s));
    }

    fn update_week(self: *State) void {
        const start = self.day - weekday_index(self.day);
        if (self.week_start == start) return;
        // A week change converts exactly seven days into the existing inline cache.
        for (&self.week_dates, 0..) |*date, index| {
            date.* = Date.from_day(start + @as(i64, @intCast(index)));
        }
        self.week_start = start;
    }

    fn append(self: *State, text: []const u8) void {
        assert(text.len > 0);
        assert(text.len <= task_bytes_max);
        assert(self.count < self.tasks.len);
        const task = &self.tasks[self.count];
        @memcpy(task.bytes[0..text.len], text);
        task.len = @intCast(text.len);
        task.day = self.day;
        self.count += 1;
    }

    fn add(self: *State) void {
        assert(self.count <= task_count_max);
        if (self.view == .done or self.count == task_count_max) return;
        const text = std.mem.trim(u8, self.draft.text(), " \t\n\r");
        self.draft_too_long = task_bytes_max < text.len;
        if (self.draft_too_long or text.len == 0) return;
        self.append(text);
        self.draft.clear();
    }

    fn select_view(self: *State, view: View) void {
        assert(self.epoch_seconds != null);
        self.view = view;
        switch (view) {
            .today => self.day = self.local.day,
            .upcoming => self.day = self.local.day + 1,
            .done => {},
        }
    }

    fn select_day(self: *State, day: i64) void {
        self.day = day;
        self.view = if (self.local.day < day) .upcoming else .today;
    }

    fn toggle_task(self: *State, index: u8) void {
        assert(self.count <= task_count_max);
        assert(index < self.count);
        self.tasks[index].done = !self.tasks[index].done;
    }

    fn toggle_light(self: *State) void {
        self.light = !self.light;
    }

    fn visible(self: *const State, task: *const Task) bool {
        return if (self.view == .done) task.done else task.day == self.day;
    }
};

extern var NSApp: ?*anyopaque;

fn install_backdrop() void {
    // Gooey orders our only window front before on_init. A headless run has none.
    const objc = @import("objc");
    const app = objc.Object.fromId(NSApp orelse return);
    const windows = app.msgSend(objc.Object, "orderedWindows", .{});
    const window = windows.msgSend(objc.Object, "firstObject", .{});
    if (window.value == null) return;
    const view = window.msgSend(objc.Object, "contentView", .{});
    assert(view.value != null);
    const Rect = extern struct { x: f64, y: f64, width: f64, height: f64 };
    const bounds = view.msgSend(Rect, "bounds", .{});
    assert(bounds.width > 0);
    assert(bounds.height > 0);

    const effect = objc.getClass("NSVisualEffectView") orelse return;
    const backdrop = effect.msgSend(objc.Object, "alloc", .{})
        .msgSend(objc.Object, "initWithFrame:", .{bounds});
    if (backdrop.value == null) return;
    defer backdrop.release();

    const hud_window: c_long = 13;
    const behind_window: c_long = 0;
    const active: c_long = 1;
    backdrop.msgSend(void, "setMaterial:", .{hud_window});
    backdrop.msgSend(void, "setBlendingMode:", .{behind_window});
    backdrop.msgSend(void, "setState:", .{active});

    // Only fade the Metal content. Fading the window would reveal the unblurred desktop.
    // Gooey retains its input view until shutdown, including while it changes parents.
    const sizable_width_and_height: c_ulong = 2 | 16;
    window.msgSend(void, "setContentView:", .{backdrop});
    view.msgSend(void, "setAutoresizingMask:", .{sizable_width_and_height});
    view.msgSend(void, "setFrame:", .{backdrop.msgSend(Rect, "bounds", .{})});
    view.msgSend(void, "setAlphaValue:", .{@as(f64, 0.90)});
    backdrop.msgSend(void, "addSubview:", .{view});
    const focused = window.msgSend(bool, "makeFirstResponder:", .{view});
    assert(focused);
}

const ink: Color = .hex(0xf3f5ff);
const muted: Color = .hex(0xb1bbd9);
const accent: Color = .hex(0x93e4ff);
const hover: Color = .hex(0x384567);
const frost: Color = .hex(0x212b47);
const edge: ui.Border = .{ .color = .{ .rgba = .hex(0xadc3ff26) } };
const heading_text: ui.Text = .{ .size = 21, .weight = .semibold, .color = .{ .rgba = ink } };
const small_text: ui.Text = .{ .size = 13, .color = .{ .rgba = muted } };
const spacer = ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{});

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    cx.requestRenderAfter(state.update_clock());
    state.update_week();
    cx.render(ui.box(.{ .style = .{
        .width = .fill,
        .height = .fill,
        .padding = cx.safeArea().plus(.all(if (ios) 12 else 24)),
        .gap = if (ios) 12 else 22,
        .background = if (metal) null else .{ .rgba = .hex(0x0b1021) },
        .fill = glass_fill(state, .sky, &.{}),
    } }, .{
        Toolbar{},
        ui.box(.{ .style = .{
            .direction = if (ios) .column else .row,
            .width = .fill,
            .height = .fill,
            .gap = if (ios) 12 else 18,
        } }, .{ Planner{}, Tasks{} }),
        if (ios) Nav{} else null,
    }));
}

const Surface = enum(u32) { sky, panel, dock, dial };

fn glass_fill(state: *const State, surface: Surface, reflection: *const Reflection) ?ui.Fill {
    const light = reflection.position;
    assert(0 <= light[0] and light[0] <= 1);
    assert(0 <= light[1] and light[1] <= 1);
    if (!metal) return null;
    return Glass.fill(.{
        .light_x = light[0],
        .light_y = light[1],
        .level = if (state.light) 0.35 + 0.65 * reflection.strength else 0,
        .surface = @backingInt(surface),
    });
}

const Toolbar = struct {
    pub fn render(_: Toolbar, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.row(.{ .width = .fill, .alignment = .center_cross, .gap = 9 }, .{
            icon(Lucide.orbit, &accent, 25),
            ui.text("Quiet Desk", .{ .size = 19, .weight = .semibold }),
            if (!ios) spacer else null,
            if (!ios) Nav{} else null,
            spacer,
            if (metal) IconButton{
                .key = "light",
                .label = if (state.light) "Dim lights" else "Lights on",
                .glyph = if (state.light)
                    icon(Lucide.sun, &accent, 21)
                else
                    icon(Lucide.moon, &muted, 21),
                .click = cx.on(State.toggle_light, .{}),
            } else null,
            IconButton{
                .key = "reset",
                .label = "Reset",
                .glyph = icon(Lucide.rotate_ccw, &muted, 18),
                .click = cx.on(State.reset, .{}),
            },
        }));
    }
};

const IconButton = struct {
    key: []const u8,
    label: []const u8,
    glyph: ui.Paint(Color),
    click: gooey.Handler,

    pub fn render(self: IconButton, cx: *Cx) void {
        assert(self.label.len != 0);
        const key: gooey.Key = .{ .name = self.key };
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = self.click,
            .a11y = .{ .role = .button, .label = self.label },
            .style = .{
                .alignment = .center,
                .height = .{ .fixed = 40 },
                .padding = .{ .left = 8, .right = 8 },
                .corner_radius = .all(7),
                .cursor = .pointer,
                .background = if (cx.hovered(cx.id(key))) .{ .rgba = hover } else null,
            },
        }, .{self.glyph}));
    }
};

const Nav = struct {
    pub fn render(_: Nav, cx: *Cx) void {
        const state = cx.state(State);
        const key: gooey.Key = .{ .name = "dock" };
        state.dock.update(cx, key, null);
        cx.render(ui.box(.{ .key = key, .style = .{
            .direction = .row,
            .width = if (ios) .fill else .{ .fixed = 360 },
            .padding = .all(5),
            .corner_radius = .all(24),
            .fill = glass_fill(state, .dock, &state.dock),
            .background = if (metal) null else .{ .rgba = frost },
        } }, .{
            Tab{ .view = .today, .label = "Today", .path = Lucide.calendar },
            Tab{ .view = .upcoming, .label = "Upcoming", .path = Lucide.clock },
            Tab{ .view = .done, .label = "Done", .path = Lucide.circle_check },
        }));
    }
};

const Tab = struct {
    view: View,
    label: []const u8,
    path: [:0]const u8,

    pub fn render(self: Tab, cx: *Cx) void {
        const view = self.view;
        const label = self.label;
        const key: gooey.Key = .{ .index = @backingInt(view) };
        const active = cx.state(State).view == view;
        const color = if (active) &accent else &muted;
        const hovered = cx.hovered(cx.id(key));
        const fill: ?Color = if (active) .hex(0x324971) else if (hovered) hover else null;
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = cx.on(State.select_view, .{ .arg = view }),
            .a11y = .{ .role = .button, .label = label, .selected = active },
            .style = .{
                .direction = .row,
                .alignment = .center,
                .width = .fill,
                .height = .{ .fixed = 38 },
                .corner_radius = .all(19),
                .background = if (fill) |value| .{ .rgba = value } else null,
                .cursor = .pointer,
                .gap = 8,
            },
        }, .{
            components.Icon{ .path = self.path, .color = if (active) .accent else .subtext },
            ui.text(label, .{ .size = 13, .color = .{ .rgba = color.* } }),
        }));
    }
};

fn icon(comptime path: []const u8, color: *const Color, size: f32) ui.Paint(Color) {
    assert(size > 0);
    return ui.paint(Color, color, struct {
        fn paint(stroke: *const Color, painter: *ui.Painter) void {
            painter.svg(path, painter.bounds, .{
                .fill = null,
                .stroke = stroke.*,
                .stroke_width = 1.6,
            });
        }
    }.paint, .{ .width = .{ .fixed = size }, .height = .{ .fixed = size } });
}

fn panel_style(state: *const State, reflection: *const Reflection) ui.Style {
    return .{
        .width = .fill,
        .height = .fill,
        .padding = .all(if (ios) 16 else 24),
        .gap = if (ios) 10 else 16,
        .corner_radius = .all(24),
        .background = if (metal) null else .{ .rgba = .hex(0x141c30) },
        .fill = glass_fill(state, .panel, reflection),
        .shadow = .{ .blur = 20, .offset_y = 7, .color = .{ .rgba = .hex(0x01031455) } },
    };
}

const Planner = struct {
    pub fn render(_: Planner, cx: *Cx) void {
        const state = cx.state(State);
        const date = state.week_dates[weekday_index(state.day)];
        var heading_bytes: [32]u8 = undefined;
        const heading = format_label(&heading_bytes, "{s} {d}", .{
            months[date.month], date.year,
        });
        const key: gooey.Key = .{ .name = "planner" };
        state.planner.update(cx, key, state.touch_light);
        var style = panel_style(state, &state.planner);
        if (ios) style.height = .fit;
        cx.render(ui.box(.{ .key = key, .style = style }, .{
            Clock{},
            ui.text(heading, small_text),
            ui.box(.{ .key = .{ .name = "week" }, .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .all(5),
                .gap = 2,
                .background = .{ .rgba = .hex(0x090f2166) },
                .corner_radius = .all(13),
                .border = edge,
            } }, .{Week{}}),
        }));
    }
};

const Week = struct {
    pub fn render(_: Week, cx: *Cx) void {
        const state = cx.state(State);
        const start = state.week_start.?;
        assert(state.day - weekday_index(state.day) == start);
        for (weekdays, &state.week_dates, 0..) |weekday, date, index| {
            const day = start + @as(i64, @intCast(index));
            const active = state.view != .done and state.day == day;
            const key: gooey.Key = .{ .index = index };
            var label_bytes: [32]u8 = undefined;
            var number_bytes: [2]u8 = undefined;
            cx.render(ui.box(.{
                .key = key,
                .focusable = true,
                .on_click = cx.on(State.select_day, .{ .arg = day }),
                .a11y = .{
                    .role = .button,
                    .label = date.label(day, &label_bytes),
                    .selected = active,
                },
                .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .fixed = 46 },
                    .alignment = .center,
                    .gap = 1,
                    .corner_radius = .all(8),
                    .cursor = .pointer,
                    .background = if (active) .{ .rgba = accent } else if (cx.hovered(cx.id(key)))
                        .{ .rgba = hover }
                    else
                        null,
                },
            }, .{
                ui.text(weekday, .{
                    .size = 11,
                    .color = .{ .rgba = if (active) frost else muted },
                }),
                ui.text(format_label(&number_bytes, "{d}", .{date.day}), .{
                    .size = 14,
                    .color = .{ .rgba = if (active) frost else ink },
                }),
            }));
        }
    }
};

const Clock = struct {
    pub fn render(_: Clock, cx: *Cx) void {
        const state = cx.state(State);
        const time = &state.local;
        var time_bytes: [10]u8 = undefined;
        var date_bytes: [32]u8 = undefined;
        const hour = (time.hour + 11) % 12 + 1;
        const digital = format_label(&time_bytes, "{d}:{d:0>2} {s}", .{
            hour, time.minute, if (time.hour < 12) "AM" else "PM",
        });
        const date = format_label(&date_bytes, "{s}, {d} {s}", .{
            weekdays[weekday_index(time.day)], time.date.day, months[time.date.month][0..3],
        });
        const diameter: ui.Sizing = .{ .fixed = if (ios) 118 else 210 };
        cx.render(ui.box(.{
            .key = clock_key,
            .on_pointer_drag = if (ios) cx.on(clock_touch, .{ .arg = cx.id(clock_key) }) else null,
            .style = .{
                .direction = if (ios) .row else .column,
                .width = .fill,
                .height = if (ios) .fit else .fill,
                .alignment = .center,
                .gap = 18,
            },
        }, .{
            ui.column(.{
                .width = diameter,
                .height = diameter,
                .corner_radius = .all(if (ios) 59 else 105),
                .fill = glass_fill(state, .dial, &state.planner),
                .background = if (metal) null else .{ .rgba = frost },
                .shadow = .{ .blur = 22, .offset_y = 8, .color = .{ .rgba = .hex(0x01051999) } },
            }, .{ui.paint(LocalTime, time, paint_clock, .{
                .width = diameter,
                .height = diameter,
            })}),
            ui.column(.{ .gap = 4, .alignment = .center }, .{
                ui.text(digital, .{ .size = if (ios) 25 else 32, .weight = .semibold }),
                ui.text(date, small_text),
            }),
        }));
    }
};

fn clock_touch(state: *State, id: gooey.ElementId, effects: *gooey.Effects) void {
    const pointer = effects.pointerDrag() orelse return;
    if (pointer.phase == .end or pointer.phase == .cancel) {
        state.touch_light = null;
        return;
    }
    const bounds = effects.bounds(id) orelse return;
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    state.touch_light = .{
        std.math.clamp((pointer.x - bounds.x) / bounds.width, 0, 1),
        std.math.clamp((pointer.y - bounds.y) / bounds.height, 0, 1),
    };
}

const Reflection = struct {
    position: [2]f32 = .{ 0.24, 0.16 },
    strength: f32 = 0,
    last_ns: ?u64 = null,

    fn update(self: *Reflection, cx: *Cx, key: gooey.Key, touch: ?[2]f32) void {
        if (!metal or !cx.state(State).light) {
            self.* = .{};
            return;
        }
        const target = if (ios) touch else hover_position(cx, cx.id(key));
        if (target == null and self.last_ns == null) return;

        // Start at the entry point and fade in. On exit, fade in place rather than
        // dragging a visible reflection back across the pane to its resting position.
        const now = cx.now();
        const previous = self.last_ns orelse now;
        assert(previous <= now);
        const elapsed_ns: f32 = @floatFromInt(now - previous);
        const follow = 1 - @exp2(-elapsed_ns / (55 * std.time.ns_per_ms));
        assert(follow >= 0);
        assert(follow <= 1);
        if (target) |point| {
            if (self.last_ns == null) self.position = point;
            for (&self.position, point) |*value, goal| value.* += (goal - value.*) * follow;
            self.strength += (1 - self.strength) * follow;
        } else {
            self.strength *= 1 - follow;
            if (self.strength < 0.005) {
                self.* = .{};
                return;
            }
        }
        self.last_ns = now;
        // Movement within the same hit target need not invalidate the frame.
        cx.requestRenderAfter(16);
    }
};

fn hover_position(cx: *Cx, id: gooey.ElementId) ?[2]f32 {
    if (!cx.hovered(id)) return null;
    const pointer = cx.pointerPosition() orelse return null;
    const bounds = cx.bounds(id) orelse return null;
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    return .{
        std.math.clamp((pointer.x - bounds.x) / bounds.width, 0, 1),
        std.math.clamp((pointer.y - bounds.y) / bounds.height, 0, 1),
    };
}

// Tick marks are fixed; the hands move independently as time advances.
const clock_ticks: [60][2]f32 = ticks: {
    var result: [60][2]f32 = undefined;
    for (&result, 0..) |*direction, tick| {
        const angle = @as(f32, @floatFromInt(tick)) * (2 * std.math.pi / 60.0);
        direction.* = .{ @sin(angle), @cos(angle) };
    }
    break :ticks result;
};

fn paint_clock(time: *const LocalTime, painter: *ui.Painter) void {
    const bounds = painter.bounds;
    assert(bounds.width == bounds.height);
    assert(bounds.width > 0);
    const center = [2]f32{ bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5 };
    const radius = bounds.width * 0.416;
    const tick_color: Color = .hex(0x798bab);
    for (clock_ticks, 0..) |direction, tick| {
        const length: f32 = radius * @as(f32, if (tick % 5 == 0) 0.105 else 0.04);
        const x, const y = direction;
        painter.line(
            .{ center[0] + radius * x, center[1] + radius * y },
            .{ center[0] + (radius - length) * x, center[1] + (radius - length) * y },
            1,
            if (tick % 5 == 0) ink else tick_color,
        );
    }
    const seconds: f32 = @floatFromInt(time.second);
    const minutes: f32 = @as(f32, @floatFromInt(time.minute)) + seconds / 60;
    const hours: f32 = @as(f32, @floatFromInt(time.hour % 12)) + minutes / 60;
    painter.line(center, hand_tip(&center, radius * 0.56, hours / 12), radius * 0.055, ink);
    painter.line(center, hand_tip(&center, radius * 0.81, minutes / 60), radius * 0.032, ink);
    painter.line(center, hand_tip(&center, radius * 0.93, seconds / 60), 1.2, accent);
    painter.circle(center, 4, accent);
    painter.circle(center, 2, frost);
}

fn hand_tip(center: *const [2]f32, radius: f32, turns: f32) [2]f32 {
    assert(radius > 0);
    assert(0 <= turns and turns <= 1);
    const angle = turns * (2 * std.math.pi);
    return .{ center[0] + radius * @sin(angle), center[1] - radius * @cos(angle) };
}

const Tasks = struct {
    pub fn render(_: Tasks, cx: *Cx) void {
        const state = cx.state(State);
        const done = state.view == .done;
        const counts = task_counts(state);
        var count_bytes: [12]u8 = undefined;
        assert(counts.open <= task_count_max);
        assert(counts.visible <= task_count_max);
        const amount = if (done) counts.visible else counts.open;
        const suffix = if (done) "done" else "open";
        assert(std.fmt.count("{d} {s}", .{ amount, suffix }) <= count_bytes.len);
        const badge = std.fmt.bufPrint(&count_bytes, "{d} {s}", .{
            amount, suffix,
        }) catch unreachable;
        const day = state.day;
        var group_bytes: [32]u8 = undefined;
        const group = if (done) "Completed tasks" else if (day == state.local.day)
            "Today’s list"
        else
            state.week_dates[weekday_index(day)].label(day, &group_bytes);
        const key: gooey.Key = .{ .name = "tasks" };
        state.tasks_light.update(cx, key, null);
        cx.render(ui.box(.{ .key = key, .style = panel_style(state, &state.tasks_light) }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .center_cross,
            } }, .{
                ui.text(group, heading_text), spacer,
                ui.box(.{ .style = .{
                    .background = .{ .rgba = frost },
                    .corner_radius = .all(13),
                    .padding = .{ .left = 9, .right = 9, .top = 4, .bottom = 4 },
                } }, .{ui.text(badge, small_text)}),
            }),
            if (!done and state.count < task_count_max) Composer{} else null,
            if (!done and state.count == task_count_max)
                ui.text("Sample list is full", small_text)
            else
                null,
            if (counts.visible == 0) ui.text(
                if (done) "No completed tasks yet." else "Nothing planned for this day.",
                small_text,
            ) else null,
            if (counts.visible != 0) ui.box(.{ .key = .{ .name = "task list" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 6,
                .scroll = .{ .x = false, .y = true },
                .padding = .{ .right = 10 },
            } }, .{TaskRows{}}) else null,
        }));
    }
};

fn task_counts(state: *const State) struct { visible: u8, open: u8 } {
    assert(state.count <= state.tasks.len);
    var visible: u8 = 0;
    var open: u8 = 0;
    for (state.tasks[0..state.count]) |*task| {
        if (!state.visible(task)) continue;
        visible += 1;
        if (!task.done) open += 1;
    }
    assert(open <= visible);
    return .{ .visible = visible, .open = open };
}

const Composer = struct {
    pub fn render(_: Composer, cx: *Cx) void {
        const state = cx.state(State);
        const add = cx.on(State.add, .{});
        cx.render(ui.column(.{ .width = .fill, .gap = 4 }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .center_cross,
                .gap = 5,
            } }, .{
                components.TextInput{
                    .key = "new task",
                    .bind = state.draft.binding(cx),
                    .on_submit = add,
                    .placeholder = "Add a task…",
                    .accessible_name = "New task",
                    .width = null,
                    .padding = 8,
                    .border_color = .hex(0x485776),
                },
                ui.box(.{
                    .key = .{ .name = "add" },
                    .focusable = true,
                    .on_click = add,
                    .a11y = .{ .role = .button, .label = "Add task" },
                    .style = .{
                        .width = .{ .fixed = 34 },
                        .height = .{ .fixed = 34 },
                        .alignment = .center,
                        .background = .{ .rgba = accent },
                        .corner_radius = .all(8),
                        .cursor = .pointer,
                    },
                }, .{icon(Lucide.plus, &frost, 19)}),
            }),
            if (state.draft_too_long)
                ui.text("Task is too long (128 UTF-8 bytes max).", small_text)
            else
                null,
        }));
    }
};

const TaskRows = struct {
    pub fn render(_: TaskRows, cx: *Cx) void {
        const state = cx.state(State);
        assert(state.count <= state.tasks.len);
        for (state.tasks[0..state.count], 0..) |*task, index| {
            if (!state.visible(task)) continue;
            const key: gooey.Key = .{ .index = index };
            const text = task.text();
            cx.render(ui.box(.{
                .key = key,
                .focusable = true,
                .on_click = cx.on(State.toggle_task, .{ .arg = @as(u8, @intCast(index)) }),
                .a11y = .{ .role = .checkbox, .label = text, .checked = task.done },
                .style = .{
                    .direction = .row,
                    .width = .{ .grow = 1 },
                    .height = .{ .fixed = 50 },
                    .alignment = .center_cross,
                    .padding = .{ .left = 10, .right = 10 },
                    .gap = 9,
                    .background = .{ .rgba = if (cx.hovered(cx.id(key))) hover else frost },
                    .corner_radius = .all(9),
                    .border = edge,
                    .cursor = .pointer,
                },
            }, .{
                if (task.done)
                    icon(Lucide.circle_check, &accent, 17)
                else
                    icon(Lucide.circle, &muted, 17),
                ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{ui.rich(&.{.{
                    .text = text,
                    .decoration = if (task.done) .struckthrough else .none,
                }}, .{
                    .size = 14,
                    .overflow = .ellipsis,
                    .color = .{ .rgba = if (task.done) muted else ink },
                })}),
            }));
        }
    }
};
