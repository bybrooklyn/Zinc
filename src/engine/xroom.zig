//! How much of the experts the GPU of a Mac holds wired (xgpu.zig): what is wired pushes other pages of the
//! model out, and then every word waits for the drive. No count of free memory tells where that begins, so
//! this finds it: it starts with a trunk's worth less than the tier may have, grows while the words wait for
//! no page, and goes back when they do, trying again later and later, unless that much was fine for long before.
const std = @import("std");

/// The whole Mac's memory just now, in bytes: wired by anyone, and free or freed without a loss.
pub const Mac = struct { total: u64, wired: u64, free: u64, pressure: c_int = 1 };
/// Percent of a Mac's memory that may be wired, by us and all others together: 10 GB of 16. With more the GPU of a 16 GB
/// Mac stood still for a fifth of a second now and then, which cost what the fewer reads won (docs/32, section 8).
pub const most_wired = 58;
/// What is taken unless ZINC_XGPU_WIRED asks for less.
pub const usual_wired = most_wired;
/// Up to this share is taken while `stays_free` stays free, the rest of it only while `stays_free_above` does: where
/// memory is short macOS warned early, so there nothing more is taken than before.
pub const sure_wired = 48;
/// And this much stays free for the user's programs.
pub const stays_free: u64 = 3_000_000_000;
pub const stays_free_above: u64 = 4_000_000_000;

/// To measure how a Mac runs with more, nothing else open (ZINC_DEV_FULL=GB): the whole Mac may wire `wired` bytes.
/// At the first sign of trouble everything goes back, and stays so (xgpu.look).
pub const Lab = struct {
    wired: u64,
    /// More are wired only while this much stays free; under `least` everything goes back.
    const free: u64 = 1_500_000_000;
    const least: u64 = 1_200_000_000;
    const most_swapped: u64 = 1_500_000_000;
    const thrash_ns = 5 * std.time.ns_per_s;
    const stall_ns = std.time.ns_per_s;
    /// Wired by others, by the trunk and the chat, about: the rest is experts.
    const beside: u64 = 5_000_000_000;

    /// The experts that stay in memory: those that are wired, and a few that wait for it.
    pub fn tier(l: Lab) u64 {
        return l.wired -| beside + (256 << 20);
    }

    pub const Why = enum { critical, free, swapped, thrashing, stalled };
    /// What was seen, since the start.
    pub const Watch = struct {
        out0: ?u64 = null,
        in: u64 = 0,
        out: u64 = 0,
        at: u64 = 0, // the last second looked at
        since: ?u64 = null, // both ways in every second since then
        why: ?Why = null,

        /// `in` and `out`: bytes swapped since the Mac started; `step_ns`: how long the last round took.
        pub fn look(w: *Watch, m: Mac, in: u64, out: u64, step_ns: u64, now: u64) bool {
            if (w.out0 == null) w.* = .{ .out0 = out, .in = in, .out = out, .at = now };
            if (now -| w.at >= std.time.ns_per_s) {
                if (in > w.in and out > w.out) {
                    if (w.since == null) w.since = w.at;
                } else w.since = null;
                w.in = in;
                w.out = out;
                w.at = now;
            }
            if (w.why != null) return false;
            w.why = if (m.pressure >= 4) .critical else if (m.free < least) .free else if (out -| w.out0.? > most_swapped) .swapped else if (w.since != null and w.at - w.since.? > thrash_ns) .thrashing else if (step_ns > stall_ns) .stalled else null;
            return w.why != null;
        }
    };
};
pub var lab_test: ??Lab = null;
var lab_env: ??Lab = null;
pub fn lab() ?Lab {
    if (lab_test) |l| return l;
    if (lab_env == null) lab_env = @as(?Lab, asked: {
        const v = std.c.getenv("ZINC_DEV_FULL") orelse break :asked null;
        const g = std.fmt.parseFloat(f64, std.mem.span(v)) catch break :asked null;
        break :asked if (g >= 6 and g <= 12.4) .{ .wired = @intFromFloat(g * 1e9) } else null;
    });
    return lab_env.?;
}

/// The most bytes of experts that may be wired, `held` of them being so already. Counted on the whole Mac, so the
/// trunk, the buffers, the K/V and other programs all come off it. At macOS's critical level none.
pub fn cap(m: Mac, held: u64, percent: u64) u64 {
    if (m.pressure >= 4) return 0;
    if (lab()) |l| return @min((held + l.wired) -| m.wired, (held + m.free) -| Lab.free);
    const sure = under(m, held, @min(percent, sure_wired), stays_free);
    return @max(sure, under(m, held, @min(percent, most_wired), stays_free_above));
}
fn under(m: Mac, held: u64, percent: u64, leave: u64) u64 {
    return @min((held + m.total / 100 * percent) -| m.wired, (held + m.free) -| leave);
}

/// macOS counts what was wired or let go of some time later. So what we did lately is kept here, each amount with
/// its own time, and our own sum beside macOS's: the larger one counts.
pub const Books = struct {
    others: u64 = 0, // wired by everyone else, as of the last quiet time
    ours: u64 = 0, // the experts and the trunk
    changed: u64 = 0, // when that last did
    up: Late = .{},
    down: Late = .{},

    /// Every amount of the last `settle` ns, in slots of a sixteenth of that.
    const Late = struct {
        const slots = 18; // (more than can be young at once)
        at: [slots]u64 = @splat(0), // when a slot began
        bytes: [slots]u64 = @splat(0),
        last: usize = 0,

        fn add(l: *Late, n: u64, now: u64, settle: u64) void {
            if (l.bytes[l.last] == 0 or now -| l.at[l.last] >= settle / 16) {
                l.last = (l.last + 1) % slots;
                l.at[l.last] = now;
                l.bytes[l.last] = 0;
            }
            l.bytes[l.last] += n;
        }
        fn sum(l: *const Late, now: u64, young: u64) u64 {
            var n: u64 = 0;
            for (l.at, l.bytes) |at, b| if (now -| at < young) {
                n += b;
            };
            return n;
        }
    };

    /// We hold `ours` now.
    pub fn see(b: *Books, ours: u64, now: u64, settle: u64) void {
        if (ours == b.ours) return;
        if (ours > b.ours) b.up.add(ours - b.ours, now, settle) else b.down.add(b.ours - ours, now, settle);
        b.ours = ours;
        b.changed = now;
    }
    /// All of ours was given back for a rest, and is wired again from here on.
    pub fn woke(b: *Books, now: u64) void {
        b.* = .{ .others = b.others, .changed = now };
    }
    /// The experts among ours (`held`) that may stay. What macOS still counts though it went is not taken for too
    /// much again, or step by step all would go. When memory is short it is: then rather too much goes.
    pub fn keep(b: *Books, m: Mac, held: u64, percent: u64, now: u64, settle: u64) u64 {
        if (now -| b.changed > 4 * settle) b.others = m.wired -| b.ours;
        const gone = if (m.pressure >= 2) 0 else b.down.sum(now, settle);
        return cap(.{ .total = m.total, .wired = @max(m.wired -| gone, b.others + b.ours), .free = m.free + gone, .pressure = m.pressure }, held, percent);
    }
    /// And the experts there may be when more are wired: what macOS may not count yet comes off.
    pub fn grow(b: *const Books, m: Mac, held: u64, percent: u64, now: u64, settle: u64) u64 {
        const new = b.up.sum(now, settle + settle / 16); // (a slot's youngest may be that much younger than it)
        return cap(.{ .total = m.total, .wired = @max(m.wired + new, b.others + b.ours), .free = m.free -| new, .pressure = m.pressure }, held, percent);
    }
};

/// macOS warns that memory is short: half of what is held goes at once, and half of the rest for every further
/// second of it. (Not at every step: a warning of a moment would take everything.)
pub const Warned = struct {
    most: u64 = none,
    at: u64 = 0,
    times: u32 = 0,
    pub const none = std.math.maxInt(u64);

    pub fn look(w: *Warned, pressure: c_int, held: u64, now: u64) u64 {
        if (pressure < 2) {
            w.most = none;
        } else if (w.most == none or now -| w.at >= std.time.ns_per_s) {
            w.times += @intFromBool(w.most == none);
            w.most = held / 2;
            w.at = now;
        }
        return w.most;
    }
};

pub const Room = struct {
    limit: u64 = 0, // 0: not begun
    recent: u32 = 0, // page faults from the drive, the last words' (eight times their mean when steady)
    calm: u32 = 0, // words since it last changed
    wait: u32 = first_wait, // words without trouble before it grows
    back: u32 = 0, // how often it went back
    trouble: u64 = 0, // the limit at which it did last
    fine: u32 = 0, // words since then with that much or more

    const first_wait = 4;
    const grow = 128 << 20;
    /// A word's faults that are nobody's fault: n-grams that were not used before.
    const usual = 16;
    /// What one word can count for: one that reads a lot by itself (a new subject) says nothing, four in a row do.
    const most = 3 * usual;
    /// So many words with that much, and the trouble came from elsewhere (another program, a new subject).
    const enough = 32;

    /// macOS says memory is short: what was wired then was too much.
    pub fn squeeze(r: *Room, held: u64) void {
        if (r.limit == 0) return;
        r.limit = @min(r.limit, held) / 4 * 3;
        r.recent = 0;
        r.calm = 0;
        r.back += 1;
        r.wait = @min(r.wait * 2, 256);
    }

    /// What may be wired without a word: while a prompt is read.
    pub fn now(r: *Room, budget: u64, trunk: u64) u64 {
        if (r.limit == 0) r.limit = @max(budget -| trunk, budget / 4);
        return @min(r.limit, budget);
    }

    /// Before a word: the bytes that may be wired. `faults` came while the word before was computed.
    pub fn step(r: *Room, budget: u64, trunk: u64, faults: u32) u64 {
        const least = budget / 4;
        _ = r.now(budget, trunk);
        r.recent = r.recent - r.recent / 8 + @min(faults, most);
        r.calm += 1;
        if (r.limit >= r.trouble) r.fine += 1;
        if (r.recent > 8 * usual) {
            r.wait = if (r.fine >= enough) first_wait else @min(r.wait * 2, 256);
            r.trouble = r.limit;
            r.fine = 0;
            r.limit = @max(@min(r.limit, budget) / 16 * 15, least);
            r.recent = 0;
            r.calm = 0;
            r.back += 1;
        } else if (r.calm >= r.wait) {
            r.calm = 0;
            if (r.limit < budget) r.limit = @min(r.limit + grow, budget);
        }
        return @min(r.limit, budget);
    }
};

test "the cap on what is wired counts everyone's, leaves memory free, and gives back when macOS says so" {
    const t = std.testing;
    const G = 1_000_000_000;
    const total = 100 * G; // (58 of them)
    // nothing of ours yet: what the system and the trunk hold comes off
    try t.expectEqual(53 * G, cap(.{ .total = total, .wired = 5 * G, .free = 90 * G }, 0, most_wired));
    // what we hold is in both counts, so the answer does not move while we grow
    try t.expectEqual(53 * G, cap(.{ .total = total, .wired = 25 * G, .free = 70 * G }, 20 * G, most_wired));
    // the switch can ask for less, and cannot go past the most
    try t.expectEqual(43 * G, cap(.{ .total = total, .wired = 5 * G, .free = 90 * G }, 0, 48));
    try t.expectEqual(53 * G, cap(.{ .total = total, .wired = 5 * G, .free = 90 * G }, 0, 100));
    // little free: less, though not much is wired; far over: none
    try t.expectEqual(1 * G, cap(.{ .total = total, .wired = 5 * G, .free = 2 * G }, 2 * G, most_wired));
    // above the sure share only what leaves 4 GB free; never less than the sure share gave
    try t.expectEqual(43 * G, cap(.{ .total = total, .wired = 5 * G, .free = 46 * G }, 0, most_wired));
    try t.expectEqual(46 * G, cap(.{ .total = total, .wired = 5 * G, .free = 50 * G }, 0, most_wired));
    try t.expectEqual(37 * G, cap(.{ .total = total, .wired = 5 * G, .free = 40 * G }, 0, most_wired));
    try t.expectEqual(0, cap(.{ .total = total, .wired = 95 * G, .free = 0 }, 1 * G, most_wired));
    // the critical level; a warning: half, once a second
    try t.expectEqual(0, cap(.{ .total = total, .wired = 13 * G, .free = 50 * G, .pressure = 4 }, 8 * G, most_wired));
    var w: Warned = .{};
    try t.expectEqual(Warned.none, w.look(1, 8 * G, 0));
    try t.expectEqual(4 * G, w.look(2, 8 * G, 1));
    for (0..9) |i| try t.expectEqual(4 * G, w.look(2, 4 * G, 2 + i * 100 * std.time.ns_per_ms));
    try t.expectEqual(2 * G, w.look(2, 4 * G, 2 + std.time.ns_per_s));
    try t.expectEqual(Warned.none, w.look(1, 2 * G, 3 + std.time.ns_per_s));
    try t.expectEqual(1, w.times);
}

test "a count of macOS that follows late never lets more be wired than the cap, nor takes everything back" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    const settle = 500 * ms;
    const M = 1_000_000;
    const total = 17_180 * M;
    const most = total / 100 * most_wired;
    for ([_]u64{ 0, 50, 200, 450 }) |late| {
        var b: Books = .{ .others = 1_800 * M };
        var was: [8000]u64 = @splat(0); // what we held at each ms
        var others: u64 = 1_800 * M;
        var held: u64 = 0;
        var peak: u64 = 0;
        for (&was, 0..) |*w, i| {
            const now = (10_000 + i) * ms;
            if (i == 6000) others += 1_000 * M; // another program
            const seen = if (i > late) was[i - late - 1] else 0;
            const m: Mac = .{ .total = total, .wired = others + seen, .free = 12_000 * M };
            if (i % 40 == 0) {
                held = @min(held, b.keep(m, held, most_wired, now, settle));
                b.see(held, now, settle);
            }
            if (i % 40 < 8 and held + 30 * M <= b.grow(m, held, most_wired, now, settle)) held += 30 * M;
            b.see(held, now, settle);
            w.* = held;
            if (i < 6000) peak = @max(peak, others + held);
            if (i > 6000 + late + 40) {
                try t.expect(others + held <= most);
                try t.expect(others + held + 400 * M > most); // (went once, not again and again)
            }
        }
        try t.expect(peak <= most and peak + 100 * M > most);
    }
}

test "what was just given back keeps nothing wired when memory is short" {
    const t = std.testing;
    const G = 1_000_000_000;
    const s = std.time.ns_per_s;
    var b: Books = .{ .others = 5 * G };
    b.see(50 * G, 10 * s, s);
    b.see(40 * G, 20 * s, s);
    // macOS still counts the 10 that went
    var m: Mac = .{ .total = 100 * G, .wired = 58 * G, .free = 30 * G };
    try t.expectEqual(50 * G, b.keep(m, 40 * G, most_wired, 20 * s + 1, s));
    try t.expectEqual(40 * G, b.grow(m, 40 * G, most_wired, 20 * s + 1, s));
    m.pressure = 2;
    try t.expectEqual(40 * G, b.keep(m, 40 * G, most_wired, 20 * s + 1, s));
    m.pressure = 4;
    try t.expectEqual(0, b.keep(m, 40 * G, most_wired, 20 * s + 1, s));
    try t.expectEqual(0, b.grow(m, 40 * G, most_wired, 20 * s + 1, s));
    // after a rest nothing of before is credited, and all that is wired is new
    b.woke(30 * s);
    b.see(10 * G, 30 * s, s);
    m = .{ .total = 100 * G, .wired = 5 * G, .free = 90 * G };
    try t.expectEqual(53 * G, b.grow(m, 10 * G, most_wired, 30 * s + 1, s));
}

test "the wired experts grow while no word waits for the drive, and go back when words do" {
    const GiB = 1 << 30;
    const t = std.testing;
    var r: Room = .{};
    try t.expectEqual(4 * GiB, r.step(6 * GiB, 2 * GiB, 3));
    for (0..100) |_| _ = r.step(6 * GiB, 2 * GiB, 5); // (a few are usual)
    try t.expectEqual(6 * GiB, r.step(6 * GiB, 2 * GiB, 5));
    try t.expectEqual(3 * GiB, r.step(3 * GiB, 2 * GiB, 0)); // other programs need it: at once
    // a machine on which more than 5 GiB push pages out: it settles under that and tries ever less often
    r = .{};
    var over: usize = 0;
    var last: usize = 0;
    for (0..3000) |i| {
        const now = r.step(8 * GiB, 2 * GiB, if (i > 0 and last > 5 * GiB) 80 else 2);
        if (i >= 1000 and now > 5 * GiB) over += 1;
        last = now;
    }
    try t.expect(over < 200 and r.back > 3);
    try t.expect(last > 3 * GiB);
    // trouble now and then, with long good times at the same size between: it is back there within some words
    r = .{};
    var low: u64 = 6 * GiB;
    var few: usize = 0;
    for (0..1000) |i| {
        const now = r.step(6 * GiB, 2 * GiB, if (i % 100 >= 96) 80 else 2);
        if (i >= 100) low = @min(low, now);
        if (i >= 100 and now < 6 * GiB) few += 1;
    }
    try t.expect(r.back >= 9 and low >= 6 * GiB / 16 * 15 and few < 200);
    // a single word that reads a lot, now and then, takes nothing away
    r = .{};
    for (0..200) |i| _ = r.step(6 * GiB, 2 * GiB, if (i % 20 == 3) 2000 else 3);
    try t.expectEqual(0, r.back);
    try t.expectEqual(6 * GiB, r.now(6 * GiB, 2 * GiB));
    r.squeeze(4 * GiB);
    try t.expectEqual(3 * GiB, r.now(8 * GiB, 2 * GiB));
    for (0..500) |_| last = r.step(8 * GiB, 2 * GiB, 1000);
    try t.expectEqual(2 * GiB, last); // never none
}

test "the lab's larger share: up to its own marks, and it ends once, for the first reason" {
    const G: u64 = 1_000_000_000;
    const S = std.time.ns_per_s;
    defer lab_test = null;
    lab_test = @as(?Lab, .{ .wired = 11 * G });
    const m: Mac = .{ .total = 17 * G, .wired = 9 * G, .free = 4 * G };
    try std.testing.expectEqual(5 * G, cap(m, 3 * G, usual_wired)); // 2 more wired leave 2 free
    try std.testing.expectEqual(3 * G + G / 2, cap(.{ .total = 17 * G, .wired = 9 * G, .free = 2 * G }, 3 * G, usual_wired));
    try std.testing.expectEqual(6 * G + (256 << 20), lab().?.tier());
    const warned: Mac = .{ .total = 17 * G, .wired = 9 * G, .free = 4 * G, .pressure = 2 };
    var w: Lab.Watch = .{};
    try std.testing.expect(!w.look(warned, 0, 7 * G, 0, S)); // (a warning is no end, nor what was swapped before)
    try std.testing.expect(!w.look(m, G, 8 * G, 0, 3 * S));
    try std.testing.expect(!w.look(m, G, 8 * G, 0, 20 * S)); // (nothing came back since: no thrashing)
    try std.testing.expect(w.look(m, G, 9 * G, 0, 21 * S) and w.why == .swapped);
    try std.testing.expect(!w.look(m, G, 9 * G, 0, 22 * S)); // said once
    w = .{};
    for (0..7) |i| try std.testing.expect(w.look(m, i, i, 0, (i + 1) * S) == (i == 6));
    try std.testing.expect(w.why == .thrashing);
    w = .{};
    try std.testing.expect(w.look(.{ .total = 17 * G, .wired = 9 * G, .free = G }, 0, 0, 0, S) and w.why == .free);
    w = .{};
    try std.testing.expect(w.look(.{ .total = 17 * G, .wired = 9 * G, .free = 4 * G, .pressure = 4 }, 0, 0, 0, S) and w.why == .critical);
    w = .{};
    try std.testing.expect(w.look(m, 0, 0, 2 * S, S) and w.why == .stalled);
    lab_test = @as(?Lab, null);
    try std.testing.expect(lab() == null);
}
