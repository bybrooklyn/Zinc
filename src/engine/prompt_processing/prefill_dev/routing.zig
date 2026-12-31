//! The experts of a chunk, chosen on the card.
pub const State = @import("../../models/qwen4/state.zig").State;
pub const prefill = @import("../prefill.zig");
pub const attn = @import("../../attention/sparse/attn.zig");
pub const moe = @import("../../experts/choosing/moe.zig");
pub const xpf = @import("../experts/xpf.zig");
pub const PfAttn = @import("../../attention/sparse/pf_attn.zig").PfAttn;
pub const PfSel = @import("../../attention/sparse/pf_sel.zig").PfSel;
const ttft = @import("../ttft.zig");
const pp = @import("../pf_prof.zig");
const prefill_dev = @import("../prefill_dev.zig");
const buffers = @import("buffers.zig");
const Ptr = prefill_dev.Ptr;
pub const Bufs = buffers.Bufs;
const gpuRoutes = prefill_dev.gpuRoutes;

/// attn.chunkBy's picker at long context: the GPU's groups (pf_sel), then attention over
/// gathered K/V (pf_attn's gather mode) when their union fits.
pub const GatherBy = struct {
    s: *PfSel,
    x: ?*PfAttn,
    out: Ptr,
    codec: @import("../../models/qwen4/state.zig").KvCodec,
    pool: ?*@import("../../hardware/cpu/pool.zig").Pool = null,
    pub fn chunkSel(g: *GatherBy, li: usize, groups: anytype, p0: usize, n: usize, iq: []const f32, sel: []u32) !void {
        return g.s.chunkSel(li, groups, p0, n, iq, sel);
    }
    pub fn attend(g: *GatherBy, li: usize, as: *const attn.AttnState, p0: usize, n: usize, q: []const f32, sel: []const u32) !bool {
        _ = li;
        const x = g.x orelse return false;
        return x.gatherAttendPool(g.pool, as, g.codec, p0, n, q, sel, g.out);
    }
};

pub const Owed = struct { info: PfSel.GpuPrepInfo, from: [*]const u8 };

pub fn routeN(c: anytype, gpu: anytype, b: *Bufs, n: usize) !void {
    var pl = b.logits;
    var Eu: u32 = @intCast(c.num_experts);
    var ku: u32 = @intCast(c.top_k);
    var norm: u32 = @intFromBool(c.norm_topk_prob);
    var ps = b.rsel;
    var pw = b.rw;
    var p = [_]?*anyopaque{ &pl, &Eu, &ku, &norm, &ps, &pw };
    try gpu.launch(try gpu.func("k_route_n"), .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
}

/// ahead: routeAhead has the picks.
pub fn routedOnGpuRes(c: anytype, st: *State, x: *xpf.XPf, ch: *prefill.Chunk, b: *Bufs, li: usize, n: usize, ahead: bool) !void {
    const H = c.hidden_size;
    const E = c.num_experts;
    const gpu = x.gpu;
    const k = c.top_k;
    if (ahead) {
        try x.routeLand(ch.mb.sel[0 .. n * k], ch.mb.wts[0 .. n * k]);
        moe.sortSlots(&ch.mb, n * k, E);
    } else if (!gpuRoutes(k)) {
        try gpu.get(ch.mb.logits[0 .. n * E], b.logits);
        moe.group(c, st, li, &ch.mb, n, ch.xs[0 .. n * H]);
    } else {
        try routeN(c, gpu, b, n);
        try gpu.get(@ptrCast(ch.mb.sel[0 .. n * k]), b.rsel);
        try gpu.get(ch.mb.wts[0 .. n * k], b.rw);
        moe.sortSlots(&ch.mb, n * k, E);
    }
    const rtr = @import("../../experts/choosing/route_trace.zig");
    if (rtr.on()) rtr.add(c.layer_kinds.len, E, k, li, n, k, k, ch.mb.sel, ch.mb.wts);
    pp.mark(.route);
    const tm = @import("../../hardware/gpu.zig").Gpu.now();
    defer st.prof.moe += @import("../../hardware/gpu.zig").Gpu.now() - tm;
    var used: usize = 0;
    if (ttft.on()) for (0..E) |e| {
        used += @intFromBool(ch.mb.start[e + 1] > ch.mb.start[e]);
    };
    try x.launchRes(li, &ch.mb, n, b.x);
    ttft.experts(used, E, 0);
    try x.finish(n, b.y, false);
    pp.mark(.xsum);
}

pub fn routedOnGpu(c: anytype, st: *State, mo: *const moe.Moe, x: *xpf.XPf, ch: *prefill.Chunk, b: *Bufs, li: usize, n: usize) !void {
    const H = c.hidden_size;
    const E = c.num_experts;
    const gpu = x.gpu;
    const share = x.eg < E;
    const k = c.top_k;
    if (share) try gpu.get(ch.xs[0 .. n * H], b.x);
    if (!gpuRoutes(k)) {
        try gpu.get(ch.mb.logits[0 .. n * E], b.logits);
        moe.group(c, st, li, &ch.mb, n, ch.xs[0 .. n * H]); // (x only for hooks, off here)
    } else { // routed on the GPU (moe.route's picks and weights): n x k of each down, not the logits
        var pl = b.logits;
        var Eu: u32 = @intCast(E);
        var ku: u32 = @intCast(k);
        var norm: u32 = @intFromBool(c.norm_topk_prob);
        var ps = b.rsel;
        var pw = b.rw;
        var p = [_]?*anyopaque{ &pl, &Eu, &ku, &norm, &ps, &pw };
        try gpu.launch(try gpu.func("k_route_n"), .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
        try gpu.get(@ptrCast(ch.mb.sel[0 .. n * k]), b.rsel);
        try gpu.get(ch.mb.wts[0 .. n * k], b.rw);
        moe.sortSlots(&ch.mb, n * k, E);
    }
    const rtr = @import("../../experts/choosing/route_trace.zig");
    if (rtr.on()) rtr.add(c.layer_kinds.len, E, k, li, n, k, k, ch.mb.sel, ch.mb.wts);
    pp.mark(.route);
    const tm = @import("../../hardware/gpu.zig").Gpu.now();
    defer st.prof.moe += @import("../../hardware/gpu.zig").Gpu.now() - tm;
    var used: usize = 0;
    if (ttft.on()) for (x.gpuIds(li)) |e| {
        used += @intFromBool(ch.mb.start[e + 1] > ch.mb.start[e]);
    };
    const c0 = x.copied; // (the copies launch queues: this layer's late pieces and the next ones)
    try x.launch(li, &ch.mb, n, b.x);
    ttft.experts(used, x.eg, x.copied - c0);
    if (share) {
        const ys = ch.ys[0 .. n * H];
        const t1 = @import("../../hardware/gpu.zig").Gpu.now();
        moe.bpBatchIds(c, st, mo.bp.?, &ch.mb, n, ch.xs[0 .. n * H], ys, x.cpuIds(li));
        x.noteCpu(li, &ch.mb, @as(f64, @floatFromInt(@import("../../hardware/gpu.zig").Gpu.now() - t1)) / 1e6);
        try gpu.put(b.y, ys);
        pp.mark(.xcpu);
    }
    try x.finish(n, b.y, share);
    pp.mark(.xsum);
}
