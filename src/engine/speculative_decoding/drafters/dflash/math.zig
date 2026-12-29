//! DFlash2's steps on the processor.
const std = @import("std");
const dflash = @import("../dflash.zig");
const config = @import("config.zig");
pub const Config = config.Config;
const Weights = dflash.Weights;

/// The block's head outputs, rows 1..B-1 (row s drafts position p + s): the target head's
/// top-k ids and logits, and the selector's gate.
pub const Heads = struct {
    cand: []u32, // [B-1][K], best first
    unary: []f32, // [B-1][K]
    gate: []f32, // [B-1][rank]
};

/// The lattice walk (llama.cpp common/speculative.cpp, DFlash2 draft): from the anchor, each
/// row's candidate with the best unary logit plus prev[pred] . gate[row] . next[candidate].
pub fn walk(c: Config, w: *const Weights, h: Heads, anchor: u32, out: []u32, scratch: []f32) usize {
    const R = c.rank;
    const K = c.top_k;
    const pv = scratch[0..R];
    const nv = scratch[R..][0..R];
    var pred = anchor;
    const n = @min(out.len, c.block - 1);
    for (0..n) |s| {
        w.prev.row(pred, pv);
        const g = h.gate[s * R ..][0..R];
        for (pv, g) |*x, y| x.* *= y;
        var best: usize = 0;
        var best_v: f32 = -std.math.inf(f32);
        for (0..K) |k| {
            const id = h.cand[s * K + k];
            w.next.row(id, nv);
            var dot: f32 = 0;
            for (pv, nv) |x, y| dot += x * y;
            const v = h.unary[s * K + k] + dot;
            if (v > best_v) {
                best_v = v;
                best = k;
            }
        }
        pred = h.cand[s * K + best];
        out[s] = pred;
    }
    return n;
}

/// out = x / rms(x) * w (out may be x).
pub fn rms(x: []const f32, w: []const f32, eps: f32, out: []f32) void {
    var ss: f32 = 0;
    for (x) |v| ss += v * v;
    const inv = 1.0 / @sqrt(ss / @as(f32, @floatFromInt(x.len)) + eps);
    for (out, x, w) |*o, v, s| o.* = v * inv * s;
}

/// NeoX rope over a whole head at `pos` (ggml_rope_ext, GGML_ROPE_TYPE_NEOX, n_rot = head).
pub fn rope(x: []f32, pos: usize, theta: f64) void {
    const half = x.len / 2;
    const lt = @log(theta);
    for (0..half) |i| {
        const ang: f32 = @as(f32, @floatFromInt(pos)) * @as(f32, @floatCast(@exp(-@as(f64, @floatFromInt(2 * i)) / @as(f64, @floatFromInt(x.len)) * lt)));
        const s = @sin(ang);
        const co = @cos(ang);
        const a = x[i];
        const b = x[i + half];
        x[i] = a * co - b * s;
        x[i + half] = a * s + b * co;
    }
}

/// llama.cpp build_dflash2_conv for one side over the block's rows.
pub fn conv(c: Config, x: []const f32, dyn: []const f32, base: []const f32, side: usize, out: []f32, accum: bool) void {
    const H = c.hidden;
    const G = c.groups();
    const K = c.conv_k;
    const D = c.dynDim();
    for (0..c.block) |r| for (0..H) |ch| {
        var acc: f32 = 0;
        var t: usize = 0;
        while (t < K and t <= r % c.block) : (t += 1) {
            acc += (base[(side * K + t) * H + ch] + dyn[r * D + side * K * G + t * G + ch / c.conv_group]) * x[(r - t) * H + ch];
        }
        if (accum) out[r * H + ch] += acc else out[r * H + ch] = acc;
    };
}

/// The k best of x, best first (ties: the lower id).
pub fn topK(x: []const f32, out: []u32) void {
    if (out.len == 0) return;
    var n: usize = 0;
    for (x, 0..) |v, j| {
        if (n == out.len and !(v > x[out[n - 1]])) continue;
        var k = if (n < out.len) n else n - 1;
        while (k > 0 and v > x[out[k - 1]]) : (k -= 1) out[k] = out[k - 1];
        out[k] = @intCast(j);
        if (n < out.len) n += 1;
    }
}
