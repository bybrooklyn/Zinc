//! A chunk's keys, values and queries made and attended to on the card.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const AttnState = @import("../attn.zig").AttnState;
pub const Rows = @import("../../../kv_cache/pages.zig").Rows;
pub const Pool = @import("../../../hardware/cpu/pool.zig").Pool;
const pf_attn = @import("../pf_attn.zig");
const B = pf_attn.B;
const Ptr = pf_attn.Ptr;
const PfAttn = pf_attn.PfAttn;
const up = pf_attn.up;
const Put = PfAttn.Put;

pub fn ensureRing(x: *PfAttn, need: usize) bool {
    if (x.kv_ring.host_ptr != null and x.kv_ring.bytes >= need) return true;
    if (x.kv_ring.host_ptr != null) B.freeHostRing(&x.kv_ring);
    x.kv_ring = .{};
    x.kv_ring = B.allocHostRing(need) catch return false;
    return true;
}

pub fn ensureKvStage(x: *PfAttn, need: usize) bool {
    if (x.kv_stage_cap >= need and x.kv_stage != 0) return true;
    B.free(x.kv_stage);
    if (x.kv_ring.host_ptr != null) B.freeHostRing(&x.kv_ring);
    x.kv_ring = .{};
    x.kv_stage = 0;
    x.kv_stage_cap = 0;
    x.kv_stage = B.allocFor(.prefill, need) catch return false;
    x.kv_stage_cap = need;
    return true;
}

/// The host rows of as in x's format.
pub fn rowsIn(x: *const PfAttn, as: anytype) [2]@TypeOf(&as.k) {
    return if (x.nv4) .{ &as.k4, &as.v4 } else if (x.i8) .{ &as.k8, &as.v8 } else .{ &as.k, &as.v };
}

/// GPU K/V prep: norm+rope K, write device K/V directly (F16/BF16, exact NVFP4 or int8
/// round-trip where the rows are kept so), and stage compact K/V bytes for kvFetchHost. Returns false if VRAM short.
pub fn kvPrep(x: *PfAttn, li: usize, as: *const AttnState, p0: usize, n: usize, pk: Ptr, pv: Ptr, knorm: []const f32) !bool {
    if (!x.canGpuPrep()) return false;
    const rb_tok = x.rowsIn(as)[0].row_bytes;
    const row16 = @as(usize, x.nkv) * x.hd * 2;
    if (!x.ensureKvStage(2 * n * rb_tok)) return false;
    const ix: usize = @intCast(x.lix[li]);
    const s = ix % x.slots;
    std.debug.assert(p0 + n <= x.cap);
    try x.gpu.segEnd();
    if (x.held[s] != x.lix[li]) {
        PfAttn.refills += @intFromBool(x.held[s] >= 0);
        x.held[s] = x.lix[li];
        x.have[s] = 0;
    }
    const from = @min(x.have[s], p0);
    if (from < p0) {
        const q = if (from == 0) try x.copyPrefix(s, li, as, p0) else 0; // (its cvt below covers them)
        if (x.nv4) {
            try x.uploadNv4Rows(x.kv[2 * s], &as.k4, @max(from, q), p0);
            try x.uploadNv4Rows(x.kv[2 * s + 1], &as.v4, @max(from, q), p0);
        } else {
            if (x.i8) try x.uploadI8Rows(x.kv[2 * s], x.kv[2 * s + 1], as, @max(from, q), p0) else {
                try up(x.gpu, x.kv[2 * s], &as.k, @max(from, q), p0);
                try up(x.gpu, x.kv[2 * s + 1], &as.v, @max(from, q), p0);
            }
            if (x.cvt != null) for ([_]Ptr{ x.kv[2 * s], x.kv[2 * s + 1] }) |d| {
                var p = d + from * row16;
                var cnt: u64 = (p0 - from) * row16 / 2;
                var pa = [_]?*anyopaque{ &p, &cnt };
                try x.gpu.launch(x.cvt, .{ @intCast((cnt + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
            };
        }
    }
    const kn_dev = x.nrm + 4 * @as(usize, x.hd);
    try B.upload(kn_dev, std.mem.sliceAsBytes(knorm[0..x.hd]), x.gpu.stream);
    var p_kk = pk;
    var p_vv = pv;
    var p_tb = x.tab;
    var p_kn = kn_dev;
    var p_kd = x.kv[2 * s] + p0 * row16;
    var p_vd = x.kv[2 * s + 1] + p0 * row16;
    var p_kh = x.kv_stage;
    var p_vh = x.kv_stage + n * rb_tok;
    var nkv = x.nkv;
    var hd = x.hd;
    var rot = x.rot;
    var eps = x.eps;
    var flags: u32 = @as(u32, @intFromBool(x.cvt != null)) | (@as(u32, @intFromBool(x.nv4)) << 1) | (@as(u32, @intFromBool(x.i8)) << 2);
    var pa = [_]?*anyopaque{ &p_kk, &p_vv, &p_tb, &p_kn, &p_kd, &p_vd, &p_kh, &p_vh, &nkv, &hd, &rot, &eps, &flags };
    try x.gpu.launch(x.fkv.?, .{ @intCast(n), x.nkv, 1 }, .{ @min(256, x.hd), 1, 1 }, 0, &pa);
    PfAttn.prepped += 1;
    x.have[s] = p0 + n;
    return true;
}

/// Download compact K/V bytes staged by kvPrep into host AttnState rows p0..p0+n.
/// Atomic from the caller's view: rows are claimed only after room for all of them
/// exists, so a failed put (OOM) leaves AttnState exactly as it was (PR75 review).
pub fn kvFetchHost(x: *PfAttn, li: usize, as: *AttnState, alloc: std.mem.Allocator, pool: ?*Pool, p0: usize, n: usize) !void {
    try x.gpu.segEnd();
    try B.syncStream(x.gpu.stream);
    return x.kvLand(li, as, alloc, pool, p0, n, false);
}

/// kvPrep's K/V bytes on their way to the host, with room for `more` bytes behind them
/// (returned): no wait. kvLand(sent) stores them once the stream is past the copy, before
/// the next kvSend. Null: no ring; kvFetchHost then.
pub fn kvSend(x: *PfAttn, n: usize, row_bytes: usize, more: usize) !?struct { dev: Ptr, host: [*]const u8 } {
    const kv = 2 * n * row_bytes;
    if (!hal.vulkan() or hal.metal) return null;
    if (x.kv_ring.host_ptr == null or x.kv_ring.bytes < kv + more) try B.syncStream(x.gpu.stream); // (the old ring goes)
    if (!x.ensureRing(kv + more)) return null;
    try x.gpu.segEnd();
    try B.copy(x.kv_ring.dev_ptr, x.kv_stage, kv, x.gpu.stream);
    return .{ .dev = x.kv_ring.dev_ptr + kv, .host = @as([*]const u8, @ptrCast(x.kv_ring.host_ptr.?)) + kv };
}

pub fn kvLand(x: *PfAttn, li: usize, as: *AttnState, alloc: std.mem.Allocator, pool: ?*Pool, p0: usize, n: usize, sent: bool) !void {
    const ix: usize = @intCast(x.lix[li]);
    const coded = x.nv4 or x.i8; // (their rows stand at their token's place, BF16 ones at the end)
    const rk, const rv = x.rowsIn(as);
    const rb = rk.row_bytes;
    const base: usize = if (coded) p0 else rk.len;
    // claim room for every new page first (and for the page-table tails): a failure
    // here has touched nothing; the puts below then cannot fail on a fresh page
    const npages = (base + n + rk.pageRows() - 1) >> rk.shift;
    try rk.reserve(alloc, npages);
    try rv.reserve(alloc, npages);
    errdefer {
        rk.truncate(base);
        rv.truncate(base);
    }
    for (0..n) |t| {
        if (coded) {
            _ = try rk.put(alloc, p0 + t);
            _ = try rv.put(alloc, p0 + t);
        } else {
            _ = try rk.put(alloc, rk.len);
            _ = try rv.put(alloc, rv.len);
        }
    }
    const kv_base: usize = if (coded) p0 else rk.len - n;
    // one copy down, then the pages from it: a page a download was a round trip each, the
    // GPU idle for all of them
    const one = sent or (hal.vulkan() and !hal.metal and x.ensureRing(2 * n * rb));
    if (one) {
        if (!sent) {
            try B.copy(x.kv_ring.dev_ptr, x.kv_stage, 2 * n * rb, x.gpu.stream);
            try B.syncStream(x.gpu.stream);
        }
        const from = @as([*]const u8, @ptrCast(x.kv_ring.host_ptr.?));
        for ([_]*Rows{ rk, rv }, [_][*]const u8{ from, from + n * rb }) |r, src| Put.all(pool, r, kv_base, n, src);
    } else for ([_]*Rows{ rk, rv }, [_]Ptr{ x.kv_stage, x.kv_stage + n * rb }) |r, src_base| {
        var t: usize = 0;
        while (t < n) {
            const row_i = kv_base + t;
            const end = @min(kv_base + n, ((row_i >> r.shift) + 1) << r.shift);
            const cnt = end - row_i;
            try B.download(r.rowMut(row_i).ptr[0 .. cnt * rb], src_base + t * rb, x.gpu.stream);
            t += cnt;
        }
    }
    if (!sent) try B.syncStream(x.gpu.stream);
    @memcpy(x.last[2 * ix * rb ..][0..rb], rk.row(kv_base + n - 1));
    @memcpy(x.last[(2 * ix + 1) * rb ..][0..rb], rv.row(kv_base + n - 1));
}

/// The chunk's n queries and gates made on the GPU from the projection qg (device,
/// [n][2 q_dim]): q's norm weights, tab [n][rot] cos | sin (empty if setTab already ran).
pub fn qprep(x: *PfAttn, qg: Ptr, norm: []const f32, tab: []const f32, n: usize) !void {
    const gpu = x.gpu;
    try gpu.segEnd();
    if (tab.len > 0) try B.upload(x.tab, std.mem.sliceAsBytes(tab[0 .. n * x.rot]), gpu.stream);
    try B.upload(x.nrm, std.mem.sliceAsBytes(norm[0..x.hd]), gpu.stream);
    var src = qg;
    var tb = x.tab;
    var nw = x.nrm;
    var q = x.qd;
    var g = x.qd + 4 * x.n_cap * x.nh * x.hd;
    var nh = x.nh;
    var hd = x.hd;
    var rot = x.rot;
    var eps = x.eps;
    var p = [_]?*anyopaque{ &src, &tb, &nw, &q, &g, &nh, &hd, &rot, &eps };
    const qblk: u32 = if (!hal.vulkan() and !hal.hip and !hal.metal and x.hd <= 256) 32 else @min(256, x.hd);
    try gpu.launch(x.fq, .{ @intCast(n), x.nh, 1 }, .{ qblk, 1, 1 }, 0, &p);
}

/// Attention for the n tokens from p0, `at` tokens into the chunk (K/V up, kvUp): its own
/// regions of the device buffers and out, so a part goes up while the one before attends.
pub fn attend(x: *PfAttn, li: usize, p0: usize, n: usize, q: []const f32, gate: []const f32, sel: []const u32, out: Ptr, at: usize) !void {
    const ix: usize = @intCast(x.lix[li]);
    const s = ix % x.slots;
    PfAttn.calls += 1;
    std.debug.assert(at + n <= x.n_cap and p0 + n <= x.have[s] and x.held[s] == x.lix[li]);
    const gpu = x.gpu;
    const qd = x.nh * x.hd;
    const pq = x.qd + 4 * at * qd;
    const pg = x.qd + 4 * (x.n_cap + at) * qd;
    const ps = x.sd + 4 * at * x.kb;
    if (q.len > 0) { // (empty: qprep made them)
        try B.upload(pq, std.mem.sliceAsBytes(q[0 .. n * qd]), gpu.stream);
        try B.upload(pg, std.mem.sliceAsBytes(gate[0 .. n * qd]), gpu.stream);
    }
    if (sel.len > 0) try B.upload(ps, std.mem.sliceAsBytes(sel[0 .. n * x.kb]), gpu.stream); // (else select's)
    return x.launch(s, p0, n, pq, pg, ps, out, at, 0);
}

/// attend with qprep's queries and the groups already on the device at sd (pf_sel.zig).
pub fn attendDev(x: *PfAttn, li: usize, p0: usize, n: usize, sd: Ptr, out: Ptr, at: usize) !void {
    const s = @as(usize, @intCast(x.lix[li])) % x.slots;
    PfAttn.calls += 1;
    std.debug.assert(at + n <= x.n_cap and p0 + n <= x.have[s] and x.held[s] == x.lix[li]);
    const qd = x.nh * x.hd;
    try x.gpu.segEnd();
    return x.launch(s, p0, n, x.qd + 4 * at * qd, x.qd + 4 * (x.n_cap + at) * qd, sd, out, at, 0);
}

pub fn launch(x: *PfAttn, s: usize, p0_in: usize, n_in: usize, q_in: Ptr, g_in: Ptr, s_in: Ptr, out: Ptr, at_in: usize, toff_: u32) !void {
    const qd = x.nh * x.hd;
    var p0 = p0_in;
    var n = n_in;
    var pq = q_in;
    var pg = g_in;
    var ps = s_in;
    var at = at_in;
    var pk = x.kv[2 * s];
    var pv = x.kv[2 * s + 1];
    var nh = x.nh;
    var nkv = x.nkv;
    var hd = x.hd;
    var gsz = x.gsz;
    var kb = x.kb;
    var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(x.hd)));
    var toff = toff_;
    const tc2s_on = tc2sOn();
    // dense prefix: tokens with p < kb * gsz see every prior token directly (2-token MMA)
    const dense_end = @as(usize, x.kb) * x.gsz;
    if (toff_ == 0 and p0 < dense_end) {
        const dn = @min(n, dense_end - p0);
        if (x.ftc4 != null and dn >= 4) {
            var po_d = out + 4 * at * qd;
            var first_d: u32 = @intCast(p0);
            var nu_d: u32 = @intCast(dn);
            var p4 = [_]?*anyopaque{ &pq, &pg, &pk, &pv, &po_d, &first_d, &nu_d, &nh, &nkv, &hd, &scale, &toff };
            try x.gpu.launch(x.ftc4.?, .{ @intCast((dn + 3) / 4), x.nkv, 1 }, .{ 256, 1, 1 }, 0, &p4);
            if (dn == n) return;
            p0 += dn;
            n -= dn;
            pq += 4 * dn * qd;
            pg += 4 * dn * qd;
            ps += 4 * dn * x.kb;
            at += dn;
        } else if (x.ftc2 != null and dn >= 2) {
            var po_d = out + 4 * at * qd;
            var first_d: u32 = @intCast(p0);
            var nu_d: u32 = @intCast(dn);
            var p2 = [_]?*anyopaque{ &pq, &pg, &pk, &pv, &po_d, &first_d, &nu_d, &nh, &nkv, &hd, &scale, &toff };
            try x.gpu.launch(x.ftc2.?, .{ @intCast((dn + 1) / 2), x.nkv, 1 }, .{ 128, 1, 1 }, 0, &p2);
            if (dn == n) return;
            p0 += dn;
            n -= dn;
            pq += 4 * dn * qd;
            pg += 4 * dn * qd;
            ps += 4 * dn * x.kb;
            at += dn;
        }
    }
    var po = out + 4 * at * qd;
    var first: u32 = @intCast(p0);
    if (x.ftc4s) |f4s| if (tc2s_on and n >= 4 and x.gsz > 0 and 16 % x.gsz == 0 and x.kb <= 512 and (p0 + n) / x.gsz <= 32768) {
        var nu: u32 = @intCast(n);
        var p4s = [_]?*anyopaque{ &pq, &pg, &pk, &pv, &ps, &po, &first, &nu, &nh, &nkv, &hd, &gsz, &kb, &scale, &toff };
        return x.gpu.launch(f4s, .{ @intCast((n + 3) / 4), x.nkv, 1 }, .{ 256, 1, 1 }, 0, &p4s);
    };
    if (x.ftc2s) |f2s| if (tc2s_on and n >= 2 and x.gsz > 0 and 16 % x.gsz == 0 and x.kb <= 512 and (p0 + n) / x.gsz <= 65536) {
        var nu: u32 = @intCast(n);
        var p2s = [_]?*anyopaque{ &pq, &pg, &pk, &pv, &ps, &po, &first, &nu, &nh, &nkv, &hd, &gsz, &kb, &scale, &toff };
        return x.gpu.launch(f2s, .{ @intCast((n + 1) / 2), x.nkv, 1 }, .{ 128, 1, 1 }, 0, &p2s);
    };
    var p = [_]?*anyopaque{ &pq, &pg, &pk, &pv, &ps, &po, &first, &nh, &nkv, &hd, &gsz, &kb, &scale, &toff };
    if (x.ftc) |f| return x.gpu.launch(f, .{ @intCast(n), x.nkv, 1 }, .{ 128, 1, 1 }, 0, &p);
    try x.gpu.launch(x.f, .{ @intCast(n), x.nkv, 1 }, .{ 32 * (x.nh / x.nkv), 1, 1 }, 0, &p);
}

pub fn tc2sOn() bool {
    return debug_env.pfTc2s();
}

/// Whether attend may take the tensor cores (ZINC_PF_TC=0 or ZINC_NO_TC=1: F32 dots).
pub fn tcOn() bool {
    if (@import("../../../hardware/gpu.zig").tc_off) return false;
    return debug_env.pfTc();
}
