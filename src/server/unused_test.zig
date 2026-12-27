//! serve() with a limit: an open chat's asking keeps it up, and when that stops it ends.
const std = @import("std");
const t = std.testing;
const http = @import("http.zig");
const here = @import("../cli/chat/here.zig");

test "a server with a limit stays while a chat asks, ends when none does, and frees its port" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    const port = try @import("../cli/serve_stop_test.zig").freePort();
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
        @import("../sys/shutdown.zig").request();
        defer @import("../sys/shutdown.zig").reset();
        th.join();
        return error.TestUnexpectedResult;
    }
    th.join();
    try t.expect(std.mem.indexOf(u8, out.written(), "no chat and no request") != null);
    try t.expect(@import("../cli/running.zig").probe(std.heap.c_allocator, port) == null);
}
