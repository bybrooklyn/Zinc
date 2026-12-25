//! /config: what a user may want to set, in the question panel. Kept in the server's
//! settings.json, beside what the web page keeps there, and in force at once.
const std = @import("std");
const settings = @import("../../server/settings_api.zig");
const think_level = @import("../../tok/think_level.zig");
const hc = @import("../hclient.zig");
const panel = @import("panel.zig");
const allowed = @import("allowed.zig");
const brings = @import("brings.zig");
const Chat = @import("repl.zig").Chat;
const eql = std.mem.eql;

const Value = struct { is: []const u8, label: []const u8, note: []const u8 = "" };
const Pref = struct { name: []const u8, text: []const u8, values: []const Value, get: *const fn (settings.Settings) []const u8, put: []const u8 };

/// `put`: the request that saves a value, `$` standing for it.
const prefs = [_]Pref{
    .{ .name = "Start mode", .text = "How should Zinc start in a project?", .get = mode, .put = "{\"tools\":{\"mode\":\"$\"}}", .values = &.{
        .{ .is = "auto", .label = "Auto", .note = "It works by itself. What reaches outside the project is checked first." },
        .{ .is = "manual", .label = "Manual", .note = "It asks before each change and command." },
    } },
    .{ .name = "Thinking", .text = "How long may it think before it answers?", .get = thinking, .put = "{\"thinking\":\"$\"}", .values = &.{
        .{ .is = "auto", .label = "By the message", .note = "Short for small things, longer for hard ones." },
        .{ .is = "off", .label = "Off" },
        .{ .is = "low", .label = "Low", .note = "Up to 512 tokens." },
        .{ .is = "medium", .label = "Medium", .note = "Up to 2K." },
        .{ .is = "high", .label = "High", .note = "Up to 8K." },
        .{ .is = "xhigh", .label = "Very high", .note = "Up to 32K." },
    } },
    .{ .name = "Thinking on screen", .text = "How much of the thinking should show?", .get = shown, .put = "{\"chat\":{\"thinking\":\"$\"}}", .values = &.{
        .{ .is = "lines", .label = "The last 3 lines", .note = "They fold into one when it is done." },
        .{ .is = "line", .label = "One line", .note = "What it is working on, no more." },
        .{ .is = "all", .label = "All of it", .note = "It stays above the answer." },
    } },
    .{ .name = "Stays after leaving", .text = "What should stay in the terminal when you leave?", .get = screen, .put = "{\"chat\":{\"screen\":\"$\"}}", .values = &.{
        .{ .is = "own", .label = "Nothing", .note = "The terminal is as it was before. zinc -c brings the chat back." },
        .{ .is = "terminal", .label = "The whole chat", .note = "It is written into the terminal's own history, from the next start on." },
    } },
    .{ .name = "Notifications", .text = "Tell you on the desktop when a long answer is ready, or a question waits?", .get = notify, .put = "{\"chat\":{\"notify\":$}}", .values = &.{
        .{ .is = "true", .label = "Yes" },
        .{ .is = "false", .label = "No" },
    } },
} ++ if (@import("builtin").os.tag == .macos) [_]Pref{stay} else [_]Pref{};

const stay: Pref = .{ .name = "Stays awake", .text = "Keep this Mac awake while Zinc works?", .get = awake, .put = "{\"chat\":{\"awake\":$}}", .values = &.{
    .{ .is = "true", .label = "Yes", .note = "Until the answer is there. The screen may still go dark." },
    .{ .is = "false", .label = "No", .note = "It may fall asleep in the middle of a task." },
} };

fn mode(s: settings.Settings) []const u8 {
    return s.tools.mode;
}
fn thinking(s: settings.Settings) []const u8 {
    return s.thinking;
}
fn shown(s: settings.Settings) []const u8 {
    return s.chat.thinking;
}
fn screen(s: settings.Settings) []const u8 {
    return s.chat.screen;
}
fn notify(s: settings.Settings) []const u8 {
    return if (s.chat.notify) "true" else "false";
}
fn awake(s: settings.Settings) []const u8 {
    return if (s.chat.awake) "true" else "false";
}

/// What of the settings a running chat follows.
pub fn apply(c: *Chat, s: settings.Settings) void {
    if (c.coder) |k| k.mode = if (eql(u8, s.tools.mode, "manual")) .manual else .auto;
    if (think_level.parse(s.thinking)) |l| c.convo.think = l;
    c.disp.show_thinking = eql(u8, s.chat.thinking, "all");
    c.disp.rows_shown = if (eql(u8, s.chat.thinking, "line")) 0 else std.math.maxInt(usize);
    c.notify = s.chat.notify;
    c.awake.wanted = s.chat.awake;
    c.own_screen = !eql(u8, s.chat.screen, "terminal");
}

const gone = "Zinc's server does not answer, and it keeps the settings. zn serve starts it.";

pub fn run(c: *Chat) !void {
    const show = c.disp.panel orelse return c.note("/config needs a terminal it can draw in; the settings are in ~/.zinc/settings.json", .{});
    if (c.eng != .remote) return c.note("/config works with a running server (`zn serve`)", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const r = c.eng.remote;
    var at: usize = 0;
    while (true) {
        const got = ask(c, a, r, "GET", "") catch return c.fail("{s}", .{gone});
        const s = parse(a, got.body);
        var list: [prefs.len + 2]panel.Choice = undefined;
        for (prefs, list[0..prefs.len]) |p, *x| x.* = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{s}", .{ p.name, if (p.get == thinking) try here(a, c, p, s) else label(p, p.get(s)) }) };
        const rules: []const allowed.Rule = if (c.coder) |k| allowed.list(a, c.io, k.allow_file, k.project.root) catch &.{} else &.{};
        const project = c.coder != null;
        const last = prefs.len + @intFromBool(project);
        if (project) list[prefs.len] = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{s}", .{ "This project", try brings.short(a, c) }) };
        list[last] = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{d} command{s}", .{ "Always allowed here", rules.len, if (rules.len == 1) "" else "s" }) };
        const i = try pick(c, show, .{ .text = "Settings", .choices = list[0 .. last + @intFromBool(rules.len > 0)], .other = "", .at = at }) orelse return;
        at = i;
        if (project and i == prefs.len) {
            if (try brings.run(c, show)) return; // it was shown in the chat
            continue;
        }
        if (i == last) {
            const all = try a.alloc(panel.Choice, @min(rules.len, panel.max_choices));
            for (all, rules[0..all.len]) |*x, y| x.* = .{ .label = y.text, .note = if (y.outside) "With your logins." else "In the sandbox, when it asks first." };
            const j = try pick(c, show, .{ .text = "Which one should it ask about again?", .choices = all, .other = "" }) orelse continue;
            try allowed.remove(a, c.io, c.coder.?.allow_file, c.coder.?.project.root, rules[j]);
            try c.note("It asks about {s} again", .{rules[j].text});
            continue;
        }
        const p = prefs[i];
        var vs: [8]panel.Choice = undefined;
        var now: usize = 0;
        for (p.values, vs[0..p.values.len], 0..) |v, *x, j| {
            x.* = .{ .label = v.label, .note = v.note };
            if (if (p.get == thinking) std.meta.eql(think_level.parse(v.is), @as(?think_level.Level, c.convo.think)) else eql(u8, v.is, p.get(s))) now = j;
        }
        const j = try pick(c, show, .{ .text = p.text, .choices = vs[0..p.values.len], .other = "", .at = now }) orelse continue;
        const resp = ask(c, a, r, "PUT", try body(a, p, p.values[j].is)) catch return c.fail("{s}", .{gone});
        if (resp.status != 200) return c.fail("the server did not take that setting ({d})", .{resp.status});
        apply(c, parse(a, resp.body));
        try c.note("{s}: {s}", .{ p.name, p.values[j].label });
    }
}

/// The settings route of the server; in a chat without one, the same code here.
fn ask(c: *Chat, a: std.mem.Allocator, r: *const @import("remote.zig").Remote, method: []const u8, put: []const u8) !hc.Resp {
    const path = "/zinc/settings";
    const w = r.who;
    if (r.port != 0 or w == null) return hc.fetch(a, method, r.port, path, r.key, put, 10);
    const got = try settings.handle(a, c.io, std.fs.path.dirname(w.?.data) orelse "", method, path, put, null, .{ .peer = .loopback, .keyed = true }) orelse return error.BadReply;
    return .{ .status = if (std.mem.startsWith(u8, got.status, "200")) 200 else 400, .body = got.body };
}

pub fn pick(c: *Chat, show: anytype, q: panel.Question) !?usize {
    const qs = [_]panel.Question{q};
    var p: panel.Panel = .init(c.gpa, "", &qs);
    p.own = true;
    defer p.deinit();
    show.f(show.ctx, &p);
    if (p.state != .done) return null;
    return p.cur[0];
}

fn parse(a: std.mem.Allocator, s: []const u8) settings.Settings {
    return std.json.parseFromSliceLeaky(settings.Settings, a, s, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

/// How long this chat thinks: /think can have said something else than the settings.
fn here(a: std.mem.Allocator, c: *const Chat, p: Pref, s: settings.Settings) ![]const u8 {
    const now = c.convo.think;
    if (think_level.parse(s.thinking)) |l| if (std.meta.eql(l, now)) return label(p, s.thinking);
    var b: [24]u8 = undefined;
    const name = label(p, think_level.name(&b, now));
    return std.fmt.allocPrint(a, "{s}{s}, in this chat", .{ if (std.ascii.isDigit(name[0])) "Up to " else "", if (std.ascii.isDigit(name[0])) try std.fmt.allocPrint(a, "{s} tokens", .{name}) else name });
}

fn label(p: Pref, is: []const u8) []const u8 {
    for (p.values) |v| if (eql(u8, v.is, is)) return v.label;
    return is;
}

fn body(a: std.mem.Allocator, p: Pref, is: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, a, p.put, "$", is);
}

test "chat /config: a server that is gone is told, and the chat goes on" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const T = struct {
        fn none(_: *anyopaque, _: *panel.Panel) void {}
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var r: @import("remote.zig").Remote = .{ .gpa = std.testing.allocator, .port = 1 };
    var c = Chat.init(std.testing.allocator, std.testing.io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.disp.panel = .{ .ctx = &r, .f = T.none };
    try std.testing.expect(try c.line("/config"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "does not answer") != null);
}

test "chat /config: every value saves as the settings route takes it, and reads back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    for (prefs ++ [_]Pref{stay}) |p| for (p.values) |v| {
        const r = (try settings.handle(a, std.testing.io, home, "PUT", "/zinc/settings", try body(a, p, v.is), null, .{ .peer = .loopback, .keyed = true })).?;
        try std.testing.expectEqualStrings("200 OK", r.status);
        try std.testing.expectEqualStrings(v.is, p.get(settings.load(a, std.testing.io, home)));
        try std.testing.expectEqualStrings(v.label, label(p, v.is));
    };
}

test "chat /config: Thinking is what this chat does, also after /think" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var c: Chat = undefined;
    const p = for (prefs) |p| {
        if (p.get == thinking) break p;
    } else unreachable;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "high", "high", "High" },                            .{ "high", "off", "Off, in this chat" },
        .{ "auto", "auto", "By the message" },                  .{ "auto", "low", "Low, in this chat" },
        .{ "auto", "3000", "Up to 3000 tokens, in this chat" },
    }) |x| {
        c.convo.think = think_level.parse(x[1]).?;
        try std.testing.expectEqualStrings(x[2], try here(ar.allocator(), &c, p, .{ .thinking = x[0] }));
    }
}
