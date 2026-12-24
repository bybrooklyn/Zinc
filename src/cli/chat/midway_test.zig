//! Chats that end between two steps, after room was made or a request broke: nothing is lost,
//! and nothing comes back twice (shorten.zig, journal.zig).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Chat = @import("repl.zig").Chat;
const Line = @import("editor.zig").Line;
const Store = @import("../../server/conv_store.zig").Store;
const saved = @import("saved.zig");
const rig = @import("coder_test.zig");
const testing = std.testing;
const io = testing.io;

const write = struct {
    fn f(comptime path: []const u8) []const u8 {
        return rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"1\\\"}" }});
    }
}.f;
const full = "data: {\"choices\":[],\"timings\":{\"prompt_n\":890,\"predicted_n\":10}}\n\n"; // of 1,000
const account = "a is there; what is left is to write b and c and then to say so in a line.";

const Two = struct {
    g: rig.Rig,
    t: testing.TmpDir,
    st: Store,
    left: usize = 0, // steps until the terminal goes

    fn init(x: *Two, replies: []const []const u8) !void {
        if (win) return error.SkipZigTest;
        try x.g.init(replies);
        x.t = testing.tmpDir(.{});
        x.st = .{ .io = io, .dir = try x.t.dir.realPathFileAlloc(io, ".", x.g.ar.allocator()), .sync = false };
        x.g.k.mode = .auto;
        x.g.c.store = &x.st;
        x.g.c.leave.on = true;
    }

    fn deinit(x: *Two) void {
        x.g.deinit();
        while (x.st.settling.load(.acquire)) std.Thread.yield() catch {};
        x.t.cleanup();
    }

    fn goes(ctx: *anyopaque) ?Line {
        const x: *Two = @ptrCast(@alignCast(ctx));
        x.left -= 1;
        if (x.left == 0) x.g.c.leave.set(.lost);
        return null;
    }

    /// What another program finds of `id`, as it would be sent.
    fn found(x: *Two, id: []const u8) ![]const u8 {
        var c = Chat.init(testing.allocator, io, .{ .remote = &x.g.r }, &x.g.out.writer, false);
        defer c.deinit();
        c.store = &x.st;
        c.coder = &x.g.k; // (its steps show as lines then, recap.zig)
        try saved.resumeFrom(&c, id);
        return c.convo.toJson(x.g.ar.allocator());
    }

    fn there(x: *Two, id: []const u8, ext: []const u8) !bool {
        x.t.dir.access(io, try std.mem.concat(x.g.ar.allocator(), u8, &.{ id, ext }), .{}) catch return false;
        return true;
    }
};

test "midway: room is made, then the terminal goes: the next chat has all that was done since" {
    var x: Two = undefined;
    try x.init(&.{ full ++ comptime write("a"), rig.says(account), comptime write("b"), comptime write("c"), rig.says("not asked for") });
    defer x.deinit();
    const c = &x.g.c;
    x.g.r.n_ctx = 1000;
    x.left = 2;
    c.steer = .{ .ctx = &x, .f = Two.goes };
    try testing.expectError(error.ReplyFailed, c.send("make a, b and c"));
    try testing.expect(c.leave.mid);
    const id = try x.g.ar.allocator().dupe(u8, c.conv_id orelse return error.NoConversation);
    try testing.expect(try x.there(id, ".open"));
    c.leave.finish(c);
    try testing.expect(try x.there(id, ".left") and !try x.there(id, ".open"));
    const all = try x.found(id);
    for ([_][]const u8{ account, "make a, b and c", "Created b, 1 line.", "Created c, 1 line." }) |p| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, p));
    try testing.expect(std.mem.indexOf(u8, all, "Created a") == null);
}

test "midway: the chat from before room was made has its steps once" {
    var x: Two = undefined;
    try x.init(&.{ comptime write("a"), full ++ comptime write("b"), rig.says(account), comptime write("c"), rig.says("not asked for") });
    defer x.deinit();
    const c = &x.g.c;
    x.g.r.n_ctx = 1000;
    x.left = 2;
    c.steer = .{ .ctx = &x, .f = Two.goes };
    try testing.expectError(error.ReplyFailed, c.send("make them"));
    c.leave.finish(c);
    const now = c.conv_id orelse return error.NoConversation;
    var d = try x.t.dir.openDir(io, ".", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var first: [64]u8 = undefined;
    var n: usize = 0;
    while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".jsonl") and !std.mem.startsWith(u8, e.name, now)) {
        n = e.name.len - ".jsonl".len;
        @memcpy(first[0..n], e.name[0..n]);
    };
    try testing.expect(n > 0 and !try x.there(first[0..n], ".live"));
    const all = try x.found(first[0..n]);
    for ([_][]const u8{ "Created a, 1 line.", "Created b, 1 line." }) |p| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, p));
}

test "midway: /retry, then the chat ends: the steps before the break come back once" {
    var x: Two = undefined;
    try x.init(&.{ comptime write("a"), "gone", comptime write("b"), rig.says("not asked for") });
    defer x.deinit();
    const c = &x.g.c;
    try testing.expect(try c.line("make both"));
    c.leave.set(.lost);
    try testing.expect(try c.line("/retry"));
    try testing.expect(c.leave.mid);
    const id = try x.g.ar.allocator().dupe(u8, c.conv_id.?);
    c.leave.finish(c);
    const all = try x.found(id);
    for ([_][]const u8{ "Created a, 1 line.", "Created b, 1 line." }) |p| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, p));
}

test "midway: room is made, and a Stop hook lets it go on after its end" {
    var x: Two = undefined;
    try x.init(&.{ comptime write("a"), comptime write("a2"), comptime write("a3"), rig.says("one"), full ++ comptime write("b"), rig.says(account), rig.says("two"), comptime write("c"), rig.says("three") });
    defer x.deinit();
    const c = &x.g.c;
    const root = x.g.k.project.root;
    c.hooks = .{ .root = root, .dir = root, .all = &.{.{ .event = .Stop, .command = "test ! -e b || test -e told || { touch told; echo and c >&2; exit 2; }" }} };
    try c.send("make a");
    x.g.r.n_ctx = 1000;
    try c.send("make b");
    try testing.expectEqualStrings("three", c.convo.last().?.content);
    try testing.expectEqualStrings("1", try x.g.file("c"));
    try testing.expectEqual(@as(usize, 9), x.g.s.seen.items.len);
}
