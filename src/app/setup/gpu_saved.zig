//! The card chosen in `zn setup`, as serve and chat start with it. An AMD or Intel card is kept by
//! its name too: Vulkan's numbers move when a card comes or goes, and ZINC_GPU may ask for another
//! backend. A saved card that is gone is no reason not to start: zn picks one, and says so.
const std = @import("std");
const hal = @import("../../engine/hardware/hal.zig");
const vk = @import("../../engine/hardware/vulkan/vk_facts.zig");
const Spec = @import("../commands/checks/gpu_opt.zig").Spec;
const SavedConfig = @import("wizard.zig").SavedConfig;

pub fn spec(c: *const SavedConfig) Spec {
    // (setup finds no card on a Mac and saves "cpu" unasked; `mac_gpu` in config.json is the choice there)
    if (hal.metal) return .{};
    if (c.cpu_only) return .{ .mode = .off };
    if (c.n_ordinals == 0) return .{};
    if (c.gpu_api == .cuda) return .{ .mode = .on, .ordinal = c.gpu_ordinal };
    if (std.c.getenv("ZINC_GPU")) |v| if (!std.mem.eql(u8, std.mem.span(v), "vulkan")) return .{};
    const V = @import("../../engine/hardware/vulkan/vulkan.zig").Backend;
    if (find(c.gpuName(), c.gpu_ordinal, V.deviceCount())) |o| {
        hal.prefer = .vulkan;
        return .{ .ordinal = o, .pinned = true };
    }
    std.debug.print("zn: the card saved in zn setup ({s}) is not there; zn picks one itself\n", .{c.gpuName()});
    return .{};
}

/// Where the card `name` is among `n`: at its old number if it still is that card, else the first of
/// that name.
fn find(name: []const u8, was: c_int, n: c_int) ?c_int {
    if (is(name, was, n)) return was;
    var i: c_int = 0;
    while (i < n) : (i += 1) if (is(name, i, n)) return i;
    return null;
}

fn is(name: []const u8, i: c_int, n: c_int) bool {
    if (i < 0 or i >= n) return false;
    const f = vk.of(i) orelse return false;
    var b: [128]u8 = undefined;
    return name.len == 0 or std.mem.eql(u8, vk.niceName(&b, f.rawName()), name);
}

test "a saved card is found by its name when its number moved, and one that is gone stops nothing" {
    const t = std.testing;
    if (comptime hal.metal) return error.SkipZigTest;
    if (@import("../../tests/testkit.zig").gpuAllowed() or std.c.getenv("ZINC_GPU") != null) return error.SkipZigTest;
    const V = @import("../../engine/hardware/vulkan/vulkan.zig").Backend;
    defer V.fake(null, .none, 0);
    defer hal.prefer = .none;
    var c: SavedConfig = .{ .mode = .single_gpu, .n_ordinals = 1, .gpu_api = .vulkan, .gpu_ordinal = 0 };
    c.setGpuName("AMD Radeon RX 6950 XT");
    V.fake(&.{ vk.seen.rx6950(), vk.seen.r610m() }, .none, 0);
    var s = spec(&c);
    try t.expect(s.mode == .auto and s.pinned and s.ordinal == 0 and hal.prefer == .vulkan);
    // a second card was put in: it is listed first now
    const new = vk.made("AMD Radeon RX 9070 XT (RADV NAVI48)", false, 3, "Mesa 26.1.0", &.{.{ 16, 15, true, true }});
    V.fake(&.{ new, vk.seen.rx6950() }, .none, 0);
    s = spec(&c);
    try t.expect(s.pinned and s.ordinal == 1);
    hal.prefer = .none;
    V.fake(&.{new}, .none, 0);
    s = spec(&c);
    try t.expect(s.mode == .auto and !s.pinned and hal.prefer == .none);
    // NVIDIA's numbers and "choose for me" are as before
    c.gpu_api = .cuda;
    try t.expect(spec(&c).mode == .on);
    c.n_ordinals = 0;
    try t.expect(spec(&c).mode == .auto);
}
