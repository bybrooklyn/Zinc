//! On a Mac whose GPU computes the experts (xgpu.zig): the small MTP head (app/commands/make_models/small_head.zig) drafts on the processor
//! and the GPU checks its drafts, a round of up to four rows at once. ZINC_METAL_DRAFT=0 or 1 decides by hand.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const verify_dev = @import("../checking/verify_dev.zig");
const xgpu = @import("../../experts/loading/mac/xgpu.zig");
const xtier = @import("../../experts/loading/small_ram/xtier.zig");
const State = @import("../../models/qwen4/state.zig").State;

/// The most drafts a round: with the word before them they are the rows xgpu.zig takes at once.
pub const most = xgpu.most_rows - 1;

/// Tests: on or off, whatever the environment says.
pub var on_test: ?bool = null;

pub fn asked() bool {
    if (comptime !hal.metal) return false;
    if (!xgpu.asked()) return false;
    return on_test orelse if (std.c.getenv("ZINC_METAL_DRAFT")) |v| v[0] != 0 and v[0] != '0' else hal.mac_gpu;
}

/// The head is loaded: rounds of several tokens may run on the GPU, until close.
pub fn open() void {
    verify_dev.metal_rounds = true;
}

pub fn close() void {
    verify_dev.metal_rounds = false;
}

/// The tier whose pages price st's rounds (spec.Depth.onFilePages): the processor computes the experts, or a
/// Mac's GPU does where they lie. Null: experts are copied to a card, or none come from a file.
pub fn tier(st: *const State) ?*xtier.Tiers {
    if (st.dev != null and !(verify_dev.metal_rounds and asked())) return null;
    return xtier.filePages();
}

/// Tells the depth rule where st's rounds run, when its experts are file pages.
pub fn price(st: *const State, depth: *@import("../spec.zig").Depth) void {
    if (tier(st) == null) return;
    depth.onFilePages();
    if (st.dev != null) depth.file.?.onGpu();
}

test {
    if (hal.metal) _ = @import("metal_drafts_test.zig");
}
