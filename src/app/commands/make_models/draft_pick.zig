//! Which drafter a start takes by itself (zn serve and the C ABI).
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const config = @import("../../../config.zig");
const hal = @import("../../../engine/hardware/hal.zig");
const load = @import("../server/load.zig");
const draft_default = @import("draft_default.zig");

/// Where a DSpine2 drafter that is here drafts by default. On Vulkan only for who asks
/// (ZINC_DS2_VK=1): not measured on a real AMD or Intel card yet.
pub fn dsCard() bool {
    if (!hal.vulkan()) return hal.api == .cuda and !hal.hip;
    return config.envOn("ZINC_DS2_VK");
}

/// The MTP head already on this machine: the package's own, else the one `zn pull --mtp` made.
pub fn autoHead(io: std.Io, arena: std.mem.Allocator, home: []const u8, model_dir: []const u8, ckpt: *const engine.Checkpoint) !?[]const u8 {
    if (load.isPackage(ckpt)) return if (@import("../../../model_files/packages/mount.zig").present(ckpt, "mtp")) model_dir else null;
    const path = try std.fmt.allocPrint(arena, "{s}/{s}/models/mtp.safetensors", .{ home, config.dataDirName(io, home) });
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return path;
}

/// Drafting pays where it was measured: CUDA, the head and its experts in VRAM.
pub fn autoFits(gpu: bool) bool {
    const p = engine.placement.current orelse return false;
    return draft_default.autoKeeps(gpu, hal.api, hal.hip, p.mtp_x);
}
