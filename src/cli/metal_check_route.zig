//! `zn metal-check`'s routing, fused and expert lines: the kernels of fused.metal, gdn.metal and
//! experts.metal against the CPU engine's own functions. A tolerance of 0 is a promise: routing
//! and the experts give the CPU's bits, so which side runs a layer changes no token.
const std = @import("std");
const mc = @import("metal_check.zig");
const Ctx = mc.Ctx;
const up = mc.up;
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const hyper = @import("../engine/hyper.zig");
const gdn = @import("../engine/gdn.zig");
const math = @import("../engine/math.zig");
const moe = @import("../engine/moe.zig");
const bpx = @import("../engine/bpx.zig");
const rot = @import("../engine/rot.zig");
const xmat = @import("../engine/xmat.zig");
const groups = @import("../engine/xwrap.zig").groups;
const kern = @import("../cpu/kern.zig");
const Config = @import("../engine/config.zig").Config;

fn grid(n: usize) [3]u32 {
    return .{ @intCast((n + 255) / 256), 1, 1 };
}
/// A simdgroup a 64, 256 threads.
fn grid64(n: usize) [3]u32 {
    return .{ @intCast((n / 64 + 7) / 8), 1, 1 };
}

fn floats(c: *Ctx, comptime T: type, v: []const T) ![]f32 {
    const f = try c.a.alloc(f32, v.len);
    for (f, v) |*o, x| o.* = @floatFromInt(x);
    return f;
}

/// An output buffer of n floats, full of NaN.
fn fresh(c: *Ctx, n: usize) !hal.DevPtr {
    const d = try B.alloc(n * 4);
    try c.poison(d, n * 4);
    return d;
}

/// The int8 copy a fused kernel left of its floats v: k_quant_x's of those floats, exactly.
fn int8(c: *Ctx, name: []const u8, v: []const f32, xq: hal.DevPtr, xs: hal.DevPtr) !void {
    const want = try c.a.alloc(f32, v.len);
    const scales = try c.a.alloc(f32, v.len / 64);
    for (scales, 0..) |*s, g| {
        var m: f32 = 0;
        for (v[g * 64 ..][0..64]) |x| m = @max(m, @abs(x));
        s.* = m / 127.0;
        const inv: f32 = if (m > 0) 127.0 / m else 0;
        for (want[g * 64 ..][0..64], v[g * 64 ..][0..64]) |*o, x| o.* = roundEven(x * inv);
    }
    var buf: [64]u8 = undefined;
    try c.report(try std.fmt.bufPrint(&buf, "{s} int8", .{name}), want, try floats(c, i8, try c.down(i8, xq, v.len)), 0);
    try c.report(try std.fmt.bufPrint(&buf, "{s} scales", .{name}), scales, try c.down(f32, xs, scales.len), 0);
}

fn roundEven(x: f32) f32 {
    const t = @trunc(x);
    const d = @abs(x - t);
    if (d < 0.5 or (d == 0.5 and @rem(t, 2) == 0)) return t;
    return t + std.math.copysign(@as(f32, 1), x);
}

test "roundEven: ties go to the even number" {
    for ([_][2]f32{ .{ 0.5, 0 }, .{ 1.5, 2 }, .{ 2.5, 2 }, .{ -1.5, -2 }, .{ -2.5, -2 }, .{ 2.4, 2 }, .{ -2.6, -3 }, .{ 7, 7 } }) |p|
        try std.testing.expectEqual(p[1], roundEven(p[0]));
}

/// k_route against moe.route: the same experts, the same weights to the bit.
pub fn route(c: *Ctx) !void {
    var cfg: Config = undefined;
    const cases = [_]struct { e: usize, k: usize, norm: bool, spread: f32, ties: bool }{
        .{ .e = 256, .k = 8, .norm = true, .spread = 3, .ties = false },
        .{ .e = 256, .k = 8, .norm = false, .spread = 3, .ties = false },
        .{ .e = 256, .k = 8, .norm = true, .spread = 40, .ties = true },
        .{ .e = 60, .k = 3, .norm = false, .spread = 1, .ties = true },
        .{ .e = 8, .k = 8, .norm = true, .spread = 1, .ties = false },
    };
    for (cases) |x| for (0..8) |_| {
        const l = try c.randf(x.e);
        for (l) |*v| v.* = if (x.ties) @round(v.* * 2) * x.spread / 2 else v.* * x.spread;
        cfg.norm_topk_prob = x.norm;
        const sel = try c.a.alloc(u32, x.k);
        const wts = try c.a.alloc(f32, x.k);
        moe.route(&cfg, l, sel, wts);
        const dt = try fresh(c, 1 + x.k);
        const dw = try fresh(c, x.k);
        try c.run("k_route", .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, .{ try up(f32, l), @as(u32, @intCast(x.e)), @as(u32, @intCast(x.k)), @as(u32, @intFromBool(x.norm)), dt, dw });
        const tb = try c.down(u32, dt, 1 + x.k);
        var name: [48]u8 = undefined;
        const what = try std.fmt.bufPrint(&name, "k_route {d}/{d}{s}{s}", .{ x.k, x.e, if (x.norm) "" else " all", if (x.ties) " ties" else "" });
        const list = try c.a.alloc(u32, 1 + x.k);
        list[0] = @intCast(x.k);
        @memcpy(list[1..], sel);
        const same = std.mem.eql(u32, list, tb);
        const got = try c.down(f32, dw, x.k);
        if (!same) {
            try c.out.print("  chose {any}, the CPU {any}\n", .{ tb, list });
            got[0] = std.math.nan(f32);
        }
        try c.report(what, wts, got, 0);
    };
}

/// The norms and activations that leave their int8 copy too.
pub fn fused(c: *Ctx) !void {
    const H = 256;
    const hc = 4;
    const N = hc * H;
    const eps: f32 = 1e-6;
    const x = try c.randf(N);
    const w = try c.randf(N);
    const want = try c.a.alloc(f32, N);
    const xq = try B.alloc(N);
    const xs = try B.alloc(N / 64 * 4);
    math.groupRms(x, w, H, eps, want);
    const dout = try fresh(c, N);
    try c.run("k_group_rms_q", .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, .{ try up(f32, x), try up(f32, w), dout, xq, xs, @as(u32, H), eps, @as(u32, hc), @as(u32, 0) });
    var got = try c.down(f32, dout, N);
    try c.report("k_group_rms_q", want, got, 1e-5);
    try int8(c, "k_group_rms_q", got, xq, xs);

    // the end of a block and the next norm: with the shared expert, and without
    const y = try c.randf(H);
    const shy = try c.randf(H);
    const scale = [_]f32{0.3};
    const raw = try c.randf(hc);
    const inj = try c.a.dupe(f32, raw);
    hyper.injectAct(hc, inj);
    const sum = try c.a.alloc(f32, H);
    for (sum, y, shy) |*o, a, b| o.* = a + math.sigmoid(scale[0]) * b;
    for ([_]bool{ true, false }) |moe_end| {
        const streams = try c.randf(N);
        const ds = try up(f32, streams);
        const ds2 = try up(f32, streams);
        hyper.inject(streams, if (moe_end) sum else y, inj);
        math.groupRms(streams, w, H, eps, want);
        try c.poison(dout, N * 4);
        const none: hal.DevPtr = 0;
        const dy = try up(f32, y);
        const dshy = if (moe_end) try up(f32, shy) else none;
        const dsc = if (moe_end) try up(f32, &scale) else none;
        const draw = try up(f32, raw);
        try c.run("k_add_rms_q", .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, .{ ds, dy, dshy, dsc, draw, try up(f32, w), dout, xq, xs, @as(u32, H), eps, @as(u32, hc), @as(u32, 0) });
        got = try c.down(f32, dout, N);
        try c.report(if (moe_end) "k_add_rms_q moe" else "k_add_rms_q", want, got, 1e-5);
        try c.report("k_add_rms_q streams", streams, try c.down(f32, ds, N), 1e-5);
        try int8(c, "k_add_rms_q", got, xq, xs);
        if (moe_end) {
            try c.run("k_moe_out", grid(N), .{ 256, 1, 1 }, 0, .{ ds2, dy, dshy, dsc, draw, @as(u32, H), @as(u32, hc) });
            try c.report("k_moe_out", streams, try c.down(f32, ds2, N), 1e-5);
        } else {
            try c.run("k_inject_raw", grid(N), .{ 256, 1, 1 }, 0, .{ ds2, dy, draw, @as(u32, H), @as(u32, hc) });
            try c.report("k_inject_raw", streams, try c.down(f32, ds2, N), 1e-5);
        }
    }

    const rank = try c.randf(H);
    const dr = try up(f32, rank);
    try c.run("k_rank_act_q", grid64(H), .{ 256, 1, 1 }, 0, .{ dr, xq, xs, @as(u32, H), @as(f32, 1.0 / @as(f32, hc)) });
    hyper.rankAct(hc, rank);
    got = try c.down(f32, dr, H);
    try c.report("k_rank_act_q", rank, got, 1e-5);
    try int8(c, "k_rank_act_q", got, xq, xs);

    const gate = try c.randf(N);
    try c.poison(dout, N * 4);
    try c.run("k_mix_q", grid64(H), .{ 256, 1, 1 }, 0, .{ try up(f32, x), try up(f32, gate), dout, xq, xs, @as(u32, H), @as(u32, hc) });
    hyper.mix(H, hc, x, gate, want[0..H]);
    got = try c.down(f32, dout, H);
    try c.report("k_mix_q", want[0..H], got, 1e-5);
    try int8(c, "k_mix_q", got, xq, xs);

    const g = try c.randf(512);
    const u = try c.randf(512);
    const dg = try up(f32, g);
    try c.run("k_silu_mul_q", grid64(512), .{ 256, 1, 1 }, 0, .{ dg, try up(f32, u), xq, xs, @as(u32, 512) });
    for (g, u) |*a, b| a.* = math.silu(a.*) * b;
    got = try c.down(f32, dg, 512);
    try c.report("k_silu_mul_q", g, got, 1e-5);
    try int8(c, "k_silu_mul_q", got, xq, xs);

    const df = try fresh(c, 300);
    try c.run("k_fetch", grid(300), .{ 256, 1, 1 }, 0, .{ try up(f32, x[0..300]), df, @as(u32, 300) });
    try c.report("k_fetch", x[0..300], try c.down(f32, df, 300), 0);
}

const dk = 128;
/// A GDN layer of random weights and state, and what the CPU makes of its tokens.
const Gdn = struct {
    const nk = 2;
    const nv = 4;
    const K = 4;
    const kd = nk * dk;
    cfg: Config,
    g: gdn.Gdn,
    gs: gdn.GdnState,
    dv: usize,

    fn init(c: *Ctx, dv: usize) !Gdn {
        var x: Gdn = undefined;
        x.dv = dv;
        x.cfg.num_k_heads = nk;
        x.cfg.k_head_dim = dk;
        x.cfg.num_v_heads = nv;
        x.cfg.v_head_dim = dv;
        x.cfg.conv_kernel = K;
        x.cfg.rms_norm_eps = 1e-6;
        x.cfg.gate_act = .silu;
        const aexp = try c.randf(nv);
        for (aexp) |*v| v.* = @abs(v.*) * 0.5;
        x.g = .{ .qkv = undefined, .z = undefined, .a = undefined, .b = undefined, .out = undefined, .conv = try c.randf(x.cd() * K), .a_exp = aexp, .dt_bias = try c.randf(nv), .norm = try c.randf(dv) };
        const s = try c.randf(nv * dk * dv);
        for (s) |*v| v.* *= 0.05;
        x.gs = .{ .s = s, .hist = try c.randf((K - 1) * x.cd()) };
        return x;
    }
    fn cd(x: *const Gdn) usize {
        return 2 * kd + nv * x.dv;
    }
};

/// Decode's fused head: k_gdn_conv_head1n (with and without the int8 copy) twice in a row, so the
/// history it shifts is the one it reads; k_gdn_head1(n) on the CPU's conv output.
pub fn gdnFused(c: *Ctx) !void {
    var x = try Gdn.init(c, 128);
    const nv = Gdn.nv;
    const kd = Gdn.kd;
    const cd = x.cd();
    const vd = nv * 128;
    const qs = 1.0 / @sqrt(@as(f32, dk));
    const ds = try up(f32, x.gs.s);
    const ds1 = try up(f32, x.gs.s);
    const ds2 = try up(f32, x.gs.s);
    const dh = try up(f32, x.gs.hist);
    const dcnt = try up(u32, &@as([Gdn.nk]u32, @splat(0)));
    const dconv = try up(f32, x.g.conv);
    const da = try up(f32, x.g.a_exp);
    const dt = try up(f32, x.g.dt_bias);
    const dn = try up(f32, x.g.norm);
    const xq = try B.alloc(vd);
    const xs = try B.alloc(vd / 64 * 4);
    const o = try c.a.alloc(f32, vd);
    const qkv = try c.a.alloc(f32, cd);
    const u32x4 = .{ @as(u32, @intCast(cd)), @as(u32, kd), @as(u32, Gdn.K), @as(u32, nv / Gdn.nk) };
    for (0..2) |step| {
        const raw = try c.randf(cd + vd + 2 * nv); // qkv | z | a | b
        const z = raw[cd..][0..vd];
        const a = raw[cd + vd ..][0..nv];
        const b = raw[cd + vd + nv ..][0..nv];
        gdn.core(&x.cfg, null, &x.g, &x.gs, raw[0..cd], z, a, b, qkv, o);
        const do_ = try fresh(c, vd);
        const none: hal.DevPtr = 0;
        const q8: [2]hal.DevPtr = if (step == 0) .{ none, none } else .{ xq, xs };
        try c.run("k_gdn_conv_head1n", .{ nv, 1, 1 }, .{ 256, 1, 1 }, 0, .{ ds, try up(f32, raw), dconv, dh, dcnt, da, dt, dn, do_, q8[0], q8[1] } ++ u32x4 ++ .{ @as(f32, 1e-6), @as(u32, 1), @as(f32, qs) });
        const got = try c.down(f32, do_, vd);
        try c.report("k_gdn_conv_head1n", o, got, 1e-4);
        try c.report("  its state", x.gs.s, try c.down(f32, ds, x.gs.s.len), 1e-4);
        try c.report("  its history", x.gs.hist, try c.down(f32, dh, x.gs.hist.len), 0);
        try c.report("  its counters", &.{ 0, 0 }, try floats(c, u32, try c.down(u32, dcnt, Gdn.nk)), 0);
        if (step == 1) try int8(c, "k_gdn_conv_head1n", got, xq, xs);
        if (step == 1) continue;
        // qkv holds the normalized q and k: head1 as it is; head1n normalizes again (q by its
        // scale: |q| = qs, |k| = 1 already)
        const dq = try up(f32, qkv);
        const head = .{ dq, dq + kd * 4, dq + 2 * kd * 4, try up(f32, z), try up(f32, a), try up(f32, b), da, dt, dn, do_, @as(u32, dk), @as(u32, 128), @as(u32, nv / Gdn.nk), @as(f32, 1e-6), @as(u32, 1) };
        try c.poison(do_, vd * 4);
        try c.run("k_gdn_head1", .{ nv, 1, 1 }, .{ 512, 1, 1 }, 0, .{ds1} ++ head);
        try c.report("k_gdn_head1", o, try c.down(f32, do_, vd), 1e-4);
        try c.report("  its state", x.gs.s, try c.down(f32, ds1, x.gs.s.len), 1e-4);
        try c.poison(do_, vd * 4);
        try c.run("k_gdn_head1n", .{ nv, 1, 1 }, .{ 512, 1, 1 }, 0, .{ds2} ++ head ++ .{@as(f32, qs)});
        try c.report("k_gdn_head1n", o, try c.down(f32, do_, vd), 1e-4);
        try c.report("  its state", x.gs.s, try c.down(f32, ds2, x.gs.s.len), 1e-4);
    }
}

/// The recurrence over 5 tokens in three launches: k_gdn_conv_n, k_l2norm_n, k_gdn_head_n(128).
pub fn gdnTokens(c: *Ctx) !void {
    const n = 5;
    const nv = Gdn.nv;
    const kd = Gdn.kd;
    for ([_]usize{ 128, 64 }) |dv| for ([_][*:0]const u8{ "k_gdn_head_n", "k_gdn_head_n128" }) |head| {
        var x = try Gdn.init(c, dv);
        const cd = x.cd();
        const vd = nv * dv;
        const raw = try c.randf(n * cd);
        const z = try c.randf(n * vd);
        const a = try c.randf(n * nv);
        const b = try c.randf(n * nv);
        const ds = try up(f32, x.gs.s);
        const dh = try up(f32, x.gs.hist);
        const o = try c.a.alloc(f32, n * vd);
        const qkv = try c.a.alloc(f32, n * cd);
        for (0..n) |t| gdn.core(&x.cfg, null, &x.g, &x.gs, raw[t * cd ..][0..cd], z[t * vd ..][0..vd], a[t * nv ..][0..nv], b[t * nv ..][0..nv], qkv[t * cd ..][0..cd], o[t * vd ..][0..vd]);
        const dq = try fresh(c, n * cd);
        const cdu: u32 = @intCast(cd);
        try c.run("k_gdn_conv_n", grid(cd), .{ 256, 1, 1 }, 0, .{ try up(f32, raw), try up(f32, x.g.conv), dh, dq, cdu, @as(u32, Gdn.K), @as(u32, n) });
        try c.report("k_gdn_conv_n history", x.gs.hist, try c.down(f32, dh, x.gs.hist.len), 0);
        const l2 = [_]struct { at: usize, scale: f32 }{ .{ .at = 0, .scale = 1.0 / @sqrt(@as(f32, dk)) }, .{ .at = kd, .scale = 1 } };
        for (l2) |s| try c.run("k_l2norm_n", .{ n * Gdn.nk, 1, 1 }, .{ dk, 1, 1 }, 0, .{ dq + s.at * 4, @as(u32, dk), s.scale, @as(u32, Gdn.nk), cdu });
        try c.report("k_gdn_conv_n + k_l2norm_n", qkv, try c.down(f32, dq, n * cd), 1e-5);
        const do_ = try fresh(c, n * vd);
        const whole = std.mem.endsWith(u8, std.mem.span(head), "128");
        try c.run(head, .{ nv, 1, 1 }, .{ if (whole) 128 else @intCast(dv), 1, 1 }, if (whole) 0 else 2 * dk * 4, .{ ds, dq, cdu, @as(u32, kd), try up(f32, z), try up(f32, a), try up(f32, b), try up(f32, x.g.a_exp), try up(f32, x.g.dt_bias), try up(f32, x.g.norm), do_, @as(u32, dk), @as(u32, @intCast(dv)), @as(u32, nv / Gdn.nk), @as(f32, 1e-6), @as(u32, 1), @as(u32, nv), @as(u32, n) });
        try c.report(std.mem.span(head), o, try c.down(f32, do_, n * vd), 1e-4);
        try c.report("  its state", x.gs.s, try c.down(f32, ds, x.gs.s.len), 1e-4);
    };
}

/// x as the CPU's experts take it: int8, sums and scales.
const Act = struct {
    aq: []i8,
    sum: []i32,
    as: []f32,
    fn of(c: *Ctx, x: []const f32) !Act {
        const n = bpx.actGroups(x.len);
        const a: Act = .{ .aq = try c.a.alloc(i8, n * bpx.ag), .sum = try c.a.alloc(i32, n), .as = try c.a.alloc(f32, n) };
        kern.scalar.act(x.ptr, x.len, a.aq.ptr, a.sum.ptr, a.as.ptr);
        return a;
    }
};

/// The experts' activations: k_xe_quant, k_xe_act and their rotated twins, and k_xe_sum.
pub fn acts(c: *Ctx) !void {
    const H = 512;
    const x = try c.randf(H);
    x[3] = 40; // one group with a large scale, one with none
    @memset(x[128..192], 0);
    x[200] = 0.5; // ties: with 127 as the group's largest, x.5 lies between two codes
    x[201] = 127;
    x[202] = -2.5;
    for (x[203..256]) |*v| v.* = @round(v.* * 4) + 0.5;
    const xq = try B.alloc(H);
    const xs = try B.alloc(H / 64 * 4);
    var a = try Act.of(c, x);
    try c.run("k_xe_quant", grid64(H), .{ 256, 1, 1 }, 0, .{ try up(f32, x), xq, xs, @as(u32, H) });
    try c.report("k_xe_quant int8", try floats(c, i8, a.aq), try floats(c, i8, try c.down(i8, xq, H)), 0);
    try c.report("k_xe_quant scales", a.as, try c.down(f32, xs, a.as.len), 0);

    const seed: u32 = 0x1234_5678;
    const signs = try c.a.alloc(f32, H);
    rot.fillSigns(seed, signs);
    const k = 1 / @sqrt(@as(f32, H));
    const turned = try c.a.dupe(f32, x);
    rot.apply(signs, turned);
    a = try Act.of(c, turned);
    for (a.as) |*s| s.* *= k;
    try c.run("k_xe_rot_x", .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, .{ try up(f32, x), xq, xs, @as(u32, H), seed });
    try c.report("k_xe_rot_x int8", try floats(c, i8, a.aq), try floats(c, i8, try c.down(i8, xq, H)), 0);
    try c.report("k_xe_rot_x scales", a.as, try c.down(f32, xs, a.as.len), 0);

    // two experts of three places: the third's buffers stay as they are
    const I = 512;
    const n = 2;
    const gu = try c.randf(3 * 2 * I);
    for (gu) |*v| v.* *= 4;
    const want = [2][]f32{ try c.a.alloc(f32, 3 * I), try c.a.alloc(f32, 3 * I / 64) };
    const dgu = try up(f32, gu);
    const cnt = try up(u32, &.{n});
    const aq = try B.alloc(3 * I);
    const as = try B.alloc(3 * I / 64 * 4);
    for ([_]bool{ false, true }) |rotated| {
        try c.poison(aq, 3 * I);
        try c.poison(as, 3 * I / 64 * 4);
        for (want) |w| @memset(w, -1); // 0xFF as int8; the scales' place 3 is left out below
        for (0..n) |i| {
            const h = try c.a.alloc(f32, I);
            for (h, gu[i * 2 * I ..][0..I], gu[i * 2 * I + I ..][0..I]) |*v, g, u| v.* = math.siluX(g) * u;
            if (rotated) rot.apply(signs, h);
            const q = try Act.of(c, h);
            if (rotated) for (q.as) |*s| {
                s.* *= k;
            };
            @memcpy(want[0][i * I ..][0..I], try floats(c, i8, q.aq));
            @memcpy(want[1][i * I / 64 ..][0 .. I / 64], q.as);
        }
        if (rotated)
            try c.run("k_xe_act_rot", .{ 3, 1, 1 }, .{ I / 2, 1, 1 }, 0, .{ dgu, cnt, aq, as, @as(u32, I), seed })
        else
            try c.run("k_xe_act", .{ (I / 64 + 7) / 8, 3, 1 }, .{ 256, 1, 1 }, 0, .{ dgu, cnt, aq, as, @as(u32, I) });
        try c.report(if (rotated) "k_xe_act_rot int8" else "k_xe_act int8", want[0], try floats(c, i8, try c.down(i8, aq, 3 * I)), 0);
        try c.report(if (rotated) "k_xe_act_rot scales" else "k_xe_act scales", want[1][0 .. n * I / 64], (try c.down(f32, as, 3 * I / 64))[0 .. n * I / 64], 0);
    }

    // the weighted sum in routing order: the experts as they lie, then a list that mixes in a CPU row
    const yk = try c.randf(3 * H);
    const yc = try c.randf(2 * H);
    const w = try c.randf(3);
    const y = try c.a.alloc(f32, H);
    const dy = try fresh(c, H);
    const none: hal.DevPtr = 0;
    const dyk = try up(f32, yk);
    const dw = try up(f32, w);
    for (y, 0..) |*o, j| {
        o.* = 0;
        for (0..n) |i| o.* += w[i] * yk[i * H + j];
    }
    try c.run("k_xe_sum", grid(H), .{ 256, 1, 1 }, 0, .{ dyk, none, none, dw, cnt, dy, @as(u32, H) });
    try c.report("k_xe_sum", y, try c.down(f32, dy, H), 0);
    for (y, 0..) |*o, j| o.* = ((0 + w[0] * yk[2 * H + j]) + w[1] * yc[H + j]) + w[2] * yk[j];
    try c.run("k_xe_sum", grid(H), .{ 256, 1, 1 }, 0, .{ dyk, try up(f32, yc), try up(u32, &.{ 3, 2, 0x8000_0001, 0 }), dw, cnt, dy, @as(u32, H) });
    try c.report("k_xe_sum listed", y, try c.down(f32, dy, H), 0);
}

/// k_mx_sel in every format and in the shapes experts have, over host memory wrapped in place:
/// 3 experts, 2 of 4 places filled, each with activations of its own; and one shared input.
pub fn experts(c: *Ctx) !void {
    const E = 3;
    for (xmat.Kind.all) |k| for ([_][2]usize{ .{ 64, 2048 }, .{ 136, 512 }, .{ 40, 1024 }, .{ 24, 128 }, .{ 16, 4096 } }) |shape| {
        const rows, const cols = shape;
        const ng = cols / 128;
        const na = cols / 64;
        const eb = rows / 8 * ng * k.tileBytes();
        const es = rows / 8 * ng * 8;
        const len = std.mem.alignForward(usize, E * (eb + 2 * es), 16384);
        const host = try c.a.alignedAlloc(u8, .fromByteUnits(16384), len);
        c.rnd.bytes(host);
        if (k == .q8) for (host) |*b| {
            b.* = @min(b.*, 254); // (its codes end there)
        };
        const sc: [*]u16 = @ptrCast(@alignCast(host.ptr + E * eb));
        for (sc[0 .. E * es]) |*v| v.* = @bitCast(@as(f16, @floatCast((0.01 + c.rnd.float(f32) * 0.01) * @as(f32, if (c.rnd.boolean()) 1 else -1))));
        if (!B.hostRegister(host)) return error.HostRegisterFailed;
        defer B.hostUnregister(host);
        const sel = [_]u32{ 2, 2, 0, 1 }; // [count | experts 2, 0 | one past the count]
        for ([_]bool{ true, false }) |shared| {
            const x = try c.randf(2 * cols);
            @memset(x[0..64], 1); // all 127: the largest sums
            var want = try c.a.alloc(f32, 4 * rows);
            const aq = try c.a.alloc(i8, 2 * cols);
            const as = try c.a.alloc(f32, 2 * na);
            for (0..2) |i| {
                const a = try Act.of(c, x[if (shared) 0 else i * cols..][0..cols]);
                @memcpy(aq[i * cols ..][0..cols], a.aq);
                @memcpy(as[i * na ..][0..na], a.as);
                const e = sel[1 + i];
                const m = xmat.XMat.init(k, rows, cols, host.ptr + e * eb, sc + e * es);
                const y = want[i * rows ..].ptr;
                switch (k) {
                    .bp2 => kern.scalar.bp2(&m.asBp2(), a.aq.ptr, a.sum.ptr, a.as.ptr, y),
                    .bp3 => kern.scalar.bp3(&m.asBp3(), a.aq.ptr, a.sum.ptr, a.as.ptr, y),
                    .q4 => kern.scalar.q4(&m.asQ4(), a.aq.ptr, a.sum.ptr, a.as.ptr, y),
                    .q8 => kern.scalar.q8(&m.asQ8(), a.aq.ptr, a.sum.ptr, a.as.ptr, y),
                    .q6, .q8s, .tcq3, .tcq3r, .tcq4 => unreachable, // (not in Kind.all)
                }
            }
            const dy = try fresh(c, 4 * rows);
            const dsel = try up(u32, &sel);
            try c.run("k_mx_sel", .{ groups(rows, cols), 4, 1 }, .{ 256, 1, 1 }, 0, .{ @as(hal.DevPtr, @intFromPtr(host.ptr)), @as(hal.DevPtr, @intFromPtr(sc)), @as(u64, eb), @as(u64, 2 * es), dsel + 4, dsel, try up(i8, aq), try up(f32, as), @as(u64, if (shared) 0 else cols), dy, @as(u32, @intCast(rows)), @as(u32, @intCast(cols)), @as(u32, k.bits()) });
            const got = try c.down(f32, dy, 4 * rows);
            for (got[2 * rows ..]) |v| if (!std.math.isNan(v)) {
                got[0] = std.math.nan(f32); // a place past the count was written
            };
            var name: [32]u8 = undefined;
            want = want[0 .. 2 * rows];
            try c.report(try std.fmt.bufPrint(&name, "k_mx_sel {s} {d}x{d}", .{ @tagName(k), rows, cols }), want, got[0 .. 2 * rows], 0);
        }
    };
}
