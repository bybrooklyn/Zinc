//! DFlash2 on the card.
const std = @import("std");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const hal = @import("../../../hardware/hal.zig");
const dflash = @import("../dflash.zig");
const config = @import("config.zig");
const math_zig = @import("math.zig");
pub const Mat = dflash.Mat;
const Ptr = dflash.Ptr;
pub const Config = config.Config;
pub const max_top_k = config.max_top_k;
const DFlash = dflash.DFlash;
pub const rms = math_zig.rms;
pub const rope = math_zig.rope;
pub const conv = math_zig.conv;

/// The GPU side: weights resident, rings and buffers in VRAM, one wait a proposal.
pub const DevSide = struct {
    gpu: *Gpu,
    k: struct { rms: hal.Func, silu: hal.Func, conv: hal.Func, rope: hal.Func, ring: hal.Func, attn: hal.Func, topk: hal.Func },
    vecs: []Ptr, // per layer: in_norm, post_norm, q_norm, k_norm, base_a, base_f; then hidden_norm, norm
    kr: Ptr,
    vr: Ptr,
    feat: Ptr,
    g: Ptr,
    kc: Ptr,
    vc: Ptr,
    x: Ptr,
    hn: Ptr,
    hc: Ptr,
    ob: Ptr,
    dyn: Ptr,
    q: Ptr,
    kb: Ptr,
    vb: Ptr,
    ao: Ptr,
    gb: Ptr,
    ub: Ptr,
    logits: Ptr,
    out: Ptr, // [B-1][nb][K] vals, [B-1][nb][K] ids, [B-1][rank] gate
    host_out: []f32,
    host_emb: []f32,
    owned: std.ArrayList(Ptr) = .empty,
    const nb = 32; // top-k chunks a row

    pub fn init(df: *DFlash, gpu: *Gpu) !*DevSide {
        const c = df.cfg;
        const gpa = df.gpa;
        const d = try gpa.create(DevSide);
        d.* = undefined;
        d.gpu = gpu;
        d.owned = .empty;
        d.vecs = &.{};
        d.host_out = &.{};
        d.host_emb = &.{};
        errdefer d.deinit(df);
        const was = gpu.weights;
        gpu.weights = .mtp; // the ledger's account for drafters (mem.zig), as the plan counts it
        defer gpu.weights = was;
        inline for (.{ .{ "rms", "k_group_rms" }, .{ "silu", "k_silu_mul" }, .{ "conv", "k_df_conv" }, .{ "rope", "k_df_rope" }, .{ "ring", "k_df_ring" }, .{ "attn", "k_df_attn" }, .{ "topk", "k_df_topk" } }) |e|
            @field(d.k, e[0]) = try gpu.func(e[1]);
        const bf16 = df.bf16;
        const up = struct {
            fn f(g: *Gpu, m: Mat, b: bool) !void {
                if (b or !Gpu.q8Ok(m)) try g.upload(m) else try g.uploadQ8(m);
            }
        }.f;
        try up(gpu, df.w.fc, bf16);
        try up(gpu, df.w.sel, bf16);
        for (df.w.layers) |*l| for ([_]Mat{ l.q, l.k, l.v, l.o, l.gate, l.up, l.down, l.conv_a, l.conv_f }) |m| try up(gpu, m, bf16);
        const H = c.hidden;
        const L = c.layers;
        d.vecs = try gpa.alloc(Ptr, 6 * L + 2);
        @memset(d.vecs, 0);
        for (df.w.layers, 0..) |*l, i| for ([_][]const f32{ l.in_norm, l.post_norm, l.q_norm, l.k_norm, l.base_a, l.base_f }, 0..) |v, j| {
            d.vecs[6 * i + j] = try d.vec(v);
        };
        d.vecs[6 * L] = try d.vec(df.w.hidden_norm);
        d.vecs[6 * L + 1] = try d.vec(df.w.norm);
        const kvd = c.kvDim();
        const B = c.block;
        const C = @min(DFlash.commit_rows, df.slots);
        d.kr = try d.alloc(L * df.slots * kvd);
        d.vr = try d.alloc(L * df.slots * kvd);
        d.feat = try d.alloc(C * df.taps.width());
        d.g = try d.alloc(C * H);
        d.kc = try d.alloc(C * kvd);
        d.vc = try d.alloc(C * kvd);
        d.x = try d.alloc(B * H);
        d.hn = try d.alloc(B * H);
        d.hc = try d.alloc(B * H);
        d.ob = try d.alloc(B * H);
        d.dyn = try d.alloc(B * c.dynDim());
        d.q = try d.alloc(B * c.qDim());
        d.kb = try d.alloc(B * kvd);
        d.vb = try d.alloc(B * kvd);
        d.ao = try d.alloc(B * c.qDim());
        d.gb = try d.alloc(B * c.inter);
        d.ub = try d.alloc(B * c.inter);
        d.logits = try d.alloc((B - 1) * c.vocab);
        const no = (B - 1) * (2 * nb * c.top_k + c.rank);
        d.out = try d.alloc(no);
        d.host_out = try gpa.alloc(f32, no);
        d.host_emb = try gpa.alloc(f32, B * H);
        return d;
    }

    pub fn alloc(d: *DevSide, n: usize) !Ptr {
        try d.owned.ensureUnusedCapacity(std.heap.page_allocator, 1);
        const p = try d.gpu.allocFor(.mtp, n);
        d.owned.appendAssumeCapacity(p);
        return p;
    }

    fn vec(d: *DevSide, v: []const f32) !Ptr {
        const p = try d.alloc(v.len);
        try d.gpu.put(p, v);
        return p;
    }

    pub fn deinit(d: *DevSide, df: *DFlash) void {
        // the matrices' host memory (the mapped file) goes next: forget their VRAM copies
        d.gpu.drop(df.w.fc);
        d.gpu.drop(df.w.sel);
        for (df.w.layers) |*l| for ([_]Mat{ l.q, l.k, l.v, l.o, l.gate, l.up, l.down, l.conv_a, l.conv_f }) |m| d.gpu.drop(m);
        for (d.owned.items) |p| d.gpu.freeDev(p);
        d.owned.deinit(std.heap.page_allocator);
        if (d.vecs.len > 0) df.gpa.free(d.vecs);
        df.gpa.free(d.host_out);
        df.gpa.free(d.host_emb);
        df.gpa.destroy(d);
    }

    fn grid(n: usize) [3]u32 {
        return .{ @intCast((n + 255) / 256), 1, 1 };
    }

    /// out = x / rms(x) * w for rows of `group` floats (out may be x).
    pub fn norm(d: *DevSide, x: Ptr, w: Ptr, out: Ptr, rows: usize, group: usize, eps: f32) !void {
        var px = x;
        var pw = w;
        var po = out;
        var gr: u32 = @intCast(group);
        var e = eps;
        var one: u32 = 1;
        var p = [_]?*anyopaque{ &px, &pw, &po, &gr, &e, &one };
        try d.gpu.launch(d.k.rms, .{ @intCast(rows), 1, 1 }, .{ if (group >= 128) 128 else 32, 1, 1 }, 0, &p);
    }

    fn ropeRows(d: *DevSide, x: Ptr, rows: usize, heads: usize, hd: usize, stride: usize, pos0: usize, theta: f64) !void {
        var px = x;
        var st: u32 = @intCast(stride);
        var h: u32 = @intCast(hd);
        var p0: u32 = @intCast(pos0);
        var lt: f32 = @floatCast(@log(theta));
        var p = [_]?*anyopaque{ &px, &st, &h, &p0, &lt };
        try d.gpu.launch(d.k.rope, .{ @intCast(rows), @intCast(heads), 1 }, .{ @intCast((hd / 2 + 31) / 32 * 32), 1, 1 }, 0, &p);
    }

    fn convSide(d: *DevSide, c: Config, x: Ptr, base: Ptr, side: u32, out: Ptr, accum: bool) !void {
        var px = x;
        var pd = d.dyn;
        var pb = base;
        var po = out;
        var H: u32 = @intCast(c.hidden);
        var gs: u32 = @intCast(c.conv_group);
        var K: u32 = @intCast(c.conv_k);
        var B: u32 = @intCast(c.block);
        var n: u32 = @intCast(c.block);
        var s = side;
        var ds: u32 = @intCast(c.dynDim());
        var acc: u32 = @intFromBool(accum);
        var p = [_]?*anyopaque{ &px, &pd, &pb, &po, &H, &gs, &K, &B, &n, &s, &ds, &acc };
        try d.gpu.launch(d.k.conv, grid(c.hidden * c.block), .{ 256, 1, 1 }, 0, &p);
    }

    fn begin(d: *DevSide) bool {
        d.gpu.segEnd() catch {};
        const was = d.gpu.graphs_on;
        d.gpu.graphs_on = false; // positions change every call: launched as they come
        return was;
    }

    pub fn commit(d: *DevSide, df: *DFlash, rows: []const f32, n: usize, pos0: usize) !void {
        const c = df.cfg;
        const gpu = d.gpu;
        const was = d.begin();
        defer gpu.graphs_on = was;
        errdefer gpu.segAbort();
        const H = c.hidden;
        const kvd = c.kvDim();
        const TW = df.taps.width();
        const C = @min(DFlash.commit_rows, df.slots);
        const L = c.layers;
        var done: usize = 0;
        while (done < n) {
            const m = @min(C, n - done);
            const p0 = pos0 + done;
            try gpu.put(d.feat, rows[done * TW ..][0 .. m * TW]);
            try gpu.mmDev(df.w.fc, m, d.feat, d.g);
            try d.norm(d.g, d.vecs[6 * L], d.g, m, H, c.eps);
            for (df.w.layers, 0..) |*l, li| {
                try gpu.mmDevEach(&.{ l.k, l.v }, m, d.g, &.{ d.kc, d.vc });
                try d.norm(d.kc, d.vecs[6 * li + 3], d.kc, m * c.kv_heads, c.head_dim, c.eps);
                try d.ropeRows(d.kc, m, c.kv_heads, c.head_dim, kvd, p0, c.theta);
                for ([_]Ptr{ d.kc, d.vc }, [_]Ptr{ d.kr, d.vr }) |src, ring| {
                    var ps = src;
                    var st: u32 = @intCast(kvd);
                    var pr: Ptr = ring + li * df.slots * kvd * 4;
                    var dd: u32 = @intCast(kvd);
                    var sl: u32 = @intCast(df.slots);
                    var pp: u32 = @intCast(p0);
                    var nn: u32 = @intCast(m);
                    var p = [_]?*anyopaque{ &ps, &st, &pr, &dd, &sl, &pp, &nn };
                    try gpu.launch(d.k.ring, grid(kvd * m), .{ 256, 1, 1 }, 0, &p);
                }
            }
            done += m;
        }
        try gpu.segEnd();
    }

    pub fn block(d: *DevSide, df: *DFlash, anchor: u32, p: usize) !void {
        const c = df.cfg;
        const gpu = d.gpu;
        const was = d.begin();
        defer gpu.graphs_on = was;
        errdefer gpu.segAbort();
        const B = c.block;
        const H = c.hidden;
        const L = c.layers;
        const kvd = c.kvDim();
        const qd = c.qDim();
        for (0..B) |r| df.embed.row(if (r == 0) anchor else c.mask, d.host_emb[r * H ..][0..H]);
        try gpu.put(d.x, d.host_emb);
        const win = if (c.window > 0) c.window else df.slots;
        // Vulkan k_df_attn keeps a fixed shared tile (smem 0); the CUDA twin stages scores
        // in extern shared memory sized nk_max*4, so only Vulkan may pass 0.
        const nk_max = @min(p - @min(p, df.lo), win) + B;
        const attn_smem: u32 = if (hal.vulkan()) 0 else @intCast(nk_max * 4);
        for (df.w.layers, 0..) |*l, li| {
            const v = d.vecs[6 * li ..][0..6];
            try d.norm(d.x, v[0], d.hn, B, H, c.eps);
            try gpu.mmDev(l.conv_a, B, d.hn, d.dyn);
            try d.convSide(c, d.hn, v[4], 0, d.hc, false);
            try gpu.mmDevEach(&.{ l.q, l.k, l.v }, B, d.hc, &.{ d.q, d.kb, d.vb });
            try d.norm(d.q, v[2], d.q, B * c.heads, c.head_dim, c.eps);
            try d.norm(d.kb, v[3], d.kb, B * c.kv_heads, c.head_dim, c.eps);
            try d.ropeRows(d.q, B, c.heads, c.head_dim, qd, p, c.theta);
            try d.ropeRows(d.kb, B, c.kv_heads, c.head_dim, kvd, p, c.theta);
            {
                var pq = d.q;
                var pkb = d.kb;
                var pvb = d.vb;
                var pkr: Ptr = d.kr + li * df.slots * kvd * 4;
                var pvr: Ptr = d.vr + li * df.slots * kvd * 4;
                var po = d.ao;
                var nh: u32 = @intCast(c.heads);
                var nkv: u32 = @intCast(c.kv_heads);
                var hd: u32 = @intCast(c.head_dim);
                var pp: u32 = @intCast(p);
                var lo: u32 = @intCast(df.lo);
                var sl: u32 = @intCast(df.slots);
                var w: u32 = @intCast(win);
                var bb: u32 = @intCast(B);
                var causal: u32 = @intFromBool(c.causal);
                var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(c.head_dim)));
                var pa = [_]?*anyopaque{ &pq, &pkb, &pvb, &pkr, &pvr, &po, &nh, &nkv, &hd, &pp, &lo, &sl, &w, &bb, &causal, &scale };
                try gpu.launch(d.k.attn, .{ @intCast(B), @intCast(c.heads), 1 }, .{ @intCast(c.head_dim), 1, 1 }, attn_smem, &pa);
            }
            try gpu.mmDev(l.o, B, d.ao, d.ob);
            try d.convSide(c, d.ob, v[4], 1, d.x, true);
            try d.norm(d.x, v[1], d.hn, B, H, c.eps);
            try gpu.mmDev(l.conv_f, B, d.hn, d.dyn);
            try d.convSide(c, d.hn, v[5], 0, d.hc, false);
            try gpu.mmDevEach(&.{ l.gate, l.up }, B, d.hc, &.{ d.gb, d.ub });
            {
                var pg = d.gb;
                var pu = d.ub;
                var n: u32 = @intCast(B * c.inter);
                var ps = [_]?*anyopaque{ &pg, &pu, &n };
                try gpu.launch(d.k.silu, grid(B * c.inter), .{ 256, 1, 1 }, 0, &ps);
            }
            try gpu.mmDev(l.down, B, d.gb, d.ob);
            try d.convSide(c, d.ob, v[5], 1, d.x, true);
        }
        try d.norm(d.x, d.vecs[6 * L + 1], d.hn, B, H, c.eps);
        const B1 = B - 1;
        const K = c.top_k;
        const rows1: Ptr = d.hn + H * 4;
        try gpu.mmDev(df.lm_head, B1, rows1, d.logits);
        {
            var px = d.logits;
            var V: u32 = @intCast(c.vocab);
            var kk: u32 = @intCast(K);
            var pv = d.out;
            var pi: Ptr = d.out + B1 * nb * K * 4;
            var pt = [_]?*anyopaque{ &px, &V, &kk, &pv, &pi };
            try gpu.launch(d.k.topk, .{ nb, @intCast(B1), 1 }, .{ 256, 1, 1 }, 0, &pt);
        }
        const gate_at = 2 * B1 * nb * K;
        try gpu.mmDev(df.w.sel, B1, rows1, d.out + gate_at * 4);
        try gpu.get(d.host_out, d.out);
        // each row's K best of its nb chunks' K
        const vals = d.host_out[0 .. B1 * nb * K];
        const ids: []const u32 = @ptrCast(d.host_out[B1 * nb * K ..][0 .. B1 * nb * K]);
        for (0..B1) |s| {
            var best: [max_top_k]u32 = undefined; // indices into the row's nb * K
            const rv = vals[s * nb * K ..][0 .. nb * K];
            const ri = ids[s * nb * K ..][0 .. nb * K];
            var n: usize = 0;
            for (rv, ri, 0..) |val, id, j| {
                if (id == 0xffffffff) continue;
                const better = struct {
                    fn f(v1: f32, ia: u32, v2: f32, ib: u32) bool {
                        return v1 > v2 or (v1 == v2 and ia < ib);
                    }
                }.f;
                if (n == K and !better(val, id, rv[best[n - 1]], ri[best[n - 1]])) continue;
                var k = if (n < K) n else n - 1;
                while (k > 0 and better(val, id, rv[best[k - 1]], ri[best[k - 1]])) : (k -= 1) best[k] = best[k - 1];
                best[k] = @intCast(j);
                if (n < K) n += 1;
            }
            if (n < K) return error.DFlashTopK;
            for (0..K) |k| {
                df.heads.cand[s * K + k] = ri[best[k]];
                df.heads.unary[s * K + k] = rv[best[k]];
            }
        }
        @memcpy(df.heads.gate, d.host_out[gate_at..][0 .. B1 * c.rank]);
    }
};
