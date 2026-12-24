//! A conversation that goes on (zn chat -c, --resume, /history N), on screen as it was: each
//! message, and an answer's steps where they came in its text. From the stored conversation: a
//! step has its line and what stood under it (saved.zig); one of an older chat gets them from its
//! arguments and result.
const std = @import("std");
const cs = @import("../../server/conv_store.zig");
const convo = @import("convo.zig");
const edit = @import("../../tools/edit.zig");
const Chat = @import("repl.zig").Chat;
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
    for (conv.msgs.items) |m| {
        _ = ar.reset(.retain_capacity);
        if (m != .object) continue;
        const o = m.object;
        const role = cs.str(o, "role") orelse continue;
        const content = cs.str(o, "content") orelse "";
        if (std.mem.eql(u8, role, "user")) {
            const said = (convo.Msg{ .role = .user, .content = content }).request();
            if (said.len > 0) try c.disp.said(said);
        } else if (std.mem.eql(u8, role, "assistant")) try answer(c, ar.allocator(), content, o.get("tools") orelse .null);
    }
    // what a killed chat had done since (journal.zig)
    const msgs = c.convo.msgs.items;
    var calls: []const convo.Call = &.{};
    for (msgs[msgs.len -| c.recovered..]) |*m| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        switch (m.role) {
            .user => if (m.words()) try c.disp.said(m.request()),
            .assistant => {
                calls = m.calls;
                try c.disp.told(m.content);
            },
            .tool => for (calls) |x| if (std.mem.eql(u8, x.id, m.call_id)) {
                const st = m.step orelse continue;
                const args = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch .null;
                const sink = c.disp.sink();
                if (sink.tool) |f| try f(sink.ctx, try std.json.Stringify.valueAlloc(a, .{ .name = x.name, .arguments = args }, .{}), st.sum, st.show, st.ok, st.ms);
            },
        }
    }
    if (c.leave.news.len > 0) try c.note("{s}", .{c.leave.news}) else if (c.recovered > 0) try c.note("This task was cut off in the middle. Its steps are back; say \"go on\" to finish it.", .{});
    if (c.returns.len > 0) try c.note("{s}", .{c.returns});
    try c.log.flush();
}

fn answer(c: *Chat, a: Allocator, content: []const u8, tools: std.json.Value) !void {
    var from: usize = 0;
    if (tools == .array) for (tools.array.items) |t| {
        if (t != .object) continue;
        const at: usize = if (t.object.get("at")) |v| if (v == .integer) @intCast(std.math.clamp(v.integer, 0, @as(i64, @intCast(content.len)))) else from else from;
        if (at > from) {
            try c.disp.told(std.mem.trim(u8, content[from..at], "\n"));
            from = at;
        }
        try step(c, a, t.object);
    };
    if (from < content.len) try c.disp.told(std.mem.trim(u8, content[from..], "\n"));
}

fn step(c: *Chat, a: Allocator, o: std.json.ObjectMap) !void {
    const name = cs.str(o, "name") orelse return;
    const args = o.get("args") orelse .null;
    const call = try std.json.Stringify.valueAlloc(a, .{ .name = name, .arguments = args }, .{});
    const sink = c.disp.sink();
    const f = sink.tool orelse return;
    const ms: i64 = if (o.get("ms")) |v| if (v == .integer) v.integer else 0 else 0;
    if (cs.str(o, "show")) |show| return f(sink.ctx, call, cs.str(o, "summary") orelse "", show, if (o.get("ok")) |v| v != .bool or v.bool else true, ms);
    const old = try older(a, name, if (args == .object) args.object else .empty, cs.str(o, "preview") orelse cs.str(o, "summary") orelse "");
    try f(sink.ctx, call, old.sum, old.show, old.ok, ms);
}

const Shown = struct { sum: []const u8, show: []const u8 = "", ok: bool = true };

/// The line and the rows under it, for a step stored without them.
fn older(a: Allocator, name: []const u8, args: std.json.ObjectMap, got_in: []const u8) !Shown {
    const got = std.mem.trimEnd(u8, got_in, "\n");
    const first = got[0 .. std.mem.indexOfScalar(u8, got, '\n') orelse got.len];
    if (std.mem.eql(u8, name, "run_command")) {
        const nl = std.mem.lastIndexOfScalar(u8, got, '\n');
        const end = got[if (nl) |n| n + 1 else 0..];
        const ok = std.mem.eql(u8, end, "[exit 0]");
        const body = got[0 .. nl orelse 0];
        const cmd = cs.str(args, "command") orelse "";
        return .{
            .sum = try std.mem.concat(a, u8, &.{ "Ran ", @import("coder.zig").headline(cmd, "/") }),
            .show = try @import("coder.zig").ending(a, if (ok) "" else std.mem.trim(u8, end, "[]"), body, 3),
            .ok = ok,
        };
    }
    if (std.mem.eql(u8, name, "read_file")) return .{ .sum = try std.mem.concat(a, u8, &.{ "Read ", std.mem.trimEnd(u8, first, ":") }) };
    if (std.mem.eql(u8, name, "edit_file") and std.mem.startsWith(u8, first, "Changed ")) if (cs.str(args, "old")) |x| if (cs.str(args, "new")) |y| {
        const line = if (std.mem.lastIndexOf(u8, first, "at line ")) |i| std.fmt.parseInt(usize, std.mem.trimEnd(u8, first[i + 8 ..], "."), 10) catch 1 else 1;
        return .{ .sum = first, .show = try moved(a, try edit.diff(a, x, y, 0), line -| 1) };
    };
    return .{ .sum = first, .ok = !std.mem.startsWith(u8, first, name) };
}

/// A hunk "@@ -a,b +c,d @@" of a piece of the file, `by` lines further down.
fn moved(a: Allocator, hunk: []const u8, by: usize) ![]const u8 {
    if (!std.mem.startsWith(u8, hunk, "@@ -")) return hunk;
    var it = std.mem.tokenizeAny(u8, hunk[4 .. std.mem.indexOfPos(u8, hunk, 4, " @@") orelse return hunk], ", +");
    var n: [4]usize = undefined;
    for (&n) |*x| x.* = std.fmt.parseInt(usize, it.next() orelse return hunk, 10) catch return hunk;
    return std.fmt.allocPrint(a, "@@ -{d},{d} +{d},{d}{s}", .{ n[0] + by, n[1], n[2] + by, n[3], hunk[std.mem.indexOfPos(u8, hunk, 4, " @@").?..] });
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
