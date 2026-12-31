//! Prefill's routed experts for wide layers (bpx.isWide): the prompt kernels read each expert's own
//! bytes in VRAM, one launch per format group and half, from a packed resident layer or from a
//! streamed piece. tcq3r and tcq4 halves share matvec_mix80.cu's tile; bp2, q6 and q8s halves
//! take the tile of matvec_wide80.cu.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const bpx = @import("../../experts/loading/bpx.zig");
const gpu_mix = @import("../../hardware/nvidia/gpu_mix.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Ptr = hal.DevPtr;

/// Slots a work item (the tiles' tokens: XM8_TN).
pub const TN = 32;
/// The kernels, by format group.
const Group = enum { trellis, bp2, q6, q8s };
const groups = 4;

pub const Kernels = struct {
    /// gate_up's and down's of each group, the work item naming each expert's places.
    any: [groups][2]hal.Func,
    /// The trellises' in a packed resident layer, whose scales lie behind each expert's tiles.
    trellis_res: [2]hal.Func,
};

pub fn load(gpu: *Gpu) !?Kernels {
    if (!gpu.hasTc() or @import("../../hardware/gpu.zig").tc_off) return null;
    var k: Kernels = undefined;
    const trel = try gpu_mix.prompt(gpu) orelse return null;
    k.any[0] = trel;
    for ([_][2][*:0]const u8{ .{ "k_xw_gu_bp2", "k_xw_dn_bp2" }, .{ "k_xw_gu_q6", "k_xw_dn_q6" }, .{ "k_xw_gu_q8s", "k_xw_dn_q8s" } }, k.any[1..]) |names, *g| {
        for (names, g) |name, *f| f.* = try gpu_mix.wide80(gpu, name) orelse return null;
    }
    for ([_][*:0]const u8{ "k_xw_gu_trel", "k_xw_dn_trel" }, &k.trellis_res) |name, *f| f.* = try gpu_mix.wide80(gpu, name) orelse return null;
    return k;
}

/// The group of a half's format code (bpx.wideClass); null: no prompt kernel takes it.
fn groupOf(code: u32) ?Group {
    return switch (code) {
        0 => .bp2,
        1, 2 => .trellis,
        3 => .q6,
        4 => .q8s,
        else => null,
    };
}

/// The bits of a weight a format code stands for.
pub fn bitsOf(code: u32) u8 {
    return switch (code) {
        0 => 2,
        1 => 3,
        2 => 4,
        3 => 6,
        else => 8,
    };
}

/// Whether a wide layer's experts have the shapes and formats the kernels take.
pub fn eligible(ol: ?bpx.Layer, E: usize, H: usize, I: usize, rot_max: usize) bool {
    const l = ol orelse return false;
    if (!bpx.isWide(l) or l.gu.len != E or l.dn.len != E or (l.rot != null and (H > rot_max or I > rot_max))) return false;
    for (l.gu, l.dn) |g, d| {
        if (g.rows != 2 * I or g.cols != H or d.rows != H or d.cols != I) return false;
        if (g.n_groups != H / 128 or g.n_row_tiles != 2 * I / 8 or d.n_groups != I / 128 or d.n_row_tiles != H / 8) return false;
        if (groupOf(bpx.wideClass(g.kind) orelse return false) == null or groupOf(bpx.wideClass(d.kind) orelse return false) == null) return false;
    }
    return true;
}

/// A routed expert of a chunk: its halves' format codes, where their tiles lie from the
/// half's base (128-byte units), where their scales lie (in sc_stride units), and its slots
/// in the chunk's order.
pub const Expert = struct { code: [2]u32, tiles: [2]u32, sc: [2]u32, first: u32, count: u32 };

/// Both halves' work lists, gate_up's then down's, each a group after another.
pub const Lists = struct {
    /// Where each half's groups end, counted within the half.
    ends: [2][groups]u32,

    pub fn len(l: Lists) u32 {
        return l.ends[0][groups - 1] + l.ends[1][groups - 1];
    }

    /// `src.get(i)` for i < `src.len` is the i-th routed expert (null: no slot routes to it).
    pub fn fill(work: []u32, src: anytype) Lists {
        var l: Lists = undefined;
        var at: usize = 0;
        for (0..2) |half| {
            var n: u32 = 0;
            for (&l.ends[half], 0..) |*end, g| {
                for (0..src.len) |i| {
                    const e: Expert = src.get(i) orelse continue;
                    if (@backingInt(groupOf(e.code[half]).?) != g) continue;
                    var t = e.first;
                    const stop = e.first + e.count;
                    while (t < stop) : (t += TN) {
                        const cnt: u32 = @min(TN, stop - t);
                        work[at..][0..4].* = if (g == @backingInt(Group.trellis)) // matvec_mix80.cu's item
                            .{ e.sc[half] | @as(u32, @intFromBool(e.code[0] == 2)) << 31 | @as(u32, @intFromBool(e.code[1] == 2)) << 30, t, cnt | (if (half == 1) e.tiles[1] << 8 else 0), if (half == 0) e.tiles[0] else 0 }
                        else
                            .{ e.tiles[half], t, cnt, e.sc[half] };
                        at += 4;
                        n += 1;
                    }
                }
                end.* = n;
            }
        }
        return l;
    }
};

/// Where a half's kernels find its tiles and scales: a packed resident layer (both from its
/// base; `resident`), or a streamed piece's two spans of that half.
pub const Half = struct {
    w: Ptr,
    sc: Ptr,
    sc_stride: u64,
    resident: bool,
};

/// What a half's launches read and write: the int8 x and its scales, the rows out, their shape,
/// and for gate_up the slots' order.
pub const Io = struct { xq: Ptr, xs: Ptr, out: Ptr, rows: u32, cols: u32, order: Ptr, k: u32 };

/// Launch half `half` (0 gate_up, 1 down) of lists `l`, which lie in VRAM at `tab`.
pub fn launch(gpu: *Gpu, k: Kernels, l: Lists, half: usize, at: Half, tab: Ptr, io: Io) !void {
    var first: u32 = if (half == 0) 0 else l.ends[0][groups - 1];
    var start: u32 = 0;
    for (l.ends[half], 0..) |end, g| {
        const n = end - start;
        start = end;
        if (n == 0) continue;
        const group: Group = @fromBackingInt(@intCast(g));
        const lone = at.resident and group == .trellis; // (its kernel finds the scales itself)
        var w = at.w;
        // a packed layer's scales lie behind the half's tiles, whose size the group names
        var sc = at.sc;
        if (at.resident and !lone) sc += std.mem.alignForward(u64, @as(u64, io.rows) * io.cols / 8 * @as(u64, switch (group) {
            .bp2 => 2,
            .q6 => 6,
            .q8s => 8,
            .trellis => unreachable,
        }), 16);
        var wk = tab + 16 * @as(u64, first);
        first += n;
        var v = io;
        var stride = at.sc_stride;
        var p: [11]?*anyopaque = undefined;
        var np: usize = 0;
        for ([_]?*anyopaque{ &w, if (lone) null else @ptrCast(&sc), &wk, &v.xq, &v.xs, if (half == 0) @ptrCast(&v.order) else null, if (half == 0) @ptrCast(&v.k) else null, &v.out, &v.rows, &v.cols, if (lone) null else @ptrCast(&stride) }) |a| if (a != null) {
            p[np] = a;
            np += 1;
        };
        try gpu.launch(if (lone) k.trellis_res[half] else k.any[g][half], .{ io.rows / 64, n, 1 }, .{ 256, 1, 1 }, 0, p[0..np]);
    }
}
