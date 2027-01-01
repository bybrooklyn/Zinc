//! Chats that end between two steps, after room was made or a request broke: nothing is lost,
//! and nothing comes back twice (shorten.zig, journal.zig).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Chat = @import("repl.zig").Chat;
const Line = @import("typing/editor.zig").Line;
const Store = @import("../../server/chat_history/conv_store.zig").Store;
const saved = @import("saved_chats/saved.zig");
const rig = @import("coding/coder_test.zig");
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
    pen: @import("../../operating_systems/pen.zig").Pen = .{ .gpa = testing.allocator, .io = io },
    left: usize = 0, // steps until the terminal goes

    fn init(x: *Two, replies: []const []const u8) !void {
        if (win) return error.SkipZigTest;
        try x.g.init(replies);
        x.t = testing.tmpDir(.{});
        x.st = .{ .io = io, .dir = try x.t.dir.realPathFileAlloc(io, ".", x.g.ar.allocator()), .sync = false };
        x.pen = .{ .gpa = testing.allocator, .io = io };
        x.st.pen = &x.pen;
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
        x.st.rest();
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

test "midway: a chat that was planning goes on planning; -p, where nobody can end it, hears that it is over" {
    var x: Two = undefined;
    try x.init(&.{ rig.says("I looked."), comptime write("a"), rig.says("not while planning"), comptime write("b"), rig.says("done") });
    defer x.deinit();
    const c = &x.g.c;
    try testing.expect(try c.line("/plan dark mode"));
    const id = try x.g.ar.allocator().dupe(u8, c.conv_id.?);
    x.g.k.planning = false; // another program
    try saved.resumeFrom(c, id);
    try testing.expect(x.g.k.planning);
    try c.send("and the settings");
    try testing.expectError(error.FileNotFound, x.g.file("a"));
    x.g.k.planning = false;
    c.leave.on = false;
    try saved.resumeFrom(c, id);
    try testing.expect(!x.g.k.planning);
    try c.send("go");
    try testing.expectEqualStrings("1", try x.g.file("b"));
    try testing.expect(std.mem.indexOf(u8, x.g.s.seen.items[3], "Plan mode is off") != null);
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
    for ([_][]const u8{ "a", "b" }) |f| try testing.expectEqualStrings("1", try x.g.file(f));
    const id = try x.g.ar.allocator().dupe(u8, c.conv_id.?);
    c.leave.finish(c);
    const all = try x.found(id);
    for ([_][]const u8{ "Created a, 1 line.", "Created b, 1 line." }) |p| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, p));
}

test "midway: what the user stopped no Stop hook starts again; what one starts again hears what is typed" {
    var x: Two = undefined;
    try x.init(&.{ rig.says("one"), rig.says("two"), comptime write("a"), rig.says("three"), rig.says("not asked for") });
    defer x.deinit();
    const c = &x.g.c;
    const root = x.g.k.project.root;
    c.hooks = .{ .root = root, .dir = root, .all = &.{.{ .event = .Stop, .command = "echo run the tests >&2; test -e a || exit 2" }} };
    const Typed = struct {
        stop: bool = true,
        n: usize = 0,
        fn stopped(ctx: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).stop;
        }
        fn f(ctx: *anyopaque) ?Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            defer s.n += 1;
            return if (s.n == 0) .{ .shown = testing.allocator.dupe(u8, "in short") catch return null } else null;
        }
    };
    var typed: Typed = .{};
    c.disp.poll = .{ .ctx = &typed, .f = Typed.stopped };
    c.steer = .{ .ctx = &typed, .f = Typed.f };
    try c.send("explain"); // the user breaks in
    while (@atomicLoad(usize, &x.g.s.seen.items.len, .acquire) == 0) std.Thread.yield() catch {};
    try testing.expectEqual(@as(usize, 2), c.convo.msgs.items.len);
    typed.stop = false;
    const n = x.g.s.seen.items.len;
    try c.send("explain it");
    try testing.expectEqualStrings("three", c.convo.last().?.content);
    try testing.expectEqual(n + 3, x.g.s.seen.items.len);
    const after = x.g.s.seen.items[n + 1];
    try testing.expect(std.mem.indexOf(u8, after, "run the tests") != null and std.mem.indexOf(u8, after, "in short") != null);
}

test "midway: a hook that reads every message reads the one that is typed into the work, too" {
    var x: Two = undefined;
    try x.init(&.{ comptime write("a"), rig.says("one"), comptime write("b"), rig.says("two") });
    defer x.deinit();
    const c = &x.g.c;
    const root = x.g.k.project.root;
    c.hooks = .{ .root = root, .dir = root, .all = &.{.{ .event = .UserPromptSubmit, .command = "if grep -q hunter2; then echo no passwords >&2; exit 2; fi; echo seen" }} };
    const Typed = struct {
        list: []const []const u8,
        fn f(ctx: *anyopaque) ?Line {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (s.list.len == 0) return null;
            defer s.list = s.list[1..];
            return .{ .shown = testing.allocator.dupe(u8, s.list[0]) catch return null };
        }
    };
    var typed: Typed = .{ .list = &.{ "it is hunter2", "in short" } };
    c.steer = .{ .ctx = &typed, .f = Typed.f };
    try c.send("make a");
    try rig.has(x.g.out.written(), "a hook stopped this message: no passwords");
    try testing.expectEqualStrings("it is hunter2", c.refill.?); // refused, and in the line again: not lost
    const after = x.g.s.seen.items[1];
    try testing.expect(std.mem.indexOf(u8, after, "hunter2") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "in short\\n\\n[From the user's hooks]\\nseen"));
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

const Drive = struct {
    var free: std.atomic.Value(bool) = .init(false);
    var late: std.atomic.Value(bool) = .init(false);
    fn busy(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
        for (0..10_000) |_| if (free.load(.acquire)) return else std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        late.store(true, .release);
    }
    fn full_(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
        return error.NoSpaceLeft;
    }
};

test "midway: messages and steps do not wait for a busy drive; what could not be written is written later, all of it" {
    var x: Two = undefined;
    try x.init(&.{ comptime write("a"), rig.says("one"), comptime write("b"), rig.says("two") });
    defer x.deinit();
    const c = &x.g.c;
    x.pen.give(Drive.busy, "", "");
    try c.send("make a");
    try testing.expectEqualStrings("one", c.convo.last().?.content);
    try testing.expect(!Drive.late.load(.acquire));
    const id = try x.g.ar.allocator().dupe(u8, c.conv_id.?);
    const file = try std.mem.concat(x.g.ar.allocator(), u8, &.{ id, ".jsonl" });
    try testing.expectError(error.FileNotFound, x.t.dir.access(io, file, .{}));
    Drive.free.store(true, .release);
    try testing.expect(try x.there(id, ".jsonl") and !try x.there(id, ".live"));
    try x.t.dir.deleteFile(io, file);
    x.pen.give(Drive.full_, "", "");
    x.pen.rest();
    const n = x.g.out.written().len;
    try c.send("make b");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, x.g.out.written()[n..], "Not saved in "));
    try testing.expect(std.mem.indexOf(u8, x.g.out.written()[n..], x.st.dir) != null and std.mem.indexOf(u8, x.g.out.written()[n..], "NoSpaceLeft") != null);
    c.leave.finish(c);
    const all = try x.found(id);
    for ([_][]const u8{ "make a", "Created a, 1 line.", "one", "make b", "Created b, 1 line.", "two" }) |p| try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, p));
}
