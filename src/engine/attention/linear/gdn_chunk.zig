//! gdn.core for a prompt's tokens at once, to the bit: the conv of each token reads the projections
//! of the few before it, so the tokens go over the pool; then each head takes its tokens one after
//! the other on one thread, its memory in that thread's cache. Token by token the pool was called
//! once a token and layer, 150,000 times for 5,000 tokens, each time for a few microseconds of work
//! on heads that another thread had last.
const std = @import("std");
const gdn = @import("gdn.zig");
const Config = @import("../../models/qwen4/config.zig").Config;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;

/// Tokens between two waits: the conv outputs of so many are kept.
pub const block = 64;

const Job = struct {
    c: *const Config,
    g: *const gdn.Gdn,
    gs: *gdn.GdnState,
    raw: []const f32, // [n][cd]
    z: []const f32,
    a: []const f32,
    b: []const f32,
    o: []f32,
    qkv: []f32, // [block][cd]
    cd: usize,
    from: usize = 0, // the block's first token
    n: usize = 0, // its tokens

    fn conv(p: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        const K = j.c.conv_kernel;
        const t = j.from + i;
        var past: [gdn.max_kernel][]const f32 = undefined; // oldest first
        for (past[0 .. K - 1], 0..) |*x, k| {
            const back = K - 1 - k; // tokens before t
            x.* = if (t >= back) j.raw[(t - back) * j.cd ..][0..j.cd] else j.gs.hist[(t + k) * j.cd ..][0..j.cd];
        }
        gdn.convOut(j.c, j.g, past[0 .. K - 1], j.raw[t * j.cd ..][0..j.cd], j.qkv[i * j.cd ..][0..j.cd]);
    }

    fn head(p: *anyopaque, h: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        const c = j.c;
        const nv = c.num_v_heads;
        const vd = nv * c.v_head_dim;
        const kd = c.num_k_heads * c.k_head_dim;
        var buf: [gdn.max_dv]f32 = undefined;
        for (0..j.n) |i| {
            const t = j.from + i;
            const q = j.qkv[i * j.cd ..][0..j.cd];
            gdn.head(c, j.g, j.gs.s, h, q[0..kd], q[kd .. 2 * kd], q[2 * kd ..], j.z[t * vd ..][0..vd], j.a[t * nv ..][0..nv], j.b[t * nv ..][0..nv], j.o[t * vd ..][0..vd], buf[0..c.v_head_dim]);
        }
    }
};

/// The n tokens of raw, z, a and b ([n][...]) through g from gs on, which moves; the heads' outputs
/// into o. False: nothing done (no memory for it, or nothing to win), gdn.core takes them.
pub fn core(c: *const Config, pool: ?*Pool, g: *const gdn.Gdn, gs: *gdn.GdnState, n: usize, raw: []const f32, z: []const f32, a: []const f32, b: []const f32, o: []f32) bool {
    const pl = pool orelse return false;
    const K = c.conv_kernel;
    if (n < 4 or K < 1 or K > gdn.max_kernel) return false;
    const cd = 2 * c.num_k_heads * c.k_head_dim + c.num_v_heads * c.v_head_dim;
    const bytes = pl.room(@min(n, block) * cd * @sizeOf(f32)) orelse return false;
    var j: Job = .{ .c = c, .g = g, .gs = gs, .raw = raw, .z = z, .a = a, .b = b, .o = o, .qkv = @ptrCast(bytes), .cd = cd };
    while (j.from < n) : (j.from += j.n) {
        j.n = @min(block, n - j.from);
        pl.run(j.n, &j, Job.conv);
        pl.run(c.num_v_heads, &j, Job.head);
    }
    // the history: the last K - 1 projections, oldest first
    const keep = K - 1;
    if (n >= keep) {
        @memcpy(gs.hist[0 .. keep * cd], raw[(n - keep) * cd ..][0 .. keep * cd]);
    } else {
        std.mem.copyForwards(f32, gs.hist[0 .. (keep - n) * cd], gs.hist[n * cd ..][0 .. (keep - n) * cd]);
        @memcpy(gs.hist[(keep - n) * cd ..][0 .. n * cd], raw[0 .. n * cd]);
    }
    return true;
}

/// gdn.core as it is written down: a number after the other.
fn plain(c: *const Config, g: *const gdn.Gdn, gs: *gdn.GdnState, raw: []const f32, z: []const f32, a: []const f32, b: []const f32, qkv: []f32, o_all: []f32) void {
    const math = @import("../../hardware/cpu/math.zig");
    const K = c.conv_kernel;
    const cd = raw.len;
    for (qkv, raw, 0..) |*y, x, ch| {
        var acc = g.conv[ch * K + K - 1] * x;
        for (0..K - 1) |k| acc += g.conv[ch * K + k] * gs.hist[k * cd + ch];
        y.* = math.silu(acc);
    }
    if (K > 1) {
        std.mem.copyForwards(f32, gs.hist[0 .. (K - 2) * cd], gs.hist[cd..]);
        @memcpy(gs.hist[(K - 2) * cd ..], raw);
    }
    gdn.normQK(c, qkv);
    const dk = c.k_head_dim;
    const dv = c.v_head_dim;
    const kd = c.num_k_heads * dk;
    for (0..c.num_v_heads) |h| {
        const kh = h / (c.num_v_heads / c.num_k_heads);
        const S = gs.s[h * dk * dv ..][0 .. dk * dv];
        const decay = @import("../../hardware/cpu/expv.zig").one(-g.a_exp[h] * math.softplus(a[h] + g.dt_bias[h]));
        const o = o_all[h * dv ..][0..dv];
        for (0..dv) |j| {
            var d: f32 = 0;
            for (0..dk) |i| {
                S[i * dv + j] *= decay;
                d += S[i * dv + j] * qkv[kd + kh * dk + i];
            }
            d = (qkv[2 * kd + h * dv + j] - d) * math.sigmoid(b[h]);
            o[j] = 0;
            for (0..dk) |i| {
                S[i * dv + j] += qkv[kd + kh * dk + i] * d;
                o[j] += S[i * dv + j] * qkv[kh * dk + i];
            }
        }
        var ss: f32 = 0;
        for (o) |v| ss += v * v;
        const inv = 1.0 / @sqrt(ss / @as(f32, @floatFromInt(dv)) + c.rms_norm_eps);
        for (o, g.norm, z[h * dv ..][0..dv]) |*v, w, zz| v.* = w * (v.* * inv) * (if (c.gate_act == .silu) math.silu(zz) else math.sigmoid(zz));
    }
}

test "gdn chunk: a prompt's tokens at once, and a reply's one by one, are the plain loops to the bit, state and outputs" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const al = ar.allocator();
    const pool = try Pool.create(t.allocator, t.io, 4);
    defer pool.destroy();
    var r = std.Random.DefaultPrng.init(3);
    for ([_]usize{ 1, 2, 4, 6 }) |kernel| for ([_]usize{ 4, 5, block, 2 * block + 7 }) |n| {
        var c = gdn.toyConfig(if (n == 5) .silu else .sigmoid);
        c.conv_kernel = kernel;
        c.k_head_dim = 12;
        c.v_head_dim = 70; // (two pieces of 32 columns and a rest)
        const nv = c.num_v_heads;
        const vd = nv * c.v_head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        const f = struct {
            fn f(a: std.mem.Allocator, rnd: std.Random, k: usize) ![]f32 {
                const x = try a.alloc(f32, k);
                for (x) |*v| v.* = rnd.floatNorm(f32);
                return x;
            }
        }.f;
        const rnd = r.random();
        const g: gdn.Gdn = .{ .qkv = undefined, .z = undefined, .a = undefined, .b = undefined, .out = undefined, .conv = try f(al, rnd, cd * kernel), .a_exp = &.{ 0.5, 0.1, 2, 0.01 }, .dt_bias = &.{ 0, -1, 1, 0 }, .norm = try f(al, rnd, c.v_head_dim) };
        const raw = try f(al, rnd, n * cd);
        const z = try f(al, rnd, n * vd);
        const a = try f(al, rnd, n * nv);
        const b = try f(al, rnd, n * nv);
        var one: gdn.GdnState = .{ .s = try f(al, rnd, nv * c.k_head_dim * c.v_head_dim), .hist = try f(al, rnd, (kernel - 1) * cd) };
        var all: gdn.GdnState = .{ .s = try al.dupe(f32, one.s), .hist = try al.dupe(f32, one.hist) };
        var it: gdn.GdnState = .{ .s = try al.dupe(f32, one.s), .hist = try al.dupe(f32, one.hist) };
        const o0 = try al.alloc(f32, n * vd);
        const o1 = try al.alloc(f32, n * vd);
        const o2 = try al.alloc(f32, n * vd);
        const qkv = try al.alloc(f32, cd);
        for (0..n) |i| plain(&c, &g, &it, raw[i * cd ..][0..cd], z[i * vd ..][0..vd], a[i * nv ..][0..nv], b[i * nv ..][0..nv], qkv, o0[i * vd ..][0..vd]);
        for (0..n) |i| gdn.core(&c, pool, &g, &one, raw[i * cd ..][0..cd], z[i * vd ..][0..vd], a[i * nv ..][0..nv], b[i * nv ..][0..nv], qkv, o1[i * vd ..][0..vd]);
        try t.expect(core(&c, pool, &g, &all, n, raw, z, a, b, o2));
        for ([_]gdn.GdnState{ one, all }, [_][]const f32{ o1, o2 }) |s, o| {
            try t.expectEqualSlices(f32, o0, o);
            try t.expectEqualSlices(f32, it.s, s.s);
            try t.expectEqualSlices(f32, it.hist, s.hist);
        }
    };
}
