//! The pressure level and the action ladder, as a pure state machine (docs/26 §5.1).
//! Levels rise at once and fall one step after `calm_ms` below. Each rung up gives back
//! one cache; rungs come down one at a time after `calm_ms` of ok with room to regrow.
const std = @import("std");

pub const Level = enum(u8) { ok, tight, critical };

/// What one poll saw. `avail` already excludes RAM we expect to take back (unlocked experts).
pub const Sample = struct {
    now_ms: u64,
    avail: u64,
    some10: f32 = 0,
    full10: f32 = 0,
    trigger: bool = false, // the PSI trigger fired since the last poll
    swapin: f32 = 0, // pages a second
    /// macOS only (0 elsewhere): pages a second written to swap, and put into the compressor more than taken out.
    swapout: f32 = 0,
    squeeze: f32 = 0,
    cg_high: u64 = 0, // memory.events increments since the last poll
    cg_max: u64 = 0,
    regrow: u64 = 0, // bytes the next rung down would take back
    /// `avail` counts no page zn needs (the experts are locked, floored or copied). While it
    /// is above the target, stalls and swap traffic are then not a shortage: another
    /// program's own limit, or its pages coming back from swap. Not so with the experts
    /// mapped and evictable: MemAvailable counts them too, and only a stall shows a shortage.
    exact: bool = false,
};

pub const Config = struct {
    pub const target_default: u64 = 4 << 30; // placement.ram_margin
    target: u64 = target_default,
    green: u64 = 2 << 30, // above target for ok
    tight_some: f32 = 5,
    crit_full: f32 = 10,
    tight_swapin: f32 = 256, // 1 MB/s
    crit_swapin: f32 = 2560, // 10 MB/s
    tight_squeeze: f32 = 4096, // 64 MB/s of 16 KB pages (a guess, not measured)
    calm_ms: u64 = 30_000,
    step_ms: u64 = 10_000, // between rungs when tight
    crit_step_ms: u64 = 2_000, // when critical
    idle_unlock_ms: u64 = 10 * 60_000,
    lock_line: u64 = lock_line,
};

/// The sample alone: 0 ok, 1 between (holds the level), 2 tight, 3 critical.
pub fn raw(c: Config, s: Sample) u2 {
    const stalls = !s.exact or s.avail < c.target;
    if (s.cg_max > 0 or s.avail < c.target / 2) return 3;
    if (stalls and (s.trigger or s.full10 > c.crit_full or s.swapin > c.crit_swapin or s.swapout > c.crit_swapin)) return 3;
    if (s.avail < c.target or s.cg_high > 0) return 2;
    if (stalls and (s.some10 > c.tight_some or s.swapin > c.tight_swapin or s.swapout > c.tight_swapin or s.squeeze > c.tight_squeeze)) return 2;
    if (s.avail >= c.target + c.green and (s.exact or (s.some10 < 1 and s.swapin < 10 and s.swapout < 10 and s.squeeze < c.tight_squeeze / 8))) return 0;
    return 1;
}

/// The first signal that makes `s` tight or critical, for the log.
pub fn cause(c: Config, s: Sample) []const u8 {
    if (s.avail < c.target) return "little RAM free";
    if (s.trigger) return "programs waited for memory";
    if (s.full10 > c.crit_full or s.some10 > c.tight_some) return "memory stalls";
    if (s.swapin > c.tight_swapin or s.swapout > c.tight_swapin) return "swapping";
    if (s.squeeze > c.tight_squeeze) return "memory is being compressed";
    if (s.cg_max > 0 or s.cg_high > 0) return "zn's own memory limit";
    return "memory is free again";
}

pub const Action = enum { none, shrink, grow };

pub const Ladder = struct {
    level: Level = .ok,
    rung: u8 = 0,
    rungs: u8, // how many there are
    below_since: ?u64 = null, // raw under the level since
    changed: u64 = 0, // last rung change

    /// Update the level from `s`; the rung move it asks for (commit with `applied`).
    pub fn step(l: *Ladder, c: Config, s: Sample) Action {
        const r = raw(c, s);
        const want: Level = switch (r) {
            3 => .critical,
            2 => .tight,
            1 => l.level,
            0 => .ok,
        };
        if (@backingInt(want) >= @backingInt(l.level)) {
            l.level = want;
            l.below_since = null;
        } else if (l.below_since) |since0| {
            if (s.now_ms -| since0 >= c.calm_ms) {
                l.level = @fromBackingInt(@intCast(@backingInt(l.level) - 1));
                l.below_since = if (l.level == want) null else s.now_ms;
            }
        } else l.below_since = s.now_ms;
        const since = s.now_ms -| l.changed;
        return switch (l.level) {
            // a level held up by hysteresis alone does not shrink further
            .critical => if (l.rung < l.rungs and r >= 2 and since >= c.crit_step_ms) .shrink else .none,
            .tight => if (l.rung < l.rungs and r >= 2 and since >= c.step_ms) .shrink else .none,
            .ok => if (l.rung > 0 and r == 0 and since >= c.calm_ms and s.avail -| s.regrow >= c.target + c.green) .grow else .none,
        };
    }

    pub fn applied(l: *Ladder, a: Action, now_ms: u64) void {
        switch (a) {
            .none => return,
            .shrink => l.rung += 1,
            .grow => l.rung -= 1,
        }
        l.changed = now_ms;
    }
};

/// With less free RAM than this, locked experts are let go (before the kernel has to kill).
pub const lock_line: u64 = 4 << 30;

/// Whether the experts' lock is off for want of RAM, given whether it was: `avail` is MemAvailable
/// (locked pages are not in it, unlocked ones are), `experts` their bytes. Taken again only when
/// locking them would leave the line and 2 GiB more.
pub fn lockShort(short: bool, avail: u64, experts: u64, line: u64) bool {
    return if (short) avail -| experts < line +| (2 << 30) else avail < line;
}

test "lockShort: let go under 4 GiB, take back only with room for the experts again" {
    const e = 13 * G;
    const l = lock_line;
    try t.expect(!lockShort(false, 5 * G, e, l)); // locked, 5 GiB free: stays
    try t.expect(lockShort(false, 3 * G, e, l)); // under the line: let go
    try t.expect(lockShort(true, 3 * G + e, e, l)); // the pages count as available now: still short
    try t.expect(lockShort(true, 5 * G + e, e, l));
    try t.expect(!lockShort(true, 7 * G + e, e, l));
}

/// Unlock the experts after `idle_unlock_ms` with no request, unless RAM is plentiful.
pub fn unlockIdle(c: Config, level: Level, idle_ms: u64) bool {
    return level != .ok and idle_ms >= c.idle_unlock_ms;
}

const t = std.testing;
const G = 1 << 30;

fn run(l: *Ladder, c: Config, s: Sample) Action {
    const a = l.step(c, s);
    l.applied(a, s.now_ms);
    return a;
}

test "levels rise at once and fall one step per calm period" {
    const c: Config = .{};
    var l: Ladder = .{ .rungs = 3 };
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 0, .avail = 10 * G }));
    try t.expectEqual(Level.ok, l.level);
    // between target and target + green: holds ok
    _ = run(&l, c, .{ .now_ms = 1000, .avail = 5 * G });
    try t.expectEqual(Level.ok, l.level);
    // the trigger: critical, shrink at once (changed was 0 long ago)
    try t.expectEqual(Action.shrink, run(&l, c, .{ .now_ms = 40_000, .avail = 10 * G, .trigger = true }));
    try t.expectEqual(Level.critical, l.level);
    // still critical: next rung only after crit_step_ms
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 41_000, .avail = 1 * G }));
    try t.expectEqual(Action.shrink, run(&l, c, .{ .now_ms = 42_000, .avail = 1 * G }));
    try t.expectEqual(@as(u8, 2), l.rung);
    // calm: critical -> tight after calm_ms, no shrink while only held tight
    var now: u64 = 43_000;
    while (now < 43_000 + c.calm_ms) : (now += 2000) {
        try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = now, .avail = 10 * G }));
        try t.expectEqual(Level.critical, l.level);
    }
    _ = run(&l, c, .{ .now_ms = now, .avail = 10 * G });
    try t.expectEqual(Level.tight, l.level);
    // a brief tight spike resets the calm clock
    now += 2000;
    _ = run(&l, c, .{ .now_ms = now, .avail = 10 * G, .some10 = 6 });
    try t.expectEqual(Level.tight, l.level);
    try t.expect(l.below_since == null);
}

test "grow back one rung per calm period, only with room to regrow" {
    const c: Config = .{};
    var l: Ladder = .{ .rungs = 3, .level = .ok, .rung = 2, .changed = 0 };
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 10_000, .avail = 10 * G }));
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 40_000, .avail = 10 * G, .regrow = 5 * G }));
    try t.expectEqual(Action.grow, run(&l, c, .{ .now_ms = 40_000, .avail = 10 * G, .regrow = G }));
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 50_000, .avail = 10 * G }));
    try t.expectEqual(Action.grow, run(&l, c, .{ .now_ms = 70_000, .avail = 10 * G }));
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 200_000, .avail = 10 * G }));
    try t.expectEqual(@as(u8, 0), l.rung);
}

test "tight shrinks every step_ms up to the last rung; swap-in and cgroup count" {
    const c: Config = .{};
    var l: Ladder = .{ .rungs = 2 };
    try t.expectEqual(Action.shrink, run(&l, c, .{ .now_ms = 20_000, .avail = 3 * G }));
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 25_000, .avail = 3 * G }));
    try t.expectEqual(Action.shrink, run(&l, c, .{ .now_ms = 30_000, .avail = 10 * G, .swapin = 300 }));
    try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = 90_000, .avail = 10 * G, .cg_high = 1 }));
    try t.expectEqual(@as(u8, 2), l.rung);
    try t.expectEqual(@as(u2, 3), raw(c, .{ .now_ms = 0, .avail = 10 * G, .cg_max = 1 }));
    try t.expect(unlockIdle(c, .tight, c.idle_unlock_ms));
    try t.expect(!unlockIdle(c, .ok, c.idle_unlock_ms * 9));
    try t.expect(!unlockIdle(c, .critical, 1000));
}

test "with an exact avail, stalls and swap-in count only under the target" {
    const c: Config = .{};
    const busy: Sample = .{ .now_ms = 0, .avail = 7 * G, .trigger = true, .full10 = 20, .some10 = 30, .swapin = 20_000 };
    var s = busy;
    try t.expectEqual(@as(u2, 3), raw(c, s)); // the experts evictable: a stall may be theirs
    s.exact = true;
    try t.expectEqual(@as(u2, 0), raw(c, s));
    s.avail = 5 * G; // between: holds the level
    try t.expectEqual(@as(u2, 1), raw(c, s));
    s.avail = 3 * G;
    try t.expectEqual(@as(u2, 3), raw(c, s));
    try t.expectEqual(@as(u2, 2), raw(c, .{ .now_ms = 0, .avail = 3 * G, .exact = true }));
    try t.expectEqual(@as(u2, 3), raw(c, .{ .now_ms = 0, .avail = 7 * G, .exact = true, .cg_max = 1 })); // our own limit
}

test "a Mac with a loaded model and 5 GB available is calm; what macOS says is not" {
    // the sample of 26 Dec: 0.8 GB free and 4.6 GB of file pages, pressure 1. Our own clean pages
    // (over 5 GB, most of them wired and so not in this figure) must not come off it
    const c: Config = .{ .target = G, .green = G / 4 };
    const calm: Sample = .{ .now_ms = 0, .avail = 5 * G + G * 2 / 5 };
    try t.expectEqual(@as(u2, 0), raw(c, calm));
    var l: Ladder = .{ .rungs = 4 };
    var now: u64 = 0;
    while (now < 300_000) : (now += 2000) try t.expectEqual(Action.none, run(&l, c, .{ .now_ms = now, .avail = calm.avail }));
    try t.expectEqual(@as(u2, 3), raw(c, .{ .now_ms = 0, .avail = 0 })); // what was seen: "0 MB free"
    var s = calm;
    s.swapout = 300;
    try t.expectEqual(@as(u2, 2), raw(c, s));
    s.swapout = 0;
    s.squeeze = 5000;
    try t.expectEqual(@as(u2, 2), raw(c, s));
    s.squeeze = 1000;
    try t.expectEqual(@as(u2, 1), raw(c, s));
}
