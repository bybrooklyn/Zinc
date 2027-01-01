//! serve() with a limit: an open chat's asking keeps it up, and when that stops it ends.
const std = @import("std");
const t = std.testing;
const http = @import("api/http.zig");
const here = @import("../app/terminal_chat/permissions/here.zig");

test "a program that took zn's place keeps its server while it runs, and no longer" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    const port = try @import("../app/commands/server/serve_stop_test.zig").freePort();
    const S = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn run(p: u16, i: std.Io, out: *std.Io.Writer) void {
            _ = http.serve(std.heap.c_allocator, .{ .io = i, .port = p, .quit_after_ms = 2000 }, out) catch {};
            done.store(true, .release);
        }
    };
    S.done.store(false, .release);
    var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer out.deinit();
    const th = try std.Thread.spawn(.{}, S.run, .{ port, io, &out.writer });
    try std.Io.sleep(io, .fromMilliseconds(200), .awake); // (it listens)
    const argv = [_:null]?[*:0]const u8{ "sleep", "5" };
    const pid = std.c.fork();
    if (pid == 0) {
        here.helper(port, 400);
        _ = std.c.execve("/bin/sleep", &argv, @ptrCast(std.c.environ));
        std.c._exit(127);
    }
    try std.Io.sleep(io, .fromSeconds(4), .awake); // twice the limit
    const up = !S.done.load(.acquire);
    var st: c_int = 0;
    _ = std.c.waitpid(pid, &st, 0);
    for (0..80) |_| {
        if (S.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    const ended = S.done.load(.acquire);
    if (!ended) @import("../operating_systems/shutdown.zig").request();
    th.join();
    if (!ended) @import("../operating_systems/shutdown.zig").reset();
    try t.expect(up and ended);
}

test "serve stays up when its log cannot be flushed after it binds (audit)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    const port = try @import("../app/commands/server/serve_stop_test.zig").freePort();
    const BadFlush = struct {
        buf: [256]u8 = undefined,
        w: std.Io.Writer = undefined,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            _ = splat;
            var n: usize = 0;
            for (data) |d| n += d.len;
            _ = w.consumeAll();
            return n;
        }
        fn flush(_: *std.Io.Writer) std.Io.Writer.Error!void {
            return error.WriteFailed;
        }
        fn init(x: *@This()) void {
            x.w = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &x.buf };
        }
    };
    const S = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn run(p: u16, i: std.Io, out: *std.Io.Writer) void {
            _ = http.serve(std.heap.c_allocator, .{ .io = i, .port = p, .quit_after_ms = 2000 }, out) catch {};
            done.store(true, .release);
        }
    };
    S.done.store(false, .release);
    var bad: BadFlush = .{};
    bad.init();
    const th = try std.Thread.spawn(.{}, S.run, .{ port, io, &bad.w });
    try std.Io.sleep(io, .fromMilliseconds(400), .awake);
    const up = !S.done.load(.acquire); // still listening: the failed flush did not end it
    for (0..100) |_| {
        if (S.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    if (!S.done.load(.acquire)) {
        @import("../operating_systems/shutdown.zig").request();
        defer @import("../operating_systems/shutdown.zig").reset();
        th.join();
        return error.TestUnexpectedResult;
    }
    th.join();
    try t.expect(up);
}

test "a server with a limit stays while a chat asks, ends when none does, and frees its port" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    const port = try @import("../app/commands/server/serve_stop_test.zig").freePort();
    const S = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn run(p: u16, i: std.Io, out: *std.Io.Writer) void {
            _ = http.serve(std.heap.c_allocator, .{ .io = i, .port = p, .quit_after_ms = 2000 }, out) catch {};
            done.store(true, .release);
        }
    };
    S.done.store(false, .release);
    var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer out.deinit();
    const th = try std.Thread.spawn(.{}, S.run, .{ port, io, &out.writer });
    for (0..10) |_| { // 4 s: twice the limit
        try std.Io.sleep(io, .fromMilliseconds(400), .awake);
        here.ask(port);
    }
    try t.expect(!S.done.load(.acquire));
    for (0..100) |_| {
        if (S.done.load(.acquire)) break;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    if (!S.done.load(.acquire)) { // never ended: stop it, so that the test can fail
        @import("../operating_systems/shutdown.zig").request();
        defer @import("../operating_systems/shutdown.zig").reset();
        th.join();
        return error.TestUnexpectedResult;
    }
    th.join();
    try t.expect(std.mem.indexOf(u8, out.written(), "no chat and no request") != null);
    try t.expect(@import("../app/commands/server/running.zig").probe(std.heap.c_allocator, port) == null);
}
