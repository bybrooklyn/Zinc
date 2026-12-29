//! The residual streams between the layers.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
pub const Model = @import("../../../models/qwen4/model.zig").Model;
pub const State = @import("../../../models/qwen4/state.zig").State;
pub const Hyper = @import("../../../models/qwen4/hyper.zig").Hyper;
pub const moe = @import("../../../experts/choosing/moe.zig");
const route_trace = @import("../../../experts/choosing/route_trace.zig");
const prefetch = @import("../../../experts/loading/prefetch.zig");
const xroute = @import("../../../experts/choosing/xroute.zig");
const xgpu_check = @import("../../../experts/loading/mac/xgpu_check.zig");
const attn_dev = @import("../../../attention/sparse/attn_dev.zig");
const devstep = @import("../devstep.zig");
const Ptr = devstep.Ptr;
pub const Dev = devstep.Dev;

/// The attention mirror for this step, or null for the CPU core (made on first use).
pub fn attnFor(d: *Dev, model: *const Model, st: *const State, n: usize) ?*attn_dev.AttnDev {
    // making or building the mirror syncs the stream: no capture may be open
    d.gpu.segEnd() catch return null;
    if (d.ad == null and !d.ad_failed) {
        d.ad = attn_dev.AttnDev.forModel(d.gpa, d.gpu, &model.cfg, model.layers) catch |e| blk: {
            std.debug.print("gpu attention: {s}, on the CPU instead\n", .{@errorName(e)});
            d.ad_failed = true;
            break :blk null;
        };
        if (d.ad) |a| {
            a.own_cap = d.ad_cap;
            if (d.ad_no_keys) a.keys_ok = false;
        }
    }
    const a = d.ad orelse return null;
    return if (a.readyFor(st, n)) a else null;
}

pub fn off(p: Ptr, floats: usize) Ptr {
    return p + floats * 4;
}

pub fn grid(n: usize) [3]u32 {
    return .{ @intCast((n + 255) / 256), 1, 1 };
}

/// Blocks of 256 threads for one warp per 64 values.
pub fn warps64(n: usize) [3]u32 {
    return .{ @intCast(@max(@as(usize, 1), ((n + 63) / 64 + 7) / 8)), 1, 1 };
}

/// hyper.pre on the GPU: x (in xl) gets the mixed input; inj the inject weights if wanted.
/// normed_done: addInto already left the streams' norm in d.normed.
pub fn pre(d: *Dev, c: anytype, h: *const Hyper, norm: Ptr, with_inject: bool, normed_done: bool) !void {
    const H: u32 = @intCast(c.hidden_size);
    const hc: u32 = @intCast(c.hc_count);
    if (!normed_done) try d.normStreams(c, norm);
    var normed = d.normed;
    if (with_inject) {
        try d.gpu.mvDevMany(&.{ h.down, h.inject.? }, d.normed, d.rank);
    } else try d.gpu.mvDev(h.down, d.normed, d.rank);
    var rank = d.rank;
    var nr: u32 = @intCast(c.hc_lowrank);
    var inv_hc: f32 = 1.0 / @as(f32, @floatFromInt(hc));
    if (d.fuse_hc and !devstep.no_fuse and H % 64 == 0 and try d.gpu.hcUpMix(h.up, d.rank, d.normed, d.xl, hc, inv_hc)) return;
    if (try d.gpu.slotFor(d.rank, nr)) |sl| {
        var xq = sl.xq;
        var xs = sl.xs;
        var p2 = [_]?*anyopaque{ &rank, &xq, &xs, &nr, &inv_hc };
        try d.gpu.launch(d.k.rank_q, warps64(nr), .{ 256, 1, 1 }, 0, &p2);
    } else {
        var p2 = [_]?*anyopaque{ &rank, &nr, &inv_hc };
        try d.gpu.launch(d.k.rank, grid(nr), .{ 256, 1, 1 }, 0, &p2);
    }
    try d.gpu.mvDev(h.up, d.rank, d.gate);
    var gate = d.gate;
    var x = d.xl;
    var hh = H;
    var hcc = hc;
    var one: u32 = 1;
    if (try d.gpu.slotFor(d.xl, H)) |sl| {
        var xq = sl.xq;
        var xs = sl.xs;
        var p3 = [_]?*anyopaque{ &normed, &gate, &x, &xq, &xs, &hh, &hcc };
        try d.gpu.launch(d.k.mix_q, warps64(H), .{ 256, 1, 1 }, 0, &p3);
    } else {
        var p3 = [_]?*anyopaque{ &normed, &gate, &x, &hh, &hcc, &one };
        try d.gpu.launch(d.k.mix, grid(H), .{ 256, 1, 1 }, 0, &p3);
    }
    // the inject weights' activation happens in addInto (k_inject_raw)
}

/// pre's first step: d.normed = the streams' group RMS norm (norm), and its int8 copy.
pub fn normStreams(d: *Dev, c: anytype, norm: Ptr) !void {
    const H: u32 = @intCast(c.hidden_size);
    const hc: u32 = @intCast(c.hc_count);
    var streams = d.streams;
    var nrm = norm;
    var normed = d.normed;
    var group = H;
    var eps: f32 = c.rms_norm_eps;
    var wmod = hc;
    // norm and int8 copy in one launch (each group must split into 64s)
    if (if (H % 64 == 0) try d.gpu.slotFor(d.normed, H * hc) else null) |sl| {
        var xq = sl.xq;
        var xs = sl.xs;
        var fast: u32 = @intFromBool(devstep.rms2048);
        var p1 = [_]?*anyopaque{ &streams, &nrm, &normed, &xq, &xs, &group, &eps, &wmod, &fast };
        try d.gpu.launch(d.k.rms_q, .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, &p1);
    } else {
        var p1 = [_]?*anyopaque{ &streams, &nrm, &normed, &group, &eps, &wmod };
        try d.gpu.launch(d.k.rms, .{ hc, 1, 1 }, .{ 256, 1, 1 }, 0, &p1);
        try d.gpu.quantX(d.normed, H * hc);
    }
}

/// streams += the mixer's output (d.y), or with moe_end the MoE block's (d.y plus the
/// gated shared expert), weighted by the inject weights. Given the next pre's norm, the
/// same launch leaves its normStreams in d.normed and this returns true (pre skips it).
pub fn addInto(d: *Dev, c: anytype, moe_end: bool, next_norm: ?Ptr) !bool {
    var streams = d.streams;
    var y = d.y;
    var shy = if (moe_end) d.shy else 0;
    var sc = if (moe_end) d.scale else 0;
    var inj = d.inj;
    var H: u32 = @intCast(c.hidden_size);
    var hc: u32 = @intCast(c.hc_count);
    if (next_norm) |nn| if (!devstep.no_fuse and H % 64 == 0) if (try d.gpu.slotFor(d.normed, H * hc)) |sl| {
        var nrm = nn;
        var normed = d.normed;
        var xq = sl.xq;
        var xs = sl.xs;
        var eps: f32 = c.rms_norm_eps;
        var fast: u32 = @intFromBool(devstep.rms2048);
        var p = [_]?*anyopaque{ &streams, &y, &shy, &sc, &inj, &nrm, &normed, &xq, &xs, &H, &eps, &hc, &fast };
        try d.gpu.launch(d.k.add_rms_q, .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
        return true;
    };
    if (moe_end) {
        var p = [_]?*anyopaque{ &streams, &y, &shy, &sc, &inj, &H, &hc };
        try d.gpu.launch(d.k.moe_out, grid(H * hc), .{ 256, 1, 1 }, 0, &p);
    } else {
        var p = [_]?*anyopaque{ &streams, &y, &inj, &H, &hc };
        try d.gpu.launch(d.k.inject_raw, grid(H * hc), .{ 256, 1, 1 }, 0, &p);
    }
    return false;
}

/// Routing on the GPU for this step's cached layers (xroute.zig), or null: the CPU
/// routes when something on the host needs its choices, or for lru2.
pub fn xrFor(d: *Dev, model: *const Model, st: *const State) !?*xroute.XRoute {
    const x = d.xc orelse return null;
    if (!(xroute.on or xroute.loop) or d.xr_off or devstep.cpu_route or devstep.serial_shared or d.dfr != null or @import("../handoff.zig").sync or hal.metal or hal.vulkan()) return null; // (k_xroute, k_xland: CUDA's)
    if (st.trace != null or route_trace.on() or st.route_hist != null) return null;
    if (x.s.o.policy != .lfu or d.pinned[0].host_ptr == null or d.pinned[1].host_ptr == null) return null;
    // slots to look up, for this model's layers (an MTP head's cache is one resident layer)
    if (x.quota == 0 or x.layers != model.layers.len or x.experts != model.cfg.num_experts) return null;
    try d.gpu.segEnd(); // its allocations sync the stream: no capture may be open
    if (d.xr == null) d.xr = xroute.XRoute.init(d.gpa, d.gpu, model.layers.len, model.cfg.num_experts, model.cfg.hidden_size) catch |e| {
        std.debug.print("gpu routing: {s}, on the CPU instead\n", .{@errorName(e)});
        d.xr_off = true;
        return null;
    };
    if (xroute.loop) if (!(d.xr.?.mapLayers(d.gpu, x, model) catch |e| {
        std.debug.print("gpu loop: {s}, the CPU routes instead\n", .{@errorName(e)});
        d.xr_off = true;
        return null;
    })) return null; // (pages still moving into RAM: the CPU routes this step)
    try d.xr.?.begin(d.gpu, x);
    return d.xr;
}

/// Layer li's routed and shared experts of d.xl on a Mac, routing included: in place on the GPU,
/// or on the CPU in the memory they share. False (nothing done): the general path.
pub fn unified(d: *Dev, c: anytype, st: *State, li: usize, m: anytype, scale_done: bool, ahead: ?*prefetch.Ahead, slots: bool) !bool {
    if (devstep.serial_shared or d.dfr != null) return false;
    // (on the GPU nobody on the host learns the choice)
    const told = devstep.cpu_route or st.bf16_experts or st.trace != null or route_trace.on() or st.route_hist != null or moe.routeBiasEps() != 0;
    if (!told) if (d.xw) |w| if (m.bp) |bp| if (w.has(li, bp)) {
        try w.route(off(d.xl, c.hidden_size), c.num_experts, c.norm_topk_prob);
        try d.shared(c, m, scale_done);
        try w.run(li, bp, d.xl, d.y);
        return true;
    };
    if (!told and slots) if (m.bp) |bp| if (d.xs.?.has(li, bp)) {
        try d.xs.?.run(d, c, li, m, scale_done);
        try xgpu_check.layer(d.xs.?, c, st, li, m, d.xl, d.y);
        return true;
    };
    try d.xh.run(d, c, st, li, m, scale_done, ahead);
    return true;
}

/// n floats from src to dst in VRAM, by kernel (inside the segment).
pub fn copyIn(d: *Dev, src: Ptr, dst: Ptr, n: usize) !void {
    var s = src;
    var t = dst;
    var nn: u32 = @intCast(n);
    var p = [_]?*anyopaque{ &s, &t, &nn };
    try d.gpu.launch(try d.gpu.func("k_fetch"), grid(n), .{ 256, 1, 1 }, 0, &p);
}

/// First half of the shared expert (reads d.xl -> writes d.sg, d.su, optional d.scale).
pub fn sharedIn(d: *Dev, c: anytype, m: anytype, scale_done: bool) !void {
    const gpu = d.gpu;
    try gpu.mvDevMany(&.{ m.sh_gate, m.sh_up }, d.xl, d.sg);
    if (!scale_done) {
        gpu.noBarrier();
        try gpu.mvDev(m.sh_scale, d.xl, d.scale);
    }
    _ = c;
}

/// Second half of the shared expert (reads d.sg/d.su -> writes d.shy).
pub fn sharedOut(d: *Dev, c: anytype, m: anytype) !void {
    const gpu = d.gpu;
    if (!devstep.no_fuse and c.shared_inter == 512 and try gpu.mvSiluDown(m.sh_down, d.sg, d.su, d.shy)) return;
    var sg = d.sg;
    var su = d.su;
    var S: u32 = @intCast(c.shared_inter);
    if (try gpu.slotFor(d.sg, S)) |sl| {
        var xq = sl.xq;
        var xs = sl.xs;
        var p1 = [_]?*anyopaque{ &sg, &su, &xq, &xs, &S };
        try gpu.launch(d.k.silu_q, warps64(S), .{ 256, 1, 1 }, 0, &p1);
    } else {
        var p1 = [_]?*anyopaque{ &sg, &su, &S };
        try gpu.launch(d.k.silu_mul, grid(S), .{ 256, 1, 1 }, 0, &p1);
    }
    try gpu.mvDev(m.sh_down, d.sg, d.shy);
}

/// The shared expert of x (d.xl): d.shy and its gate's input d.scale.
pub fn shared(d: *Dev, c: anytype, m: anytype, scale_done: bool) !void {
    try d.sharedIn(c, m, scale_done);
    try d.sharedOut(c, m);
}

/// After the step's last wait: the final streams too, if wanted (an MTP head reads them).
/// The stream is idle, so the copy waits on nothing.
pub fn streamsOut(d: *Dev, st: *State) !void {
    if (d.want_streams) try hal.Backend.download(std.mem.sliceAsBytes(st.streams), d.streams, d.gpu.stream);
    if (st.taps) |tp| try tp.land(d.gpu, 1);
}

/// The expert cache's fills of this step (timed).
pub fn fill(d: *Dev, st: *State) !void {
    const t0 = Gpu.now();
    defer st.step_prof.fill += Gpu.now() - t0;
    if (d.xc) |x| {
        x.fill_pool = st.pool;
        try x.flushFills();
    }
}
