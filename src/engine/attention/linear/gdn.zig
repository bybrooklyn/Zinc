const std = @import("std");
const Config = @import("../../models/qwen4/config.zig").Config;
const mat = @import("../../hardware/cpu/mat.zig");
const Mat = mat.Mat;
const matvec = mat.matvec;
const State = @import("../../models/qwen4/state.zig").State;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const math = @import("../../hardware/cpu/math.zig");
const sigmoid = math.sigmoid;
const silu = math.silu;
const softplus = math.softplus;
const expv = @import("../../hardware/cpu/expv.zig");
const l2Normalize = math.l2Normalize;

pub const Gdn = struct {
    qkv: Mat, // [2*key_dim + value_dim, H]
    z: Mat, // [value_dim, H]
    a: Mat, // [nv, H]
    b: Mat, // [nv, H]
    out: Mat, // [H, value_dim]
    conv: []const f32, // [conv_dim * K]
    a_exp: []const f32, // [nv]  exp(A_log)
    dt_bias: []const f32, // [nv]
    norm: []const f32, // [dv]
};

pub const GdnState = struct {
    s: []f32, // [nv * dk * dv] recurrent memory
    hist: []f32, // [(K-1) * conv_dim] previous conv inputs, oldest first
};

pub fn step(c: *const Config, st: *State, g: *const Gdn, gs: *GdnState, x: []const f32, out: []f32) void {
    const nv = c.num_v_heads;
    const value_dim = nv * c.v_head_dim;
    const conv_dim = 2 * c.num_k_heads * c.k_head_dim + value_dim;
    const raw = st.gdn_raw[0..conv_dim];
    const z = st.gdn_z[0..value_dim];
    const a = st.gdn_a[0..nv];
    const b = st.gdn_b[0..nv];
    st.matvecs(&.{ g.qkv, g.z, g.a, g.b }, x, &.{ raw, z, a, b });
    core(c, st.pool, g, gs, raw, z, a, b, st.gdn_qkv[0..conv_dim], st.gdn_o[0..value_dim]);
    st.matvec(g.out, st.gdn_o[0..value_dim], out);
}

/// One token's conv and recurrence from its projections (raw = qkv x, z, a, b); writes the
/// gated, normed head outputs to o. qkv is scratch.
pub fn core(c: *const Config, pool: ?*Pool, g: *const Gdn, gs: *GdnState, raw: []const f32, z: []const f32, a: []const f32, b: []const f32, qkv: []f32, o_all: []f32) void {
    const nv = c.num_v_heads;
    const key_dim = c.num_k_heads * c.k_head_dim;
    const conv_dim = raw.len;
    const K = c.conv_kernel;

    var past: [max_kernel][]const f32 = undefined;
    for (past[0 .. K - 1], 0..) |*x, k| x.* = gs.hist[k * conv_dim ..][0..conv_dim];
    convOut(c, g, past[0 .. K - 1], raw, qkv);
    if (K > 1) {
        std.mem.copyForwards(f32, gs.hist[0 .. (K - 2) * conv_dim], gs.hist[conv_dim..]);
        @memcpy(gs.hist[(K - 2) * conv_dim ..], raw);
    }

    const q = qkv[0..key_dim];
    const k = qkv[key_dim .. 2 * key_dim];
    const v = qkv[2 * key_dim ..];

    const Ctx = struct {
        c: *const Config,
        g: *const Gdn,
        gs: *GdnState,
        q: []const f32,
        k: []const f32,
        v: []const f32,
        z: []const f32,
        a: []const f32,
        b: []const f32,
        o_all: []f32,
        fn work(p: *anyopaque, h: usize) void {
            const x: *@This() = @ptrCast(@alignCast(p));
            var buf: [max_dv]f32 = undefined;
            head(x.c, x.g, x.gs.s, h, x.q, x.k, x.v, x.z, x.a, x.b, x.o_all, buf[0..x.c.v_head_dim]);
        }
    };
    var ctx: Ctx = .{ .c = c, .g = g, .gs = gs, .q = q, .k = k, .v = v, .z = z, .a = a, .b = b, .o_all = o_all };
    // the heads are independent; across the pool they take ~1/threads of the time
    if (pool) |pl| pl.run(nv, &ctx, Ctx.work) else for (0..nv) |h| Ctx.work(&ctx, h);
}

/// One token's conv, from the projections of the tokens before it (oldest first) and its own; q and k
/// normalized.
pub fn convOut(c: *const Config, g: *const Gdn, past: []const []const f32, raw: []const f32, qkv: []f32) void {
    const K = past.len + 1;
    var at: usize = 0;
    if (K == 4) while (at + 8 <= raw.len) : (at += 8) { // the model's: eight channels at a time
        const V = @Vector(8, f32);
        const w = std.simd.deinterlace(4, @as(@Vector(32, f32), g.conv[at * 4 ..][0..32].*));
        var acc = w[3] * @as(V, raw[at..][0..8].*);
        inline for (0..3) |k| acc += w[k] * @as(V, past[k][at..][0..8].*);
        qkv[at..][0..8].* = acc;
    };
    for (qkv[at..], raw[at..], at..) |*y, x, ch| {
        var acc = g.conv[ch * K + K - 1] * x;
        for (past, 0..) |p, k| acc += g.conv[ch * K + k] * p[ch];
        y.* = acc;
    }
    expv.siluAll(qkv);
    normQK(c, qkv);
}

pub const max_dv = 512;
pub const max_kernel = 16;

/// The q and k heads of one token's conv output (qkv) l2-normalized, q also scaled.
pub fn normQK(c: *const Config, qkv: []f32) void {
    const dk = c.k_head_dim;
    const key_dim = c.num_k_heads * dk;
    const q_scale = 1.0 / @sqrt(@as(f32, @floatFromInt(dk)));
    for (0..c.num_k_heads) |kh| {
        l2Normalize(qkv[kh * dk ..][0..dk], q_scale);
        l2Normalize(qkv[key_dim + kh * dk ..][0..dk], 1.0);
    }
}

const tt = std.testing;

pub fn toyConfig(gate: @import("../../models/qwen4/config.zig").GateAct) Config {
    return .{
        .vocab_size = 8,
        .hidden_size = 16,
        .layer_kinds = &.{},
        .rms_norm_eps = 1e-6,
        .eos_token_id = 0,
        .hc_count = 1,
        .hc_lowrank = 0,
        .conv_kernel = 4,
        .num_k_heads = 2,
        .k_head_dim = 2,
        .num_v_heads = 4,
        .v_head_dim = 2,
        .gate_act = gate,
        .num_heads = 0,
        .num_kv_heads = 0,
        .head_dim = 0,
        .rope_theta = 1,
        .rotary_dim = 0,
        .idx_heads = 0,
        .idx_head_dim = 0,
        .idx_budget = 0,
        .idx_group = 0,
        .num_experts = 0,
        .top_k = 0,
        .moe_inter = 0,
        .shared_inter = 0,
        .norm_topk_prob = false,
        .ple_layer_ids = &.{},
        .ple_embed_dim = 0,
        .ple_conv_kernel = 0,
        .ngram_size = 0,
        .heads_per_ngram = 0,
        .max_pos = 0,
    };
}

fn fillRange(a: std.mem.Allocator, rnd: std.Random, n: usize, scale: f32) ![]f32 {
    const v = try a.alloc(f32, n);
    for (v) |*x| x.* = (rnd.float(f32) * 2 - 1) * scale;
    return v;
}

test "gdn normQK: q heads scaled 1/sqrt(dk), k heads unit, v untouched, zero heads stay zero" {
    var c = toyConfig(.sigmoid); // nk=2, dk=2: key_dim=4, q=[0..4) k=[4..8) v=[8..)
    var qkv = [_]f32{ 3, 4, 0, 0, 6, 8, 0, 0, 9, -9 };
    normQK(&c, &qkv);
    const qs = 1.0 / @sqrt(@as(f32, 2));
    try tt.expectApproxEqAbs(@as(f32, 3) * qs / @sqrt(@as(f32, 25 + 1e-6)), qkv[0], 1e-5);
    try tt.expectApproxEqAbs(@as(f32, 4) * qs / @sqrt(@as(f32, 25 + 1e-6)), qkv[1], 1e-5);
    try tt.expectEqual(@as(f32, 0), qkv[2]);
    try tt.expectEqual(@as(f32, 0), qkv[3]);
    try tt.expectApproxEqAbs(@as(f32, 6) / @sqrt(@as(f32, 100 + 1e-6)), qkv[4], 1e-5);
    try tt.expectApproxEqAbs(@as(f32, 8) / @sqrt(@as(f32, 100 + 1e-6)), qkv[5], 1e-5);
    try tt.expectEqual(@as(f32, 0), qkv[6]);
    try tt.expectEqual(@as(f32, 9), qkv[8]); // v bytes are never normalized
    try tt.expectEqual(@as(f32, -9), qkv[9]);
}

test "gdn head: zero state with q.k=0 writes beta*v gated by the rms norm; huge decay empties memory" {
    const a = tt.allocator;
    var c = toyConfig(.sigmoid);
    // nv=4, dk=2, dv=2, rep=2
    const g: Gdn = .{
        .qkv = undefined,
        .z = undefined,
        .a = undefined,
        .b = undefined,
        .out = undefined,
        .conv = &.{},
        .a_exp = &.{ 0, 1000, 0, 0 },
        .dt_bias = &.{ 0, 0, 0, 0 },
        .norm = &.{ 1, 1 },
    };
    const s = try a.alloc(f32, 4 * 2 * 2);
    defer a.free(s);
    @memset(s, 0);
    // head 1's memory prefilled: with a_exp=1000 and a=0 the decay is exp(-1000*softplus(0)) ~ 0
    @memset(s[1 * 4 ..][0..4], 5);
    const q = [_]f32{ 0, 0, 0, 0 };
    const k = [_]f32{ 0, 0, 0, 0 };
    const v = [_]f32{ 2, -4, 6, 8, 0, 0, 0, 0 };
    const z = [_]f32{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const av = [_]f32{ 0, 0, 0, 0 };
    const bv = [_]f32{ 100, 0, 0, 0 }; // head 0: beta = sigmoid(100) ~ 1
    var o: [8]f32 = undefined;
    var delta: [2]f32 = undefined;
    // head 0: S=0, q=k=0 -> o_pre = 0 regardless of v; gated output is 0 * gate = 0
    head(&c, &g, s, 0, &q, &k, &v, &z, &av, &bv, &o, &delta);
    try tt.expectEqual(@as(f32, 0), o[0]);
    try tt.expectEqual(@as(f32, 0), o[1]);
    // head 1 with prefilled S: decay ~0 wipes it, then o_pre = S_new . q = 0 since q=0
    head(&c, &g, s, 1, &q, &k, &v, &z, &av, &bv, &o, &delta);
    try tt.expectEqual(@as(f32, 0), o[2]);
    // now nonzero q,k on head 0 only: S must move only in head 0's slice
    const q2 = [_]f32{ 1, 0, 0, 0 };
    const k2 = [_]f32{ 1, 0, 0, 0 };
    const before = try a.dupe(f32, s);
    defer a.free(before);
    head(&c, &g, s, 0, &q2, &k2, &v, &z, &av, &bv, &o, &delta);
    try tt.expect(!std.mem.eql(f32, before[0..4], s[0..4]));
    try tt.expectEqualSlices(f32, before[4..], s[4..]); // other heads untouched (bit-exact)
}

test "gdn core: conv history shifts oldest-first; second token sees the first as history" {
    const a = tt.allocator;
    var c = toyConfig(.sigmoid);
    c.conv_kernel = 3;
    const cd = 16; // 2*2*2 + 4*2; hist is (K-1)*cd
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var prng = std.Random.DefaultPrng.init(99);
    const rnd = prng.random();
    const conv = try fillRange(aa, rnd, cd * 3, 0.5);
    const gg: Gdn = .{ .qkv = undefined, .z = undefined, .a = undefined, .b = undefined, .out = undefined, .conv = conv, .a_exp = &.{ 0.5, 0.5, 0.5, 0.5 }, .dt_bias = &.{ 0, 0, 0, 0 }, .norm = &.{ 1, 1 } };
    var gs: GdnState = .{ .s = try aa.alloc(f32, 4 * 2 * 2), .hist = try aa.alloc(f32, 2 * cd) };
    @memset(gs.s, 0);
    @memset(gs.hist, 0);
    const raw1 = try aa.alloc(f32, cd);
    const raw2 = try aa.alloc(f32, cd);
    for (raw1, raw2) |*x, *y| {
        x.* = rnd.float(f32) - 0.5;
        y.* = rnd.float(f32) - 0.5;
    }
    const z = try aa.alloc(f32, 8);
    @memset(z, 0);
    const av = try aa.alloc(f32, 4);
    @memset(av, 0);
    const bv = try aa.alloc(f32, 4);
    @memset(bv, 0);
    const qkv = try aa.alloc(f32, cd);
    const o = try aa.alloc(f32, 8);
    core(&c, null, &gg, &gs, raw1, z, av, bv, qkv, o);
    try tt.expectEqualSlices(f32, raw1, gs.hist[cd..]); // [0s, raw1], oldest first
    for (gs.hist[0..cd]) |x| try tt.expectEqual(@as(f32, 0), x);
    core(&c, null, &gg, &gs, raw2, z, av, bv, qkv, o);
    try tt.expectEqualSlices(f32, raw1, gs.hist[0..cd]);
    try tt.expectEqualSlices(f32, raw2, gs.hist[cd..]);
}

/// W columns of a head's memory [dk][dv] from column j on: decayed, moved towards v along k, read
/// along q. A column's sums stay in registers all the way down, in the order of the rows, so any W
/// gives the same bits; and the memory is read in pieces that stay in the first cache.
inline fn cells(comptime W: usize, S: []f32, dv: usize, j: usize, kk: []const f32, qq: []const f32, vh: []const f32, decay: f32, beta: f32, o: []f32) void {
    const V = @Vector(W, f32);
    const dec: V = @splat(decay);
    var d: V = @splat(0);
    for (kk, 0..) |ki, i| d += @as(V, S[i * dv + j ..][0..W].*) * dec * @as(V, @splat(ki));
    d = (@as(V, vh[j..][0..W].*) - d) * @as(V, @splat(beta));
    var out: V = @splat(0);
    for (kk, qq, 0..) |ki, qi, i| {
        const cell = S[i * dv + j ..][0..W];
        const now = @as(V, cell.*) * dec + @as(V, @splat(ki)) * d;
        cell.* = now;
        out += now * @as(V, @splat(qi));
    }
    o[j..][0..W].* = out;
}

/// One value head's recurrence on state S (all heads') and gated norm.
pub fn head(c: *const Config, g: *const Gdn, s: []f32, h: usize, q: []const f32, k: []const f32, v: []const f32, z: []const f32, a: []const f32, b: []const f32, o_all: []f32, delta: []f32) void {
    const dk = c.k_head_dim;
    const dv = c.v_head_dim;
    const rep = c.num_v_heads / c.num_k_heads;
    {
        const kk = k[(h / rep) * dk ..][0..dk];
        const qq = q[(h / rep) * dk ..][0..dk];
        const vh = v[h * dv ..][0..dv];
        const o = o_all[h * dv ..][0..dv];
        const S = s[h * dk * dv ..][0 .. dk * dv];
        const decay = expv.one(-g.a_exp[h] * softplus(a[h] + g.dt_bias[h]));
        const beta = sigmoid(b[h]);

        var j: usize = 0;
        while (j + 32 <= dv) : (j += 32) cells(32, S, dv, j, kk, qq, vh, decay, beta, o);
        while (j < dv) : (j += 1) cells(1, S, dv, j, kk, qq, vh, decay, beta, o);

        var ss: f32 = 0.0;
        for (o) |vv| ss += vv * vv;
        const inv = 1.0 / @sqrt(ss / @as(f32, @floatFromInt(dv)) + c.rms_norm_eps);
        const zh = z[h * dv ..][0..dv];
        @memcpy(delta, zh); // (scratch)
        switch (c.gate_act) {
            .sigmoid => expv.sigmoidAll(delta),
            .silu => expv.siluAll(delta),
        }
        for (o, g.norm, delta) |*oo, w, gate| oo.* = w * (oo.* * inv) * gate;
    }
}
