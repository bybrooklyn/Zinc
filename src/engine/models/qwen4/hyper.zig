const std = @import("std");
const Config = @import("config.zig").Config;
const mat = @import("../../hardware/cpu/mat.zig");
const Mat = mat.Mat;
const matvec = mat.matvec;
const State = @import("state.zig").State;
const math = @import("../../hardware/cpu/math.zig");
const expv = @import("../../hardware/cpu/expv.zig");
const sigmoid = math.sigmoid;
const groupRms = math.groupRms;

pub const Hyper = struct {
    norm1p: []const f32, // [hc*H]  1 + hc_norm.weight
    down: Mat, // [rank, hc*H]
    up: Mat, // [hc*H, rank]
    inject: ?Mat, // [hc, hc*H]
};

pub fn pre(c: *const Config, st: *State, h: *const Hyper, mixed: []f32, inj: ?[]f32) void {
    const H = c.hidden_size;
    const hc = c.hc_count;
    const profile = if (inj == null) st.decode_profile else null;
    const start = if (profile != null) st.decodeNow() else 0;
    groupRms(st.streams, h.norm1p, H, c.rms_norm_eps, st.hc_normed);
    const norm_end = if (profile != null) st.decodeNow() else 0;
    defer if (profile) |timing| {
        timing.final_norm += norm_end - start;
        st.timeDecode(.hyper, norm_end);
    };
    if (inj) |out| {
        st.matvecs(&.{ h.down, h.inject.? }, st.hc_normed, &.{ st.hc_rank, out });
        injectAct(hc, out);
    } else st.matvec(h.down, st.hc_normed, st.hc_rank);
    rankAct(hc, st.hc_rank);
    st.matvec(h.up, st.hc_rank, st.hc_gate);
    mix(H, hc, st.hc_normed, st.hc_gate, mixed);
}

pub fn rankAct(hc: usize, rank: []f32) void {
    const inv_hc = 1.0 / @as(f32, @floatFromInt(hc));
    for (rank) |*r| r.* *= inv_hc;
    expv.siluAll(rank);
}

/// mixed = mean over streams of sigmoid(gate) * normed.
pub fn mix(H: usize, hc: usize, normed: []const f32, gate: []const f32, mixed: []f32) void {
    const inv_hc = 1.0 / @as(f32, @floatFromInt(hc));
    var i: usize = 0;
    while (i + expv.n <= H) : (i += expv.n) {
        var sum: expv.V = @splat(0);
        for (0..hc) |s| sum += expv.sigmoid(gate[s * H + i ..][0..expv.n].*) * @as(expv.V, normed[s * H + i ..][0..expv.n].*);
        mixed[i..][0..expv.n].* = sum * @as(expv.V, @splat(inv_hc));
    }
    for (mixed[i..], i..) |*m, j| {
        var sum: f32 = 0.0;
        for (0..hc) |s| sum += sigmoid(gate[s * H + j]) * normed[s * H + j];
        m.* = sum * inv_hc;
    }
}

pub fn injectAct(hc: usize, w: []f32) void {
    const inv_hc = 1.0 / @as(f32, @floatFromInt(hc));
    for (w) |*v| v.* = 2.0 * sigmoid(v.* * inv_hc);
}

pub fn inject(streams: []f32, y: []const f32, inj: []const f32) void {
    const H = y.len;
    for (inj, 0..) |w, s| {
        for (streams[s * H ..][0..H], y) |*d, v| d.* += w * v;
    }
}

test "mix: eight values at a time are the bits of one at a time" {
    const H = 43;
    const hc = 4;
    var r = std.Random.DefaultPrng.init(5);
    var normed: [H * hc]f32 = undefined;
    var gate: [H * hc]f32 = undefined;
    for (&normed, &gate) |*a, *g| {
        a.* = r.random().floatNorm(f32);
        g.* = r.random().floatNorm(f32) * 12;
    }
    gate[3] = -200; // (out of the fast range)
    var got: [H]f32 = undefined;
    mix(H, hc, &normed, &gate, &got);
    for (got, 0..) |v, j| {
        var sum: f32 = 0;
        for (0..hc) |s| sum += sigmoid(gate[s * H + j]) * normed[s * H + j];
        try std.testing.expectEqual(sum * 0.25, v);
    }
}
