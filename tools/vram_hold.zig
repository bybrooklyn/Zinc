//! Hold all but N MB of VRAM so serve tests run under deterministic pressure:
//! `zig build vram-hold -- <free_mb> [<seconds>]` allocates through the HAL until
//! free VRAM is at most free_mb, prints its pid and held MiB, then sleeps. Kill
//! the exact pid to release. 0 seconds: hold until killed.
const std = @import("std");
const hal = @import("zinc").gpu;

/// Bytes to hold so at most `free_mb` stays free; null: target already met
/// or the arithmetic overflows (no card that big, no hold).
fn wantFree(free_mb: u64) ?u64 {
    return std.math.mul(u64, free_mb, 1 << 20) catch return null;
}

/// Next 64 MiB chunk keeping the loop's stop rule; null stops (at/below the
/// target, or no memInfo). Pure over the same numbers memInfo yields.
fn nextChunk(free: u64, want: u64) ?u64 {
    if (free <= want) return null;
    const chunk = @min(@as(u64, 64) << 20, free - want);
    return if (chunk == 0) null else chunk;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    defer args.deinit();
    _ = args.next(); // program name
    const free_mb = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 600;
    const secs = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 0;
    if (!hal.Backend.init(0)) {
        std.debug.print("vram-hold: no GPU\n", .{});
        return error.NoGpu;
    }
    defer hal.Backend.shutdown();
    const fallback = hal.Backend.info() orelse return error.NoGpu;
    var held: std.ArrayList(hal.DevPtr) = .empty;
    defer {
        for (held.items) |p| hal.Backend.free(p);
        held.deinit(a);
    }
    const want_free = wantFree(free_mb) orelse std.math.maxInt(u64);
    // Allocate in 64 MiB chunks until the remainder is at most the target (or an
    // allocation refuses, which is exactly the pressure we want).
    while (true) {
        const cur = hal.Backend.memInfo() orelse break;
        const chunk = nextChunk(cur.free, want_free) orelse break;
        if (hal.Backend.alloc(@intCast(chunk))) |p| {
            try held.append(a, p);
        } else |_| break;
    }
    const after_free = if (hal.Backend.memInfo()) |mi| mi.free else fallback.vram_free;
    const after_total = if (hal.Backend.memInfo()) |mi| mi.total else fallback.vram_total;
    var bytes: u64 = 0;
    for (held.items) |_| bytes += 64 << 20; // (last chunk may be smaller; report free)
    std.debug.print("vram-hold: pid {d} holding ~{d} MiB, free {d} MiB of {d} MiB (target free {d} MiB)\n", .{
        std.c.getpid(), bytes >> 20, after_free >> 20, after_total >> 20, free_mb,
    });
    if (secs == 0) {
        while (true) init.io.sleep(.fromSeconds(3600), .awake) catch {};
    }
    init.io.sleep(.fromSeconds(@intCast(secs)), .awake) catch {};
}

test {
    _ = @import("zinc").testkit; // keep the runner's weak zinc_test_global linked here too
}

test "wantFree scales MiB and refuses overflow" {
    try std.testing.expectEqual(@as(?u64, 0), wantFree(0));
    try std.testing.expectEqual(@as(?u64, 1 << 20), wantFree(1));
    try std.testing.expectEqual(@as(?u64, 600 << 20), wantFree(600));
    try std.testing.expectEqual(@as(?u64, (std.math.maxInt(u64) >> 20) << 20), wantFree(std.math.maxInt(u64) >> 20));
    try std.testing.expectEqual(@as(?u64, null), wantFree((std.math.maxInt(u64) >> 20) + 1));
    try std.testing.expectEqual(@as(?u64, null), wantFree(std.math.maxInt(u64)));
}

test "nextChunk stops at the target and clips the last chunk" {
    const mb: u64 = 1 << 20;
    try std.testing.expectEqual(@as(?u64, null), nextChunk(0, 0));
    try std.testing.expectEqual(@as(?u64, null), nextChunk(600 * mb, 600 * mb));
    try std.testing.expectEqual(@as(?u64, null), nextChunk(599 * mb, 600 * mb));
    try std.testing.expectEqual(@as(?u64, 64 * mb), nextChunk(2000 * mb, 600 * mb));
    try std.testing.expectEqual(@as(?u64, mb), nextChunk(601 * mb, 600 * mb));
    try std.testing.expectEqual(@as(?u64, 1), nextChunk(600 * mb + 1, 600 * mb));
    try std.testing.expectEqual(@as(?u64, 64 * mb), nextChunk(std.math.maxInt(u64), std.math.maxInt(u64) - 100 * mb));
}

test "the hold loop drives a fake card to at most the target free" { // gpu tier: inits the backend
    // fake_card path: hal.Backend.alloc refuses past the ledger's free. Needs
    // an initialised context for memInfo to answer (Backend.init(0)); the
    // unit tier hides the GPU, so this skips there like other GPU tests.
    if (!hal.Backend.init(0)) return error.SkipZigTest;
    defer hal.Backend.shutdown();
    // fake_card path: hal.Backend.alloc refuses past the ledger's free, so
    // this needs no real VRAM; restore both globals (the runner snapshots them).
    const saved = hal.fake_card;
    defer hal.fake_card = saved;
    var card: hal.FakeCard = .{ .total = 1000 * (1 << 20), .outside = 0 };
    hal.fake_card = &card;
    const want: u64 = 600 << 20;
    var held: std.ArrayList(hal.DevPtr) = .empty;
    defer {
        for (held.items) |p| hal.Backend.free(p);
        held.deinit(std.testing.allocator);
    }
    var refused = false;
    while (true) {
        const cur = hal.Backend.memInfo() orelse break;
        const chunk = nextChunk(cur.free, want) orelse break;
        if (hal.Backend.alloc(@intCast(chunk))) |*p| {
            try held.append(std.testing.allocator, p.*);
        } else |_| {
            refused = true;
            break;
        }
    }
    const end = hal.Backend.memInfo() orelse return error.SkipZigTest;
    try std.testing.expect(end.free <= want);
    try std.testing.expectEqual(@as(usize, 7), held.items.len); // 6x64MiB + 16MiB clipped
    try std.testing.expect(!refused);
    try std.testing.expectEqual(@as(usize, 0), card.refused);
}
