//! How much of the experts the GPU of a Mac holds wired (xgpu.zig): what is wired pushes other pages of the
//! model out, and then every word waits for the drive. No count of free memory tells where that begins, so
//! this finds it: it starts with a trunk's worth less than the tier may have, grows while the words wait for
//! no page, and goes back when they do, trying again later and later, unless that much was fine for long before.
const std = @import("std");

/// The whole Mac's memory just now, in bytes: wired by anyone, and free or freed without a loss.
pub const Mac = struct { total: u64, wired: u64, free: u64, pressure: c_int = 1 };
/// Percent of a Mac's memory that may be wired, by us and all others together (10 of 16 GB).
pub const most_wired = 58;
/// And this much stays free for the user's programs.
pub const stays_free: u64 = 3_000_000_000;

/// The most bytes of experts that may be wired, `held` of them being so already. Counted on the whole Mac, so the
/// trunk, the buffers, the K/V and other programs all come off it. Memory is short by macOS's word: half of what
/// is held, a step later half of that; at its critical level none.
pub fn cap(m: Mac, held: u64, percent: u64) u64 {
    if (m.pressure >= 4) return 0;
    const fits = @min((held + m.total / 100 * @min(percent, most_wired)) -| m.wired, (held + m.free) -| stays_free);
    return if (m.pressure >= 2) @min(fits, held / 2) else fits;
}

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
    // the switch can only lower it
    try t.expectEqual(43 * G, cap(.{ .total = total, .wired = 5 * G, .free = 90 * G }, 0, 48));
    try t.expectEqual(53 * G, cap(.{ .total = total, .wired = 5 * G, .free = 90 * G }, 0, 100));
    // little free: less, though not much is wired; far over: none
    try t.expectEqual(1 * G, cap(.{ .total = total, .wired = 5 * G, .free = 2 * G }, 2 * G, most_wired));
    try t.expectEqual(0, cap(.{ .total = total, .wired = 95 * G, .free = 0 }, 1 * G, most_wired));
    // a warning, and the critical level
    try t.expectEqual(4 * G, cap(.{ .total = total, .wired = 13 * G, .free = 50 * G, .pressure = 2 }, 8 * G, most_wired));
    try t.expectEqual(0, cap(.{ .total = total, .wired = 13 * G, .free = 50 * G, .pressure = 4 }, 8 * G, most_wired));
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
