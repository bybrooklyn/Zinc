//! The Vulkan HAL over a made-up driver (vulkan_fake.c): which card is taken, how its memory is used
//! up, and that a lost or hung one ends every wait at once. No graphics card is touched.
const std = @import("std");
const t = std.testing;
const V = @import("vulkan.zig").Backend;
const hal = @import("../hal.zig");
const facts = @import("vk_facts.zig");
const seen = facts.seen;

fn nz(p: hal.DevPtr) !hal.DevPtr {
    return if (p == 0) error.GpuOom else p;
}

fn begin(cards: []const facts.Facts, fault: V.Fault, good: c_int) !void {
    if (@import("../../../tests/testkit.zig").gpuAllowed()) return error.SkipZigTest; // (a real device may be open here)
    V.fake(cards, fault, good);
}

test "made-up driver: the card before the chip beside it, by name and memory" {
    // the drivers list the processor's chip first on many PCs
    try begin(&.{ seen.r610m(), seen.rx6950() }, .none, 0);
    defer V.fake(null, .none, 0);
    try t.expectEqual(@as(c_int, 2), V.deviceCount());
    var buf: [16]hal.Cand = undefined;
    const cs = V.candidatesInto(&buf);
    const p = hal.pickVulkan(cs);
    try t.expectEqualStrings("AMD Radeon RX 6950 XT", cs[p.idx.?].nameSlice());
    try t.expectEqualStrings("AMD Radeon in the Ryzen 7 9700X", cs[1].nameSlice());
    try t.expect(cs[p.idx.?].vram_total > 15 << 30 and cs[p.idx.?].vram_total < 16 << 30);
}

test "made-up driver: Mesa's processor renderer is no graphics card, an old Vulkan is named" {
    var soft = facts.made("llvmpipe (LLVM 20.1.8, 256 bits)", false, 13, "Mesa 26.1.0 (LLVM 20.1.8)", &.{.{ 30, 30, true, true }});
    soft.type = 4;
    soft.vendor = 0x10005;
    var old = facts.made("AMD RADV POLARIS10", false, 3, "Mesa 19.2.8", &.{.{ 8, 8, true, true }});
    old.api = (1 << 22) | (1 << 12);
    try begin(&.{soft}, .none, 0);
    defer V.fake(null, .none, 0);
    var f: facts.Facts = undefined;
    try t.expectEqual(@as(c_int, 0), V.deviceCount());
    try t.expectEqual(facts.Trouble.no_driver, facts.trouble(&f));
    V.fake(&.{ soft, old }, .none, 0);
    try t.expectEqual(@as(c_int, 0), V.deviceCount());
    try t.expectEqual(facts.Trouble.too_old, facts.trouble(&f));
    try t.expectEqualStrings("AMD RADV POLARIS10", f.rawName());
}

test "made-up driver: a full first heap sends buffers to the second; full is out of memory" {
    var c = seen.mi50();
    c.budget[0] = 40 << 20;
    c.budget[2] = 40 << 20;
    try begin(&.{c}, .none, 0);
    defer V.fake(null, .none, 0);
    try t.expect(V.init(0));
    const m0 = V.memInfo().?;
    try t.expectEqual(@as(u64, 80 << 20), m0.free);
    const a = try nz(V.alloc(30 << 20));
    const b = try nz(V.alloc(30 << 20)); // (the first heap has 10 MB left)
    try t.expectEqual(@as(u64, 20 << 20), V.memInfo().?.free);
    try t.expectEqual(@as(hal.DevPtr, 0), V.alloc(30 << 20));
    try t.expect(!V.lost());
    V.free(a);
    V.free(b);
    try t.expectEqual(m0.free, V.memInfo().?.free);
}

test "made-up driver: bytes go up and come back" {
    try begin(&.{seen.rx6950()}, .none, 0);
    defer V.fake(null, .none, 0);
    try t.expect(V.init(0));
    const p = try nz(V.alloc(256));
    defer V.free(p);
    var x: [256]u8 = undefined;
    for (&x, 0..) |*v, i| v.* = @truncate(i * 7);
    try V.upload(p, &x, null);
    var y: [256]u8 = @splat(0);
    try V.download(&y, p, null);
    try t.expectEqualSlices(u8, &x, &y);
}

test "made-up driver: more small buffers than it promises allocations, each with its own bytes" {
    try begin(&.{seen.rx6950()}, .none, 0);
    defer V.fake(null, .none, 0);
    try t.expect(V.init(0));
    const m0 = V.memInfo().?;
    const ps = try t.allocator.alloc(hal.DevPtr, 5000);
    defer t.allocator.free(ps);
    for (ps, 0..) |*p, i| p.* = try nz(V.alloc(1 + i * 37 % 200_000)); // (1 to 4 pieces)
    for (ps, 0..) |p, i| try V.upload(p, std.mem.asBytes(&@as(u8, @truncate(i * 7))), null);
    for (0..ps.len / 2) |i| { // holes are used again
        V.free(ps[2 * i]);
        ps[2 * i] = try nz(V.alloc(100_000));
        try V.upload(ps[2 * i], &.{@as(u8, @truncate(i))}, null);
    }
    for (ps, 0..) |p, i| {
        var x: [1]u8 = undefined;
        try V.download(&x, p, null);
        try t.expectEqual(@as(u8, @truncate(if (i % 2 == 0) i / 2 else i * 7)), x[0]);
    }
    for (ps) |p| V.free(p);
    try t.expectEqual(m0.free, V.memInfo().?.free);
}

/// The device goes after some uploads: that call fails, every later one at once, and giving back a
/// hundred buffers takes no time (it was the full wait for each).
fn goes(fault: V.Fault) !void {
    const pc = @import("../../../operating_systems/pc.zig");
    _ = pc.setenv("ZINC_GPU_TIMEOUT_S", "0.05", 1);
    defer _ = pc.unsetenv("ZINC_GPU_TIMEOUT_S");
    try begin(&.{seen.rx6950()}, fault, 2);
    defer V.fake(null, .none, 0);
    try t.expect(V.init(0));
    var ps: [100]hal.DevPtr = undefined;
    for (&ps) |*p| p.* = try nz(V.alloc(4096));
    const x: [64]u8 = @splat(1);
    var y: [64]u8 = undefined;
    var failed = false;
    for (0..4) |_| {
        V.upload(ps[0], &x, null) catch {
            failed = true;
            break;
        };
        V.download(&y, ps[0], null) catch {
            failed = true;
            break;
        };
    }
    try t.expect(failed and V.lost());
    const t0 = @import("../../../operating_systems/os.zig").monoNs();
    for (ps) |p| V.free(p);
    try t.expectError(error.GpuTransferFailed, V.download(&y, ps[1], null));
    try t.expect(@import("../../../operating_systems/os.zig").monoNs() - t0 < 40 * std.time.ns_per_ms);
}

test "made-up driver: a card the driver resets is lost for good, and nothing waits on it" {
    try goes(.lost);
}

test "made-up driver: a card that hangs is given up once, not once a buffer" {
    try goes(.hangs);
}
