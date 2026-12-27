//! When a server that a chat started ends by itself: no request for so long. An open chat
//! asks /health every 20 s (cli/chat/here.zig), so it counts; one that crashed stops asking.
//! A `zn serve` that a person started has no limit.
const std = @import("std");

pub const default_min = 30;
/// The loop looks every second; a longer gap means the computer slept, which is not idle time.
const gap_ms = 60_000;

pub const Unused = struct {
    after_ms: u64, // 0: never
    used_ms: i64,
    seen_ms: i64,

    pub fn start(after_ms: u64, now: i64) Unused {
        return .{ .after_ms = after_ms, .used_ms = now, .seen_ms = now };
    }

    /// Whether it ends now. `busy`: a connection is open, or an agent is between two steps.
    pub fn over(u: *Unused, now: i64, busy: bool) bool {
        if (busy or now - u.seen_ms > gap_ms) u.used_ms = now;
        u.seen_ms = now;
        return u.after_ms > 0 and now - u.used_ms >= @as(i64, @intCast(u.after_ms));
    }
};

/// config.json "server_idle_min": minutes; 0: never; not given: 30.
pub fn afterMs(minutes: ?u64) u64 {
    return @min(minutes orelse default_min, 1 << 30) * std.time.ms_per_min;
}

test "unused: ends after the time without use, not before; 0 never; sleep does not count" {
    const t = std.testing;
    const min = 60_000;
    var u: Unused = .start(afterMs(null), 0);
    var now: i64 = 0;
    while (now < 30 * min) : (now += 1000) try t.expect(!u.over(now, false));
    try t.expect(u.over(30 * min, false));

    // a request (or an open chat's) starts the time again; a running reply holds it
    u = .start(afterMs(1), 0);
    now = 0;
    while (now <= 600_000) : (now += 1000) try t.expect(!u.over(now, @rem(now, 20_000) == 0));
    while (now <= 659_000) : (now += 1000) try t.expect(!u.over(now, false));
    try t.expect(u.over(660_000, false));

    // the computer slept for 8 hours
    u = .start(afterMs(30), 0);
    try t.expect(!u.over(8 * 60 * min, false));
    try t.expect(!u.over(8 * 60 * min + 1000, false));

    u = .start(afterMs(0), 0);
    now = 0;
    while (now < 100 * min) : (now += 50_000) try t.expect(!u.over(now, false));
}
