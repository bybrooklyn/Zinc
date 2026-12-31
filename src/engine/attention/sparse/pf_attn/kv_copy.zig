//! The prompt's keys and values, copied to the card in their format.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const AttnState = @import("../attn.zig").AttnState;
pub const Rows = @import("../../../kv_cache/pages.zig").Rows;
pub const mem = @import("../../../memory_planner/mem.zig");
const pf_attn = @import("../pf_attn.zig");
const B = pf_attn.B;
const Ptr = pf_attn.Ptr;
const PfAttn = pf_attn.PfAttn;
const up = pf_attn.up;
const upBase = pf_attn.upBase;

/// Rows [0, q) of slot s's K and V from the card's mirror of layer li (x.mir), q the rows
/// the host still has as copied (AttnDev.prefix). BF16 rows copy as they are (the cvt that
/// follows makes them F16); int8 rows unpack to BF16 and NVFP4 codes decode here, both from
/// the mirror itself. 0 when there is none (RAM's rows then).
pub fn copyPrefix(x: *PfAttn, s: usize, li: usize, as: *const AttnState, p0: usize) !usize {
    const a = x.mir orelse return 0;
    if (p0 == 0 or a.gpu != x.gpu or a.i8 != x.i8 or a.nv4 != x.nv4 or a.m.hd != x.hd or a.m.nkv != x.nkv) return 0;
    if (x.i8 and x.fi8 == null) return 0;
    const pf = a.prefix(li, as, p0);
    if (pf.rows == 0) return 0;
    const row16 = @as(usize, x.nkv) * x.hd * 2;
    for ([_]Ptr{ x.kv[2 * s], x.kv[2 * s + 1] }, [_]Ptr{ pf.k, pf.v }) |dst, src| {
        if (x.nv4) {
            try x.decodeNv4(dst, src, pf.rows);
        } else if (x.i8) {
            var p_src = src;
            var p_dst = dst;
            var heads: u64 = pf.rows * x.nkv;
            var hd = x.hd;
            var pa = [_]?*anyopaque{ &p_src, &p_dst, &heads, &hd };
            try x.gpu.launch(x.fi8, .{ @intCast((heads * (hd / 2) + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
        } else {
            if (as.k.row_bytes != row16) return 0;
            try B.copy(dst, src, pf.rows * row16, x.gpu.stream);
        }
    }
    PfAttn.copied += pf.rows;
    return pf.rows;
}

/// Layer li's K/V rows up to p0 + n on the device: those from p0 (or the first missing).
pub fn kvUp(x: *PfAttn, li: usize, as: *const AttnState, p0: usize, n: usize) !void {
    const ix: usize = @intCast(x.lix[li]);
    const s = ix % x.slots;
    std.debug.assert(p0 + n <= x.cap);
    try x.gpu.segEnd();
    if (x.held[s] != x.lix[li]) { // another layer's rows: all of this one's go up
        PfAttn.refills += @intFromBool(x.held[s] >= 0);
        x.held[s] = x.lix[li];
        x.have[s] = 0;
    }
    const from = @min(x.have[s], p0);
    const q = if (from == 0) try x.copyPrefix(s, li, as, p0) else 0; // (its cvt below covers them)
    if (x.nv4) {
        try x.uploadNv4Rows(x.kv[2 * s], &as.k4, @max(from, q), p0 + n);
        try x.uploadNv4Rows(x.kv[2 * s + 1], &as.v4, @max(from, q), p0 + n);
        x.have[s] = p0 + n;
        const rb = as.k4.row_bytes;
        @memcpy(x.last[2 * ix * rb ..][0..rb], as.k4.row(p0 + n - 1));
        @memcpy(x.last[(2 * ix + 1) * rb ..][0..rb], as.v4.row(p0 + n - 1));
        return;
    }
    const row16 = @as(usize, x.nkv) * x.hd * 2;
    if (x.i8) try x.uploadI8Rows(x.kv[2 * s], x.kv[2 * s + 1], as, @max(from, q), p0 + n) else {
        try up(x.gpu, x.kv[2 * s], &as.k, @max(from, q), p0 + n);
        try up(x.gpu, x.kv[2 * s + 1], &as.v, @max(from, q), p0 + n);
    }
    x.have[s] = p0 + n;
    if (x.cvt != null) for ([_]Ptr{ x.kv[2 * s], x.kv[2 * s + 1] }) |d| { // F16 for the TC attend
        var p = d + from * row16;
        var cnt: u64 = (p0 + n - from) * row16 / 2;
        var pa = [_]?*anyopaque{ &p, &cnt };
        const gx: u32 = if (hal.vulkan()) @intCast(@min((cnt + 2047) / 2048, 65535)) else @intCast((cnt + 255) / 256);
        try x.gpu.launch(x.cvt, .{ @max(1, gx), 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
    };
    const rk = if (x.i8) &as.k8 else &as.k;
    const rv = if (x.i8) &as.v8 else &as.v;
    const rb = rk.row_bytes;
    @memcpy(x.last[2 * ix * rb ..][0..rb], rk.row(p0 + n - 1));
    @memcpy(x.last[(2 * ix + 1) * rb ..][0..rb], rv.row(p0 + n - 1));
}

/// Int8 rows of K and V up as BF16, some at a time through the staging `gk`.
pub fn uploadI8Rows(x: *PfAttn, dk: Ptr, dv: Ptr, as: *const AttnState, from: usize, to: usize) !void {
    const kvd: usize = @as(usize, x.nkv) * x.hd;
    var t0 = from;
    while (t0 < to) {
        const m: usize = @min(to - t0, 4096); // (untyped it is a u13, and 2 * m wraps)
        if (x.gk.len < 2 * m * kvd) {
            const was = x.gk.len * 2;
            x.gk = try x.gpa.realloc(x.gk, 2 * m * kvd);
            mem.ram.getPtr(.gather).resize(was, x.gk.len * 2);
        }
        const k = x.gk[0 .. m * kvd];
        const v = x.gk[m * kvd ..][0 .. m * kvd];
        for (0..m) |i| x.stageRow(as, .int8, t0 + i, k[i * kvd ..][0..kvd], v[i * kvd ..][0..kvd]);
        try B.upload(dk + t0 * kvd * 2, std.mem.sliceAsBytes(k), x.gpu.stream); // (pageable: staged when it returns)
        try B.upload(dv + t0 * kvd * 2, std.mem.sliceAsBytes(v), x.gpu.stream);
        t0 += m;
    }
}

pub fn ensureNv4Buf(x: *PfAttn, rows: usize, rb: usize) !void {
    // cap chunk rows so decodeNv4's 1D grid stays within Vulkan's 65535 workgroup minimum
    const max_grid_rows = @max(1, (65535 * 256) / @max(1, @as(usize, x.nkv) * (x.hd / 2)));
    const cap = @min(rows, 4096, max_grid_rows);
    if (x.nv4_cap >= cap and x.nv4_buf != 0) return;
    B.free(x.nv4_buf);
    x.nv4_buf = 0;
    x.nv4_cap = 0;
    x.nv4_buf = try B.allocFor(.prefill, cap * rb);
    x.nv4_cap = cap;
}

pub fn decodeNv4(x: *PfAttn, dst: Ptr, src: Ptr, n_tok: usize) !void {
    var ps = src;
    var pd = dst;
    var nrows: u64 = @as(u64, n_tok) * x.nkv;
    var hd = x.hd;
    var to_f16: u32 = @intFromBool(x.cvt != null);
    var pa = [_]?*anyopaque{ &ps, &pd, &nrows, &hd, &to_f16 };
    const threads: u64 = nrows * (x.hd / 2);
    try x.gpu.launch(x.fnv4, .{ @intCast((threads + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
}

pub fn uploadNv4Rows(x: *PfAttn, dst_base: Ptr, r: *const Rows, from: usize, to: usize) !void {
    if (from >= to) return;
    try x.ensureNv4Buf(to - from, r.row_bytes);
    const row16 = @as(usize, x.nkv) * x.hd * 2;
    var t0 = from;
    while (t0 < to) {
        const end = @min(to, t0 + x.nv4_cap);
        try upBase(x.gpu, x.nv4_buf, r, t0, end);
        try x.decodeNv4(dst_base + t0 * row16, x.nv4_buf, end - t0);
        t0 = end;
    }
}

pub fn uploadNv4Host(x: *PfAttn, dst_base: Ptr, src: []const u8, rows: usize, rb: usize) !void {
    if (rows == 0) return;
    try x.ensureNv4Buf(rows, rb);
    const row16 = @as(usize, x.nkv) * x.hd * 2;
    var t0: usize = 0;
    while (t0 < rows) {
        const cnt = @min(rows - t0, x.nv4_cap);
        try B.upload(x.nv4_buf, src[t0 * rb ..][0 .. cnt * rb], x.gpu.stream);
        try x.decodeNv4(dst_base + t0 * row16, x.nv4_buf, cnt);
        t0 += cnt;
    }
}
