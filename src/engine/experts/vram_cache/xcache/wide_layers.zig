//! Layers whose expert halves have sizes of their own.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const xcache = @import("../xcache.zig");
const Ptr = xcache.Ptr;
const max_hits = xcache.max_hits;
const XCache = xcache.XCache;
const wide_align = XCache.wide_align;

/// mixMv for a wide layer (k_xz_mv).
pub fn wideMv(x: *XCache, pool_: Ptr, stride: usize, table: Ptr, xq: Ptr, xs: Ptr, xstride_: usize, out_: Ptr, half: usize) !void {
    var pool = pool_;
    var sl = table + 4;
    var cnt = table;
    var map = x.residentMap(pool_);
    var sb: u64 = if (map != 0) wide_align else stride;
    var hf: u32 = @intCast(half);
    var pq = xq;
    var ps = xs;
    var xstride: u64 = xstride_;
    var out = out_;
    var rows: u32 = @intCast(if (half == 0) 2 * x.inter else x.hidden);
    var cols: u32 = @intCast(if (half == 0) x.hidden else x.inter);
    var L = lanes(cols);
    var p = [_]?*anyopaque{ &pool, &sl, &cnt, &sb, &hf, &pq, &ps, &xstride, &out, &rows, &cols, &L, &map };
    try x.gpu.launch(x.kz[0] orelse return error.Unsupported, .{ blocks(rows), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// mixGroups for a wide layer (k_xz_tp_grp, k_xz_mv_grp).
pub fn wideGroups(x: *XCache, pool_: Ptr, stride: usize, grp: Ptr, xq: Ptr, xs: Ptr, xst: [2]usize, out_: Ptr, out_row: u32, half: usize, max_g: u32) !void {
    var pool = pool_;
    var pg = grp;
    var map = x.residentMap(pool_);
    var sb: u64 = if (map != 0) wide_align else stride;
    var hf: u32 = @intCast(half);
    var pq = xq;
    var ps = xs;
    var xr: u64 = xst[0];
    var xh: u64 = xst[1];
    var out = out_;
    var ors = out_row;
    var rows: u32 = @intCast(if (half == 0) 2 * x.inter else x.hidden);
    var cols: u32 = @intCast(if (half == 0) x.hidden else x.inter);
    var L = lanes(cols);
    var p = [_]?*anyopaque{ &pool, &pg, &sb, &hf, &pq, &ps, &xr, &xh, &out, &ors, &rows, &cols, &L, &map };
    // each takes the groups in its formats and leaves the others
    if (x.zt[half] != .none) try x.gpu.launch(x.kz[2] orelse return error.Unsupported, .{ blocks(rows), max_g, 1 }, .{ 128, 1, 1 }, 0, &p);
    if (x.zt[half] != .all) try x.gpu.launch(x.kz[1] orelse return error.Unsupported, .{ blocks(rows), max_g, 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// The tile-per-warp grouped kernel (k_xe_tp4 / k_xe_tp6) for a Q4 / Q6 matrix, or null: k_xe_mv_grp then.
pub fn tpFor(x: *XCache, fmt: u32, rows: usize, cols: usize) hal.Func {
    if (rows % 8 != 0 or (cols != 256 and cols != 512 and cols != 1024 and cols != 2048)) return null;
    return switch (fmt) {
        4 => x.kb[6],
        14 => x.kb[8],
        6 => if (cols <= 512) x.kb[7] else null,
        else => null,
    };
}

/// k_xe_mv's lanes a row: cols / 64 terms over a power of two up to a warp.
pub fn lanes(cols: usize) u32 {
    return @intCast(@min(32, std.math.ceilPowerOfTwoAssert(usize, cols / 64)));
}

/// k_xe_mv's blocks: 8 warps of XE_RW (4) rows.
pub fn blocks(n: usize) u32 {
    return @intCast((n + 31) / 32);
}
