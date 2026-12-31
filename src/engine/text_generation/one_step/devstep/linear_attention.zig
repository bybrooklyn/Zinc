//! Linear attention (GDN) in a step.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
const hal = @import("../../../hardware/hal.zig");
const devstep = @import("../devstep.zig");
const gdn_seq_max = devstep.gdn_seq_max;
const gdnRowsShape = devstep.gdnRowsShape;
const gdn_rows_threads = devstep.gdn_rows_threads;
const Ptr = devstep.Ptr;
const GdnDev = devstep.GdnDev;
pub const Dev = devstep.Dev;
pub const off = Dev.off;
pub const grid = Dev.grid;

pub fn freeChunk(d: *Dev) void {
    for ([_]*Ptr{ &d.c_raw, &d.c_z, &d.c_a, &d.c_b, &d.c_o, &d.c_qkv }) |p| {
        if (p.* != 0) d.gpu.freeDev(p.*);
        p.* = 0;
    }
    d.cap = 0;
}

/// Prefill's GDN recurrence for one layer on the GPU from host projections: they go up
/// with the layer's state, the tokens run, the head outputs and the state come back.
pub fn gdnChunk(d: *Dev, c: anytype, li: usize, gs: anytype, n: usize, raw: []const f32, z: []const f32, a: []const f32, b: []const f32, o: []f32) !void {
    const vd = c.num_v_heads * c.v_head_dim;
    const nv = c.num_v_heads;
    const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
    try d.gpu.segEnd();
    const graphs = d.gpu.graphs_on;
    d.gpu.graphs_on = false; // the launch count varies with the chunk
    defer d.gpu.graphs_on = graphs;
    try d.ensureChunk(c, n);
    try d.gpu.put(d.c_raw, raw[0 .. n * cd]);
    try d.gpu.put(d.c_z, z[0 .. n * vd]);
    try d.gpu.put(d.c_a, a[0 .. n * nv]);
    try d.gpu.put(d.c_b, b[0 .. n * nv]);
    try d.gdnRun(c, li, gs, n, d.c_raw, d.c_z, d.c_a, d.c_b, d.c_o, d.c_qkv);
    try d.gpu.get(o[0 .. n * vd], d.c_o);
}

pub fn ensureChunk(d: *Dev, c: anytype, n: usize) !void {
    if (n <= d.cap) return;
    const vd = c.num_v_heads * c.v_head_dim;
    const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
    // alloc-before-free: the new set first (contents are scratch); on failure
    // drop the old set and fail, so pointers are never left freed-but-set.
    var nb: [6]Ptr = @splat(0);
    const sz = [_]usize{ cd, vd, c.num_v_heads, c.num_v_heads, vd, cd };
    for (&nb, sz) |*p, s| p.* = d.gpu.allocFor(.prefill, n * s) catch |e| {
        hal.noteGrowFail("devstep.ensureChunk", n * s * 4, e);
        for (nb) |q| if (q != 0) d.gpu.freeDev(q);
        d.freeChunk();
        return e;
    };
    d.freeChunk();
    d.c_raw = nb[0];
    d.c_z = nb[1];
    d.c_a = nb[2];
    d.c_b = nb[3];
    d.c_o = nb[4];
    d.c_qkv = nb[5];
    d.cap = n;
}

/// The GDN recurrence over n tokens whose projections are in VRAM (raw, z, a, b are
/// [n][...]); writes the head outputs to o [n][vd]. The layer's state goes up from gs
/// first and comes back after.
pub fn gdnRun(d: *Dev, c: anytype, li: usize, gs: anytype, n: usize, raw: Ptr, zp: Ptr, ap: Ptr, bp: Ptr, op: Ptr, qkv: Ptr) !void {
    const nk = c.num_k_heads;
    const dk = c.k_head_dim;
    const nv = c.num_v_heads;
    const dv = c.v_head_dim;
    const key_dim = nk * dk;
    const vd = nv * dv;
    const cd = 2 * key_dim + vd;
    const gd = d.gdn[li].?;
    if (d.kn == null) d.kn = .{ try d.gpu.func("k_gdn_conv_n"), try d.gpu.func("k_l2norm_n"), try d.gpu.func("k_gdn_head_n") };
    const kn = d.kn.?;
    if (!d.gdn_on_dev) {
        try d.gpu.put(gd.s, gs.s);
        try d.gpu.put(gd.hist, gs.hist);
    }
    // Vulkan's row kernels sum in another order than the step's: a round's rows (and a cut
    // back's kept ones) go through the step's, one by one
    if (d.step_rows and n >= 1 and headShape(c)) {
        const z = off(d.raw, cd);
        const a = off(z, vd);
        for (0..n) |t| {
            try d.gpu.copy(d.raw, off(raw, t * cd), cd);
            try d.gpu.copy(z, off(zp, t * vd), vd);
            try d.gpu.copy(a, off(ap, t * nv), nv);
            try d.gpu.copy(off(a, nv), off(bp, t * nv), nv);
            try convHead(d, c, gd, off(op, t * vd), 0, 0);
        }
        if (!d.gdn_on_dev) {
            try d.gpu.get(gs.s, gd.s);
            try d.gpu.get(gs.hist, gd.hist);
        }
        return;
    }
    // small n (a round's rows, a kept prefix at any n): one fused launch, the state
    // read and written once; a tree commit (gdn_regs) takes it at any n so its
    // arithmetic is the pass's (gdn_tree.run), as the register kernel's was.
    if (n >= 1 and (n <= gdn_seq_max or d.gdn_regs) and gdnRowsShape(c)) {
        if (d.krows == null) d.krows = try d.gpu.func("k_gdn_conv_head_rowsn");
        var s = gd.s;
        var rawp = raw;
        var conv = gd.conv;
        var hist = gd.hist;
        var zz = zp;
        var aa = ap;
        var bb = bp;
        var aexp = gd.a_exp;
        var dtb = gd.dt_bias;
        var nw = gd.norm;
        var oo = op;
        var snap: Ptr = 0;
        var cntp = d.cnt;
        var Ku: u32 = @intCast(c.conv_kernel);
        var repu: u32 = @intCast(nv / nk);
        var nn: u32 = @intCast(n);
        var eps: f32 = c.rms_norm_eps;
        var gsl: u32 = if (c.gate_act == .silu) 1 else 0;
        var qs: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
        var inplace: u64 = std.math.maxInt(u64);
        var pr = [_]?*anyopaque{ &s, &rawp, &conv, &hist, &cntp, &zz, &aa, &bb, &aexp, &dtb, &nw, &oo, &snap, &Ku, &repu, &nn, &eps, &gsl, &qs, &inplace };
        try d.gpu.launch(d.krows.?, .{ @intCast(nv), 1, 1 }, .{ gdn_rows_threads, 1, 1 }, 0, &pr);
        if (!d.gdn_on_dev) {
            try d.gpu.get(gs.s, gd.s);
            try d.gpu.get(gs.hist, gd.hist);
        }
        return;
    }
    // three launches for the whole chunk: conv, the q/k norms, the recurrence
    var rawp = raw;
    var conv = gd.conv;
    var hist = gd.hist;
    var qkvp = qkv;
    var cdu: u32 = @intCast(cd);
    var K: u32 = @intCast(c.conv_kernel);
    var nn: u32 = @intCast(n);
    const conv2d_on = n > 64 and !hal.metal and d.gdn_conv2d_on and !d.k_gdn_conv2d_off;
    if (conv2d_on and d.k_gdn_conv2d == null) {
        const f0 = d.gpu.func("k_gdn_conv_n2d") catch null;
        const f1 = d.gpu.func("k_gdn_hist_n") catch null;
        if (f0 != null and f1 != null) d.k_gdn_conv2d = .{ f0.?, f1.? } else d.k_gdn_conv2d_off = true;
    }
    if (conv2d_on and d.k_gdn_conv2d != null) {
        const c2 = d.k_gdn_conv2d.?;
        var p1 = [_]?*anyopaque{ &rawp, &conv, &hist, &qkvp, &cdu, &K, &nn };
        try d.gpu.launch(c2[0], .{ @intCast((cd + 255) / 256), @intCast((n + 63) / 64), 1 }, .{ 256, 1, 1 }, 0, &p1);
        var ph = [_]?*anyopaque{ &rawp, &hist, &cdu, &K, &nn };
        try d.gpu.launch(c2[1], grid(cd), .{ 256, 1, 1 }, 0, &ph);
    } else {
        var p1 = [_]?*anyopaque{ &rawp, &conv, &hist, &qkvp, &cdu, &K, &nn };
        try d.gpu.launch(kn[0], grid(cd), .{ 256, 1, 1 }, 0, &p1);
    }
    var dku: u32 = @intCast(dk);
    var qs: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
    var one: f32 = 1.0;
    var nku: u32 = @intCast(nk);
    const nb: u32 = @intCast(@min(1024, std.mem.alignForward(usize, dk, 32)));
    var kp = off(qkv, key_dim);
    var pq = [_]?*anyopaque{ &qkvp, &dku, &qs, &nku, &cdu };
    try d.gpu.launch(kn[1], .{ @intCast(n * nk), 1, 1 }, .{ nb, 1, 1 }, 0, &pq);
    var pk = [_]?*anyopaque{ &kp, &dku, &one, &nku, &cdu };
    try d.gpu.launch(kn[1], .{ @intCast(n * nk), 1, 1 }, .{ nb, 1, 1 }, 0, &pk);
    var s = gd.s;
    var kd: u32 = @intCast(key_dim);
    var zz = zp;
    var aa = ap;
    var bb = bp;
    var aexp = gd.a_exp;
    var dtb = gd.dt_bias;
    var nw = gd.norm;
    var oo = op;
    var dvu: u32 = @intCast(dv);
    var rep: u32 = @intCast(nv / nk);
    var eps: f32 = c.rms_norm_eps;
    var gsl: u32 = if (c.gate_act == .silu) 1 else 0;
    var nvu: u32 = @intCast(nv);
    var ph = [_]?*anyopaque{ &s, &qkvp, &cdu, &kd, &zz, &aa, &bb, &aexp, &dtb, &nw, &oo, &dku, &dvu, &rep, &eps, &gsl, &nvu, &nn };
    const hb: u32 = @intCast(std.mem.alignForward(usize, dv, 32));
    if (dk == 128 and dv == 128 and n > gdn_seq_max and !devstep.gdn_seq and !d.gdn_regs and !hal.metal) { // chunkwise: prep, state, out (no MSL twins)
        const nch: u32 = @intCast((n + 63) / 64);
        try d.gdnScratch(nv, n);
        if (d.kc == null) {
            // TF32 (3-MMA, not bit-exact) is opt-in: the default stays the FP32 chunkwise kernels (PR75 review: lossy defaults need a KL check)
            const use_tc = !@import("../../../hardware/gpu.zig").tc_off and if (libc.getenv("ZINC_GDN_TC")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
            const tc = if (use_tc) blk: {
                if (hal.vulkan()) {
                    const p = d.gpu.func("k_gdn_prep_tc") catch break :blk null;
                    const st_f = d.gpu.func("k_gdn_state_tc") catch break :blk null;
                    const o_f = d.gpu.func("k_gdn_out_tc") catch break :blk null;
                    d.kc_st_120 = false;
                    break :blk [3]hal.Func{ p, st_f, o_f };
                }
                const p = try d.gpu.func80("k_gdn_prep_tc80") orelse break :blk null;
                const st120 = try d.gpu.func120("k_gdn_state_tc120");
                const st_f = st120 orelse (try d.gpu.func80("k_gdn_state_tc80") orelse break :blk null);
                const o_f = try d.gpu.func80("k_gdn_out_tc80") orelse break :blk null;
                d.kc_st_120 = st120 != null;
                break :blk [3]hal.Func{ p, st_f, o_f };
            } else null;
            d.kc = tc orelse .{ try d.gpu.func("k_gdn_prep"), try d.gpu.func("k_gdn_state"), try d.gpu.func("k_gdn_out") };
        }
        const kc = d.kc.?;
        var scr = d.scr;
        var pp = [_]?*anyopaque{ &qkvp, &cdu, &kd, &aa, &bb, &aexp, &dtb, &scr, &rep, &nvu, &nn };
        try d.gpu.launch(kc[0], .{ @intCast(nv), nch, 1 }, .{ 256, 1, 1 }, 0, &pp);
        var ps = [_]?*anyopaque{ &s, &qkvp, &cdu, &kd, &scr, &oo, &rep, &nvu, &nn };
        try d.gpu.launch(kc[1], .{ @intCast(nv), 4, 1 }, .{ 256, 1, 1 }, if (d.kc_st_120) 41472 else 0, &ps);
        var po = [_]?*anyopaque{ &qkvp, &cdu, &kd, &zz, &nw, &scr, &oo, &rep, &nvu, &eps, &gsl, &nn };
        try d.gpu.launch(kc[2], .{ @intCast(nv), nch, 1 }, .{ 256, 1, 1 }, 0, &po);
    } else if (dk == 128 and dv <= 128) { // the state in registers (the real model's shape)
        if (d.k128 == null) d.k128 = try d.gpu.func("k_gdn_head_n128");
        try d.gpu.launch(d.k128.?, .{ @intCast(nv), 1, 1 }, .{ if (hal.vulkan()) 512 else 128, 1, 1 }, 0, &ph); // (Vulkan: head1n's 512)
    } else try d.gpu.launch(kn[2], .{ @intCast(nv), 1, 1 }, .{ hb, 1, 1 }, @intCast(2 * dk * 4), &ph);
    if (!d.gdn_on_dev) {
        try d.gpu.get(gs.s, gd.s);
        try d.gpu.get(gs.hist, gd.hist);
    }
}

/// State-only GDN commit over n kept tokens (verify_dev.keep): skips q/o/z/normw/o_all
/// when dk == 128 and dv <= 128, matching gdnRun's state to the bit. The k norm runs
/// as gdnRun's launch, not k_gdn_keep_n128's inline copy (rounds differently on sm_61).
pub fn gdnKeep(d: *Dev, c: anytype, li: usize, gs: anytype, n: usize, raw: Ptr, zp: Ptr, ap: Ptr, bp: Ptr, op: Ptr, qkv: Ptr) !void {
    const nk = c.num_k_heads;
    const dk = c.k_head_dim;
    const nv = c.num_v_heads;
    const dv = c.v_head_dim;
    // the fused rows kernel's commit at any n: the state is the pass's (gdn_tree.run) to the
    // bit, which the 128-long sequential k_gdn_keep_n128 sums are not
    if (n >= 1 and d.gdn_on_dev and gdnRowsShape(c)) {
        const was = d.gdn_regs;
        d.gdn_regs = true;
        defer d.gdn_regs = was;
        return d.gdnRun(c, li, gs, n, raw, zp, ap, bp, op, qkv);
    }
    if (hal.metal or hal.vulkan() or dk != 128 or dv > 128 or !d.gdn_on_dev or (!d.gdn_regs and !devstep.gdn_seq and n > gdn_seq_max)) return d.gdnRun(c, li, gs, n, raw, zp, ap, bp, op, qkv);
    const key_dim = nk * dk;
    const cd = 2 * key_dim + nv * dv;
    const gd = d.gdn[li].?;
    if (d.kn == null) d.kn = .{ try d.gpu.func("k_gdn_conv_n"), try d.gpu.func("k_l2norm_n"), try d.gpu.func("k_gdn_head_n") };
    if (d.k_gdn_keep == null) d.k_gdn_keep = try d.gpu.func("k_gdn_keep_n128");
    var rawp = raw;
    var conv = gd.conv;
    var hist = gd.hist;
    var qkvp = qkv;
    var cdu: u32 = @intCast(cd);
    var K: u32 = @intCast(c.conv_kernel);
    var nn: u32 = @intCast(n);
    var p1 = [_]?*anyopaque{ &rawp, &conv, &hist, &qkvp, &cdu, &K, &nn };
    try d.gpu.launch(d.kn.?[0], grid(cd), .{ 256, 1, 1 }, 0, &p1);
    // k_l2norm_n on k alone, as gdnRun (k_gdn_keep_n128 reads the normalized k)
    var dku: u32 = @intCast(dk);
    var one: f32 = 1.0;
    var nku: u32 = @intCast(nk);
    var kp = off(qkv, key_dim);
    var pkq = [_]?*anyopaque{ &kp, &dku, &one, &nku, &cdu };
    try d.gpu.launch(d.kn.?[1], .{ @intCast(n * nk), 1, 1 }, .{ 128, 1, 1 }, 0, &pkq);
    var s = gd.s;
    var kd: u32 = @intCast(key_dim);
    var aa = ap;
    var bb = bp;
    var aexp = gd.a_exp;
    var dtb = gd.dt_bias;
    var dvu: u32 = @intCast(dv);
    var rep: u32 = @intCast(nv / nk);
    var nvu: u32 = @intCast(nv);
    var pk = [_]?*anyopaque{ &s, &qkvp, &cdu, &kd, &aa, &bb, &aexp, &dtb, &dvu, &rep, &nvu, &nn };
    try d.gpu.launch(d.k_gdn_keep.?, .{ @intCast(nv * 2), 1, 1 }, .{ 64, 1, 1 }, 0, &pk);
}

pub fn gdnLayer(d: *Dev, c: anytype, g: anytype, gd: GdnDev) !void {
    try d.gpu.mvDevMany(&.{ g.qkv, g.z, g.a, g.b }, d.xl, d.raw);
    try d.gdnCore(c, gd);
    try d.gpu.mvDev(g.out, d.o, d.y);
}

fn headShape(c: anytype) bool {
    return c.k_head_dim == 128 and c.v_head_dim == 128 and c.conv_kernel <= 8 and c.num_k_heads <= 64;
}

/// k_gdn_conv_head1n over the token in d.raw: its output in o, and o's int8 copy (xq 0: none).
fn convHead(d: *Dev, c: anytype, gd: GdnDev, o: Ptr, xq: Ptr, xs: Ptr) !void {
    const nk = c.num_k_heads;
    const dk = c.k_head_dim;
    const nv = c.num_v_heads;
    const key_dim = nk * dk;
    const cd = 2 * key_dim + nv * c.v_head_dim;
    var p = [_]Ptr{ gd.s, d.raw, gd.conv, gd.hist, d.cnt, gd.a_exp, gd.dt_bias, gd.norm, o, xq, xs };
    var u = [_]u32{ @intCast(cd), @intCast(key_dim), @intCast(c.conv_kernel), @intCast(nv / nk) };
    var eps: f32 = c.rms_norm_eps;
    var gsl: u32 = if (c.gate_act == .silu) 1 else 0;
    var qs: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
    var pc: [18]?*anyopaque = undefined;
    for (&p, 0..) |*x, i| pc[i] = x;
    for (&u, 11..) |*x, i| pc[i] = x;
    pc[15] = &eps;
    pc[16] = &gsl;
    pc[17] = &qs;
    return d.gpu.launch(d.k.conv_head, .{ @intCast(nv), 1, 1 }, .{ if (hal.vulkan()) @as(u32, 512) else 256, 1, 1 }, 0, &pc);
}

/// The GDN layer between its projections (d.raw: qkv | z | a | b) and the out projection:
/// conv, head and d.o's int8 copy, one launch for dk = dv = 128.
pub fn gdnCore(d: *Dev, c: anytype, gd: GdnDev) !void {
    const nk = c.num_k_heads;
    const dk = c.k_head_dim;
    const nv = c.num_v_heads;
    const dv = c.v_head_dim;
    const key_dim = nk * dk;
    const vd = nv * dv;
    const cd = 2 * key_dim + vd;
    var raw = d.raw;
    if (headShape(c) and !devstep.no_fuse) {
        const sl = try d.gpu.slotFor(d.o, vd);
        return convHead(d, c, gd, d.o, if (sl) |x| x.xq else 0, if (sl) |x| x.xs else 0);
    }
    var conv = gd.conv;
    var hist = gd.hist;
    var qkv = d.qkv;
    var cdu: u32 = @intCast(cd);
    var K: u32 = @intCast(c.conv_kernel);
    var p1 = [_]?*anyopaque{ &raw, &conv, &hist, &qkv, &cdu, &K };
    try d.gpu.launch(d.k.conv, grid(cd), .{ 256, 1, 1 }, 0, &p1);
    var qp = d.qkv;
    var kp = off(d.qkv, key_dim);
    var dku: u32 = @intCast(dk);
    var qs: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
    var one: f32 = 1.0;
    const nb: u32 = @intCast(@min(1024, std.mem.alignForward(usize, dk, 32)));
    const fused = dk == 128 and dv == 128; // norms inside the head kernel
    if (!fused) {
        var pq = [_]?*anyopaque{ &qp, &dku, &qs };
        try d.gpu.launch(d.k.l2, .{ @intCast(nk), 1, 1 }, .{ nb, 1, 1 }, 0, &pq);
        var pk = [_]?*anyopaque{ &kp, &dku, &one };
        try d.gpu.launch(d.k.l2, .{ @intCast(nk), 1, 1 }, .{ nb, 1, 1 }, 0, &pk);
    }
    var s = gd.s;
    var vp = off(d.qkv, 2 * key_dim);
    var z = d.z;
    var a = d.ga;
    var b = d.gb;
    var aexp = gd.a_exp;
    var dtb = gd.dt_bias;
    var nw = gd.norm;
    var o = d.o;
    var dvu: u32 = @intCast(dv);
    var rep: u32 = @intCast(nv / nk);
    var eps: f32 = c.rms_norm_eps;
    var gs: u32 = if (c.gate_act == .silu) 1 else 0;
    var ph = [_]?*anyopaque{ &s, &qp, &kp, &vp, &z, &a, &b, &aexp, &dtb, &nw, &o, &dku, &dvu, &rep, &eps, &gs };
    const hb: u32 = @intCast(std.mem.alignForward(usize, dv, 32));
    if (fused) {
        var phn = [_]?*anyopaque{ &s, &qp, &kp, &vp, &z, &a, &b, &aexp, &dtb, &nw, &o, &dku, &dvu, &rep, &eps, &gs, &qs };
        try d.gpu.launch(d.k.head1n, .{ @intCast(nv), 1, 1 }, .{ 512, 1, 1 }, 0, &phn);
    } else try d.gpu.launch(d.k.head, .{ @intCast(nv), 1, 1 }, .{ hb, 1, 1 }, @intCast(2 * dk * 4), &ph);
    try d.gpu.quantX(d.o, vd);
}
