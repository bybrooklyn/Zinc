//! The expert cache is one buffer, and a Vulkan driver has a largest one: AMD's own drivers (Windows,
//! AMDVLK) refuse more than 2 GiB, Mesa states 4. What the cache may not take goes to whole layers,
//! which are buffers of their own; until this an 8 GB Radeon on Windows had no cache at all.
const std = @import("std");
const hal = @import("../gpu/hal.zig");

pub const Fit = struct { mb: u64, nres: usize };

/// `mb` MB of cache beside `nres` whole layers of `per` bytes, with no buffer over `limit` bytes.
pub fn fit(mb: u64, nres: usize, limit: u64, per: u64, layers: usize) Fit {
    if (mb << 20 <= limit or per == 0) return .{ .mb = mb, .nres = nres };
    const cut = (limit >> 20) / 256 * 256;
    const more: usize = @intCast(((mb - cut) << 20) / per);
    if (nres + more >= layers) return .{ .mb = 0, .nres = layers }; // (every layer whole: no slots are needed)
    return .{ .mb = cut, .nres = nres + more };
}

/// The largest buffer to ask for: at first what the driver is known to insist on, then (`refused`)
/// what it states. No Vulkan: no limit.
pub fn most(refused: bool) u64 {
    const none = std.math.maxInt(u64);
    if (hal.metal or !hal.vulkan()) return none;
    const f = @import("../gpu/vk_facts.zig").of(-1) orelse return none;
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

test "made-up driver: AMD's own is asked for no more than it allows, Mesa's only after it refused" {
    if (hal.metal or @import("../testkit.zig").gpuAllowed()) return error.SkipZigTest;
    const vk = @import("../gpu/vk_facts.zig");
    const V = @import("../gpu/vulkan.zig").Backend;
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
