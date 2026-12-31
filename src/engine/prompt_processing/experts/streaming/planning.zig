//! Which experts the card takes, and which the processor.
const std = @import("std");
const moe = @import("../../../experts/choosing/moe.zig");
const xhot = @import("../xhot.zig");
const xcost = @import("../xpf_cost.zig");
const xl = @import("../../../experts/loading/file/xlayout.zig");
const xpf = @import("../xpf.zig");
const B = xpf.B;
const Ptr = xpf.Ptr;
const copy_low = xpf.copy_low;
const probe_bytes = xpf.probe_bytes;
const betterCopyGbs = xpf.betterCopyGbs;
const CacheSrc = xpf.CacheSrc;
const XPf = xpf.XPf;
const Res = XPf.Res;

/// Attach the VRAM expert cache to reuse (audit B3): held experts copy
/// device-to-device into the ring. Between chunks only (prefill_dev sets it at
/// streamer creation); null detaches. The caller guarantees the spans agree
/// (H/I/E and slot layout; prefill_dev checks).
pub fn attachCache(x: *XPf, cs: ?CacheSrc) void {
    x.cache = cs;
    x.fresh = true;
}

/// Whether model layer li runs directly from VRAM-resident experts (live-checked against eviction).
pub fn hasRes(x: *const XPf, li: usize) bool {
    return li < x.res.len and x.res[li] != 0 and li < x.res_live.len and x.res_live[li] == x.res[li];
}

pub fn syncRes(x: *XPf) void {
    if (x.n_res == 0) return;
    for (x.res, 0..) |*p, li| {
        if (p.* != 0 and (li >= x.res_live.len or x.res_live[li] != p.*)) {
            p.* = 0;
            x.n_res -= 1;
        }
    }
}

/// Whether cached resident pointers still match XCache's current resident layers.
pub fn matchesRes(x: *const XPf, res: ?Res) bool {
    if (res == null) return x.n_res == 0;
    const r = res.?;
    if (x.n_res > 0 and (x.res_stride != r.stride or !std.mem.eql(usize, &x.res_off, &r.off))) return false;
    for (x.res, 0..) |p, li| {
        const cur: Ptr = if (li < x.res_elig.len and x.res_elig[li] and li < r.ptrs.len) r.ptrs[li] else 0;
        if (p != cur) return false;
    }
    return true;
}

/// At a chunk of n tokens' start: get the first layer's pieces copying under the trunk.
/// False: no VRAM for it now (the chunk's experts run on the CPU).
pub fn begin(x: *XPf, n: usize) !bool {
    return x.beginMode(n, true);
}

pub fn beginMode(x: *XPf, n: usize, want_stream: bool) !bool {
    const need_ring = want_stream and x.spans.len > 0;
    if (x.xq == 0 or (need_ring and x.ring == 0)) {
        if (x.xq != 0) x.release();
        var ok = try x.acquireMode(need_ring);
        x.syncRes();
        if (!ok and need_ring and x.n_res > 0) {
            ok = try x.acquireMode(false);
            x.syncRes();
        }
        if (!ok) return false;
    } else {
        x.syncRes();
    }
    if (need_ring and x.ring != 0) {
        x.settle();
        if (x.auto) try x.share(autoEg(x, n));
        if (x.fresh) { // nothing in flight: each layer's order for this chunk
            for (0..x.spans.len) |ix| x.decide(ix, n);
            x.fresh = false;
        }
        try x.seek(0);
    }
    return true;
}

/// Whether the ring and its buffers are held or can be had now (a streamer kept from the
/// last prompt holds none: release); they are taken here, before the first chunk.
pub fn takeRing(x: *XPf) !bool {
    if (x.spans.len == 0 or x.ring != 0) return true;
    if (x.xq != 0) x.release();
    const ok = try x.acquireMode(true);
    x.syncRes();
    return ok;
}

/// Places [0, eg) on the GPU from now on; copies in flight are drained first.
pub fn share(x: *XPf, eg: usize) !void {
    if (eg == x.eg) return;
    try x.drain();
    x.eg = eg;
    x.ppl = (eg + x.pe - 1) / x.pe;
    x.retable();
    x.fresh = true;
}

pub fn drain(x: *XPf) !void {
    try x.drainCopies();
    try B.syncStream(x.gpu.stream);
    x.rewind();
}

/// Rank each streamed layer's experts by a route profile (model layers; a layer it
/// lacks keeps id order). Between chunks only.
pub fn setHot(x: *XPf, h: *const xhot.Hot) !void {
    if (h.experts != x.E) return error.ShapeMismatch;
    try x.drain();
    for (x.lix, 0..) |ix, li| if (ix >= 0 and li < h.layers) {
        const o = @as(usize, @intCast(ix)) * x.E;
        var id: [xl.max_experts]u16 = undefined;
        for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
        xcost.shares(h.row(li), id[0..x.E], x.cost.trust, x.pshare[o..][0..x.E]);
    };
    x.profiled = true;
    x.forget();
}

/// A new prompt: rank by the profile alone.
pub fn forget(x: *XPf) void {
    if (x.last.len != x.spans.len * x.E) return; // (init failed partway)
    @memset(x.last, 0);
    x.pend = null;
    for (0..x.spans.len) |ix| x.rerank(ix);
    @memset(x.ranked, false);
    x.retable();
    x.fresh = true;
}

/// Streamed layer ix's rank and shares from the profile and, with adapt, the last chunk
/// (half each; without a profile, trust of the chunk and the rest uniform: chunks drift).
/// Equal scores keep id order: no profile, no chunk yet is today's order.
pub fn rerank(x: *XPf, ix: usize) void {
    const o = ix * x.E;
    const last = x.last[o..][0..x.E];
    var tot: f64 = 0;
    for (last) |v| tot += @floatFromInt(v);
    const w: f64 = if (!x.adapt or tot == 0) 0 else if (x.profiled) 0.5 else x.cost.trust;
    var sc: [xl.max_experts]u32 = undefined;
    for (sc[0..x.E], x.pshare[o..][0..x.E], last) |*s, p, v| {
        s.* = @intFromFloat(@round(1e8 * ((1 - w) * p + w * @as(f64, @floatFromInt(v)) / @max(tot, 1))));
    }
    xhot.rankOf(sc[0..x.E], x.rank[o..][0..x.E]);
    var id: [xl.max_experts]u16 = undefined;
    for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
    xcost.shares(sc[0..x.E], id[0..x.E], 1, x.hsc[o..][0..x.E]);
}

pub fn loadHot(x: *XPf, path: [:0]const u8) void {
    var h = xhot.load(x.gpa, path) catch |e| {
        std.debug.print("ZINC_XPF_HOT: cannot use {s} ({s}); experts stay in id order\n", .{ path, @errorName(e) });
        return;
    };
    defer h.deinit(x.gpa);
    x.setHot(&h) catch |e| std.debug.print("ZINC_XPF_HOT: {s} ({s})\n", .{ path, @errorName(e) });
}

pub fn retable(x: *XPf) void {
    for (0..x.spans.len) |ix| x.place(ix);
}

/// Layer ix's places at eg in its order (with skip, the hottest early ones first).
pub fn place(x: *XPf, ix: usize) void {
    const ids = x.ids[ix * x.E ..][0..x.E];
    const early = if (x.skip) @min(x.eg, @as(usize, x.je[ix]) * x.pe) else x.eg;
    if (x.ranked[ix]) return xhot.split(x.rank[ix * x.E ..][0..x.E], early, x.eg, ids);
    for (ids, 0..) |*v, e| v.* = @intCast(e);
}

/// Fraction of a layer's experts the attached VRAM cache holds (0 without one:
/// the cost model then picks exactly as before). Resident layers hold all;
/// slot layers hold only the experts a slot has landed (occupancy, not quota).
pub fn heldShareLayer(x: *const XPf, ix: usize) f32 {
    const cs = x.cache orelse return 0;
    return if (x.near) cs.held_share(cs.ctx, x.li_of(ix)) else 0;
}

/// Layer ix's order for chunks of n: hottest first where the model says it pays; with
/// skip, its pieces copied before its routing.
pub fn decide(x: *XPf, ix: usize, n: usize) void {
    const o = ix * x.E;
    const s = x.shape();
    const c = x.rates();
    const sc = x.hsc[o..][0..x.E];
    const rk = x.rank[o..][0..x.E];
    const ahead = xcost.layerBest(c, s, sc, rk, n, x.eg, x.pe, x.order, xcost.heldShare(x.heldShareLayer(ix), x.eg));
    x.ranked[ix] = ahead.hot;
    x.je[ix] = @intCast(x.ppl);
    defer x.place(ix);
    if (!x.skip) return;
    const t: ?f64 = if (x.tr[ix] > 0) x.tr[ix] * @as(f64, @floatFromInt(n)) else null;
    const j = if (x.early) |e| std.math.clamp(@as(usize, e), 1, x.ppl) else xcost.earlyPieces(c, s, n, x.eg, x.pe, t);
    var od: [xl.max_experts]f32 = undefined; // the odds a token routes to each, by the chunk before
    xcost.odds(x.last[o..][0..x.E], sc, n, x.k, od[0..x.E]);
    const sk = xcost.skipBest(c, s, sc, od[0..x.E], rk, n, x.eg, x.pe, j, x.order, null, xcost.heldShare(x.heldShareLayer(ix), x.eg));
    // where the model has it faster than copying ahead (both on its trunk; always at a
    // fixed ZINC_XPF_EARLY)
    if (x.early == null and sk.ms >= ahead.ms) return;
    x.ranked[ix] = sk.hot;
    x.je[ix] = @intCast(j);
}

/// At a long prompt's start: a copy rate that was measured low is measured again (not
/// one set by ZINC_XPF_COST), where the probe's VRAM is free: it is nobody's to ask for.
pub fn recheckCopy(x: *XPf) void {
    const had = xpf.measured_copy_gbs orelse return;
    if (x.cost.copy_gbs != had or had >= copy_low) return;
    if (x.gpu.freeVram() < 2 * probe_bytes) return;
    x.cost.copy_gbs = betterCopyGbs() orelse return;
    if (x.cost.copy_gbs > had and !@import("builtin").is_test) std.debug.print("prefill: the copy to VRAM measures {d:.1} GB/s now, {d:.1} before\n", .{ x.cost.copy_gbs, had });
}

/// The cost model's rates, the CPU's scaled by its measured time.
pub fn rates(x: *const XPf) xcost.Cost {
    var c = x.cost;
    c.slot_us *= x.cpu_k;
    c.read_us *= x.cpu_k;
    return c;
}

/// The caller's CPU share of model layer li (cpuIds) took ms (summed over the chunk).
pub fn noteCpu(x: *XPf, li: usize, b: *const moe.Batch, ms: f64) void {
    x.cpu_t[0] += ms;
    x.cpu_t[1] += xcost.cpuUs(x.cost, x.shape(), b.start, x.cpuIds(li)) / 1e3;
}

/// Between chunks: cpu_k half way to the last chunk's measured over modelled CPU time,
/// so the split follows this machine and its load, not one layer's noise. No ceiling
/// (xpf_cost.nextCpuK): a slow CPU's factor is respected, not clamped to 4x.
pub fn settle(x: *XPf) void {
    defer x.cpu_t = .{ 0, 0 };
    x.cpu_k = xcost.nextCpuK(x.cpu_k, x.cpu_t[0], x.cpu_t[1]);
}

pub fn shape(x: *const XPf) xcost.Shape {
    return xcost.Shape.of(x.E, x.k, x.H, x.I, if (x.xb > 0) x.xb else x.per[0] + x.per[1] + x.per[2] + x.per[3]);
}

/// Model layer li's experts on the GPU (ascending), then the CPU's.
pub fn gpuIds(x: *const XPf, li: usize) []const u16 {
    return x.ids[@as(usize, @intCast(x.lix[li])) * x.E ..][0..x.eg];
}

pub fn cpuIds(x: *const XPf, li: usize) []const u16 {
    return x.ids[@as(usize, @intCast(x.lix[li])) * x.E ..][x.eg..x.E];
}

/// Mean held share over the streamed layers (0 with no cache): the split's copy
/// term shrinks by it, so a cache holding a quarter of a layer streams more.
pub fn heldMean(x: *const XPf) f32 {
    if (x.cache == null or x.spans.len == 0) return 0;
    var t: f64 = 0;
    for (0..x.spans.len) |ix| t += x.heldShareLayer(ix);
    return @floatCast(t / @as(f64, @floatFromInt(x.spans.len)));
}

/// The GPU's experts for a chunk of n: the least summed layer time (xpf_cost.zig) over
/// whole pieces, each layer in its faster order, from hsc (profile and chunk before;
/// uniform without either). The current eg stays unless 2% slower: a change drains the
/// copies in flight.
pub fn autoEg(x: *const XPf, n: usize) usize {
    const s = x.shape();
    var u: [xl.max_experts]f32 = undefined;
    var id: [xl.max_experts]u16 = undefined;
    @memset(u[0..x.E], 1 / @as(f32, @floatFromInt(x.E)));
    for (id[0..x.E], 0..) |*v, e| v.* = @intCast(e);
    const one = x.hsc.len == 0;
    const sc = if (one) u[0..x.E] else x.hsc;
    const rk = if (one) id[0..x.E] else x.rank;
    const c = x.rates();
    const eg = xcost.pick(c, s, sc, rk, n, x.pe, x.order, x.heldMean());
    if (eg == x.eg or x.eg == 0 or x.eg > x.E) return eg;
    const t = xcost.total(c, s, sc, rk, n, eg, x.pe, x.order, x.heldMean());
    return if (t < 0.98 * xcost.total(c, s, sc, rk, n, x.eg, x.pe, x.order, x.heldMean())) eg else x.eg;
}
