//! /config: what a user may want to set, in the question panel. Kept in the server's
//! settings.json, beside what the web page keeps there, and in force at once.
const std = @import("std");
const settings = @import("../../server/settings_api.zig");
const think_level = @import("../../tok/think_level.zig");
const hc = @import("../hclient.zig");
const panel = @import("panel.zig");
const allowed = @import("allowed.zig");
const brings = @import("brings.zig");
const opens = @import("opens.zig");
const helpers = @import("helpers.zig");
const search_set = @import("search_set.zig");
const servers = @import("servers.zig");
const Chat = @import("repl.zig").Chat;
const RemoteMode = @import("repl.zig").RemoteMode;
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
    .{ .name = "Files open in", .text = "Where should a file open that you click in the chat?", .get = editor, .put = "{\"chat\":{\"editor\":\"$\"}}", .values = blk: {
        const all = std.enums.values(opens.Choice);
        var l: [all.len]Value = undefined;
        for (all, &l) |x, *v| v.* = .{ .is = @tagName(x), .label = x.label() };
        const l_ = l;
        break :blk &l_;
    } },
    memory,
    .{ .name = "Language servers", .text = "Should your language servers look at each change?", .get = lsp, .put = "{\"chat\":{\"lsp\":$}}", .values = &.{
        .{ .is = "false", .label = "No" },
        .{ .is = "true", .label = "Yes", .note = "The model hears at once what it broke, in other files too." },
    } },
    .{ .name = "Qwen4 with zn chat", .text = "What should zn chat do when Qwen4 does not run yet?", .get = ownStart, .put = "{\"chat\":{\"own\":\"$\"}}", .values = &.{
        .{ .is = "ask", .label = "Ask first", .note = "When another model could answer, too." },
        .{ .is = "always", .label = "Start it", .note = "It loads behind the chat, and goes on when you leave." },
    } },
    .{ .name = "Reachable from phone", .text = "Make new sessions reachable from your phone or another computer?", .get = remoteMode, .put = "{\"chat\":{\"remote\":\"$\"}}", .values = &.{
        .{ .is = "ask", .label = "Ask first", .note = "Once, at the first interactive chat." },
        .{ .is = "on", .label = "On", .note = "Every new interactive chat, until you leave. /remote off stops one chat." },
        .{ .is = "off", .label = "Off", .note = "Until you change it here. /remote on still works in a chat." },
    } },
} ++ if (@import("builtin").os.tag == .macos) [_]Pref{stay} else [_]Pref{};

const stay: Pref = .{ .name = "Stays awake", .text = "Keep this Mac awake while Zinc works?", .get = awake, .put = "{\"chat\":{\"awake\":$}}", .values = &.{
    .{ .is = "true", .label = "Yes", .note = "Until the answer is there. The screen may still go dark." },
    .{ .is = "false", .label = "No", .note = "It may fall asleep in the middle of a task." },
} };

pub const memory: Pref = .{ .name = "Memory", .text = "Should Zinc note for later chats what it learns of you and your projects?", .get = remembers, .put = "{\"chat\":{\"memory\":$}}", .values = &.{
    .{ .is = "true", .label = "Yes", .note = "The notes stay on this computer, and whichever model answers reads them. /memory shows them." },
    .{ .is = "false", .label = "No", .note = "From now on nothing is noted, and no new chat reads what is there." },
} };

fn remembers(s: settings.Settings) []const u8 {
    return if (s.chat.memory) "true" else "false";
}
fn ownStart(s: settings.Settings) []const u8 {
    return s.chat.own;
}
fn remoteMode(s: settings.Settings) []const u8 {
    return s.chat.remote;
}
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
fn editor(s: settings.Settings) []const u8 {
    return @tagName(opens.Choice.of(s.chat.editor));
}

fn lsp(s: settings.Settings) []const u8 {
    return if (s.chat.lsp) "true" else "false";
}

/// The editors that are here, what "Automatic" is now, and the one that is set though it is gone.
fn editors(a: std.mem.Allocator, there: []const opens.Program, set: opens.Choice) ![]const Value {
    var l: std.ArrayList(Value) = .empty;
    for (std.enums.values(opens.Choice)) |x| {
        const here_ = x == .auto or x == .system or for (there) |p| {
            if (p.is == x) break true;
        } else false;
        if (!here_ and x != set) continue;
        const note: []const u8 = if (!here_) "It is not on this computer now." else switch (x) {
            .auto => try std.fmt.allocPrint(a, "Now that is {s}. VISUAL or EDITOR goes first, if it is a program with a window.", .{try opens.automatic(a, there)}),
            .system => "It cannot go to the line.",
            else => "",
        };
        try l.append(a, .{ .is = @tagName(x), .label = x.label(), .note = note });
    }
    return l.items;
}

fn awake(s: settings.Settings) []const u8 {
    return if (s.chat.awake) "true" else "false";
}

/// The running chat follows what was set just now. The mode and the thinking only when they are what
/// was set: Shift+Tab, /think and Ctrl+T have said something else for this chat.
pub fn apply(c: *Chat, p: *const Pref, s: settings.Settings) void {
    if (p.get == mode) if (c.coder) |k| {
        k.mode = if (eql(u8, s.tools.mode, "manual")) .manual else .auto;
    };
    if (p.get == thinking) if (think_level.parse(s.thinking)) |l| {
        c.convo.think = l;
    };
    if (p.get == shown) {
        c.disp.show_thinking = eql(u8, s.chat.thinking, "all");
        c.disp.rows_shown = if (eql(u8, s.chat.thinking, "line")) 0 else std.math.maxInt(usize);
    }
    if (c.coder) |k| {
        k.lsp = s.chat.lsp;
        if (!k.lsp and k.servers.live.items.len > 0) k.servers.deinit(k.project.gpa);
    }
    c.audit.model = s.superverify.model;
    c.notify = s.chat.notify;
    c.awake.wanted = s.chat.awake;
    c.opens_in = .of(s.chat.editor);
    c.own_screen = !eql(u8, s.chat.screen, "terminal");
    c.own_always = eql(u8, s.chat.own, "always");
    c.remote_want = RemoteMode.of(s.chat.remote);
    c.aside_note = s.chat.note;
    c.memory.on = s.chat.memory;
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
        const there = try opens.installed(a, c.io);
        var list: [prefs.len + 6]panel.Choice = undefined;
        for (prefs, list[0..prefs.len]) |p, *x| x.* = .{ .label = try std.fmt.allocPrint(a, "{s: <23}{s}", .{ p.name, if (p.get == thinking) try here(a, c, p, s) else if (p.get == editor and opens.Choice.of(s.chat.editor) == .auto) try std.fmt.allocPrint(a, "Automatic: {s}", .{try opens.automatic(a, there)}) else label(p, p.get(s)) }) };
        const rules: []const allowed.Rule = if (c.coder) |k| allowed.list(a, c.io, k.allow_file, k.project.root) catch &.{} else &.{};
        const project = c.coder != null;
        const w = r.who;
        const stuck = if (w) |x| try helpers.stuckRow(a, x) else null;
        const web = if (w) |x| try helpers.webRow(a, x) else null;
        const search = if (w) |x| try search_set.short(a, x) else null;
        var last = prefs.len;
        var rows: [3]enum { stuck, search, claude } = undefined; // those that are there
        for ([_][]const u8{ "When Qwen gets stuck", "Web search", "Claude's web search" }, [_]?[]const u8{ stuck, search, web }, std.enums.values(@TypeOf(rows[0]))) |name, x, row| if (x) |is| {
            list[last] = .{ .label = try std.fmt.allocPrint(a, "{s: <23}{s}", .{ name, is }) };
            rows[last - prefs.len] = row;
            last += 1;
        };
        const line = last;
        list[last] = .{ .label = try std.fmt.allocPrint(a, "{s: <23}{s}", .{ "Status line", "which parts, in what order" }) };
        last += 1;
        const mine = last;
        if (project) {
            list[last] = .{ .label = try std.fmt.allocPrint(a, "{s: <23}{s}", .{ "This project", try brings.short(a, c) }) };
            last += 1;
        }
        list[last] = .{ .label = try std.fmt.allocPrint(a, "{s: <23}{d} command{s}", .{ "Always allowed here", rules.len, if (rules.len == 1) "" else "s" }) };
        const i = try pick(c, show, .{ .text = "Settings", .choices = list[0 .. last + @intFromBool(rules.len > 0)], .other = "", .at = at }) orelse return;
        at = i;
        if (i == line) {
            try @import("status.zig").config(c, a, show, s.chat.status);
            continue;
        }
        if (i >= prefs.len and i < line) {
            switch (rows[i - prefs.len]) {
                .stuck => try helpers.stuck(c, w.?, show),
                .search => try search_set.run(c, w.?, show),
                .claude => try helpers.web(c, a, w.?, show),
            }
            continue;
        }
        if (project and i == mine) {
            if (try brings.run(c, show)) return; // it was shown in the chat
            continue;
        }
        if (i == last) {
            const all = try a.alloc(panel.Choice, @min(rules.len, panel.max_choices));
            for (all, rules[0..all.len]) |*x, y| x.* = .{ .label = y.text, .note = if (y.outside) "With your logins." else "When it asks first." };
            const j = try pick(c, show, .{ .text = "Which one should it ask about again?", .choices = all, .other = "" }) orelse continue;
            try allowed.remove(a, c.io, c.coder.?.allow_file, c.coder.?.project.root, rules[j]);
            try c.note("It asks about {s} again", .{rules[j].text});
            continue;
        }
        var p = prefs[i];
        if (p.get == editor) p.values = try editors(a, there, .of(s.chat.editor));
        var vs: [8]panel.Choice = undefined;
        var now: usize = 0;
        for (p.values, vs[0..p.values.len], 0..) |v, *x, j| {
            x.* = .{ .label = v.label, .note = v.note };
            if (if (p.get == thinking) std.meta.eql(think_level.parse(v.is), @as(?think_level.Level, c.convo.think)) else eql(u8, v.is, p.get(s))) now = j;
        }
        const j = try pick(c, show, .{ .text = p.text, .block = if (p.get == lsp) try servers.listed(a, c.io, c.coder) else "", .choices = vs[0..p.values.len], .other = "", .at = now }) orelse continue;
        const resp = ask(c, a, r, "PUT", try body(a, p, p.values[j].is)) catch return c.fail("{s}", .{gone});
        if (resp.status != 200) return c.fail("Not saved: {s}", .{why(a, resp.body)});
        apply(c, &p, parse(a, resp.body));
        if (p.get == remembers and c.convo.msgs.items.len == 0) try c.remember();
        try c.note("{s}: {s}", .{ p.name, p.values[j].label });
    }
}

/// The settings route of the server; in a chat without one, the same code here.
fn ask(c: *Chat, a: std.mem.Allocator, r: *const @import("remote.zig").Remote, method: []const u8, put: []const u8) !hc.Resp {
    const path = "/zinc/settings";
    const w = r.who;
    // (the settings of a chat are this computer's, also when the model runs on another one)
    if (w == null or (r.port != 0 and !@import("other_pc.zig").on(w.?))) return hc.fetch(a, method, r.port, path, r.key, put, 10);
    const got = try settings.handle(a, c.io, std.fs.path.dirname(w.?.data) orelse "", method, path, put, null, .{ .peer = .loopback, .keyed = true }) orelse return error.BadReply;
    return .{ .status = if (std.mem.startsWith(u8, got.status, "200")) 200 else 400, .body = got.body };
}

/// One setting is kept from now on, `put` as in `prefs`.
pub fn save(a: std.mem.Allocator, c: *Chat, put: []const u8) !void {
    if ((try ask(c, a, c.eng.remote, "PUT", put)).status != 200) return error.NotSaved;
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

/// What the settings route says of a change that it did not take.
fn why(a: std.mem.Allocator, s: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(struct { @"error": struct { message: []const u8 } }, a, s, .{ .ignore_unknown_fields = true }) catch return "the server did not take it";
    return v.@"error".message;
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

test "chat /config: a change sets what it names; what Shift+Tab and /think said for this chat holds" {
    var c: Chat = undefined;
    var k: @import("coder.zig").Coder = .{ .project = undefined, .mode = .manual };
    c.coder = &k;
    c.convo.think = .off;
    c.disp.show_thinking = true;
    const at = struct {
        fn f(name: []const u8) *const Pref {
            for (&prefs) |*p| if (eql(u8, p.name, name)) return p;
            unreachable;
        }
    }.f;
    apply(&c, at("Notifications"), .{ .chat = .{ .notify = false } });
    try std.testing.expect(!c.notify and k.mode == .manual and c.convo.think == .off and c.disp.show_thinking);
    apply(&c, at("Start mode"), .{});
    try std.testing.expect(k.mode == .auto and c.convo.think == .off);
    apply(&c, at("Thinking"), .{});
    try std.testing.expect(c.convo.think == .auto and c.disp.show_thinking);
}

test "chat /config: Files open in shows the editors that are here, and the chosen one also when it is gone" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const there = [_]opens.Program{ .{ .is = .code, .way = .goto, .path = "/x/code" }, .{ .is = .zed, .way = .colon, .path = "/x/zed" } };
    for ([_]struct { opens.Choice, []const u8 }{ .{ .auto, "auto code zed system" }, .{ .zed, "auto code zed system" }, .{ .cursor, "auto code cursor zed system" } }) |x| {
        var o: std.ArrayList(u8) = .empty;
        for (try editors(a, &there, x[0])) |v| {
            try o.print(a, "{s}{s}", .{ if (o.items.len > 0) " " else "", v.is });
            try std.testing.expectEqual(eql(u8, v.is, "cursor"), std.mem.indexOf(u8, v.note, "not on this computer") != null);
        }
        try std.testing.expectEqualStrings(x[1], o.items);
    }
    try std.testing.expectEqual(opens.Choice.auto, opens.Choice.of("vim")); // (a word from elsewhere)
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
