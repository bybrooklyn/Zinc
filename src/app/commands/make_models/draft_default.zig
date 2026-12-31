//! Who drafts when the user has not said, the same in `zn serve` and `zn gen`.
const std = @import("std");
const hal = @import("../../../engine/hardware/hal.zig");
const spec = @import("../../../engine/speculative_decoding/spec.zig");

/// Prompt lookup's depth. 0 beside a head or drafter model; else --spec N, else the backend's default.
pub fn lookup(spec_n: ?usize, vulkan: bool, head: bool) usize {
    return if (head) 0 else spec_n orelse spec.lookupDefault(vulkan);
}

/// "mtp": "auto" keeps the head it found only where drafting was measured to pay:
/// CUDA, with the head and its experts in VRAM.
pub fn autoKeeps(gpu: bool, api: hal.Api, hip: bool, mtp_x: bool) bool {
    return gpu and api == .cuda and !hip and mtp_x;
}

/// The log line where drafting was turned on and may not write what plain steps write.
pub fn warning(vulkan: bool, drafting: bool) ?[]const u8 {
    return if (vulkan and drafting) "drafting is on under Vulkan: answers can differ slightly from those without drafting\n" else null;
}

test "drafting settings: Vulkan drafts only when asked, CUDA and Metal as before" {
    const t = std.testing;
    const d = spec.default_lookup_depth;
    try t.expectEqual(0, lookup(null, true, false)); // Vulkan, nothing said
    try t.expectEqual(3, lookup(3, true, false)); // Vulkan, --spec 3
    try t.expectEqual(0, lookup(0, true, false));
    try t.expectEqual(0, lookup(null, true, true)); // "mtp": "on": the head drafts, not lookup
    try t.expectEqual(d, lookup(null, false, false)); // CUDA, Metal, processor
    try t.expectEqual(3, lookup(3, false, false));
    try t.expectEqual(0, lookup(null, false, true));
}

test "drafting settings: the automatic MTP head is kept on CUDA alone" {
    const t = std.testing;
    try t.expect(autoKeeps(true, .cuda, false, true));
    try t.expect(!autoKeeps(true, .vulkan, false, true));
    try t.expect(!autoKeeps(true, .cuda, true, true)); // HIP
    try t.expect(!autoKeeps(true, .cuda, false, false)); // its experts not in VRAM
    try t.expect(!autoKeeps(false, .cuda, false, true));
}

test "drafting settings: the Vulkan warning only where drafting is on" {
    const t = std.testing;
    try t.expect(warning(true, true) != null);
    try t.expect(warning(true, false) == null);
    try t.expect(warning(false, true) == null);
}
