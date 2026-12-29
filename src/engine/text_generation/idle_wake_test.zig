//! The idle scheduler sleeps on a counter that submit bumps: a request ends the sleep at once,
//! also one that lands between the loop's look for work and its sleep.
const std = @import("std");
const testing = std.testing;
const Scheduler = @import("scheduler.zig").Scheduler;

fn elapsedMs(io: std.Io, since: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(since.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, 1_000_000));
}

fn sleeper(s: *Scheduler, ms: *i64) void {
    const t0 = std.Io.Timestamp.now(s.io, .awake);
    s.idleSleep(s.wake.load(.acquire), 5_000_000);
    ms.* = elapsedMs(s.io, t0);
}

test "idle wake: a kick during the sleep ends it" {
    var s: Scheduler = undefined;
    s.io = testing.io;
    s.wake = .init(0);
    var ms: i64 = -1;
    const t = try std.Thread.spawn(.{}, sleeper, .{ &s, &ms });
    std.Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};
    s.kick();
    t.join();
    try testing.expect(ms >= 0 and ms < 2000);
}

test "idle wake: a kick between the look for work and the sleep is not lost" {
    var s: Scheduler = undefined;
    s.io = testing.io;
    s.wake = .init(0);
    const seen = s.wake.load(.acquire);
    s.kick();
    const t0 = std.Io.Timestamp.now(testing.io, .awake);
    s.idleSleep(seen, 5_000_000);
    try testing.expect(elapsedMs(testing.io, t0) < 2000);
}
