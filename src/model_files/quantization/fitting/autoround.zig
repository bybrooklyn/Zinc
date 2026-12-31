//! AutoRound (sign-gradient rounding) for one expert, onto the experts' midrise levels
//! w ~= s (2c - (L-1)). Ported from intel/auto-round at 641c27e (sign_round/quantizer.py,
//! wrapper.py, data_type/int.py), in its midrise setting: scales start from the
//! imatrix-weighted search, each weight has a rounding offset v (from 0) and each group a
//! scale multiplier m in [0.5, 1.5], both moved by the sign of the straight-through
//! gradient with lr = 1 / iters decayed linearly to 0; the best iterate is kept.
//! Changes from the reference: the best iterate is judged by loss / batch energy; a warm
//! start from given codes (u = c0 + v, lr = 2 / iters) is added.
//!
//! Two objectives: `matrix`, e^T H e with GPTQ's Hessian, and `expert`, the reference's
//! block output error on token minibatches (gate_up, SiLU, rotation and down together).
//!
//! Copyright (c) 2026 Intel Corporation. Copyright (c) the zinc authors (changes).
//! Licensed under the Apache License, Version 2.0 (the "License"); you may not use this
//! file except in compliance with the License. You may obtain a copy of the License at
//! http://www.apache.org/licenses/LICENSE-2.0 (LICENSE-APACHE). Unless required by
//! applicable law or agreed to in writing, software distributed under the License is
//! distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either
//! express or implied. See the License for the specific language governing permissions and
//! limitations under the License.
const std = @import("std");
const la = @import("../../../engine/hardware/cpu/linalg.zig");
const quantize = @import("../formats/quantize.zig");
const rot = @import("../../../engine/experts/loading/rot.zig");
const silu = @import("../../../engine/hardware/cpu/math.zig").silu;
const Format = @import("../formats/qmat.zig").Format;

pub const default_iters = 200;
pub const default_batch = 256;

/// One matrix under tuning: codes [rows][padded cols] and scales as the file stores them.
pub const Param = struct {
    fmt: Format,
    rows: usize,
    d: usize,
    w: []const f32,
    warm: bool,
    d0: []f32,
    m: []f32,
    v: []f32,
    base: []u8,
    codes: []u8,
    scales: []f16,
    /// the current quantized weights [rows x d]
    q: []f32,
    best_codes: []u8,
    best_scales: []f16,

    /// With `warm`, codes and scales start from the given ones; otherwise from the
    /// imatrix search (imp: diag of the input Gram).
    pub fn init(gpa: std.mem.Allocator, fmt: Format, rows: usize, d: usize, w: []const f32, imp: []const f32, warm: ?struct { codes: []const u8, scales: []const f16 }) !Param {
        const pc = fmt.paddedCols(d);
        const ng = pc / fmt.group;
        var p: Param = .{ .fmt = fmt, .rows = rows, .d = d, .w = w, .warm = warm != null, .d0 = &.{}, .m = &.{}, .v = &.{}, .base = &.{}, .codes = &.{}, .scales = &.{}, .q = &.{}, .best_codes = &.{}, .best_scales = &.{} };
        errdefer p.deinit(gpa);
        p.d0 = try gpa.alloc(f32, rows * ng);
        p.m = try gpa.alloc(f32, rows * ng);
        p.v = try gpa.alloc(f32, rows * d);
        p.base = try gpa.alloc(u8, rows * pc);
        p.codes = try gpa.alloc(u8, rows * pc);
        p.scales = try gpa.alloc(f16, rows * ng);
        p.q = try gpa.alloc(f32, rows * d);
        p.best_codes = try gpa.alloc(u8, rows * pc);
        p.best_scales = try gpa.alloc(f16, rows * ng);
        if (warm) |s| {
            @memcpy(p.base, s.codes);
            @memcpy(p.scales, s.scales);
        } else for (0..rows) |r| {
            _ = quantize.rowCodes(fmt, .{ .imp = imp }, w[r * d ..][0..d], p.base[r * pc ..][0..pc], p.scales[r * ng ..][0..ng]);
        }
        for (p.d0, p.scales) |*a, s| a.* = s;
        @memset(p.m, 1);
        @memset(p.v, 0);
        @memcpy(p.codes, p.base);
        @memcpy(p.best_codes, p.base);
        @memcpy(p.best_scales, p.scales);
        return p;
    }

    pub fn deinit(p: *Param, gpa: std.mem.Allocator) void {
        inline for (.{ "d0", "m", "v", "base", "codes", "scales", "q", "best_codes", "best_scales" }) |f| gpa.free(@field(p, f));
    }

    /// codes, scales and q from v and m.
    pub fn forward(p: *Param) void {
        const G: usize = p.fmt.group;
        const pc = p.fmt.paddedCols(p.d);
        const ng = pc / G;
        const lm1: f32 = @floatFromInt(p.fmt.levels - 1);
        for (0..p.rows) |r| for (0..ng) |g| {
            const si = r * ng + g;
            const s16: f16 = @floatCast(p.d0[si] * p.m[si]);
            p.scales[si] = s16;
            const s: f32 = s16;
            const inv: f32 = if (s != 0) 0.5 / s else 0;
            for (g * G..@min(p.d, (g + 1) * G)) |j| {
                const i = r * p.d + j;
                if (s == 0) { // an all-zero group keeps its codes
                    p.q[i] = 0;
                    continue;
                }
                const u = if (p.warm) @as(f32, @floatFromInt(p.base[r * pc + j])) + p.v[i] else p.w[i] * inv + lm1 * 0.5 + p.v[i];
                const c = std.math.clamp(@round(u), 0, lm1);
                p.codes[r * pc + j] = @intFromFloat(c);
                p.q[i] = s * (c + c - lm1);
            }
        };
    }

    /// One sign step from grad = dLoss/dq [rows x d] (any positive factor).
    pub fn step(p: *Param, grad: []const f32, lr: f32) void {
        const G: usize = p.fmt.group;
        const pc = p.fmt.paddedCols(p.d);
        const ng = pc / G;
        const lm1: f32 = @floatFromInt(p.fmt.levels - 1);
        for (0..p.rows) |r| for (0..ng) |g| {
            const si = r * ng + g;
            const s: f32 = p.scales[si];
            if (s == 0) continue;
            const inv = 0.5 / s;
            var gm: f32 = 0;
            for (g * G..@min(p.d, (g + 1) * G)) |j| {
                const i = r * p.d + j;
                const u = if (p.warm) @as(f32, @floatFromInt(p.base[r * pc + j])) + p.v[i] else p.w[i] * inv + lm1 * 0.5 + p.v[i];
                // clipped weights pass no gradient to v or to the rounding
                const in = u > -0.5 and u < lm1 + 0.5;
                const c: f32 = @floatFromInt(p.codes[r * pc + j]);
                var ds = c + c - lm1;
                if (in and !p.warm) ds -= p.w[i] / s;
                gm += grad[i] * ds;
                if (in) p.v[i] -= lr * sgn(grad[i]);
            }
            p.m[si] = std.math.clamp(p.m[si] - lr * sgn(gm), 0.5, 1.5);
        };
    }

    pub fn keep(p: *Param) void {
        @memcpy(p.best_codes, p.codes);
        @memcpy(p.best_scales, p.scales);
    }

    /// The kept iterate into codes, scales and e = w - q.
    pub fn result(p: *const Param, e: []f32, codes: []u8, scales: []f16) void {
        @memcpy(codes[0..p.best_codes.len], p.best_codes);
        @memcpy(scales[0..p.best_scales.len], p.best_scales);
        @import("refine.zig").residual(p.fmt, p.rows, p.d, p.w, p.best_codes, p.best_scales, e);
    }
};

fn sgn(x: f32) f32 {
    return if (x > 0) 1 else if (x < 0) -1 else 0;
}

fn rate(p: *const Param, it: usize, iters: usize) f32 {
    const lr0: f32 = @as(f32, if (p.warm) 2 else 1) / @as(f32, @floatFromInt(iters));
    return lr0 * (1 - @as(f32, @floatFromInt(it)) / @as(f32, @floatFromInt(iters)));
}

/// Minimize sum_r e_r^T H e_r (h: full symmetric [d x d]).
pub fn matrix(gpa: std.mem.Allocator, p: *Param, h: []const f32, iters: usize) !void {
    const n = p.rows * p.d;
    const buf = try gpa.alloc(f32, 2 * n);
    defer gpa.free(buf);
    const e = buf[0..n];
    const g = buf[n..];
    var best = std.math.inf(f64);
    for (0..iters + 1) |it| {
        p.forward();
        for (e, p.w[0..n], p.q) |*o, w, q| o.* = w - q;
        @memset(g, 0);
        la.gemm(p.rows, p.d, p.d, 1, e.ptr, p.d, h.ptr, p.d, g.ptr, p.d);
        var loss: f64 = 0;
        for (e, g) |a, b| loss += a * b;
        if (loss < best) {
            best = loss;
            p.keep();
        }
        if (it == iters) break;
        for (g) |*v| v.* = -v.*; // dLoss/dq = -2 e H
        p.step(g, rate(p, it, iters));
    }
}

/// y [n x hid] = down f(gate_up x): gu [2 inter x hid], dn [hid x inter], x [n x hid] as the
/// kernel gets it (rotated when the weights are), signs: down's input rotation.
pub fn forwardExpert(gpa: std.mem.Allocator, gu: []const f32, dn: []const f32, signs: ?[]const f32, x: []const f32, n: usize, hid: usize, inter: usize, y: []f32) !void {
    var b = try Block.init(gpa, hid, inter, @min(n, 256));
    defer b.deinit(gpa);
    var t0: usize = 0;
    while (t0 < n) : (t0 += b.cap) {
        const m = @min(b.cap, n - t0);
        for (0..m) |t| b.load(t, x[(t0 + t) * hid ..][0..hid], m);
        b.run(gu, dn, signs, m);
        for (0..m) |t| for (0..hid) |c| {
            y[(t0 + t) * hid + c] = b.yt[c * m + t];
        };
    }
}

/// Scratch for a minibatch of up to cap tokens.
const Block = struct {
    hid: usize,
    inter: usize,
    cap: usize,
    x: []f32, // [m x hid]
    xt: []f32, // [hid x m]
    pre: []f32, // [2 inter x m]
    h: []f32, // [m x inter], rotated
    ht: []f32, // [inter x m]
    yt: []f32, // [hid x m]

    fn init(gpa: std.mem.Allocator, hid: usize, inter: usize, cap: usize) !Block {
        const buf = try gpa.alloc(f32, cap * (3 * hid + 4 * inter));
        var at: usize = 0;
        const take = struct {
            fn f(b: []f32, i: *usize, len: usize) []f32 {
                defer i.* += len;
                return b[i.*..][0..len];
            }
        }.f;
        return .{ .hid = hid, .inter = inter, .cap = cap, .x = take(buf, &at, cap * hid), .xt = take(buf, &at, cap * hid), .yt = take(buf, &at, cap * hid), .pre = take(buf, &at, 2 * cap * inter), .h = take(buf, &at, cap * inter), .ht = take(buf, &at, cap * inter) };
    }

    fn deinit(b: *Block, gpa: std.mem.Allocator) void {
        gpa.free(b.x.ptr[0 .. b.cap * (3 * b.hid + 4 * b.inter)]);
    }

    fn load(b: *Block, t: usize, row: []const f32, m: usize) void {
        @memcpy(b.x[t * b.hid ..][0..b.hid], row);
        for (row, 0..) |v, c| b.xt[c * m + t] = v;
    }

    fn run(b: *Block, gu: []const f32, dn: []const f32, signs: ?[]const f32, m: usize) void {
        const H = b.hid;
        const I = b.inter;
        const pre = b.pre[0 .. 2 * I * m];
        @memset(pre, 0);
        la.gemm(2 * I, m, H, 1, gu.ptr, H, b.xt.ptr, m, pre.ptr, m);
        for (0..m) |t| for (0..I) |j| {
            b.h[t * I + j] = silu(pre[j * m + t]) * pre[(I + j) * m + t];
        };
        if (signs) |r| rot.rotateRows(r, b.h[0 .. m * I]);
        for (0..m) |t| for (0..I) |j| {
            b.ht[j * m + t] = b.h[t * I + j];
        };
        @memset(b.yt[0 .. H * m], 0);
        la.gemm(H, m, I, 1, dn.ptr, I, b.ht.ptr, m, b.yt.ptr, m);
    }
};

/// Minimize ||target - down_q f(gate_up_q x)||^2 over minibatches of the tokens x [n x hid];
/// target [n x hid] is the full-precision expert output. gu and dn are tuned together.
pub fn expert(gpa: std.mem.Allocator, gu: *Param, dn: *Param, signs: ?[]const f32, x: []const f32, target: []const f32, n: usize, iters: usize, batch: usize, seed: u64) !void {
    const H = gu.d;
    const I = dn.d;
    const m = @min(batch, n);
    var b = try Block.init(gpa, H, I, m);
    defer b.deinit(gpa);
    const buf = try gpa.alloc(f32, H * m + H * I + 2 * I * H + I * H + 2 * I * m);
    defer gpa.free(buf);
    const res = buf[0 .. H * m]; // [hid x m]
    const gdn = buf[H * m ..][0 .. H * I];
    const ggu = buf[H * m + H * I ..][0 .. 2 * I * H];
    const dnt = buf[H * m + H * I + 2 * I * H ..][0 .. I * H];
    const dpre = buf[H * m + H * I + 3 * I * H ..][0 .. 2 * I * m];
    const order = try gpa.alloc(u32, n);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var at: usize = n;
    var best = std.math.inf(f64);
    for (0..iters + 1) |it| {
        if (at + m > n) {
            rnd.shuffle(u32, order);
            at = 0;
        }
        const idx = order[at..][0..m];
        at += m;
        gu.forward();
        dn.forward();
        for (idx, 0..) |t, k| b.load(k, x[t * H ..][0..H], m);
        b.run(gu.q, dn.q, signs, m);
        var loss: f64 = 0;
        var energy: f64 = 0;
        for (idx, 0..) |t, k| for (0..H) |c| {
            const y = target[t * H + c];
            const r = b.yt[c * m + k] - y;
            res[c * m + k] = r;
            loss += r * r;
            energy += y * y;
        };
        if (loss / @max(energy, 1e-30) < best) {
            best = loss / @max(energy, 1e-30);
            gu.keep();
            dn.keep();
        }
        if (it == iters) break;
        // down: dL/dq = r h^T; then r back through down_q and the rotation to f's inputs
        @memset(gdn, 0);
        la.gemm(H, I, m, 1, res.ptr, m, b.h.ptr, I, gdn.ptr, I);
        la.transpose(dn.q.ptr, I, H, I, dnt.ptr, H);
        const gh = b.ht[0 .. I * m]; // dL/dh, [inter x m]
        @memset(gh, 0);
        la.gemm(I, m, H, 1, dnt.ptr, H, res.ptr, m, gh.ptr, m);
        for (0..m) |t| for (0..I) |j| {
            b.h[t * I + j] = gh[j * m + t];
        };
        if (signs) |s| {
            // R^T = D H / sqrt(n)
            const k = 1 / @sqrt(@as(f32, @floatFromInt(I)));
            for (0..m) |t| {
                const row = b.h[t * I ..][0..I];
                rot.fwht(row);
                for (row, s) |*v, sg| v.* *= sg * k;
            }
        }
        for (0..m) |t| for (0..I) |j| {
            const a = b.pre[j * m + t];
            const u = b.pre[(I + j) * m + t];
            const sig = 1 / (1 + @exp(-a));
            const g = b.h[t * I + j];
            dpre[j * m + t] = g * u * sig * (1 + a * (1 - sig));
            dpre[(I + j) * m + t] = g * a * sig;
        };
        @memset(ggu, 0);
        la.gemm(2 * I, H, m, 1, dpre.ptr, m, b.x.ptr, H, ggu.ptr, H);
        dn.step(gdn, rate(dn, it, iters));
        gu.step(ggu, rate(gu, it, iters));
    }
}

test "Param.step: sign steps on v, the scale multiplier clamps to [0.5, 1.5], clipped and zero-scale groups pass nothing" {
    const gpa = std.testing.allocator;
    const f3: Format = .{ .bits = 3, .levels = 8, .group = 128 };
    const gradp = try gpa.alloc(f32, 128);
    defer gpa.free(gradp);
    @memset(gradp, 1);
    const gradm = try gpa.alloc(f32, 128);
    defer gpa.free(gradm);
    @memset(gradm, -1);
    const grad0 = try gpa.alloc(f32, 128);
    defer gpa.free(grad0);
    @memset(grad0, 0);
    // warm start at code 4 (level s*(2*4-7) = s), scale 1/2
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        @memset(w, 0);
        var codes_in: [128]u8 = @splat(4);
        var scales_in: [1]f16 = .{0.5};
        var p = try Param.init(gpa, f3, 1, 128, w, &.{}, .{ .codes = &codes_in, .scales = &scales_in });
        defer p.deinit(gpa);
        p.forward();
        for (p.codes, p.q) |c, q| try std.testing.expect(c == 4 and q == 0.5);
        p.step(gradp, 0.1); // positive gradient: v down by lr, m down (ds = 2c-7 = 1 per weight)
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, -0.1), v, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), p.m[0], 1e-6);
        p.step(gradm, 0.1);
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, 0), v, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), p.m[0], 1e-6);
        p.step(grad0, 0.1); // sgn(0) = 0: nothing moves
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, 0), v, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), p.m[0], 1e-6);
        p.step(gradp, 10); // v = -10 lands u = 4-10 outside (-0.5, 7.5); m hits the 0.5 floor
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, -10), v, 1e-5);
        try std.testing.expectEqual(@as(f32, 0.5), p.m[0]);
        p.step(gradp, 10); // clipped: v passes no gradient any more (m still sees gm)
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, -10), v, 1e-5);
        try std.testing.expectEqual(@as(f32, 0.5), p.m[0]);
    }
    // the ceiling, from a fresh warm start
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        @memset(w, 0);
        var codes_in: [128]u8 = @splat(4);
        var scales_in: [1]f16 = .{0.5};
        var p = try Param.init(gpa, f3, 1, 128, w, &.{}, .{ .codes = &codes_in, .scales = &scales_in });
        defer p.deinit(gpa);
        p.forward();
        p.step(gradm, 10);
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, 10), v, 1e-5);
        try std.testing.expectEqual(@as(f32, 1.5), p.m[0]);
        p.step(gradm, 10); // clipped above: v stays
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, 10), v, 1e-5);
        try std.testing.expectEqual(@as(f32, 1.5), p.m[0]);
    }
    // a zero-scale group is skipped whole, whatever the gradient
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        @memset(w, 0.25);
        var codes_in: [128]u8 = @splat(4);
        var scales_in: [1]f16 = .{0};
        var p = try Param.init(gpa, f3, 1, 128, w, &.{}, .{ .codes = &codes_in, .scales = &scales_in });
        defer p.deinit(gpa);
        p.forward(); // an all-zero group keeps its codes and quantizes to 0
        for (p.codes, p.q) |c, q| try std.testing.expect(c == 4 and q == 0);
        p.step(gradp, 10);
        for (p.v) |v| try std.testing.expectEqual(@as(f32, 0), v);
        try std.testing.expectEqual(@as(f32, 1), p.m[0]);
    }
    // non-warm's ds subtracts w/s: weights already on their levels give gm = 0 and m stays,
    // where the same codes warm-started move m (the warm ds has no w/s term)
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        for (w, 0..) |*v, j| v.* = if (j % 2 == 0) -1.5 else 2.5; // codes 2 and 6 at s = 1/2
        const imp = try gpa.alloc(f32, 128);
        defer gpa.free(imp);
        @memset(imp, 1);
        var p = try Param.init(gpa, f3, 1, 128, w, imp, null);
        defer p.deinit(gpa);
        p.d0[0] = 0.5;
        p.forward();
        for (w, 0..) |wv, j| try std.testing.expect(p.codes[j] == @as(u8, if (j % 2 == 0) 2 else 6) and p.q[j] == wv);
        p.step(gradp, 0.1);
        for (p.v) |v| try std.testing.expectApproxEqAbs(@as(f32, -0.1), v, 1e-6);
        try std.testing.expectEqual(@as(f32, 1), p.m[0]);
    }
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        @memset(w, 0);
        var codes_in: [128]u8 = undefined;
        for (&codes_in, 0..) |*c, j| c.* = if (j % 2 == 0) 2 else 6;
        var scales_in: [1]f16 = .{0.5};
        var p = try Param.init(gpa, f3, 1, 128, w, &.{}, .{ .codes = &codes_in, .scales = &scales_in });
        defer p.deinit(gpa);
        p.forward();
        p.step(gradp, 0.1); // gm = 64*(-3) + 64*5 = 128 > 0
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), p.m[0], 1e-6);
    }
}

test "warm start round trip: forward crosses a rounding boundary and clamps, keep/result hold the kept iterate; rate decays; matrix with 0 iters steps nothing" {
    const gpa = std.testing.allocator;
    const f3: Format = .{ .bits = 3, .levels = 8, .group = 128 };
    const gradm = try gpa.alloc(f32, 128);
    defer gpa.free(gradm);
    @memset(gradm, -1);
    {
        const w = try gpa.alloc(f32, 128);
        defer gpa.free(w);
        @memset(w, -1); // code 3 at scale 1 decodes to -1
        var codes_in: [128]u8 = @splat(3);
        var scales_in: [1]f16 = .{1};
        var p = try Param.init(gpa, f3, 1, 128, w, &.{}, .{ .codes = &codes_in, .scales = &scales_in });
        defer p.deinit(gpa);
        // init copied the warm start into base, codes, best_codes, d0 and scales
        try std.testing.expect(p.warm and p.base[0] == 3 and p.best_codes[0] == 3);
        try std.testing.expect(p.d0[0] == 1 and p.m[0] == 1 and p.v[0] == 0);
        p.forward();
        for (p.codes, p.q) |c, q| try std.testing.expect(c == 3 and q == -1);
        p.step(gradm, 0.6); // v = 0.6: u = 3.6 rounds up to code 4; gm > 0 drives m to its 0.5 floor, halving the scale
        p.forward();
        for (p.codes, p.q) |c, q| try std.testing.expect(c == 4 and q == 0.5);
        p.keep();
        p.step(gradm, 10); // v = 10.6: u = 13.6 clamps to the top level 7; m to its 1.5 ceiling, scale 3/2
        p.forward();
        for (p.codes, p.q) |c, q| try std.testing.expect(c == 7 and q == 10.5);
        var e: [128]f32 = undefined;
        var codes_out: [128]u8 = undefined;
        var scales_out: [1]f16 = undefined;
        p.result(&e, &codes_out, &scales_out); // the kept iterate, not the current one: e = w - q = -1 - 1/2
        for (codes_out, e) |c, v| try std.testing.expect(c == 4 and v == -1.5);
        try std.testing.expectEqual(@as(f16, 0.5), scales_out[0]);
        // the linear decay: warm starts at 2/iters, cold at 1/iters, both 0 at it == iters
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), rate(&p, 0, 10), 1e-7);
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), rate(&p, 5, 10), 1e-7);
        try std.testing.expectEqual(@as(f32, 0), rate(&p, 10, 10));
    }
    {
        const rows = 2;
        const w = try gpa.alloc(f32, rows * 128);
        defer gpa.free(w);
        for (w, 0..) |*v, i| v.* = @as(f32, @floatFromInt(@as(i32, @intCast(i % 11)) - 5)) * 0.01;
        const imp = try gpa.alloc(f32, 128);
        defer gpa.free(imp);
        @memset(imp, 1);
        var p = try Param.init(gpa, f3, rows, 128, w, imp, null);
        defer p.deinit(gpa);
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), rate(&p, 0, 10), 1e-7);
        try std.testing.expectEqual(@as(f32, 0), rate(&p, 10, 10));
        p.forward();
        p.keep();
        const codes0 = try gpa.dupe(u8, p.codes);
        defer gpa.free(codes0);
        const scales0 = try gpa.dupe(f16, p.scales);
        defer gpa.free(scales0);
        const h = try gpa.alloc(f32, 128 * 128);
        defer gpa.free(h);
        @memset(h, 0);
        for (0..128) |i| h[i * 128 + i] = 1;
        try matrix(gpa, &p, h, 0); // one forward, no step: v and m untouched, the iterate kept
        for (p.v) |v| try std.testing.expectEqual(@as(f32, 0), v);
        for (p.m) |v| try std.testing.expectEqual(@as(f32, 1), v);
        var e: [2 * 128]f32 = undefined;
        var codes_out: [2 * 128]u8 = undefined;
        var scales_out: [2]f16 = undefined;
        p.result(&e, &codes_out, &scales_out);
        try std.testing.expectEqualSlices(u8, codes0, &codes_out);
        try std.testing.expectEqualSlices(f16, scales0, &scales_out);
    }
}

test "forwardExpert past one 256-token block and with no rotation signs" {
    const gpa = std.testing.allocator;
    const H = 16;
    const I = 16; // a rotation length fwht takes (>= 16, a power of two)
    const n = 300; // the block cap is 256: token 256 starts a second chunk
    var prng = std.Random.DefaultPrng.init(0x40);
    const rnd = prng.random();
    const gu = try gpa.alloc(f32, 2 * I * H);
    defer gpa.free(gu);
    const dn = try gpa.alloc(f32, H * I);
    defer gpa.free(dn);
    const x = try gpa.alloc(f32, n * H);
    defer gpa.free(x);
    for (gu) |*v| v.* = 0.1 * rnd.floatNorm(f32);
    for (dn) |*v| v.* = 0.1 * rnd.floatNorm(f32);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const naive = struct {
        fn f(gu_: []const f32, dn_: []const f32, signs_: ?[]const f32, x_: []const f32, t: usize, y_: []f32) void {
            var act: [II]f32 = undefined;
            for (0..II) |j| {
                var a: f32 = 0;
                var b: f32 = 0;
                for (0..HH) |c| {
                    a += gu_[j * HH + c] * x_[t * HH + c];
                    b += gu_[(II + j) * HH + c] * x_[t * HH + c];
                }
                act[j] = silu(a) * b;
            }
            if (signs_) |sg| rot.rotate(sg, &act);
            for (0..HH) |c| {
                var v: f32 = 0;
                for (0..II) |j| v += dn_[c * II + j] * act[j];
                y_[c] = v;
            }
        }
        const HH = 16;
        const II = 16;
    };
    const y = try gpa.alloc(f32, n * H);
    defer gpa.free(y);
    try forwardExpert(gpa, gu, dn, null, x, n, H, I, y);
    var want: [H]f32 = undefined;
    for ([_]usize{ 0, 255, 256, 299 }) |t| {
        naive.f(gu, dn, null, x, t, &want);
        for (want, y[t * H ..][0..H]) |wv, gv| try std.testing.expectApproxEqAbs(wv, gv, 1e-4);
    }
    var signs: [I]f32 = undefined;
    rot.fillSigns(9, &signs);
    try forwardExpert(gpa, gu, dn, &signs, x, n, H, I, y);
    for ([_]usize{ 0, 255, 256, 299 }) |t| {
        naive.f(gu, dn, &signs, x, t, &want);
        for (want, y[t * H ..][0..H]) |wv, gv| try std.testing.expectApproxEqAbs(wv, gv, 1e-4);
    }
}

test {
    _ = @import("xtune_test.zig");
}
