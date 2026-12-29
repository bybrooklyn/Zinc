//! One home for an expert on a small-RAM machine: what the VRAM cache serves needs no second copy
//! in the RAM tier, whose room keeps another expert off the SSD. The tier counts CPU uses only, so
//! such copies left by themselves, but only after ~1,000 tokens of decay. Now the cache says every
//! 64 tokens which of its experts are there to stay, and the tier ranks those at a quarter
//! of their uses. Replay (synthetic traces, 44 slots and 185 RAM experts a layer): SSD reads the
//! CPU waits for fell from 4.2 to 3.2 and 5.2 to 3.5 a token; at no weight at all to 2.0 and 1.8, but
//! experts then moved in and out twice as often and the disk read as much as before.
//! Placement only: every home holds the same bytes. ZINC_XHOME=1; off until timed on the real model.
const std = @import("std");
const Slots = @import("xslots.zig").Slots;
const Tiers = @import("../loading/small_ram/xtier.zig").Tiers;

const every = 64; // tokens between two looks
/// A slot's expert stays if it scores this many times its layer's weakest: near the bottom it
/// may lose the slot to the next miss, and would then be read from the SSD.
const solid = 2;
/// What a use of an expert with a VRAM home weighs in the tier's order.
pub const weight = 0.25;

var on: ?bool = null;

fn enabled() bool {
    if (on == null) on = if (std.c.getenv("ZINC_XHOME")) |v| v[0] == '1' else false;
    return on.?;
}

/// After a token (the step thread): tell a partial tier of the same model what VRAM holds.
pub fn tell(s: *const Slots, t: *Tiers) void {
    if (s.token % every != 0 or t.in_vram.len != s.layers * s.experts) return;
    if (t.budget.load(.acquire) >= t.total or !enabled()) return;
    mark(s, t.in_vram);
}

fn mark(s: *const Slots, out: []bool) void {
    for (0..s.layers) |l| {
        const row = out[l * s.experts ..][0..s.experts];
        const own = s.owner[s.base[l]..s.base[l + 1]];
        var weakest = std.math.inf(f32);
        for (own) |o| weakest = @min(weakest, if (o < 0) 0 else s.score(l * s.experts + @as(usize, @intCast(o))));
        for (row, 0..) |*v, e| {
            const i = l * s.experts + e;
            const stays = s.slot_of[i] >= 0 and s.score(i) >= solid * weakest;
            @atomicStore(bool, v, stays, .monotonic); // (the tier's thread reads them)
        }
    }
}

test "an expert has a VRAM home where its slot is safe" {
    const t = std.testing;
    var s = try Slots.init(t.allocator, 4, &.{ 2, 2 }, .{ .half = std.math.inf(f32) });
    defer s.deinit(t.allocator);
    s.beginToken();
    for (0..6) |_| _ = s.lookup(0, 1);
    for (0..2) |_| _ = s.lookup(0, 3);
    _ = s.lookup(1, 0);
    s.owner[0..4].* = .{ 1, 3, 0, -1 };
    s.slot_of[1] = 0;
    s.slot_of[3] = 1;
    s.slot_of[4] = 2;
    var out: [8]bool = @splat(true);
    mark(&s, &out);
    // layer 0: expert 1 scores three times the weakest, expert 3 is the weakest; layer 1 has an
    // empty slot, so nothing there loses its place
    try t.expectEqualSlices(bool, &.{ false, true, false, false, true, false, false, false }, &out);
}
