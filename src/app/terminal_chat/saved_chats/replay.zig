//! A conversation that goes on (zn chat -c, --resume, /history N), on screen as it was: each
//! message, and an answer's steps where they came in its text. From the stored conversation: a
//! step has its line and what stood under it (saved.zig); one of an older chat gets them from its
//! arguments and result.
const std = @import("std");
const cs = @import("../../../server/chat_history/conv_store.zig");
const convo = @import("../convo.zig");
const edit = @import("../../../agent_tools/files/edit.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

pub fn all(c: *Chat) !void {
    const store = c.store orelse return;
    const id = c.conv_id orelse return;
    if (!c.disp.color and !c.disp.docked) return c.dropOpened();
    var conv = blk: {
        const x = c.opened orelse break :blk store.load(c.gpa, id) catch return;
        c.opened = null;
        if (std.mem.eql(u8, x.id, id)) break :blk x;
        var other = x;
        other.deinit();
        break :blk store.load(c.gpa, id) catch return;
    };
    defer conv.deinit();
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const skip = try before(c, store, &ar, &conv, most);
    try rows(c, &ar, conv.msgs.items, skip, std.math.maxInt(usize));
    // what a killed chat had done since (journal.zig)
    const msgs = c.convo.msgs.items;
    var calls: []const convo.Call = &.{};
    for (msgs[msgs.len -| c.recovered..]) |*m| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        switch (m.role) {
            .user => if (m.words()) {
                try c.disp.turnOver();
                try c.disp.said(try folded(c, a, m.request()));
            },
            .assistant => {
                calls = m.calls;
                for (@import("../../other_ai_providers/formats/searches.zig").read(a, m.searched)) |*x| if (x.id.len == 0) try x.show(a, c.disp.sink());
                try c.disp.thinks(m.reasoning);
                try c.disp.told(m.content);
            },
            .tool => for (calls) |x| if (std.mem.eql(u8, x.id, m.call_id)) {
                const st = m.step orelse continue;
                const args = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch .null;
                const sink = c.disp.sink();
                if (sink.tool) |f| try f(sink.ctx, try std.json.Stringify.valueAlloc(a, .{ .name = x.name, .arguments = args }, .{}), st.sum, st.show, st.ok, st.ms);
                if (sink.tool_all) |f| try f(sink.ctx, m.content);
            },
        }
    }
    try c.disp.turnOver();
    if (c.leave.news.len > 0) try c.note("{s}", .{c.leave.news}) else if (c.recovered > 0) try c.note("This task was cut off in the middle. Its steps are back; say \"go on\" to finish it.", .{});
    if (c.returns.len > 0) try c.note("{s}", .{c.returns});
    try c.log.flush();
}

/// So many chats, one shortened from the other, stand on screen.
const most = 8;

/// The chat that this one was shortened from (shorten.zig) stands above it, up to where it went
/// over. How many messages of this one stand for that: the user's words again, and the summary.
fn before(c: *Chat, store: anytype, ar: *std.heap.ArenaAllocator, conv: *const cs.Conv, left: usize) anyerror!usize {
    const id = conv.from.id;
    if (id.len == 0 or std.mem.eql(u8, id, conv.id)) return 0;
    const own = for (conv.msgs.items, 0..) |m, i| {
        if (m == .object and std.mem.startsWith(u8, cs.str(m.object, "content") orelse "", convo.sum_mark)) break i + 1;
    } else return 0;
    if (left == 0) {
        try c.note("What was said before that is in /history.", .{});
        return own;
    }
    var old = store.load(c.gpa, id) catch return 0; // it was deleted
    defer old.deinit();
    const skip = try before(c, store, ar, &old, left - 1);
    try rows(c, ar, old.msgs.items, skip, conv.from.row);
    try c.note("Room was made here. The model has a summary of what stands above.", .{});
    return own;
}

/// The messages from `from` on (a place in `msgs`), and none from the `to`th on (the system text
/// does not count there).
fn rows(c: *Chat, ar: *std.heap.ArenaAllocator, msgs: []const std.json.Value, from: usize, to: usize) !void {
    var n: usize = 0;
    for (msgs, 0..) |m, i| {
        _ = ar.reset(.retain_capacity);
        if (m != .object) continue;
        const o = m.object;
        const role = cs.str(o, "role") orelse continue;
        if (std.mem.eql(u8, role, "system")) continue;
        defer n += 1;
        if (i < from or n >= to) continue;
        const content = cs.str(o, "content") orelse "";
        if (std.mem.eql(u8, role, "user")) {
            if (o.get("ours") == null) try user(c, content);
        } else if (std.mem.eql(u8, role, "assistant")) try answer(c, ar.allocator(), o, content);
    }
}

/// A long paste is a mark in it, as it was when it was sent.
fn folded(c: *Chat, a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const Editor = @import("../typing/editor.zig").Editor;
    var out = s;
    var n: usize = 0;
    for (try c.pasted.in(a, s)) |t| if (Editor.long(t)) {
        const at = std.mem.indexOf(u8, out, t) orelse continue; // (it lies in one before it)
        n += 1;
        var b: [64]u8 = undefined;
        out = try std.mem.concat(a, u8, &.{ out[0..at], Editor.mark(&b, n, t), out[at + t.len ..] });
    };
    return out;
}

fn user(c: *Chat, s: []const u8) !void {
    const words = (convo.Msg{ .role = .user, .content = s }).request();
    try c.disp.turnOver(); // the reply before it
    if (words.len > 0) {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const as = try folded(c, ar.allocator(), words);
        try c.disp.said(as);
        return c.disp.keep(.{ .text = words, .as = as, .mine = true });
    }
    if (std.mem.startsWith(u8, s, convo.job_mark)) return c.note("{s}", .{convo.jobLine(s)});
    if (!std.mem.startsWith(u8, s, convo.ran_mark ++ "$ ")) return;
    // a command of their own, "!git status", and what it printed (repl.zig, `own`)
    const l = s[convo.ran_mark.len + 2 ..];
    const nl = std.mem.indexOfScalar(u8, l, '\n') orelse l.len;
    var got = l[@min(nl + 1, l.len)..];
    var end: []const u8 = "";
    if (std.mem.endsWith(u8, got, "]")) if (std.mem.lastIndexOf(u8, got, "\n[")) |i| {
        const x = got[i + 2 .. got.len - 1];
        if (std.mem.startsWith(u8, x, "exit ") or std.mem.startsWith(u8, x, "stopped")) {
            end = x;
            got = got[0..i];
        }
    };
    const line = try std.mem.concat(c.gpa, u8, &.{ "!", l[0..nl] });
    defer c.gpa.free(line);
    try c.disp.said(line);
    try c.disp.printed(got);
    if (end.len > 0) try c.note("{s}", .{end});
}

/// An answer's text with its steps in it, and before each part what was thought for it.
fn answer(c: *Chat, a: Allocator, o: std.json.ObjectMap, content: []const u8) !void {
    const tools: []const std.json.Value = if (o.get("tools")) |t| (if (t == .array) t.array.items else &.{}) else &.{};
    var th: Thoughts = .{ .all = cs.str(o, "reasoning") orelse "", .at = if (o.get("thoughts")) |t| (if (t == .array) t.array.items else &.{}) else &.{} };
    var from: usize = 0;
    for (tools, 0..) |t, i| {
        if (t != .object) continue;
        try th.show(c, i);
        const at: usize = if (t.object.get("at")) |v| if (v == .integer) @intCast(std.math.clamp(v.integer, 0, @as(i64, @intCast(content.len)))) else from else from;
        if (at > from) {
            try c.disp.told(std.mem.trim(u8, content[from..at], "\n"));
            from = at;
        }
        try step(c, a, t.object);
    }
    try th.show(c, tools.len);
    if (from < content.len) try c.disp.told(std.mem.trim(u8, content[from..], "\n"));
}

/// The parts of an answer's thinking, each before the steps it led to (saved.Row). An older chat
/// has all of it at the start.
const Thoughts = struct {
    all: []const u8,
    at: []const std.json.Value,
    n: usize = 0,

    fn part(t: *const Thoughts, i: usize) [2]usize {
        const x = if (i < t.at.len and t.at[i] == .array) t.at[i].array.items else return .{ if (i == 0) 0 else t.all.len, 0 };
        if (x.len != 2 or x[0] != .integer or x[1] != .integer) return .{ t.all.len, 0 };
        return .{ @intCast(std.math.clamp(x[0].integer, 0, @as(i64, @intCast(t.all.len)))), @intCast(@max(0, x[1].integer)) };
    }

    /// Those that came before step `done`.
    fn show(t: *Thoughts, c: *Chat, done: usize) !void {
        while (t.n < @max(t.at.len, 1) and t.part(t.n)[1] <= done) : (t.n += 1) {
            const from = t.part(t.n)[0];
            try c.disp.thinks(t.all[from..@max(from, t.part(t.n + 1)[0])]);
        }
    }
};

fn step(c: *Chat, a: Allocator, o: std.json.ObjectMap) !void {
    const name = cs.str(o, "name") orelse return;
    const args = o.get("args") orelse .null;
    const call = try std.json.Stringify.valueAlloc(a, .{ .name = name, .arguments = args }, .{});
    const sink = c.disp.sink();
    const f = sink.tool orelse return;
    const ms: i64 = if (o.get("ms")) |v| if (v == .integer) v.integer else 0 else 0;
    const got = cs.str(o, "preview") orelse cs.str(o, "summary") orelse "";
    if (cs.str(o, "show")) |show| {
        try f(sink.ctx, call, cs.str(o, "summary") orelse "", show, if (o.get("ok")) |v| v != .bool or v.bool else true, ms);
    } else {
        const old = try older(a, name, if (args == .object) args.object else .empty, got);
        try f(sink.ctx, call, old.sum, old.show, old.ok, ms);
    }
    if (sink.tool_all) |g| try g(sink.ctx, got); // all of it, for Ctrl+O
}

const Shown = struct { sum: []const u8, show: []const u8 = "", ok: bool = true };

/// The line and the rows under it, for a step stored without them.
fn older(a: Allocator, name: []const u8, args: std.json.ObjectMap, got_in: []const u8) !Shown {
    const got = std.mem.trimEnd(u8, got_in, "\n");
    const first = got[0 .. std.mem.indexOfScalar(u8, got, '\n') orelse got.len];
    if (std.mem.eql(u8, name, "run_command")) {
        const nl = std.mem.lastIndexOfScalar(u8, got, '\n');
        const end = got[if (nl) |n| n + 1 else 0..];
        const ok = std.mem.startsWith(u8, end, "[exit 0]") or std.mem.startsWith(u8, end, "[exit 0,");
        const body = got[0 .. nl orelse 0];
        const cmd = cs.str(args, "command") orelse "";
        return .{
            .sum = try std.mem.concat(a, u8, &.{ "Ran ", @import("../coding/coder.zig").headline(cmd, "/") }),
            .show = try @import("../coding/coder.zig").ending(a, if (ok) "" else std.mem.trim(u8, end, "[]"), body, 3),
            .ok = ok,
        };
    }
    if (std.mem.eql(u8, name, "read_file")) return .{ .sum = try std.mem.concat(a, u8, &.{ "Read ", std.mem.trimEnd(u8, first, ":") }) };
    if (std.mem.eql(u8, name, "edit_file") and std.mem.startsWith(u8, first, "Changed ")) if (cs.str(args, "old")) |x| if (cs.str(args, "new")) |y| {
        const line = if (std.mem.lastIndexOf(u8, first, "at line ")) |i| std.fmt.parseInt(usize, std.mem.trimEnd(u8, first[i + 8 ..], "."), 10) catch 1 else 1;
        return .{ .sum = first, .show = try edit.moved(a, try edit.diff(a, x, y, 0), line -| 1) };
    };
    return .{ .sum = first, .ok = !std.mem.startsWith(u8, first, name) };
}

test {
    _ = @import("replay_test.zig");
}

test "replay: an older step has its line, its end and its change" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const args = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"command\":\"cd /w/p && make\\nx\",\"old\":\"a\\nb\",\"new\":\"a\\nc\"}", .{})).object;
    const r = try older(a, "run_command", args, "1\n2\nbad\n[exit 2]");
    try std.testing.expectEqualStrings("Ran make", r.sum);
    try std.testing.expectEqualStrings("exit 2\n1\n2\nbad", r.show);
    try std.testing.expect(!r.ok and (try older(a, "run_command", args, "fine\n[exit 0]")).ok);
    const e = try older(a, "edit_file", args, "Changed a.zig at line 40.");
    try std.testing.expect(std.mem.startsWith(u8, e.show, "@@ -41,1 +41,1 @@") and std.mem.indexOf(u8, e.show, "-b\n+c") != null);
    try std.testing.expectEqualStrings("Read a.zig, 9 lines", (try older(a, "read_file", args, "a.zig, 9 lines:\nx")).sum);
}
