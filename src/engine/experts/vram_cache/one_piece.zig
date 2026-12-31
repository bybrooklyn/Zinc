//! The expert cache is one buffer, and a Vulkan driver has a largest one: AMD's own drivers (Windows,
//! AMDVLK) refuse more than 2 GiB, Mesa states 4. What the cache may not take goes to whole layers,
//! which are buffers of their own; until this an 8 GB Radeon on Windows had no cache at all.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");

pub const Fit = struct { mb: u64, nres: usize };

/// `mb` MB of cache beside `nres` whole layers of `per` bytes, with no buffer over `limit` bytes.
pub fn fit(mb: u64, nres: usize, limit: u64, per: u64, layers: usize) Fit {
    if (mb << 20 <= limit or per == 0) return .{ .mb = mb, .nres = nres };
    const cut = (limit >> 20) / 256 * 256;
    const more: usize = @intCast(((mb - cut) << 20) / per);
    if (nres + more >= layers) return .{ .mb = 0, .nres = layers }; // (every layer whole: no slots are needed)
    return .{ .mb = cut, .nres = nres + more };
}

/// The next size to try when the card refused `mb` MB: three quarters, in 256 MB steps. Null: give up.
pub fn less(mb: u64) ?u64 {
    const n = mb * 3 / 4 / 256 * 256;
    return if (n >= 256) n else null;
}

test "a refused cache is tried smaller, and it ends" {
    try std.testing.expectEqual(@as(?u64, 3072), less(4352));
    try std.testing.expectEqual(@as(?u64, 256), less(512));
    try std.testing.expectEqual(@as(?u64, null), less(256));
    try std.testing.expectEqual(@as(?u64, null), less(0));
}

/// The largest buffer to ask for: at first what the driver is known to insist on, then (`refused`)
/// what it states. No Vulkan: no limit.
pub fn most(refused: bool) u64 {
    const none = std.math.maxInt(u64);
    if (hal.metal or !hal.vulkan()) return none;
    const f = @import("../../hardware/vulkan/vk_facts.zig").of(-1) orelse return none;
    if (f.max_alloc == 0) return none;
    return if (refused or f.maker() == .amd_own or f.maker() == .amdvlk) f.max_alloc else none;
}

const t = std.testing;
const GiB = 1 << 30;

test "a cache over the driver's largest buffer: the rest becomes whole layers, and no byte more" {
    const per: u64 = 1_359_872 * 256;
    // 8 GB on Windows: 4352 MB wanted, 2 GiB allowed
    const a = fit(4352, 0, 2 * GiB, per, 40);
    try t.expect(a.mb == 2048 and a.nres == 6);
    try t.expect((a.mb << 20) + a.nres * per <= 4352 << 20);
    try t.expectEqual(Fit{ .mb = 3840, .nres = 16 }, fit(4352, 15, 4 * GiB - 4, per, 40));
    try t.expectEqual(Fit{ .mb = 4352, .nres = 0 }, fit(4352, 0, std.math.maxInt(u64), per, 40));
    try t.expectEqual(Fit{ .mb = 1024, .nres = 34 }, fit(1024, 34, 2 * GiB, per, 40));
    // no room for a layer's rest beside the limit is no reason to go over it
    try t.expect(fit(2304, 38, 2 * GiB, per, 40).nres <= 40);
}

test "Radeon cards of 8, 12, 16, 20 and 24 GB: more memory holds more experts, on Windows in pieces of 2 GiB, and it all fits" {
    const placement = @import("../../memory_planner/placement.zig");
    const q = placement.qwen4;
    const per = q.slot * q.experts;
    var last: u64 = 0;
    for ([_]u64{ 8, 12, 16, 20, 24 }) |gb| {
        const free = gb * GiB - 700 * (1 << 20); // (the desktop has some)
        const p = placement.plan(q, free, 26 * GiB, .{ .ctx = 32768, .sessions = 3 });
        try t.expect(p.trunk_fits);
        const f = fit(p.xcache_mb, p.xres_layers, 2 * GiB, per, q.layers);
        try t.expect(f.mb <= 2048);
        const held = (f.mb << 20) + f.nres * per;
        try t.expect(p.trunk_bytes + placement.headroom + p.attn_bytes + held <= free);
        // no more is lost to the pieces than one layer
        try t.expect(held + per > (p.xcache_mb << 20) + p.xres_layers * per or f.nres == q.layers);
        try t.expect(held > last or f.nres == q.layers);
        last = held;
    }
}

test "made-up driver: AMD's own is asked for no more than it allows, Mesa's only after it refused" {
    if (hal.metal or @import("../../../tests/testkit.zig").gpuAllowed()) return error.SkipZigTest;
    const vk = @import("../../hardware/vulkan/vk_facts.zig");
    const V = @import("../../hardware/vulkan/vulkan.zig").Backend;
    const was = hal.api;
    defer hal.api = was;
    defer V.fake(null, .none, 0);
    hal.api = .vulkan;
    var f = vk.seen.rx6950();
    f.max_alloc = 2 * GiB;
    V.fake(&.{f}, .none, 0);
    try t.expect(V.init(0));
    try t.expectEqual(@as(u64, 2 * GiB), most(false));
    f = vk.made("AMD Radeon RX 7600 (RADV NAVI33)", false, 3, "Mesa 26.1.0", &.{.{ 8, 7.4, true, true }});
    f.max_alloc = 4 * GiB - 4;
    V.fake(&.{f}, .none, 0);
    try t.expect(V.init(0));
    try t.expect(most(false) == std.math.maxInt(u64) and most(true) == 4 * GiB - 4);
}
