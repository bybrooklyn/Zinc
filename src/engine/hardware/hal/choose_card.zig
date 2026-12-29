//! Which card is taken.
const std = @import("std");
const Vk = @import("../vulkan/vulkan.zig").Backend;
const hal = @import("../hal.zig");
pub const metal = hal.metal;

pub const DevInfo = extern struct {
    name: [128]u8,
    vram_total: u64,
    vram_free: u64,
    cc_major: c_int,
    cc_minor: c_int,
    sm_count: c_int,
    warp_size: c_int,
    has_int8_dot: bool,
    has_fp16_mma: bool,
    mem_clock_khz: u32 = 0,
    mem_bus_bits: u32 = 0,

    pub fn nameSlice(self: *const DevInfo) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }

    /// DRAM peak bandwidth in GB/s: clock x bus, double data rate (the reported
    /// clock is the effective rate; 9501 MHz x 256 bit = 608 GB/s on a 3070 Ti).
    /// Null when the device does not say.
    pub fn peakGbs(self: *const DevInfo) ?f64 {
        if (self.mem_clock_khz == 0 or self.mem_bus_bits == 0) return null;
        return @as(f64, @floatFromInt(self.mem_clock_khz)) * @as(f64, @floatFromInt(self.mem_bus_bits)) / 4e6;
    }
};

/// Lowest CUDA compute capability zn's kernels run on (sm_61, Pascal).
pub const min_cc: c_int = 61;

pub fn ccOf(d: *const DevInfo) c_int {
    return d.cc_major * 10 + d.cc_minor;
}

/// A CUDA card zn can load kernels on: compute 6.1+.
pub fn cudaUsable(d: *const DevInfo) bool {
    return ccOf(d) >= min_cc;
}

/// One enumerated card, for picking (and zn doctor). Pure data: tests drive
/// pickDevice directly with fake lists.
pub const Cand = struct {
    ordinal: c_int,
    name: [128]u8 = @splat(0),
    vram_total: u64 = 0,
    vram_free: u64 = 0,
    cc: c_int = 0, // CUDA: cc*10; Vulkan: API version*10 (informational)
    usable: bool = false,
    rank: i32 = 0, // Vulkan device-type class: discrete 0 < integrated 1 < other 2

    pub fn nameSlice(self: *const Cand) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

pub const Pick = struct { idx: ?usize, why: []const u8 };

/// CUDA rule: skip cards below compute 6.1; among the rest take the most VRAM
/// (total, then free; ties keep the lower ordinal). No capable card: null.
pub fn pickCuda(cands: []const Cand) Pick {
    var best: ?usize = null;
    for (cands, 0..) |cand, i| {
        if (!cand.usable) continue;
        const b = best orelse {
            best = i;
            continue;
        };
        const bb = cands[b];
        if (cand.vram_total > bb.vram_total or (cand.vram_total == bb.vram_total and cand.vram_free > bb.vram_free)) best = i;
    }
    const i = best orelse return .{ .idx = null, .why = "no CUDA card with compute 6.1+" };
    // ordinal 0 is only "first" when it is itself capable and won outright
    const why = if (cands[0].usable and i == 0) "first capable card" else "most VRAM of the capable cards";
    return .{ .idx = i, .why = why };
}

/// Vulkan rule: keep the type order (discrete, integrated, other -- the C list
/// is already so ordered), most VRAM within the best type present.
pub fn pickVulkan(cands: []const Cand) Pick {
    var best: ?usize = null;
    for (cands, 0..) |cand, i| {
        if (!cand.usable) continue;
        const b = best orelse {
            best = i;
            continue;
        };
        const bb = cands[b];
        if (cand.rank < bb.rank or (cand.rank == bb.rank and (cand.vram_total > bb.vram_total or (cand.vram_total == bb.vram_total and cand.vram_free > bb.vram_free)))) best = i;
    }
    const i = best orelse return .{ .idx = null, .why = "no usable Vulkan device" };
    return .{ .idx = i, .why = if (i == 0) "best device type" else "most VRAM in its device type" };
}

/// Vulkan's number of the card a run takes (`want`, or auto_ordinal: its own pick), without opening it.
pub fn vulkanOrdinal(want: c_int) ?c_int {
    if (metal) return null;
    if (want >= 0) return want;
    var buf: [16]Cand = undefined;
    const cs = Vk.candidatesInto(&buf);
    return cs[pickVulkan(cs).idx orelse return null].ordinal;
}
