//! The trunk's own kernels: hyper-connections, activations, packed matrices.
const std = @import("std");
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
pub const spec = @import("../nvidia/mv_spec.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const warp_rows_min = gpu_zig.warp_rows_min;
const prof = gpu_zig.prof;
const Gpu = gpu_zig.Gpu;
const Hit = Gpu.Hit;

/// The int8 copy of x made by quantX (null if there is none).
pub fn xslot(self: *const Gpu, x: hal.DevPtr, cols: usize) ?struct { xq: hal.DevPtr, xs: hal.DevPtr } {
    for (self.xslots[0..self.n_xslots]) |sl| {
        if (sl.src == x and sl.cols == cols) return .{ .xq = sl.xq, .xs = sl.xs };
    }
    return null;
}

/// y = m x with x and y in VRAM; no copy, no wait. `m` must be resident.
pub fn mvDev(self: *Gpu, m: Mat, x: hal.DevPtr, y: hal.DevPtr) !void {
    const w = self.findHit(m) orelse return error.NotResident;
    if (prof.on) prof.shape(m.rows, m.cols);
    return self.mvHit(w, m.enc, m.rows, m.cols, x, y);
}

/// Pre-allocate zeroed atomic counters for k_hc_up_mix4 before graph capture.
pub fn ensureHcumCnt(self: *Gpu, ng: usize) !void {
    if (self.hcum_cnt_n >= ng) return;
    const n = @max(ng, 64);
    const p = try B.allocFor(.scratch, n * 4);
    const z = try self.gpa.alloc(f32, n);
    defer self.gpa.free(z);
    @memset(z, 0);
    try self.put(p, z);
    B.free(self.hcum_cnt);
    self.hcum_cnt = p;
    self.hcum_cnt_n = n;
}

/// k_rank_act_q, the hyper-connection's up matvec and k_mix_q in one launch (rank: the
/// down projection's floats, out: the mixed input with its int8 slot), bit for bit what
/// they give apart. False: this shape or backend has no such kernel; run them apart.
pub fn hcUpMix(self: *Gpu, up: Mat, rank: hal.DevPtr, normed: hal.DevPtr, out: hal.DevPtr, hc: usize, inv_hc: f32) !bool {
    if (hal.metal or self.hcum_off or !self.act8 or hc != 4 or up.cols != 256 or up.rows % (4 * 64) != 0) return false;
    const w = self.findHit(up) orelse return false;
    if (!w.q8 or w.q4 or w.fact or w.gl != 6) return false;
    const H = up.rows / 4;
    // Only where the plain up matvec is mv_spec's T = 16 one (the same sums, at every RW): on
    // Vulkan there is none, and its sum order gave a step other bits than a round's.
    const fmt: spec.Fmt = if (w.q6) .q6q8 else .q8q8;
    const pk = (try self.specFor(fmt, up.rows, 256)) orelse return false;
    if (pk.t != 16) return false;
    const sl = (try self.slotFor(out, H)) orelse return false;
    const ng = H / 64;
    const kf_pair: struct { hal.Func, u32, u32 } = if (w.q6) blk: {
        if (self.hcum_q6_off) return false;
        if (self.hcum_q6 == null) self.hcum_q6 = self.func("k_hc_up_mix4_q6") catch {
            self.hcum_q6_off = true;
            return false;
        };
        break :blk .{ self.hcum_q6.?, @intCast(H / 16), 256 };
    } else blk: {
        if (self.mod120 != null and !self.hcum_120_off) {
            if (self.hcum_120 == null) self.hcum_120 = (self.func120("k_hc_up_mix1_120") catch null) orelse blk2: {
                self.hcum_120_off = true;
                break :blk2 null;
            };
            if (self.hcum_120) |f120| break :blk .{ f120, @intCast(H / 64), 512 };
        }
        if (self.hcum == null) self.hcum = self.func("k_hc_up_mix4") catch {
            self.hcum_off = true;
            return false;
        };
        break :blk .{ self.hcum.?, @intCast(H / 16), 256 };
    };
    if (self.hcum_cnt_n < ng) {
        if (self.mode != .direct) return false;
        try self.ensureHcumCnt(ng);
    }
    if (prof.on) prof.shape(up.rows, up.cols);
    var pw = w.dev;
    var pr = rank;
    var pn = normed;
    var po = out;
    var pq = sl.xq;
    var ps = sl.xs;
    var pc = self.hcum_cnt;
    var hh: u32 = @intCast(H);
    var iv = inv_hc;
    var params = [_]?*anyopaque{ &pw, &pr, &pn, &po, &pq, &ps, &pc, &hh, &iv };
    try self.launch(kf_pair[0], .{ kf_pair[1], 1, 1 }, .{ kf_pair[2], 1, 1 }, 0, &params);
    return true;
}

/// Fused prefill hyper-connection: silu(rank * inv_hc) quant + up GEMM (q8 or q6) + sigmoid mix
/// + optional int8 quant of out, skipping the b.gate intermediate and k_mix_qn launch.
pub fn hcUpMixPrefill(self: *Gpu, up: Mat, n: usize, rank: hal.DevPtr, normed: hal.DevPtr, out: hal.DevPtr, with_q: bool, hc: usize, inv_hc: f32) !bool {
    if (gpu_zig.hcpf_off or self.k_hcpf_off or hal.metal or !self.act8 or gpu_zig.gemm_off or hc != 4 or up.cols != 256 or n < 64 or up.rows % (4 * 64) != 0) return false;
    const use_sm80 = !hal.vulkan() and !hal.hip and !gpu_zig.tc_off and self.mod80 != null;
    const use_vk_coop = hal.vulkan() and !gpu_zig.tc_off and self.coop;
    const use_dp4a = !use_sm80 and !use_vk_coop;
    if (!use_sm80 and !use_vk_coop and !use_dp4a) return false;
    const w = self.findHit(up) orelse return false;
    if (!w.q8 or w.q4 or w.fact or w.gl != 6) return false;
    if (self.k_hcpf == null) {
        if (use_sm80) {
            self.k_hcpf = try self.func80("mm_hc_up_mix_tc80");
        } else if (use_vk_coop) {
            self.k_hcpf = self.func("mm_hc_up_mix_tc") catch null;
        } else {
            self.k_hcpf = self.func("mm_hc_up_mix") catch null;
        }
        if (self.k_hcpf == null) {
            self.k_hcpf_off = true;
            return false;
        }
    }
    const kf = self.k_hcpf.?;
    const H = up.rows / 4;
    var pw = w.dev;
    if (w.q6) {
        const rb8 = @import("../cpu/mat.zig").q8RowBytes(256);
        try self.ensureQ6(up.rows * rb8, 0);
        if (self.k_q6 == null) self.k_q6 = .{ self.func("k_q6_unpack") catch return false, self.func("k_rows_scatter") catch return false };
        var ps_u = w.dev;
        var pd_u = self.q6w;
        var rows_u: u32 = @intCast(up.rows);
        var cols_u: u32 = 256;
        var pu = [_]?*anyopaque{ &ps_u, &pd_u, &rows_u, &cols_u };
        try self.launch(self.k_q6.?[0], .{ rows_u, 1, 1 }, .{ 256, 1, 1 }, 0, &pu);
        pw = self.q6w;
    }
    var pq: hal.DevPtr = 0;
    var ps: hal.DevPtr = 0;
    if (with_q) {
        const q = (try self.rowsQ(out, H, n)) orelse return false;
        pq = q.xq;
        ps = q.xs;
    } else {
        self.bq_keep = false;
    }
    var pr = rank;
    var pn = normed;
    var po = out;
    var hh: u32 = @intCast(H);
    var nn: u32 = @intCast(n);
    var iv = inv_hc;
    var params = [_]?*anyopaque{ &pw, &pr, &pn, &po, &pq, &ps, &hh, &nn, &iv };
    const tn: usize = if (use_dp4a) 32 else 64;
    const blk: u32 = if (use_vk_coop) 128 else 256;
    const grid_x: u32 = @intCast((H / 64) * ((n + tn - 1) / tn));
    try self.launch(kf, .{ grid_x, 1, 1 }, .{ blk, 1, 1 }, 0, &params);
    return true;
}

/// y = down (silu(g) * u): k_silu_mul_q and the down matvec (512 columns, T = 32) in one
/// launch, bit for bit. False: no such kernel here; run them apart.
pub fn mvSiluDown(self: *Gpu, down: Mat, g: hal.DevPtr, u: hal.DevPtr, y: hal.DevPtr) !bool {
    if (hal.metal or self.siluq_off or !self.act8 or down.cols != 512) return false;
    const w = self.findHit(down) orelse return false;
    if (!w.q8 or w.fact or w.gl != 6) return false;
    if (!hal.vulkan()) {
        const fmt: spec.Fmt = if (w.q4) .q4q8 else if (w.q6) .q6q8 else .q8q8;
        const pk = (try self.specFor(fmt, down.rows, 512)) orelse return false;
        if (pk.t != 32) return false; // (its sums are T = 32's, bit-identical across RW)
    }
    const kf = if (w.q4) blk: {
        if (self.siluq_q4_off) return false;
        if (self.siluq_q4 == null) self.siluq_q4 = self.func("k_mv_silu_q4_512_r2") catch {
            self.siluq_q4_off = true;
            return false;
        };
        break :blk self.siluq_q4.?;
    } else if (w.q6) blk: {
        if (self.siluq_q6_off) return false;
        if (self.siluq_q6 == null) self.siluq_q6 = self.func("k_mv_silu_q6_512_r2") catch {
            self.siluq_q6_off = true;
            return false;
        };
        break :blk self.siluq_q6.?;
    } else blk: {
        if (self.siluq == null) self.siluq = self.func("k_mv_silu_q8_512_r2") catch {
            self.siluq_off = true;
            return false;
        };
        break :blk self.siluq.?;
    };
    if (prof.on) prof.shape(down.rows, down.cols);
    var pw = w.dev;
    var pg = g;
    var pu = u;
    var py = y;
    var rows: u32 = @intCast(down.rows);
    var params = [_]?*anyopaque{ &pw, &pg, &pu, &py, &rows };
    try self.launch(kf, .{ @intCast((down.rows + 15) / 16), 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    return true;
}

/// y = a q6 or q4 weight x, one row of x: mvs_q6q8/q4q8 on the int8 copy of x.
pub fn mvPacked(self: *Gpu, w: Hit, rows_n: usize, cols_n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    if (!self.act8 or cols_n % 64 != 0) return error.Q6NeedsAct8;
    if (hal.vulkan()) {
        var pq: hal.DevPtr = undefined;
        var ps: hal.DevPtr = undefined;
        if (self.xslot(x, cols_n)) |sl| {
            pq = sl.xq;
            ps = sl.xs;
        } else {
            try self.quantRows(x, cols_n, 1, false);
            pq = self.bq;
            ps = self.bs;
        }
        var pw = w.dev;
        var py = y;
        var rows: u32 = @intCast(rows_n);
        var cols: u32 = @intCast(cols_n);
        var params = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols };
        const fns = if (w.q4) blk: {
            if (self.k_q4_mv == null) self.k_q4_mv = .{ try self.func("mv_warp_q4q8_r2"), try self.func("mv_block_q4q8_r2") };
            break :blk self.k_q4_mv.?;
        } else blk: {
            if (self.k_q6_mv == null) self.k_q6_mv = .{ try self.func("mv_warp_q6q8_r2"), try self.func("mv_block_q6q8_r2") };
            break :blk self.k_q6_mv.?;
        };
        if (rows_n >= warp_rows_min) return self.launch(fns[0], .{ (rows + 15) / 16, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
        return self.launch(fns[1], .{ (rows + 1) / 2, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    }
    const fmt: spec.Fmt = if (w.q4) .q4q8 else .q6q8;
    const k = (try self.specFor(fmt, rows_n, cols_n)) orelse return error.Q6NoKernel;
    var pq: hal.DevPtr = undefined;
    var ps: hal.DevPtr = undefined;
    if (self.xslot(x, cols_n)) |sl| {
        pq = sl.xq;
        ps = sl.xs;
    } else {
        try self.quantRows(x, cols_n, 1, false);
        pq = self.bq;
        ps = self.bs;
    }
    var pw = w.dev;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var params = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows };
    const sh = spec.shape(rows_n, k.t, k.rw);
    return self.launch(k.f, sh.grid, sh.block, 0, &params);
}

/// mvs_q8g and mvs_bf16 read w's rows and x 16 bytes at a time: rows of a descriptor width
/// (q8gRowBytes, or 2 bytes a column) from a cuMemAlloc base, x a float row.
pub fn vec16(w: hal.DevPtr, x: hal.DevPtr) void {
    if (comptime !hal.metal) if (!hal.vulkan()) std.debug.assert(w % 16 == 0 and x % 16 == 0);
}

pub fn mvHit(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    if (w.q6 or w.q4) return self.mvPacked(w, rows_n, cols_n, x, y);
    if (w.q8 and !w.fact and w.gl == 6 and self.act8) if (self.xslot(x, cols_n)) |sl| {
        return self.launchQ8(w.dev, sl.xq, sl.xs, y, rows_n, cols_n);
    };
    var pw = w.dev;
    var px = x;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var cols: u32 = @intCast(cols_n);
    var gl: u32 = w.gl;
    var params = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols, &gl };
    const f = self.funcs(w, enc);
    const np: usize = if (w.q8 and w.gl != 6) 6 else 5;
    // gl == 6's int8 kernels take the float x (a slot would have gone to launchQ8
    // above); the tuned-RW branch below must therefore never fire for them: it
    // launches mvs_<fmt> with params[0..4], right only for a float-x fmt.
    const sf: ?spec.Fmt = if (w.q8) (if (w.gl == 5) .q8g else null) else if (enc == .bf16) .bf16 else null;
    if (sf) |fmt| if (try self.specFor(fmt, rows_n, cols_n)) |k| {
        vec16(pw, px);
        const sh = spec.shape(rows_n, k.t, k.rw);
        return self.launch(k.f, sh.grid, sh.block, 0, params[0..4]);
    };
    if (!self.spec.off and self.spec.model != null) {
        if (self.ktMvPick(w, enc, rows_n, cols_n, x)) |rw| {
            if (rw > 1) {
                const fmt2 = sf orelse return self.launch(f[if (rows_n >= warp_rows_min) 0 else 1], if (rows_n >= warp_rows_min) .{ (rows + 7) / 8, 1, 1 } else .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, params[0..np]);
                const t = spec.default(fmt2, rows_n, cols_n);
                if (t != 0) {
                    vec16(pw, px);
                    var b: [64]u8 = undefined;
                    const nm = try std.fmt.bufPrint(&b, "mvs_{s}_{d}_{d}_r{d}", .{ @tagName(fmt2), cols_n, t, rw });
                    const kf = try self.funcOwned(nm);
                    const sh = spec.shape(rows_n, t, rw);
                    return self.launch(kf, sh.grid, sh.block, 0, params[0..4]);
                }
            }
        }
    }
    if (rows_n >= warp_rows_min) {
        try self.launch(f[0], .{ (rows + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, params[0..np]);
    } else {
        try self.launch(f[1], .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, params[0..np]);
    }
}
