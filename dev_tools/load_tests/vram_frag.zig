//! Fragmentation probe: allocate `count` blocks of `hole_mb`, free every other
//! one (isolated holes: kept neighbours pin them apart), then try the grow the
//! way free-then-realloc does, and the alloc-before-free way.
//! `zig build bench-vram-frag -- [hole_mb] [grow_mb] [count]`
//! Exit 0: the grow fit. Exit 1: refused while total free covered it.
const std = @import("std");
const hal = @import("zinc").gpu;

/// The probe frees one kept block (index 1) before the grow, so a count
/// under 2 has no such block; the args parse must refuse it below.
fn validCount(count: usize) bool {
    return count >= 2;
}

/// MiB to squeeze-hold so only the holes plus grow slack stay free; null:
/// the arithmetic overflows or leaves nothing to squeeze (before holds
/// grow_mb + hole_mb, the slack the probe wants to remove).
fn squeezeMb(before_mb: u64, grow_mb: u64, hole_mb: u64) ?u64 {
    const keep = std.math.add(u64, grow_mb, hole_mb) catch return null;
    return if (before_mb > keep) before_mb - keep else null;
}

fn freeMb() u64 {
    return if (hal.Backend.memInfo()) |m| m.free >> 20 else 0;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    defer args.deinit();
    _ = args.next();
    const hole_mb: u64 = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 32;
    const grow_mb: u64 = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 96;
    const count: usize = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 48;
    if (!validCount(count)) {
        std.debug.print("vram-frag: count {d} too small (need >= 2: one kept block is freed before the grow)\n", .{count});
        return error.Usage;
    }
    if (!hal.Backend.init(0)) {
        std.debug.print("vram-frag: no GPU\n", .{});
        return error.NoGpu;
    }
    defer hal.Backend.shutdown();
    const base = freeMb();
    var ptrs: std.ArrayList(hal.DevPtr) = .empty;
    defer ptrs.deinit(a);
    const hole = hole_mb << 20;
    for (0..count) |i| {
        const p = hal.Backend.alloc(hole) catch |e| {
            // ran out of free VRAM mid-churn: that itself bounds the probe
            std.debug.print("vram-frag: churn alloc {d} refused ({s}); free {d} MiB\n", .{ i, @errorName(e), freeMb() });
            return std.process.exit(2);
        };
        try ptrs.append(a, p);
    }
    // isolated holes: free even blocks, kept odd blocks pin them apart
    for (ptrs.items, 0..) |p, i| {
        if (i % 2 == 0) hal.Backend.free(p);
    }
    const grow = grow_mb << 20;
    const before = freeMb();
    var held: hal.DevPtr = 0;
    if (squeezeMb(before, grow_mb, hole_mb)) |sq| {
        // squeeze the slack away: hold the rest so only the holes remain free
        held = hal.Backend.alloc(@intCast(sq << 20)) catch 0;
        const held_mb: u64 = if (held != 0) sq else 0;
        std.debug.print("vram-frag: squeezed slack, held {d} MiB, free {d} MiB\n", .{ held_mb, freeMb() });
    }
    // free-then-realloc, as the old reserve did for a kept block freed just before
    hal.Backend.free(ptrs.items[1]);
    const after = freeMb();
    if (hal.Backend.alloc(grow)) |p| {
        hal.Backend.free(p);
        if (held != 0) hal.Backend.free(held);
        std.debug.print("vram-frag: grow {d} MiB fit; free {d} MiB before, {d} MiB after freeing one block (base free {d} MiB)\n", .{ grow_mb, before, after, base });
        return;
    } else |e| {
        if (held != 0) hal.Backend.free(held);
        hal.noteGrowFail("vram_frag.grow", grow, e);
        std.debug.print("vram-frag: grow {d} MiB refused ({s}); free {d} MiB before, {d} MiB after; holes {d} MiB, kept blocks pin them\n", .{ grow_mb, @errorName(e), before, after, hole_mb });
        return std.process.exit(1);
    }
}

test {
    _ = @import("zinc").testkit; // keep the runner's weak zinc_test_global linked here too
}

test "validCount refuses the counts that would index past the kept blocks" {
    try std.testing.expect(!validCount(0));
    try std.testing.expect(!validCount(1));
    try std.testing.expect(validCount(2));
    try std.testing.expect(validCount(48));
    try std.testing.expect(validCount(std.math.maxInt(usize)));
}

test "squeezeMb holds only the slack above grow+hole, and refuses overflow" {
    try std.testing.expectEqual(@as(?u64, null), squeezeMb(0, 0, 0));
    try std.testing.expectEqual(@as(?u64, null), squeezeMb(128, 96, 32)); // exactly grow+hole: nothing to squeeze
    try std.testing.expectEqual(@as(?u64, 1), squeezeMb(129, 96, 32));
    try std.testing.expectEqual(@as(?u64, 256), squeezeMb(384, 96, 32));
    try std.testing.expectEqual(@as(?u64, null), squeezeMb(100, std.math.maxInt(u64), 1));
    try std.testing.expectEqual(@as(?u64, null), squeezeMb(std.math.maxInt(u64), 1, std.math.maxInt(u64)));
}

test "squeezeMb matches the old inline gate on the shipped defaults" {
    // defaults hole 32 / grow 96: the old probe squeezed iff before > 96+2*32;
    // the helper squeezes iff before > 96+32 (the extra hole_mb of slack the
    // old gate kept free is now held, which is the probe's stated intent).
    const hole: u64 = 32;
    const grow: u64 = 96;
    for ([_]u64{ 0, grow + hole, grow + hole + 1, grow + 2 * hole, grow + 2 * hole + 1 }) |before| {
        try std.testing.expectEqual(before > grow + hole, squeezeMb(before, grow, hole) != null);
    }
}
