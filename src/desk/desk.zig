//! `desk`: the user's screen, mouse and keyboard (docs: DESIGN). One call is a list of short
//! steps; the answer is what stands on the screen after them.
const std = @import("std");
const builtin = @import("builtin");
const guard = @import("guard.zig");
const keys = @import("keys.zig");
const picture = @import("../tools/picture.zig");
const Allocator = std.mem.Allocator;

pub const Shot = struct { rgb: []const u8, w: usize, h: usize };
pub const Window = struct {
    pid: i32 = 0,
    app: []const u8 = "",
    title: []const u8 = "",
    id: []const u8 = "",
    min: bool = false, // minimized
    active: bool = false,
    desktop: bool = false, // the wallpaper's window
    x: f64 = 0, // the content, in the compositor's units
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    fx: f64 = 0, // with its frame
    fy: f64 = 0,
    fw: f64 = 0,
    fh: f64 = 0,
};
/// The windows, bottom first.
pub const View = struct { cursor: [2]f64, size: [2]f64, windows: []const Window };
pub const Element = struct {
    role: []const u8,
    name: []const u8 = "",
    value: []const u8 = "",
    password: bool = false,
    focused: bool = false,
    off: bool = false,
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
};

/// What the system does for us; a test has its own.
pub const Os = struct {
    ctx: *anyopaque,
    vt: *const struct {
        capture: *const fn (*anyopaque, Allocator) anyerror!Shot,
        /// `stopped` is set when Esc was pressed.
        view: *const fn (*anyopaque, Allocator, stopped: *bool) anyerror!View,
        elements: *const fn (*anyopaque, Allocator, Window) anyerror![]Element,
        move: *const fn (*anyopaque, f64, f64) anyerror!void,
        button: *const fn (*anyopaque, u32, bool) anyerror!void,
        scroll: *const fn (*anyopaque, i32, i32) anyerror!void,
        key: *const fn (*anyopaque, u32, bool) anyerror!void,
        stroke: *const fn (*anyopaque, u21) anyerror!?keys.Stroke,
        /// Whether Esc is watched for; off while we press it ourselves.
        esc: *const fn (*anyopaque, bool) void,
        pause: *const fn (*anyopaque, u32) void,
        /// Bring the window of this id forward.
        activate: *const fn (*anyopaque, []const u8) anyerror!void,
    },
};

pub const Step = union(enum) {
    look: bool, // the active window only
    click: struct { at: Target, button: u32 = btn_left, times: u8 = 1 },
    type: []const u8,
    key: struct { codes: [4]u32, n: usize, name: []const u8 },
    scroll: struct { dx: i32 = 0, dy: i32 = 0 },
    wait: u32,
    focus: []const u8,
};
pub const Target = union(enum) { element: usize, at: [2]f64 };

const btn_left = 0x110;
const btn_right = 0x111;
const btn_middle = 0x112;

/// "click e3", "double 512,300", "type hello", "key ctrl+s", "scroll down 3", "wait 500", "look window".
pub fn parse(s: []const u8) !Step {
    const t = std.mem.trimStart(u8, s, " ");
    const sp = std.mem.indexOfScalar(u8, t, ' ') orelse t.len;
    const verb = t[0..sp];
    const rest = if (sp < t.len) t[sp + 1 ..] else "";
    const arg = std.mem.trim(u8, rest, " ");
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(verb, "look")) return .{ .look = eq(arg, "window") };
    if (eq(verb, "click")) return .{ .click = .{ .at = try target(arg) } };
    if (eq(verb, "double")) return .{ .click = .{ .at = try target(arg), .times = 2 } };
    if (eq(verb, "right")) return .{ .click = .{ .at = try target(arg), .button = btn_right } };
    if (eq(verb, "middle")) return .{ .click = .{ .at = try target(arg), .button = btn_middle } };
    if (eq(verb, "type")) return if (rest.len > 0 and rest.len <= 4000) .{ .type = rest } else error.BadStep;
    if (eq(verb, "key")) {
        var k: @FieldType(Step, "key") = .{ .codes = undefined, .n = 0, .name = arg };
        var it = std.mem.splitScalar(u8, arg, '+');
        while (it.next()) |name| {
            if (k.n == 4) return error.BadStep;
            // (a letter's code is found in the layout when it is pressed: kept as 0x1000000 + c)
            k.codes[k.n] = keys.code(name) orelse if (name.len == 1 and std.ascii.isPrint(name[0])) 0x1000000 + @as(u32, std.ascii.toLower(name[0])) else return error.BadStep;
            k.n += 1;
        }
        return .{ .key = k };
    }
    if (eq(verb, "scroll")) {
        var it = std.mem.tokenizeScalar(u8, arg, ' ');
        const dir = it.next() orelse return error.BadStep;
        const n: i32 = std.math.clamp(if (it.next()) |x| std.fmt.parseInt(i32, x, 10) catch return error.BadStep else 3, 1, 50);
        if (eq(dir, "down")) return .{ .scroll = .{ .dy = n } };
        if (eq(dir, "up")) return .{ .scroll = .{ .dy = -n } };
        if (eq(dir, "right")) return .{ .scroll = .{ .dx = n } };
        if (eq(dir, "left")) return .{ .scroll = .{ .dx = -n } };
        return error.BadStep;
    }
    if (eq(verb, "focus")) return if (arg.len > 0) .{ .focus = arg } else error.BadStep;
    if (eq(verb, "wait")) return .{ .wait = @min(10_000, std.fmt.parseInt(u32, arg, 10) catch return error.BadStep) };
    return error.BadStep;
}

fn target(s: []const u8) !Target {
    if (s.len > 1 and s[0] == 'e') return .{ .element = std.fmt.parseInt(usize, s[1..], 10) catch return error.BadStep };
    var it = std.mem.tokenizeAny(u8, s, ", ");
    var p: [2]f64 = undefined;
    for (&p) |*v| {
        v.* = std.fmt.parseFloat(f64, it.next() orelse return error.BadStep) catch return error.BadStep;
        if (!(v.* >= 0 and v.* <= 1000)) return error.BadStep;
    }
    if (it.next() != null) return error.BadStep;
    return .{ .at = p };
}

pub const Answer = struct {
    text: []const u8,
    ok: bool = true,
    /// The user stopped it: the reply ends here.
    stop: bool = false,
    picture: ?picture.Picture = null,
};

/// The one at the keyboard: asked about an action (false: no); `broke`: they broke the reply off.
pub const Asker = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque, what: []const u8) anyerror!bool,
    broke: ?*const fn (*anyopaque) bool = null,
};

pub const Desk = struct {
    os: Os,
    own: []const i32, // Zinc's process and its parents: never acted on
    arena: std.heap.ArenaAllocator, // the last answer's elements and windows
    list: []const Element = &.{},
    shown: u64 = 0, // the hash of the last picture sent
    /// The last picture's place, in the compositor's units: what x,y of 0-1000 mean.
    frame: [4]f64 = .{ 0, 0, 0, 0 },
    cursor: ?[2]f64 = null, // where we left it
    stopped: bool = false,
    user: ?Asker = null, // of the running call

    pub fn init(gpa: Allocator, os: Os, own: []const i32) Desk {
        return .{ .os = os, .own = own, .arena = .init(gpa) };
    }

    pub fn deinit(d: *Desk) void {
        d.os.vt.esc(d.os.ctx, false);
        d.arena.deinit();
    }

    /// A new message of the user's: what stopped it is over.
    pub fn again(d: *Desk) void {
        d.stopped = false;
        d.cursor = null;
    }

    /// The reply is over: Esc is the user's own again.
    pub fn idle(d: *Desk) void {
        d.os.vt.esc(d.os.ctx, false);
        d.cursor = null;
    }

    const halt = "Stopped: the user moved the mouse or pressed Esc. Do nothing more with the computer until they ask.";

    /// The screen now, unless the user took over.
    fn see(d: *Desk, a: Allocator) !View {
        var esc = false;
        const v = try d.os.vt.view(d.os.ctx, a, &esc);
        if (d.cursor) |c| if (@abs(v.cursor[0] - c[0]) > 3 or @abs(v.cursor[1] - c[1]) > 3) {
            esc = true;
        };
        if (d.user) |u| if (u.broke) |f| if (f(u.ctx)) {
            esc = true;
        };
        if (esc) d.stopped = true;
        if (d.stopped) return error.UserStopped;
        d.cursor = v.cursor;
        return v;
    }

    pub fn run(d: *Desk, a: Allocator, steps: []const []const u8, ask: Asker) !Answer {
        if (d.stopped) return .{ .text = halt, .ok = false, .stop = true };
        if (steps.len > 30) return .{ .text = "Not run: at most 30 steps a call.", .ok = false };
        // all read first: a slip in the last step must not leave the first ones done
        const todo = try a.alloc(Step, steps.len);
        for (steps, todo) |s, *t| t.* = parse(s) catch return .{ .text = try std.fmt.allocPrint(a, "Not run: cannot read the step \"{s}\". Steps: look, look window, focus NAME, click e3, click 500,500, double, right, type TEXT, key ctrl+s, scroll down 3, wait 500.", .{s}), .ok = false };
        d.os.vt.esc(d.os.ctx, true);
        d.user = ask;
        defer d.user = null;
        var said: std.ArrayList(u8) = .empty;
        var window_only = false;
        var ok = true;
        for (todo, steps) |step, words| {
            const no = d.one(a, step, ask, &window_only) catch |e| switch (e) {
                error.UserStopped => return .{ .text = halt, .ok = false, .stop = true },
                else => try std.fmt.allocPrint(a, "it failed ({s})", .{@errorName(e)}),
            };
            if (no) |why| {
                try said.print(a, "Stopped at \"{s}\": {s}.\n", .{ words, why });
                ok = false;
                break;
            }
            if (step != .look) try said.print(a, "Done: {s}\n", .{words});
        }
        var out = d.look(a, window_only, said.items) catch |e| switch (e) {
            error.UserStopped => return .{ .text = halt, .ok = false, .stop = true },
            else => return .{ .text = try std.fmt.allocPrint(a, "{s}The screen cannot be read ({s}).", .{ said.items, @errorName(e) }), .ok = false },
        };
        out.ok = ok;
        return out;
    }

    /// Null: done. Else why not.
    fn one(d: *Desk, a: Allocator, step: Step, ask: Asker, window_only: *bool) !?[]const u8 {
        const os = d.os;
        switch (step) {
            .look => |w| window_only.* = w,
            .wait => |ms| {
                var left = ms;
                while (left > 0) {
                    const n = @min(left, 250);
                    os.vt.pause(os.ctx, n);
                    left -= n;
                    _ = try d.see(a);
                }
            },
            .focus => |name| {
                const v = try d.see(a);
                const w = for (v.windows) |w| {
                    if (w.desktop) continue;
                    if (std.ascii.findIgnoreCase(w.title, name) != null or std.ascii.findIgnoreCase(w.app, name) != null) {
                        if (guard.window(w, d.own) == null) break w;
                    }
                } else return "no window of that name that may be used";
                try os.vt.activate(os.ctx, w.id);
                os.vt.pause(os.ctx, 200);
            },
            .click => |c| {
                const v = try d.see(a);
                var named: []const u8 = "";
                const p: [2]f64 = switch (c.at) {
                    .element => |n| blk: {
                        if (n == 0 or n > d.list.len) return "there is no such element in the last answer";
                        const e = d.list[n - 1];
                        named = e.name;
                        break :blk .{ e.x + e.w / 2, e.y + e.h / 2 };
                    },
                    .at => |q| blk: {
                        if (d.frame[2] == 0) return "look first: there is no picture yet to point in";
                        break :blk .{ d.frame[0] + q[0] / 1000 * d.frame[2], d.frame[1] + q[1] / 1000 * d.frame[3] };
                    },
                };
                const w = under(v, p) orelse return "nothing is there";
                if (guard.window(w, d.own)) |why| return why;
                const there = try os.vt.elements(os.ctx, a, w);
                if (guard.fields(there)) |why| return why;
                // the name of what stands at the point, the smallest first
                var best: f64 = std.math.floatMax(f64);
                if (named.len == 0) for (there) |e| if (p[0] >= e.x and p[0] < e.x + e.w and p[1] >= e.y and p[1] < e.y + e.h and e.w * e.h < best) {
                    best = e.w * e.h;
                    named = e.name;
                };
                if (guard.risky(named)) {
                    if (!try d.may(ask, w, try std.fmt.allocPrint(a, "click \"{s}\" in {s}", .{ named, w.title }))) return "the user said no to it";
                    const now = under(try d.see(a), p) orelse return "the window is gone";
                    if (!std.mem.eql(u8, now.id, w.id)) return "another window is in the way now";
                } else _ = try d.see(a);
                try os.vt.move(os.ctx, p[0], p[1]);
                d.cursor = p;
                for (0..c.times) |_| {
                    try os.vt.button(os.ctx, c.button, true);
                    try os.vt.button(os.ctx, c.button, false);
                }
                os.vt.pause(os.ctx, 100);
            },
            .scroll => |s| {
                const v = try d.see(a);
                const w = active(v) orelse return "no window is active";
                if (guard.window(w, d.own)) |why| return why;
                var p = v.cursor;
                if (p[0] < w.x or p[0] >= w.x + w.w or p[1] < w.y or p[1] >= w.y + w.h) {
                    p = .{ w.x + w.w / 2, w.y + w.h / 2 };
                    try os.vt.move(os.ctx, p[0], p[1]);
                    d.cursor = p;
                }
                try os.vt.scroll(os.ctx, s.dx, s.dy);
                os.vt.pause(os.ctx, 100);
            },
            .type => |text| {
                const w = try d.typing(a) orelse return "no window is active";
                if (try d.barred(a, w)) |why| return why;
                if (guard.shell(w) and !try d.may(ask, w, try std.fmt.allocPrint(a, "type \"{s}\" into {s}", .{ text, w.title }))) return "the user said no to it";
                // a space presses a focused button: type only into a field
                if (try d.pressable(a, w)) |b| return try std.fmt.allocPrint(a, "the focus is on \"{s}\", not in a field: click the field first", .{b});
                if (std.mem.indexOfScalar(u8, text, '\t') != null) return "a tab moves the focus: use key tab, then type";
                // every letter is found before the first is pressed
                var it = (std.unicode.Utf8View.init(text) catch return "that is not text").iterator();
                var strokes: std.ArrayList(keys.Stroke) = .empty;
                while (it.nextCodepoint()) |c| try strokes.append(a, try os.vt.stroke(os.ctx, c) orelse return try std.fmt.allocPrint(a, "this keyboard layout has no key for U+{X}", .{c}));
                for (strokes.items, 0..) |k, i| {
                    if (i % 16 == 0) {
                        const now = try d.typing(a) orelse return "no window is active any more";
                        if (now.pid != w.pid or !std.mem.eql(u8, now.id, w.id)) return "another window came forward while typing";
                    }
                    for (k.mods) |m| if (m != 0) try os.vt.key(os.ctx, m, true);
                    try os.vt.key(os.ctx, k.code, true);
                    try os.vt.key(os.ctx, k.code, false);
                    for (k.mods) |m| if (m != 0) try os.vt.key(os.ctx, m, false);
                }
                os.vt.pause(os.ctx, 100);
            },
            .key => |k| {
                const codes = k.codes[0..k.n];
                // switching windows and the launcher are the compositor's keys: no window gets them
                if (std.mem.eql(u32, codes, &.{125}) or std.mem.eql(u32, codes, &.{ 56, 15 })) {
                    _ = try d.see(a);
                    for (codes) |c| try os.vt.key(os.ctx, c, true);
                    var i = codes.len;
                    while (i > 0) : (i -= 1) try os.vt.key(os.ctx, codes[i - 1], false);
                    os.vt.pause(os.ctx, 300);
                    return null;
                }
                const w = try d.typing(a) orelse return "no window is active";
                if (try d.barred(a, w)) |why| return why;
                if (std.mem.indexOfScalar(u32, codes, 29) != null and std.mem.indexOfScalar(u32, codes, 56) != null) return "ctrl+alt keys belong to the system";
                var del = std.mem.indexOfScalar(u32, codes, 111) != null;
                // enter or space on a focused button is a click on it
                if (std.mem.indexOfScalar(u32, codes, 28) != null or std.mem.indexOfScalar(u32, codes, 57) != null) {
                    if (try d.pressable(a, w)) |b| del = del or guard.risky(b);
                }
                if ((del or guard.shell(w)) and !try d.may(ask, w, try std.fmt.allocPrint(a, "press {s} in {s}", .{ k.name, w.title }))) return "the user said no to it";
                var real: [4]u32 = undefined;
                for (codes, 0..) |c, i| real[i] = if (c < 0x1000000) c else (try os.vt.stroke(os.ctx, @intCast(c - 0x1000000)) orelse return "this keyboard layout has no such key").code;
                const esc = std.mem.indexOfScalar(u32, codes, 1) != null;
                if (esc) os.vt.esc(os.ctx, false); // ours, not the user's
                defer if (esc) os.vt.esc(os.ctx, true);
                for (real[0..k.n]) |c| try os.vt.key(os.ctx, c, true);
                var i = k.n;
                while (i > 0) : (i -= 1) try os.vt.key(os.ctx, real[i - 1], false);
                os.vt.pause(os.ctx, 100);
            },
        }
        return null;
    }

    /// The name of what a space or enter would press now; null in a field, or when nothing tells.
    fn pressable(d: *Desk, a: Allocator, w: Window) !?[]const u8 {
        const presses = [_][]const u8{ "button", "checkbox", "radio", "switch", "menu", "tab", "link" };
        for (try d.os.vt.elements(d.os.ctx, a, w)) |e| if (e.focused) {
            for (presses) |r| if (std.mem.eql(u8, e.role, r)) return e.name;
        };
        return null;
    }

    /// Ask, then bring the window back: answering took the user to the chat.
    fn may(d: *Desk, ask: Asker, w: Window, what: []const u8) !bool {
        d.os.vt.esc(d.os.ctx, false); // Esc answers the question, in the chat
        defer d.os.vt.esc(d.os.ctx, true);
        if (!try ask.f(ask.ctx, what)) return false;
        d.cursor = null; // the user may have moved it to answer
        try d.os.vt.activate(d.os.ctx, w.id);
        d.os.vt.pause(d.os.ctx, 300);
        return true;
    }

    fn typing(d: *Desk, a: Allocator) !?Window {
        return active(try d.see(a));
    }

    fn barred(d: *Desk, a: Allocator, w: Window) !?[]const u8 {
        return guard.window(w, d.own) orelse guard.fields(try d.os.vt.elements(d.os.ctx, a, w));
    }

    pub fn active(v: View) ?Window {
        for (v.windows) |w| if (w.active and !w.desktop and !w.min) return w;
        return null;
    }

    /// The topmost window at p, frame included.
    pub fn under(v: View, p: [2]f64) ?Window {
        var i = v.windows.len;
        while (i > 0) {
            i -= 1;
            const w = v.windows[i];
            if (!w.min and p[0] >= w.fx and p[0] < w.fx + w.fw and p[1] >= w.fy and p[1] < w.fy + w.fh) return w;
        }
        return null;
    }

    /// The screen once it stands still (a second at most).
    fn settled(d: *Desk, a: Allocator) !Shot {
        const gpa = d.arena.child_allocator; // frames come and go: not the call's arena
        var last = try d.os.vt.capture(d.os.ctx, gpa);
        defer gpa.free(last.rgb);
        for (0..6) |_| {
            d.os.vt.pause(d.os.ctx, 150);
            const next = try d.os.vt.capture(d.os.ctx, gpa);
            const same = std.mem.eql(u8, last.rgb, next.rgb);
            gpa.free(last.rgb);
            last = next;
            if (same) break;
        }
        return .{ .rgb = try a.dupe(u8, last.rgb), .w = last.w, .h = last.h };
    }

    fn look(d: *Desk, a: Allocator, window_only: bool, said: []const u8) !Answer {
        const shot = try d.settled(a);
        const v = try d.see(a);
        const keep = d.arena.allocator();
        _ = d.arena.reset(.retain_capacity);
        d.list = &.{};
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, said);
        const w = active(v);
        if (w) |x| {
            try out.print(a, "Active window: {s} ({s})\n", .{ x.title, x.app });
            if (guard.window(x, d.own)) |why| try out.print(a, "It is left alone: {s}.\n", .{why}) else {
                d.list = d.os.vt.elements(d.os.ctx, keep, x) catch &.{};
                for (d.list, 1..) |e, n| {
                    try out.print(a, "e{d} {s}", .{ n, e.role });
                    if (e.name.len > 0) try out.print(a, " \"{s}\"", .{e.name});
                    if (e.value.len > 0 and !e.password) try out.print(a, " = \"{s}\"", .{e.value});
                    try out.print(a, "{s}{s}\n", .{ if (e.focused) " (focused)" else "", if (e.off) " (off)" else "" });
                }
                if (d.list.len == 0) try out.appendSlice(a, "Its program tells no buttons or fields: go by the picture.\n");
            }
        }
        try out.appendSlice(a, "Other windows:");
        for (v.windows) |x| if (!x.active and !x.desktop and x.title.len > 0) try out.print(a, " \"{s}\"", .{x.title});
        try out.append(a, '\n');

        // the picture: native pixels, padded to the encoder's step, so nothing is scaled
        const scale = @as(f64, @floatFromInt(shot.w)) / v.size[0];
        var r: [4]usize = .{ 0, 0, shot.w, shot.h };
        if (window_only) if (w) |x| {
            const px: usize = @intFromFloat(std.math.clamp(x.fx * scale, 0, @as(f64, @floatFromInt(shot.w - 1))));
            const py: usize = @intFromFloat(std.math.clamp(x.fy * scale, 0, @as(f64, @floatFromInt(shot.h - 1))));
            r = .{ px, py, std.math.clamp(@as(usize, @intFromFloat(x.fw * scale)), 1, shot.w - px), std.math.clamp(@as(usize, @intFromFloat(x.fh * scale)), 1, shot.h - py) };
        };
        const pw = std.mem.alignForward(usize, @max(r[2], 320), 32);
        const ph = std.mem.alignForward(usize, @max(r[3], 224), 32);
        const planes = try a.alloc(u8, 3 * pw * ph);
        @memset(planes, 0);
        for (0..r[3]) |y| for (0..r[2]) |x| for (0..3) |ch| {
            planes[ch * pw * ph + y * pw + x] = shot.rgb[((r[1] + y) * shot.w + r[0] + x) * 3 + ch];
        };
        d.frame = .{ @as(f64, @floatFromInt(r[0])) / scale, @as(f64, @floatFromInt(r[1])) / scale, @as(f64, @floatFromInt(pw)) / scale, @as(f64, @floatFromInt(ph)) / scale };
        const hash = std.hash.Wyhash.hash(pw, planes);
        if (hash == d.shown) {
            try out.appendSlice(a, "The screen has not changed since the last picture.\n");
            return .{ .text = out.items };
        }
        var png = try picture.pngAt(a, planes, pw, ph, .level_1);
        if (png.len > picture.max_send) png = try picture.pngAt(a, planes, pw, ph, .level_9);
        d.shown = hash;
        try out.appendSlice(a, "The picture: x,y for click are 0-1000 across and down it.\n");
        return .{ .text = out.items, .picture = .{ .path = "screen", .bytes = png, .kind = .png, .w = pw, .h = ph } };
    }
};

test "desk: steps are read, or refused whole" {
    try std.testing.expectEqual(3, (try parse("click e3")).click.at.element);
    try std.testing.expectEqual([2]f64{ 512, 300 }, (try parse("double 512,300")).click.at.at);
    try std.testing.expectEqualStrings("hello  there ", (try parse("type hello  there ")).type);
    try std.testing.expectEqual(2, (try parse("key ctrl+s")).key.n);
    try std.testing.expectEqual(-3, (try parse("scroll up")).scroll.dy);
    for ([_][]const u8{ "click", "click 2000,1", "click e", "key hyper+x", "press a", "type ", "scroll sideways" }) |s| try std.testing.expectError(error.BadStep, parse(s));
}

test {
    _ = guard;
    _ = keys;
    _ = @import("fake_test.zig");
}
