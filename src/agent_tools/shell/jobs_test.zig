//! jobs.zig in the real sandbox (skipped where bubblewrap does not work).
const std = @import("std");
const jobs = @import("jobs.zig");
const shell = @import("shell.zig");
const Box = @import("shell_test.zig").Box;
const testing = std.testing;
const io = testing.io;

fn options(b: *Box, cmd: []const u8) !shell.Options {
    return .{ .root = b.root, .command = cmd, .cache = b.cache, .tmp = try std.fmt.allocPrint(b.ar.allocator(), "{s}/../tmp/1", .{b.root}) };
}

fn until(j: *jobs.Job) !void {
    for (0..200) |_| {
        if (j.done.load(.acquire)) return;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.StillRunning;
}

test "jobs: one that is waited for gives its result, and leaves no file" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    const j = try s.start("echo", try options(&b, "echo one; exit 3"));
    defer j.drop();
    try testing.expect(try s.wait(j, .{ .limit_s = 20 }));
    const r = try j.got;
    try testing.expectEqualStrings("one\n", r.text);
    try testing.expect(r.code == 3 and s.running() == 0 and s.news() == null);
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "tmp/1/job-1.txt", .{}));
}

test "jobs: Ctrl+B and the time limit send it to the background; it goes on, and its file has all of it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    const press = struct {
        fn f(x: *jobs.Jobs) void {
            while (!x.waits.load(.acquire)) std.Thread.yield() catch {};
            x.key.store(true, .release);
        }
    }.f;
    const one = try s.start("one", try options(&b, "echo before; sleep 0.6; echo after"));
    const th = try std.Thread.spawn(.{}, press, .{&s});
    try testing.expect(!try s.wait(one, .{ .limit_s = 20, .leave = &s.key }));
    th.join();
    try testing.expect(!s.key.load(.acquire) and !s.waits.load(.acquire) and one.id == 1 and s.running() == 1);
    const two = try s.start("two", try options(&b, "sleep 1.5; echo late"));
    try testing.expect(!try s.wait(two, .{ .limit_s = 1 }));
    try until(one);
    try until(two);
    for ([_][]const u8{ "before\nafter\n", "late\n" }, 1..) |want, n| {
        const p = try std.fmt.allocPrint(b.ar.allocator(), "tmp/1/job-{d}.txt", .{n});
        try testing.expectEqualStrings(want, try b.tmp.dir.readFileAlloc(io, p, b.ar.allocator(), .limited(1 << 16)));
    }
    try testing.expect(s.news().? == one);
    one.told = true;
    try testing.expect(s.news().? == two and s.get(2).? == two and s.running() == 0);
}

test "jobs: an adopted job reads its handed-over pipe to its end, and is tracked" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "run");
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const run_dir = try tmp.dir.realPathFileAlloc(io, "run", ar.allocator());
    const child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "echo one; sleep 0.3; echo two; exit 3" }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    try s.adopt(&.{.{
        .id = 7,
        .name = "sh",
        .command = "echo one; sleep 0.3; echo two; exit 3",
        .tmp = run_dir,
        .log_name = "job-7.txt",
        .pid = child.id.?,
        .fd = child.stdout.?.handle,
        .from_ms = @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms)),
    }}, 7, 0);
    const j = s.get(7) orelse return error.TestUnexpectedResult;
    try until(j);
    const r = try j.got;
    try testing.expect(r.code == 3 and r.end == .exited);
    try testing.expect(std.mem.indexOf(u8, r.text, "one\n") != null and std.mem.indexOf(u8, r.text, "two") != null);
    try testing.expectEqualStrings("one\ntwo\n", try tmp.dir.readFileAlloc(io, "run/job-7.txt", ar.allocator(), .limited(1 << 16)));
    try testing.expect(s.last == 7 and s.running() == 0);
}

test "jobs: Ctrl+C ends one; without a place for its output the limit does; the rest end with the chat" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    const yes = struct {
        fn f(_: *anyopaque) bool {
            return true;
        }
    }.f;
    const one = try s.start("one", try options(&b, "sleep 60"));
    defer one.drop();
    try testing.expect(try s.wait(one, .{ .limit_s = 20, .stop = yes }));
    try testing.expect((try one.got).end == .stopped and !one.late);
    var o = try options(&b, "sleep 60");
    o.tmp = null;
    const two = try s.start("two", o);
    defer two.drop();
    try testing.expect(try s.wait(two, .{ .limit_s = 1 }));
    try testing.expect(two.late);
    const three = try s.start("three", try options(&b, "sleep 60"));
    try testing.expect(try s.leave(three));
    s.stop(); // over, and still there for who draws the list
    try testing.expect(three.done.load(.acquire) and s.running() == 0 and s.get(1).? == three);
    const four = try s.start("four", try options(&b, "sleep 60"));
    try testing.expect(try s.leave(four)); // still running when deinit comes
}

test "jobs: the end of a command rings, once" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const T = struct {
        var rung: std.atomic.Value(u32) = .init(0);
        fn ring() void {
            _ = rung.fetchAdd(1, .acq_rel);
        }
    };
    jobs.on_end = T.ring;
    defer jobs.on_end = null;
    {
        var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
        defer s.deinit(); // (its thread is over then)
        const j = try s.start("sleep", try options(&b, "sleep 1.3"));
        try testing.expect(!try s.wait(j, .{ .limit_s = 1 }));
        try testing.expectEqual(@as(u32, 0), T.rung.load(.acquire));
        try until(j);
    }
    try testing.expectEqual(@as(u32, 1), T.rung.load(.acquire));
}

test "jobs: one that does nothing goes to the background early and says what it waits for; work and servers do not" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var s: jobs.Jobs = .{ .gpa = testing.allocator, .io = io };
    defer s.deinit();
    var o = try options(&b, "sleep 30");
    o.stall = .{ .tty_ms = 1500, .idle_ms = 1500 };
    const j = try s.start("sleep", o);
    try testing.expect(!try s.wait(j, .{ .limit_s = 25 }));
    try testing.expect(std.mem.indexOf(u8, j.quiet.text(), "`sleep 30` sleeps") != null);
    try testing.expect(!j.done.load(.acquire)); // not ended
    j.halt.store(true, .release);
    // busy, and listening with nothing to do
    for ([_][]const u8{
        "end=$((SECONDS+4)); while [ $SECONDS -lt $end ]; do :; done",
        "command -v python3 >/dev/null || exit 0; python3 -c 'import socket,time; s=socket.socket(); s.bind((\"127.0.0.1\",0)); s.listen(); time.sleep(4)'",
    }) |cmd| {
        var x = try options(&b, cmd);
        x.stall = .{ .tty_ms = 1500, .idle_ms = 1500 };
        const k = try s.start("x", x);
        try testing.expect(try s.wait(k, .{ .limit_s = 25 })); // (in the background it would be the list's, dropped by `s`)
        try testing.expectEqual(@as(i32, 0), (try k.got).code);
        k.drop();
    }
}
