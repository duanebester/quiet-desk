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
    .width = 920,
    .height = 610,
    .min_width = 740,
    .min_height = 550,
    .limits = if (ios) .iphone_standard else .small,
    .theme = &gooey.Theme.light,
    .keymap = gooey.keymaps.text_default ++ &[_]gooey.keymaps.Binding{
        .{
            .keys = "enter",
            .action = ui.action(AddTask),
            .key_context = gooey.keymaps.context_input,
        },
        .{
            .keys = "numpadenter",
            .action = ui.action(AddTask),
            .key_context = gooey.keymaps.context_input,
        },
    },
    .shaders = if (metal) &.{Glass} else &.{},
    .on_init = State.initialize,
});

const ios = builtin.os.tag == .ios;
// iOS shares the Metal renderer with macOS.
const metal = builtin.os.tag == .macos or ios;
const AddTask = struct {};
const clock_key: gooey.Key = .{ .name = "clock" };
const task_count_max: u8 = 16;
const task_bytes_max: u8 = 128;

// One window, at most 16 task rows with 2 KiB of text storage, six navigation
// buttons and seven day cells. The .small profile caps layout, glyphs, SVGs and
// framebuffer size. At most three shader quads (backdrop, rail and clock), with
// 80 parameter bytes and no texture samples. The backdrop covers at most one
// framebuffer (3840×2160), and the rail and clock only cover their own bounds.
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
    draft: []const u8 = "",
    draft_too_long: bool = false,
    io: std.Io = undefined,
    local: LocalTime = undefined,
    epoch_seconds: ?i64 = null,
    week_start: ?i64 = null,
    week_dates: [weekdays.len]Date = undefined,

    fn initialize(self: *State, init: gooey.Init, _: *gooey.Effects) void {
        // Let libc load the system timezone before entering the event loop.
        tzset();
        self.io = init.io;
        _ = self.update_clock();
        self.reset();
        self.update_week();
    }

    fn reset(self: *State) void {
        assert(self.epoch_seconds != null);
        self.* = .{ .io = self.io, .local = self.local, .epoch_seconds = self.epoch_seconds };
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
        const text = std.mem.trim(u8, self.draft, " \t\n\r");
        self.draft_too_long = task_bytes_max < text.len;
        if (self.draft_too_long or text.len == 0) return;
        self.append(text);
        self.draft = "";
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

const ink: Color = .hex(0x151e33);
const muted: Color = .hex(0x435763);
const white: Color = .hex(0xf6fbfe);
const frost: Color = .hex(0xe9f2f7);
const edge: ui.Border = .{ .color = .{ .rgba = .hex(0xf5fbff) } };
const heading_text: ui.Text = .{ .size = 21, .weight = .semibold, .color = .{ .rgba = ink } };
const small_text: ui.Text = .{ .size = 13, .color = .{ .rgba = muted } };
const spacer = ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{});

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    cx.requestRenderAfter(state.update_clock());
    state.update_week();
    cx.render(ui.box(.{ .style = .{
        .direction = .row,
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = cx.safeArea().plus(.all(11)),
        .gap = 11,
        .background = .{ .rgba = .hex(0xe2edf2) },
    } }, .{
        ui.box(.{ .key = .{ .name = "rail" }, .style = .{
            .width = .{ .fixed = 58 },
            .height = .{ .grow = 1 },
            .padding = .all(5),
            .gap = 8,
            .corner_radius = .all(16),
            .border = edge,
            .background = if (metal) null else .{ .rgba = .hex(0xf0f9fc) },
            .fill = glass_fill(state.light, .rail, .{ 0.12, 0.10 }),
        } }, .{Nav{ .rail = true }}),
        ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .gap = 6 } }, .{
            Toolbar{},
            ui.box(.{ .style = .{
                .direction = if (ios) .column else .row,
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 8,
            } }, .{ Planner{}, Tasks{} }),
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .center_cross,
            } }, .{
                ui.text("Local time · Sample tasks", small_text),
                spacer,
                TextButton{ .key = "reset", .label = "Reset", .click = cx.on(State.reset, .{}) },
            }),
        }),
    }));
}

const Surface = enum(u32) { clock, rail };

fn glass_fill(enabled: bool, surface: Surface, light: [2]f32) ?ui.Fill {
    assert(0 <= light[0] and light[0] <= 1);
    assert(0 <= light[1] and light[1] <= 1);
    if (!metal) return null;
    return Glass.fill(.{
        .light_x = light[0],
        .light_y = light[1],
        .level = if (enabled) 1 else 0,
        .surface = @backingInt(surface),
    });
}

const Toolbar = struct {
    pub fn render(_: Toolbar, cx: *Cx) void {
        const state = cx.state(State);
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .height = .{ .fixed = 39 },
            .padding = .{ .left = 16, .right = 10 },
            .alignment = .center_cross,
            .gap = 6,
        } }, .{
            ui.text("Floor", small_text),
            ui.text("Main", .{ .size = 14, .weight = .semibold, .color = .{ .rgba = ink } }),
            spacer,
            if (metal) TextButton{
                .key = "light",
                .label = if (state.light) "Light on" else "Light off",
                .click = cx.on(State.toggle_light, .{}),
            } else null,
        }));
    }
};

const TextButton = struct {
    key: []const u8,
    label: []const u8,
    click: gooey.Handler,

    pub fn render(self: TextButton, cx: *Cx) void {
        assert(self.label.len != 0);
        const key: gooey.Key = .{ .name = self.key };
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = self.click,
            .a11y = .{ .role = .button, .label = self.label },
            .style = .{
                .alignment = .center,
                .height = .{ .fixed = 28 },
                .padding = .{ .left = 8, .right = 8 },
                .corner_radius = .all(7),
                .cursor = .pointer,
                .background = if (cx.hovered(cx.id(key))) .{ .rgba = white } else null,
            },
        }, .{ui.text(self.label, small_text)}));
    }
};

const Nav = struct {
    rail: bool,

    pub fn render(self: Nav, cx: *Cx) void {
        self.item(cx, .today, "Today", Lucide.calendar);
        self.item(cx, .upcoming, "Upcoming", Lucide.clock);
        self.item(cx, .done, "Done", Lucide.circle_check);
    }

    fn item(self: Nav, cx: *Cx, view: View, label: []const u8, comptime path: []const u8) void {
        const key: gooey.Key = .{ .index = @backingInt(view) };
        const active = cx.state(State).view == view;
        const color = if (self.rail and active) &white else &ink;
        const hovered = cx.hovered(cx.id(key));
        const fill = if (self.rail and active) ink else if (active or hovered) white else null;
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = cx.on(State.select_view, .{ .arg = view }),
            .a11y = .{ .role = .button, .label = label, .selected = active },
            .style = .{
                .direction = .row,
                .alignment = if (self.rail) .center else .center_cross,
                .width = .{ .grow = 1 },
                .height = .{ .fixed = if (self.rail) 47 else 34 },
                .padding = if (self.rail) .zero else .{ .left = 9, .right = 9 },
                .corner_radius = .all(if (self.rail) 12 else 9),
                .background = if (fill) |value| .{ .rgba = value } else null,
                .cursor = .pointer,
                .gap = 8,
            },
        }, .{
            icon(path, color, if (self.rail) 23 else 18),
            if (!self.rail) ui.text(label, small_text) else null,
            if (!self.rail and active) spacer else null,
            if (!self.rail and active) icon(Lucide.chevron_right, &muted, 14) else null,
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

const panel_style: ui.Style = .{
    .width = .{ .grow = 1 },
    .height = .{ .grow = 1 },
    .padding = .all(16),
    .gap = 11,
    .corner_radius = .all(20),
    .background = .{ .rgba = .hex(0xd4e3ea) },
    .border = .{ .color = .{ .rgba = .hex(0xe8f1f5) } },
};

const Planner = struct {
    pub fn render(_: Planner, cx: *Cx) void {
        const state = cx.state(State);
        const date = state.week_dates[weekday_index(state.day)];
        var heading_bytes: [32]u8 = undefined;
        const heading = format_label(&heading_bytes, "{s} {d}", .{
            months[date.month], date.year,
        });
        cx.render(ui.box(.{ .style = panel_style }, .{
            ui.text("Planner", heading_text),
            ui.box(.{ .key = .{ .name = "planner views" }, .style = .{
                .width = .{ .grow = 1 },
                .gap = 3,
            } }, .{Nav{ .rail = false }}),
            Clock{},
            ui.text(heading, small_text),
            ui.box(.{ .key = .{ .name = "week" }, .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .padding = .all(5),
                .gap = 2,
                .background = .{ .rgba = frost },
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
                .a11y = .{ .role = .button, .label = date.label(day, &label_bytes), .selected = active },
                .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .fixed = 46 },
                    .alignment = .center,
                    .gap = 1,
                    .corner_radius = .all(8),
                    .cursor = .pointer,
                    .background = if (active) .{ .rgba = ink } else if (cx.hovered(cx.id(key)))
                        .{ .rgba = white }
                    else
                        null,
                },
            }, .{
                ui.text(weekday, .{
                    .size = 11,
                    .color = .{ .rgba = if (active) white else muted },
                }),
                ui.text(format_label(&number_bytes, "{d}", .{date.day}), .{
                    .size = 14,
                    .color = .{ .rgba = if (active) white else ink },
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
        const digital = format_label(&time_bytes, "{d}:{d:0>2}{s}", .{
            hour, time.minute, if (time.hour < 12) "am" else "pm",
        });
        const date = format_label(&date_bytes, "{s}, {d} {s}", .{
            weekdays[weekday_index(time.day)], time.date.day, months[time.date.month][0..3],
        });
        cx.render(ui.box(.{
            .key = clock_key,
            .on_pointer_drag = if (ios) cx.on(clock_touch, .{ .arg = cx.id(clock_key) }) else null,
            .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = .{ .fixed = 133 },
                .padding = .all(12),
                .alignment = .center_cross,
                .gap = 14,
                .corner_radius = .all(18),
                .border = edge,
                .shadow = .{ .blur = 16, .offset_y = 1, .color = .{ .rgba = .hex(0xa6bbc829) } },
                .background = if (metal) null else .{ .rgba = frost },
                .fill = glass_fill(state.light, .clock, if (metal and state.light)
                    clock_light(cx)
                else
                    .{ 0.29, 0.33 }),
            },
        }, .{
            ui.paint(LocalTime, time, paint_clock, .{
                .width = .{ .fixed = 105 },
                .height = .{ .fixed = 105 },
            }),
            ui.box(.{ .style = .{ .gap = 3 } }, .{
                ui.text(digital, .{ .size = 27, .weight = .semibold, .color = .{ .rgba = ink } }),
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

fn clock_light(cx: *Cx) [2]f32 {
    const rest: [2]f32 = .{ 0.29, 0.33 };
    if (ios) return cx.state(State).touch_light orelse rest;
    const id = cx.id(clock_key);
    if (!cx.hovered(id)) return rest;
    const pointer = cx.pointerPosition() orelse return rest;
    const bounds = cx.bounds(id) orelse return rest;
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    // Pointer movement inside one hit target does not otherwise invalidate the frame.
    cx.requestRenderAfter(16);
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
    const radius = bounds.width * 0.44;
    const tick_color: Color = .hex(0x9aafbf);
    for (clock_ticks, 0..) |direction, tick| {
        const length: f32 = if (tick % 5 == 0) 4.5 else 1.8;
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
    painter.line(center, hand_tip(&center, radius * 0.65, hours / 12), 1.6, ink);
    painter.line(center, hand_tip(&center, radius * 0.83, minutes / 60), 1.4, ink);
    painter.line(center, hand_tip(&center, radius * 0.86, seconds / 60), 0.9, tick_color);
    painter.circle(center, 3.4, ink);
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
        cx.render(ui.box(.{ .style = panel_style }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .center_cross,
            } }, .{
                ui.text("Tasks", heading_text), spacer,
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
            ui.text(group, small_text),
            if (counts.visible == 0) ui.text(
                if (done) "No completed tasks yet." else "Nothing planned for this day.",
                small_text,
            ) else null,
            if (counts.visible != 0) ui.box(.{ .key = .{ .name = "task list" }, .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .gap = 6,
                .scroll = .{},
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
        cx.render(ui.box(.{
            .actions = &.{.{ .action = ui.action(AddTask), .handler = add }},
            .style = .{ .width = .{ .grow = 1 }, .gap = 4 },
        }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .alignment = .center_cross,
                .gap = 5,
            } }, .{
                components.TextInput{
                    .key = "new task",
                    .bind = &state.draft,
                    .placeholder = "Add a task…",
                    .accessible_name = "New task",
                    .width = null,
                    .padding = 8,
                    .border_color = .hex(0xf5fbff),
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
                        .background = .{ .rgba = frost },
                        .corner_radius = .all(8),
                        .cursor = .pointer,
                    },
                }, .{icon(Lucide.plus, &ink, 19)}),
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
                    .height = .{ .fixed = 42 },
                    .alignment = .center_cross,
                    .padding = .{ .left = 10, .right = 10 },
                    .gap = 9,
                    .background = .{ .rgba = if (cx.hovered(cx.id(key))) white else frost },
                    .corner_radius = .all(9),
                    .border = edge,
                    .cursor = .pointer,
                },
            }, .{
                if (task.done)
                    icon(Lucide.circle_check, &muted, 17)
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
