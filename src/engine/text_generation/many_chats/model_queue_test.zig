//! Waiting for the model is first come, first served, and a waiter that leaves lets the rest pass.
const std = @import("std");
const testing = std.testing;
const http = @import("../../../server/api/http.zig");

const Run = struct {
    cfg: http.ServerConfig,
    id: u8,
    order: *std.ArrayList(u8),
    mu: *std.atomic.Mutex,
    returned: std.atomic.Value(bool) = .init(false), // set once `result` is written
    result: @typeInfo(@TypeOf(http.waitForModel)).@"fn".return_type.? = undefined,

    fn go(r: *Run) void {
        r.result = http.waitForModel(r.cfg, -1);
        r.returned.store(true, .release);
        if (r.result != .locked) return;
        while (!r.mu.tryLock()) {}
        r.order.append(testing.allocator, r.id) catch {};
        r.mu.unlock();
        std.Io.sleep(testing.io, .fromMilliseconds(25), .awake) catch {}; // let the others' polls pass
        http.unlockModel(r.cfg);
    }
};

test "model queue: waiters get the model in arrival order, a leaver is skipped" {
    const long: http.ServerConfig = .{ .io = testing.io, .queue_timeout_ms = 20_000 };
    var short = long;
    short.queue_timeout_ms = 150;
    try http.lockModel(long, -1);
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(testing.allocator);
    var mu: std.atomic.Mutex = .unlocked;
    var runs: [6]Run = undefined;
    var threads: [6]std.Thread = undefined;
    const base = http.model_waiters.load(.acquire);
    for (&runs, 0..) |*r, i| {
        r.* = .{ .cfg = if (i == 2) short else long, .id = @intCast(i), .order = &order, .mu = &mu };
        threads[i] = try std.Thread.spawn(.{}, Run.go, .{r});
        while (http.model_waiters.load(.acquire) != base + i + 1) std.Thread.yield() catch {};
        std.Io.sleep(testing.io, .fromMilliseconds(7), .awake) catch {}; // polls out of step
    }
    // the short waiter (2) times out while the model is still held; the ones behind it still pass
    var spins: u32 = 0; // bounded: a regression fails here, it does not hang
    while (!runs[2].returned.load(.acquire) and spins < 2000) : (spins += 1) std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    try testing.expect(runs[2].returned.load(.acquire));
    http.unlockModel(long);
    for (threads) |t| t.join();
    try testing.expect(runs[2].result == .timeout);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 3, 4, 5 }, order.items);
}
