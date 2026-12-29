//! A chat that goes on shows the rows that stood there (replay.zig): what was drawn while it ran
//! against what is drawn from the store.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const rig = @import("../coding/coder_test.zig");
const calls = rig.calls;
const says = rig.says;
const has = rig.has;
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Chat = @import("../repl.zig").Chat;
const saved = @import("saved.zig");
const replay = @import("replay.zig");

const Set = struct {
    g: rig.Rig,
    tmp: t.TmpDir,
    st: Store,

    fn init(s: *Set, list: []const []const u8) !void {
        try s.g.init(list);
        s.tmp = t.tmpDir(.{});
        s.st = .{ .io = io, .dir = try s.tmp.dir.realPathFileAlloc(io, ".", s.g.ar.allocator()), .sync = false };
        s.g.c.store = &s.st;
        s.g.k.mode = .auto;
        look(&s.g.c);
    }
    fn deinit(s: *Set) void {
        s.g.deinit();
        while (s.st.settling.load(.acquire)) std.Thread.yield() catch {};
        s.tmp.cleanup();
    }
    fn look(c: *Chat) void {
        c.disp.color = true;
        c.log_color = true;
        c.disp.show_thinking = true;
        c.disp.width = 100;
    }

    /// Its rows as another program draws them.
    fn again(s: *Set, id: []const u8) ![]const []const u8 {
        s.g.c.leave.finish(&s.g.c); // (one at a time: it has the files)
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var c = Chat.init(t.allocator, io, .{ .remote = &s.g.r }, &out.writer, true);
        defer c.deinit();
        look(&c);
        c.store = &s.st;
        c.coder = &s.g.k;
        try saved.resumeFrom(&c, id);
        out.clearRetainingCapacity();
        try replay.all(&c);
        if (c.disp.steps.items.len > 0) try has(c.disp.steps.items[0].out, "a.txt, 1 line:\none"); // whole, for Ctrl+O
        return plain(s.g.ar.allocator(), out.written());
    }

    fn rows(s: *Set) ![]const []const u8 {
        return plain(s.g.ar.allocator(), s.g.out.written());
    }
};

/// The words of each row, without what holds for the running chat alone.
fn plain(a: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var one: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (std.mem.startsWith(u8, s[i..], "\r\x1b[J")) one.shrinkRetainingCapacity(if (std.mem.lastIndexOfScalar(u8, one.items, '\n')) |n| n + 1 else 0); // a live line goes
        if (s[i] != 0x1b) {
            if (s[i] != '\r') try one.append(a, s[i]);
            continue;
        }
        i += 1;
        if (i < s.len and s[i] == '[') while (i + 1 < s.len) {
            i += 1;
            if (s[i] >= '@' and s[i] <= '~') break;
        };
    }
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, one.items, '\n');
    while (it.next()) |l| {
        const x = std.mem.trimEnd(u8, l, " ");
        for ([_][]const u8{ "tok/s", "Shortened: ", "Thought for", "thought for", "Room was made here." }) |p| {
            if (std.mem.indexOf(u8, x, p) != null) break;
        } else if (x.len > 0) try out.append(a, x);
    }
    return out.items;
}

fn same(want: []const []const u8, got: []const []const u8) !void {
    for (0..@max(want.len, got.len)) |i| {
        const x = if (i < want.len) want[i] else "(nothing)";
        const y = if (i < got.len) got[i] else "(nothing)";
        if (std.mem.eql(u8, x, y)) continue;
        std.debug.print("row {d}: \"{s}\" stood there, now \"{s}\"\n", .{ i, x, y });
        for (want) |l| std.debug.print("  - {s}\n", .{l});
        for (got) |l| std.debug.print("  + {s}\n", .{l});
        return error.TestUnexpectedResult;
    }
}

fn thinks(comptime why: []const u8, comptime rest: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"" ++ why ++ "\"},\"finish_reason\":null}]}\n\n" ++ rest;
}
fn talks(comptime s: []const u8, comptime rest: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" ++ s ++ "\"},\"finish_reason\":null}]}\n\n" ++ rest;
}
const work = [_][]const u8{
    thinks("First the file.", talks("I look at both.", calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"1\\\\n2\\\\n\\\"}" } }))),
    thinks("Now the change.", calls(&.{.{ "edit_file", "{\\\"path\\\":\\\"b.txt\\\",\\\"old\\\":\\\"2\\\",\\\"new\\\":\\\"3\\\"}" }})),
    thinks("It is done.", says("**Done.** In `b.txt`:\\n\\n- one\\n- two")),
};

test "replay: a chat goes on with the rows that stood there, thinking and own commands too" {
    if (win) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&(work ++ [_][]const u8{says("Yes.")}));
    defer s.deinit();
    try s.g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const c = &s.g.c;
    for ([_][]const u8{ "do it", "!echo out; echo two; exit 3", "sure?" }) |l| {
        try c.disp.said(l);
        try t.expect(try c.line(l));
    }
    const rows = try s.rows();
    for ([_][]const u8{ "First the file.", "Now the change.", "!echo out; echo two; exit 3", "exit 3" }) |x| try t.expect(for (rows) |l| {
        if (std.mem.endsWith(u8, l, x)) break true;
    } else false);
    try same(rows, try s.again(c.conv_id.?));
}

test "replay: a long paste is a mark again, as it was when it was sent, and the words around it stand" {
    if (win) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{says("I see")});
    defer s.deinit();
    const a = s.g.ar.allocator();
    const paste = comptime blk: {
        var x: []const u8 = "";
        for (0..42) |i| x = x ++ std.fmt.comptimePrint("row {d} of the log\n", .{i});
        break :blk x;
    };
    try s.g.c.pasted.note(t.allocator, &.{try a.dupe(u8, paste)});
    try s.g.c.send("why does this fail? " ++ paste ++ " please look");
    const all = try std.mem.join(a, "\n", try s.again(s.g.c.conv_id.?));
    try has(all, "why does this fail? [pasted 1: 42 lines]");
    try has(all, "please look");
    try t.expect(std.mem.indexOf(u8, all, "row 7 of the log") == null);
}

test "replay: what was said before the chat was shortened stands above it, over two cuts" {
    if (win) return error.SkipZigTest;
    var s: Set = undefined;
    const sum = says("b.txt has one and three in it now, and nothing is left to do for the moment.");
    try s.init(&(work ++ [_][]const u8{ sum, says("The second answer."), sum, says("The third answer.") }));
    defer s.deinit();
    try s.g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const c = &s.g.c;
    const first = "do it";
    for ([_][]const u8{ first, "/compact", "and the second?", "/compact", "and the third?" }) |l| {
        if (l[0] != '/') try c.disp.said(l);
        try t.expect(try c.line(l));
    }
    try same(try s.rows(), try s.again(c.conv_id.?));
    // the one from before is deleted: this one alone stands there
    const id = c.back.past.?.id.?;
    try s.st.delete(s.g.ar.allocator(), id);
    const rows = try s.again(c.conv_id.?);
    var n: usize = 0;
    for (rows) |l| n += @intFromBool(std.mem.indexOf(u8, l, "The second answer.") != null);
    try t.expectEqual(@as(usize, 0), n);
    try t.expect(std.mem.indexOf(u8, rows[0], first) != null);
}
