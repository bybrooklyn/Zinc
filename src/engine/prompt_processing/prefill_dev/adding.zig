//! Each layer's result added to the streams.
const hal = @import("../../hardware/hal.zig");
pub const Hyper = @import("../../models/qwen4/hyper.zig").Hyper;
const devstep = @import("../../text_generation/one_step/devstep.zig");
const prefill_dev = @import("../prefill_dev.zig");
const buffers = @import("buffers.zig");
pub const Dev = prefill_dev.Dev;
const Ptr = prefill_dev.Ptr;
pub const grid = prefill_dev.grid;
pub const Bufs = buffers.Bufs;
const injRms4Enabled = prefill_dev.injRms4Enabled;

pub const PendingInj = struct { y: Ptr, shy: Ptr = 0, scale: Ptr = 0 };

pub fn preAdd(d: *Dev, b: *Bufs, c: anytype, h: *const Hyper, norm: Ptr, n: usize, with_inject: bool, pending: ?PendingInj) !void {
    const S = prefill_dev.hc_slice;
    if (S == 0 or n < S + S / 2) return preAddAll(d, b, c, h, norm, n, with_inject, pending);
    const row = @as(usize, c.hidden_size) * 4;
    const hc: usize = c.hc_count;
    var at: usize = 0;
    while (at < n) {
        const left = n - at;
        const k = if (left < S + S / 2) left else S; // (no short last slice)
        var s = b.*; // normed, rank and gate: the same rows every slice
        s.streams = b.streams + at * hc * row;
        s.inj = b.inj + at * hc * 4;
        s.x = b.x + at * row;
        const pj: ?PendingInj = if (pending) |q| .{
            .y = q.y + at * row,
            .shy = if (q.shy != 0) q.shy + at * row else 0,
            .scale = if (q.scale != 0) q.scale + at * 4 else 0,
        } else null;
        try preAddAll(d, &s, c, h, norm, k, with_inject, pj);
        at += k;
    }
}

fn preAddAll(d: *Dev, b: *Bufs, c: anytype, h: *const Hyper, norm: Ptr, n: usize, with_inject: bool, pending: ?PendingInj) !void {
    const gpu = d.gpu;
    var H: u32 = @intCast(c.hidden_size);
    var hc: u32 = @intCast(c.hc_count);
    const nn: u32 = @intCast(n);
    var streams = b.streams;
    var nrm = norm;
    var normed = b.normed;
    var eps: f32 = c.rms_norm_eps;
    // each multiply's int8 x made by the kernel before it (Gpu.rowsQ), as the step does
    const nq = if (H % 64 == 0) try gpu.rowsQ(b.normed, H * hc, n) else null; // (each group in 64s)
    if (nq) |q| {
        var xq = q.xq;
        var xs = q.xs;
        if (pending) |pj| {
            if (!hal.metal) {
                if (H == 2048 and hc == 4 and injRms4Enabled()) {
                    const aligned32 = streams % 32 == 0 and pj.y % 32 == 0 and (pj.shy == 0 or pj.shy % 32 == 0) and nrm % 32 == 0 and normed % 32 == 0 and xq % 8 == 0;
                    if (aligned32 and gpu.mod120 != null and !d.k_inj_rms_q4_120_off) {
                        if (d.k_inj_rms_q4_120 == null) {
                            d.k_inj_rms_q4_120 = (gpu.func120("k_inject_rms_q4_120") catch null) orelse blk: {
                                d.k_inj_rms_q4_120_off = true;
                                break :blk null;
                            };
                        }
                        if (d.k_inj_rms_q4_120) |kf120| {
                            var py = pj.y;
                            var pshy = pj.shy;
                            var psc = pj.scale;
                            var pinj = b.inj;
                            var p1 = [_]?*anyopaque{ &streams, &py, &pshy, &psc, &pinj, &nrm, &normed, &xq, &xs, &eps };
                            try gpu.launch(kf120, .{ nn, 1, 1 }, .{ 256, 1, 1 }, 0, &p1);
                            return preAfterNorm(d, b, c, h, n, with_inject);
                        }
                    }
                    if (!d.k_inj_rms_q4_off) {
                        if (d.k_inj_rms_q4 == null) {
                            d.k_inj_rms_q4 = gpu.func("k_inject_rms_q4") catch null;
                            if (d.k_inj_rms_q4 == null) d.k_inj_rms_q4_off = true;
                        }
                        if (d.k_inj_rms_q4) |kf4| {
                            var py = pj.y;
                            var pshy = pj.shy;
                            var psc = pj.scale;
                            var pinj = b.inj;
                            var p1 = [_]?*anyopaque{ &streams, &py, &pshy, &psc, &pinj, &nrm, &normed, &xq, &xs, &eps };
                            try gpu.launch(kf4, .{ nn, 1, 1 }, .{ 256, 1, 1 }, 0, &p1);
                            return preAfterNorm(d, b, c, h, n, with_inject);
                        }
                    }
                }
                if (d.k_inj_rms_q == null) d.k_inj_rms_q = gpu.func("k_inject_rms_q") catch null;
                if (d.k_inj_rms_q) |kf| {
                    var py = pj.y;
                    var pshy = pj.shy;
                    var psc = pj.scale;
                    var pinj = b.inj;
                    var fast: u32 = @intFromBool(devstep.rms2048);
                    var p1 = [_]?*anyopaque{ &streams, &py, &pshy, &psc, &pinj, &nrm, &normed, &xq, &xs, &H, &eps, &hc, &fast };
                    try gpu.launch(kf, .{ hc * nn, 1, 1 }, .{ 1024, 1, 1 }, 0, &p1);
                    return preAfterNorm(d, b, c, h, n, with_inject);
                }
            }
            try finishPending(d, b, c, n, pj);
        }
        var fast: u32 = @intFromBool(devstep.rms2048);
        var p1 = [_]?*anyopaque{ &streams, &nrm, &normed, &xq, &xs, &H, &eps, &hc, &fast };
        try gpu.launch(d.k.rms_q, .{ hc * nn, 1, 1 }, .{ 1024, 1, 1 }, 0, &p1);
    } else {
        if (pending) |pj| try finishPending(d, b, c, n, pj);
        var p1 = [_]?*anyopaque{ &streams, &nrm, &normed, &H, &eps, &hc };
        // (on Metal the threads of a step's norm, normStreams: they decide the order of the sum)
        try gpu.launch(d.k.rms, .{ hc * nn, 1, 1 }, .{ if (hal.metal and H % 64 == 0) 1024 else 256, 1, 1 }, 0, &p1);
    }
    return preAfterNorm(d, b, c, h, n, with_inject);
}

pub fn finishPending(d: *Dev, b: *Bufs, c: anytype, n: usize, pj: PendingInj) !void {
    const H = c.hidden_size;
    if (pj.shy != 0) {
        if (!hal.metal) {
            if (d.k_moe_inj_n == null) d.k_moe_inj_n = d.gpu.func("k_moe_inject_n") catch null;
            if (d.k_moe_inj_n) |kf| {
                var st = b.streams;
                var py = pj.y;
                var pshy = pj.shy;
                var psc = pj.scale;
                var pinj = b.inj;
                var Hu: u32 = @intCast(H);
                var hcu: u32 = @intCast(c.hc_count);
                var nn: u32 = @intCast(n);
                var pa = [_]?*anyopaque{ &st, &py, &pshy, &psc, &pinj, &Hu, &hcu, &nn };
                try d.gpu.launch(kf, grid(H * n), .{ 256, 1, 1 }, 0, &pa);
                return;
            }
        }
        var y = pj.y;
        var shy = pj.shy;
        var sc = pj.scale;
        var Hu: u32 = @intCast(H);
        var nn: u32 = @intCast(n);
        var pa = [_]?*anyopaque{ &y, &shy, &sc, &Hu, &nn };
        try d.gpu.launch(d.k.add_sig, grid(H * n), .{ 256, 1, 1 }, 0, &pa);
    }
    var s = b.*;
    s.y = pj.y; // (a slice's own rows)
    try inject(d, &s, c, n);
}

fn preAfterNorm(d: *Dev, b: *Bufs, c: anytype, h: *const Hyper, n: usize, with_inject: bool) !void {
    const gpu = d.gpu;
    var H: u32 = @intCast(c.hidden_size);
    var hc: u32 = @intCast(c.hc_count);
    var nn: u32 = @intCast(n);
    var normed = b.normed;
    if (with_inject) try gpu.mmDevEach(&.{ h.down, h.inject.? }, n, b.normed, &.{ b.rank, b.inj }) else try gpu.mmDev(h.down, n, b.normed, b.rank);
    var rank = b.rank;
    var nr: u32 = @intCast(c.hc_lowrank * n);
    var inv_hc: f32 = 1.0 / @as(f32, @floatFromInt(hc));
    const want_q = with_inject and H % 64 == 0;
    if (!try gpu.hcUpMixPrefill(h.up, n, b.rank, b.normed, b.x, want_q, c.hc_count, inv_hc)) {
        if (try gpu.rowsQ(b.rank, c.hc_lowrank, n)) |q| {
            var xq = q.xq;
            var xs = q.xs;
            var p2 = [_]?*anyopaque{ &rank, &xq, &xs, &nr, &inv_hc };
            try gpu.launch(d.k.rank_q, .{ (nr / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &p2);
        } else {
            var p2 = [_]?*anyopaque{ &rank, &nr, &inv_hc };
            try gpu.launch(d.k.rank, grid(nr), .{ 256, 1, 1 }, 0, &p2);
        }
        try gpu.mmDev(h.up, n, b.rank, b.gate);
        var gate = b.gate;
        var x = b.x;
        // (not the mixer's: q.apply changes its x before the lm_head)
        const mq = if (want_q) try gpu.rowsQ(b.x, H, n) else null;
        if (mq) |q| {
            if (d.k_mix_qn == null) d.k_mix_qn = try gpu.func("k_mix_qn");
            var xq = q.xq;
            var xs = q.xs;
            var p3 = [_]?*anyopaque{ &normed, &gate, &x, &xq, &xs, &H, &hc, &nn };
            try gpu.launch(d.k_mix_qn.?, .{ (H * nn / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &p3);
        } else {
            var p3 = [_]?*anyopaque{ &normed, &gate, &x, &H, &hc, &nn };
            try gpu.launch(d.k.mix, grid(H * nn), .{ 256, 1, 1 }, 0, &p3);
        }
    }
    if (with_inject) {
        var inj = b.inj;
        var p4 = [_]?*anyopaque{ &inj, &hc, &nn };
        try gpu.launch(d.k.inj_act, grid(hc * nn), .{ 256, 1, 1 }, 0, &p4);
    }
}

pub fn inject(d: *Dev, b: *Bufs, c: anytype, n: usize) !void {
    var streams = b.streams;
    var y = b.y;
    var inj = b.inj;
    var H: u32 = @intCast(c.hidden_size);
    var hc: u32 = @intCast(c.hc_count);
    var nn: u32 = @intCast(n);
    var p = [_]?*anyopaque{ &streams, &y, &inj, &H, &hc, &nn };
    try d.gpu.launch(d.k.inject, grid(H * hc * nn), .{ 256, 1, 1 }, 0, &p);
}
