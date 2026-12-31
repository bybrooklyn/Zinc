//! GPTQ for one matrix W [rows x cols] with input second moment H [cols x cols].
//! Natural column order; one block per scale group. Formulation: with P the reversal,
//! chol(P H P) = M gives H = V V^T, V = P M P upper, so the output error
//! e^T H e = sum_j V_jj^2 (t_j - q_j)^2 where t_j = w_j + sum_{k<j} C_kj e_k,
//! C_kj = V_kj / V_jj and e = w - q. Column j is rounded to t_j: GPTQ's update without
//! inverting H. Each group's scales are fitted (quantize.rowCodes, weights V_jj^2) on t
//! with the errors of earlier groups applied, as GPTQ fits on the updated weights.
const std = @import("std");
const builtin = @import("builtin");
const la = @import("../../../engine/hardware/cpu/linalg.zig");
const quantize = @import("../formats/quantize.zig");
const qmat = @import("../formats/qmat.zig");
const Format = qmat.Format;
const Slot = @import("gptq_gpu.zig").Slot;

/// H = X^T X (lower triangle) for X [n x d]; xt gets X^T [d x n].
pub fn gram(x: []const f32, n: usize, d: usize, xt: []f32, h: []f32) void {
    @memset(h[0 .. d * d], 0);
    gramAdd(x, n, d, xt, h, 1);
}

/// h += alpha * X^T X (lower triangle) for X [n x d]; xt gets X^T [d x n]. Flushing in
/// 256-row pieces accumulates in gemm's k-blocks, so chunked sums are bit-identical to
/// one gram over all rows.
pub fn gramAdd(x: []const f32, n: usize, d: usize, xt: []f32, h: []f32, alpha: f32) void {
    for (0..n) |t| for (0..d) |i| {
        xt[i * n + t] = x[t * d + i];
    };
    if (n > 0) la.gemmLower(d, n, alpha, xt.ptr, n, x.ptr, d, h.ptr, d);
}

/// outErr from H = X^T X (lower) instead of X: [||W X^T||^2, ||E X^T||^2] as traces,
/// within ulps of outErr. hsym is d*d scratch.
pub fn outErrH(rows: usize, d: usize, w: []const f32, e: []const f32, h: []const f32, hsym: []f32, buf: []f32) [2]f64 {
    @memcpy(hsym[0 .. d * d], h[0 .. d * d]);
    la.symmetrize(hsym[0 .. d * d], d);
    var res: [2]f64 = .{ 0, 0 };
    var r0: usize = 0;
    while (r0 < rows) : (r0 += 64) {
        const m = @min(64, rows - r0);
        for ([_][]const f32{ w, e }, 0..) |src, k| {
            const y = buf[0 .. m * d];
            @memset(y, 0);
            la.gemm(m, d, d, 1, src.ptr + r0 * d, d, hsym.ptr, d, y.ptr, d);
            for (0..m * d) |i| res[k] += @as(f64, y[i]) * @as(f64, src[r0 * d + i]);
        }
    }
    return res;
}

/// Turn H (lower triangle; consumed) into C (strict upper) and vjj2 = V_jj^2, after adding
/// damp * mean(diag) to the diagonal. scratch: 128 * d floats.
pub fn prepare(h: []f32, d: usize, damp: f32, scratch: []f32, vjj2: []f32) !void {
    var mean: f64 = 0;
    for (0..d) |i| mean += h[i * d + i];
    mean /= @floatFromInt(d);
    const lam: f32 = if (mean > 0) @floatCast(damp * mean) else 1;
    for (0..d) |i| h[i * d + i] += lam;
    la.symmetrize(h, d);
    std.mem.reverse(f32, h[0 .. d * d]);
    try la.cholesky(h[0 .. d * d], d, scratch);
    std.mem.reverse(f32, h[0 .. d * d]); // V, upper
    for (0..d) |j| {
        const v = h[j * d + j];
        vjj2[j] = v * v;
        scratch[j] = 1 / v;
    }
    for (0..d) |k| for (h[k * d + k + 1 .. (k + 1) * d], scratch[k + 1 .. d]) |*x, inv| {
        x.* *= inv;
    };
}

/// Quantize w [rows x d] with C, vjj2 from `prepare`. codes [rows][fmt.paddedCols(d)]
/// (padding gets the middle code, as quantize does), scales [rows][groups]. e gets w - q
/// [rows x d]; t is rows * fmt.group scratch. Returns sum_j vjj2_j (t_j - q_j)^2 = e^T H e.
pub fn solve(fmt: Format, rows: usize, d: usize, w: []const f32, c: []const f32, vjj2: []const f32, e: []f32, t: []f32, codes: []u8, scales: []f16) f64 {
    return solveOn(null, null, fmt, rows, d, w, c, vjj2, e, t, codes, scales) catch unreachable; // only the GPU fails
}

/// `solve` with the GEMMs on `gpu` when given (bit-identical), which keeps w and e
/// resident for its outErr. `bits`: a trellis's values as q8s codes (fmt), not the grid's.
pub fn solveOn(gpu: ?*Slot, bits: ?u8, fmt: Format, rows: usize, d: usize, w: []const f32, c: []const f32, vjj2: []const f32, e: []f32, t: []f32, codes: []u8, scales: []f16) !f64 {
    const G: usize = fmt.group;
    const pc = fmt.paddedCols(d);
    const ng = pc / G;
    const mid: u8 = @intCast((fmt.levels - 1) / 2);
    if (gpu) |s| if (bits) |b| if (b == tcq3r) { // tcq3r (quant/quant_tcq3r.h), 5 tries; e stays on the card
        try s.solveTrellis3r(5, rows, d, w, c, vjj2, codes, scales);
        return 0;
    };
    if (gpu) |s| if (bits) |b| if (b >= 14) { // (e stays on the card)
        try s.solveTrellis4(b / 10, rows, d, w, c, vjj2, codes, scales);
        return 0;
    };
    var err: f64 = 0;
    var b0: usize = 0;
    var g: usize = 0;
    if (gpu) |s| try s.solveBegin(rows, d, w, c);
    while (b0 < d) : ({
        b0 += G;
        g += 1;
    }) {
        const wd = @min(G, d - b0);
        if (gpu) |s| try s.solveT(rows, d, b0, wd, G, t) else {
            for (0..rows) |r| @memcpy(t[r * G ..][0..wd], w[r * d + b0 ..][0..wd]);
            if (b0 > 0) la.gemm(rows, wd, b0, 1, e.ptr, d, c.ptr + b0, d, t.ptr, G);
        }
        if (bits) |b| {
            err += trellis(b, rows, d, b0, w, c, vjj2[b0..], e, t, codes, scales, g, ng);
            if (gpu) |s| try s.solveErr(rows, d, b0, wd, e, t);
            continue;
        }
        for (0..rows) |r| {
            var tmp: [256]u8 = undefined;
            var sc: [1]f16 = undefined;
            _ = quantize.rowCodes(fmt, .{ .imp = vjj2[b0..][0..wd] }, t[r * G ..][0..wd], tmp[0..G], &sc);
            scales[r * ng + g] = sc[0];
            @memset(codes[r * pc + b0 ..][0..G], mid);
        }
        // 16 rows at a time, transposed: each column's rounding and its updates are vectors
        var r0: usize = 0;
        while (r0 < rows) : (r0 += RB) err += columns(fmt, RB0(rows - r0), d, b0, wd, w[r0 * d ..], c, vjj2, e[r0 * d ..], t[r0 * G ..], codes[r0 * pc ..], scales[r0 * ng + g ..], ng);
        if (gpu) |s| try s.solveErr(rows, d, b0, wd, e, t);
    }
    return err;
}

/// The trellis encoder (quant/quant_trellis.c) is in this build.
pub const trellis_ok = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);
extern "c" fn zinc_trellis_group(bits: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, out: [*]f32) f32;
extern "c" fn zinc_tcq3r_encode(tries: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, codes: [*]u8, scales: [*]u16, ss: usize, e: [*]f32) f32;
/// `solveOn`'s bits for tcq3r (quant/quant_tcq3r.c), rows rounded on the CPU: codes get u << 1 | P, scales the
/// file's u16s (the scale and the path's start state), both as packBpx takes them.
pub const tcq3r: u8 = 13;
const tcq3r_tries = 5; // scales tried with the feedback: the encoder's note
extern "c" fn zinc_trellis4_real(tries: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, out: [*]f32, codes: [*]u8, scales: [*]u16) f32;

/// Group g (columns from b0): tcq3r codes, or 3- or 4-bit trellis values stored on the q8s grid, so q8s's
/// kernels run them. c null: plain rounding of t, no feedback.
fn trellis(bits: u8, rows: usize, d: usize, b0: usize, w: []const f32, c: ?[]const f32, v: []const f32, e: []f32, t: []const f32, codes: []u8, scales: []f16, g: usize, ng: usize) f64 {
    if (!trellis_ok) unreachable; // fill refuses the run
    std.debug.assert(rows % 16 == 0 and d % 128 == 0);
    var err: f64 = 0;
    var r0: usize = 0;
    while (r0 < rows) : (r0 += 16) {
        var out: [16 * 128]f32 = undefined;
        if (bits == tcq3r) {
            var cd: [16 * 128]u8 = undefined;
            var sc: [16]u16 = undefined;
            err += zinc_tcq3r_encode(tcq3r_tries, t.ptr + r0 * 128, w.ptr + r0 * d + b0, if (c) |x| x.ptr + b0 * d + b0 else null, d, v.ptr, &cd, &sc, 1, e.ptr + r0 * d + b0);
            for (0..16) |i| {
                scales[(r0 + i) * ng + g] = @bitCast(sc[i]);
                @memcpy(codes[(r0 + i) * d + b0 ..][0..128], cd[i * 128 ..][0..128]);
            }
            continue;
        }
        if (bits >= 14) { // the real file's format: 14 (one try), 24 (two); codes are table entries, scales T
            var cd: [16 * 128]u8 = undefined;
            var sc: [16]u16 = undefined;
            err += zinc_trellis4_real(bits / 10, t.ptr + r0 * 128, w.ptr + r0 * d + b0, if (c) |x| x.ptr + b0 * d + b0 else null, d, v.ptr, &out, &cd, &sc);
            for (0..16) |i| {
                scales[(r0 + i) * ng + g] = @bitCast(sc[i]);
                for (0..128) |k| {
                    const at = (r0 + i) * d + b0 + k;
                    codes[at] = cd[i * 128 + k];
                    e[at] = w[at] - out[i * 128 + k];
                }
            }
            continue;
        }
        err += zinc_trellis_group(bits, t.ptr + r0 * 128, w.ptr + r0 * d + b0, if (c) |x| x.ptr + b0 * d + b0 else null, d, v.ptr, &out);
        for (0..16) |i| {
            const o = out[i * 128 ..][0..128];
            var top: f32 = 0;
            for (o) |x| top = @max(top, @abs(x));
            const df: f16 = @floatCast(top / 255);
            const f: f32 = df;
            scales[(r0 + i) * ng + g] = df;
            for (o, 0..) |x, k| {
                const q: f32 = if (f > 0) std.math.clamp(@round((x / f + 255) * 0.5), 0, 255) else 127;
                const at = (r0 + i) * d + b0 + k;
                codes[at] = @intFromFloat(q);
                e[at] = w[at] - f * (2 * q - 255);
            }
        }
    }
    return err;
}

const RB = 16;
const VR = @Vector(RB, f32);

fn RB0(n: usize) usize {
    return @min(RB, n);
}

/// Group columns [b0, b0 + wd) of nr <= 16 rows: round each column against its scale, then
/// carry the error into the group's later columns (t rows hold the updated weights).
fn columns(fmt: Format, nr: usize, d: usize, b0: usize, wd: usize, w: []const f32, c: []const f32, vjj2: []const f32, e: []f32, t: []const f32, codes: []u8, scales: []const f16, ng: usize) f64 {
    const G: usize = fmt.group;
    const pc = fmt.paddedCols(d);
    const lm1: VR = @splat(@floatFromInt(fmt.levels - 1));
    const half: VR = @splat(0.5);
    const zero: VR = @splat(0);
    var tt: [256][RB]f32 align(64) = undefined; // [column][row]
    var wv: [256][RB]f32 align(64) = undefined;
    var ev: [256][RB]f32 align(64) = undefined;
    var dfa: [RB]f32 = @splat(0);
    for (0..nr) |r| {
        dfa[r] = scales[r * ng];
        for (0..wd) |j| {
            tt[j][r] = t[r * G + j];
            wv[j][r] = w[r * d + b0 + j];
        }
    }
    for (nr..RB) |r| for (0..wd) |j| {
        tt[j][r] = 0;
        wv[j][r] = 0;
    };
    const df: VR = dfa;
    const inv = @select(f32, df != zero, @as(VR, @splat(1)) / df, zero);
    const midv: VR = @splat(@floatFromInt((fmt.levels - 1) / 2));
    var err: f32 = 0;
    for (0..wd) |j| {
        const tj: VR = tt[j];
        const cf = @min(@max(@round((tj * inv + lm1) * half), zero), lm1);
        const cq = @select(f32, df != zero, cf, midv);
        const q = df * (cq + cq - lm1);
        const ej: VR = @as(VR, wv[j]) - q;
        ev[j] = ej;
        const diff = tj - q;
        err += vjj2[b0 + j] * @reduce(.Add, diff * diff);
        tt[j] = cq; // the codes, for the write-back
        const cr = c[(b0 + j) * d + b0 ..];
        for (j + 1..wd) |k| tt[k] = @as(VR, tt[k]) + @as(VR, @splat(cr[k])) * ej;
    }
    for (0..nr) |r| for (0..wd) |j| {
        codes[r * pc + b0 + j] = @intFromFloat(tt[j][r]);
        e[r * d + b0 + j] = ev[j][r];
    };
    return err;
}

/// Output energy and error on samples: ||W X^T||^2 and ||E X^T||^2, xt [d x n].
pub fn outErr(rows: usize, d: usize, w: []const f32, e: []const f32, xt: []const f32, n: usize, buf: []f32) [2]f64 {
    var res: [2]f64 = .{ 0, 0 };
    if (n == 0) return res;
    var r0: usize = 0;
    while (r0 < rows) : (r0 += 64) {
        const m = @min(64, rows - r0);
        for ([_][]const f32{ w, e }, 0..) |src, k| {
            const y = buf[0 .. m * n];
            @memset(y, 0);
            la.gemm(m, n, d, 1, src.ptr + r0 * d, d, xt.ptr, n, y.ptr, n);
            for (y) |v| res[k] += v * v;
        }
    }
    return res;
}

/// Round to nearest with fitted scales weighted by imp (the imatrix quantizer); e = w - q.
pub fn rtn(fmt: Format, rows: usize, d: usize, w: []const f32, imp: ?[]const f32, e: []f32, codes: []u8, scales: []f16) void {
    const pc = fmt.paddedCols(d);
    const ng = pc / fmt.group;
    for (0..rows) |r| {
        const cr = codes[r * pc ..][0..pc];
        _ = quantize.rowCodes(fmt, .{ .imp = imp }, w[r * d ..][0..d], cr, scales[r * ng ..][0..ng]);
        for (0..d) |j| e[r * d + j] = w[r * d + j] - @as(f32, scales[r * ng + j / fmt.group]) * quantize.qval(cr[j], fmt.levels);
    }
}

/// rtn onto the trellis of `bits`, as q8s codes.
pub fn rtnTrellis(bits: u8, rows: usize, d: usize, w: []const f32, imp: []const f32, e: []f32, codes: []u8, scales: []f16) void {
    const ng = d / 128;
    var t: [16 * 128]f32 = undefined;
    for (0..ng) |g| {
        var r0: usize = 0;
        while (r0 < rows) : (r0 += 16) {
            for (0..16) |i| @memcpy(t[i * 128 ..][0..128], w[(r0 + i) * d + g * 128 ..][0..128]);
            _ = trellis(bits, 16, d, g * 128, w[r0 * d ..], null, imp[g * 128 ..], e[r0 * d ..], &t, codes[r0 * d ..], scales[r0 * ng ..], g, ng);
        }
    }
}

test {
    _ = @import("gptq_test.zig");
    _ = @import("gptq_tcq3r_test.zig");
    _ = @import("gptq_grid_test.zig");
}
