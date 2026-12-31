//! A round's cached layers (round_dev.zig) routed on the GPU, 1 to max_rows rows at once:
//! xroute.zig for rows. k_route_rows picks, k_xroute_tab looks the choice up in a map in VRAM
//! and writes round_x.tables' tables, and the hits run at once, beside the shared expert.
//! The host stays a layer behind: layer l + 1's segment, which starts with l's gate and sum,
//! is queued before the host takes l's flag. With every expert in VRAM the gate opens by
//! itself and x never leaves the GPU; with misses the CPU runs them from x in mapped memory,
//! writes their rows there and gives the go. The host counts every pair in row order, layer
//! after layer, as round_x.mixed does: same counts, same fills, same bits.
//!
//! No slot moves under a pending layer: fills land after the round, and anything else that
//! could move one, or that blocks this thread on the GPU, first runs the pending layer's host
//! part (hal.Backend.before_wait). A move between layers sends a new map (XCache.moves).
//! A gate gives up after gate_ns, so no kernel spins for a host that is gone; finish sees it
//! and the round is run again with the CPU's routing (verify_dev.run).
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const B = hal.Backend;
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const prof = @import("../../hardware/gpu_prof.zig");
const debug_env = @import("debug_env");
const xnext = @import("../../xnext.zig");
const devstep = @import("../../text_generation/one_step/devstep.zig");
const Dev = devstep.Dev;
const Model = @import("../../models/qwen4/model.zig").Model;
const State = @import("../../models/qwen4/state.zig").State;
const XCache = @import("../vram_cache/xcache.zig").XCache;
const bpx = @import("../loading/bpx.zig");
const moe = @import("moe.zig");
const prefill = @import("../../prompt_processing/prefill.zig");
const batch_round = @import("../../text_generation/many_chats/batch_round.zig");
const round_x = @import("../../speculative_decoding/checking/round_x.zig");
const Prof = @import("../../speculative_decoding/checking/round_dev.zig").Prof;
const Ptr = hal.DevPtr;
const off = Dev.off;
const mh = @import("../vram_cache/xcache.zig").max_hits;

pub var on = true;
/// How long a gate waits for the CPU's rows.
pub var gate_ns: u64 = 1_000_000_000;
/// Rows a round may have here (hitsRowsBatch's most).
pub const max_rows = 16;
/// Tests: layer li's host part fails, or sleeps this many ms before its go.
pub var fail_layer: ?usize = null;
pub var late_ms: u64 = 0;

const none = std.math.maxInt(u32);
const stride_w = 2 * max_rows * mh; // u32 words of a layer's log: [n k] pairs | [n k] weights

pub const XRound = struct {
    gpa: std.mem.Allocator,
    layers: usize,
    experts: usize,
    ring: hal.HostRing = .{}, // flags [L] | go [L] | late [L] | logs [L][stride_w]
    rows: hal.HostRing = .{}, // the CPU's rows of a layer's misses, [max_rows mh][H]
    mirror: hal.HostRing = .{}, // the map as last sent, [L][E]
    fresh: bool = false, // the device map matches the mirror
    moves: u32 = 0, // XCache.moves the map was made at
    map: Ptr = 0, // [L][E] pool slot or ~0
    nm: Ptr = 0, // the CPU's pairs of the last lookup
    k: [2]hal.Func = .{ null, null },
    pend: ?usize = null, // the layer whose host part has not run yet
    err: ?anyerror = null, // from a host part run by before_wait
    // the round
    d: *Dev = undefined,
    m: *const Model = undefined,
    st: *State = undefined,
    ch: *prefill.Chunk = undefined,
    p: *Prof = undefined,
    xs: hal.HostRing = .{}, // ch.xs, mapped
    n: usize = 0,
    reruns: u64 = 0, // rounds run again on the CPU's routing
    next: ?*xnext.Next = null, // ZINC_L3_AHEAD: the experts read while the card chooses

    fn init(gpa: std.mem.Allocator, gpu: *Gpu, layers: usize, experts: usize, hidden: usize) !*XRound {
        const x = try gpa.create(XRound);
        x.* = .{ .gpa = gpa, .layers = layers, .experts = experts };
        errdefer x.deinit(gpu);
        x.k = .{ try gpu.func("k_xroute_tab"), try gpu.func("k_xroute_gate") };
        x.ring = try B.allocHostRing(layers * (3 + stride_w) * 4);
        x.mirror = try B.allocHostRing(layers * experts * 4);
        x.rows = try B.allocHostRing(max_rows * mh * hidden * 4);
        x.map = try gpu.allocFor(.scratch, layers * experts);
        x.nm = try gpu.allocFor(.scratch, 1);
        return x;
    }

    pub fn deinit(x: *XRound, gpu: *Gpu) void {
        x.release(gpu);
        if (x.next) |a| a.destroy();
        for ([_]*hal.HostRing{ &x.ring, &x.mirror, &x.rows }) |r| if (r.host_ptr != null) B.freeHostRing(r);
        for ([_]Ptr{ x.map, x.nm }) |p| if (p != 0) gpu.freeDev(p);
        x.gpa.destroy(x);
    }

    fn words(x: *const XRound) [*]volatile u32 {
        return @ptrCast(@alignCast(x.ring.host_ptr.?));
    }

    fn dev(x: *const XRound, word: usize) Ptr {
        return x.ring.dev_ptr + word * 4;
    }

    /// After a failed round: every go given, so no kernel waits for a host that left; idle.
    pub fn release(x: *XRound, gpu: *Gpu) void {
        B.before_wait = null;
        x.pend = null;
        gpu.segAbort();
        x.giveAll();
        B.syncStream(gpu.stream) catch {};
    }

    fn giveAll(x: *XRound) void {
        if (x.ring.host_ptr != null) for (x.layers..2 * x.layers) |i| @atomicStore(u32, @volatileCast(&x.words()[i]), 1, .release);
    }

    /// The cache's map to VRAM if it changed since the last one (fills landed, slots moved).
    fn sendMap(x: *XRound, gpu: *Gpu, xc: *const XCache) !void {
        const m: [*]u32 = @ptrCast(@alignCast(x.mirror.host_ptr.?));
        var changed = !x.fresh;
        for (m[0 .. x.layers * x.experts], xc.s.slot_of, 0..) |*v, sl, i| {
            const s = if (sl >= 0) xc.idAt(i, @intCast(sl)) else none;
            changed = changed or v.* != s;
            v.* = s;
        }
        x.moves = xc.moves;
        if (!changed) return;
        x.fresh = false;
        try gpu.segEnd();
        try B.upload(x.map, std.mem.sliceAsBytes(m[0 .. x.layers * x.experts]), gpu.stream);
        x.fresh = true;
    }

    /// The pending layer's host part: its flag, every pair counted in row order as
    /// round_x.mixed counts them, the misses run and the go given.
    fn host(x: *XRound) !void {
        const li = x.pend orelse return;
        x.pend = null;
        const d = x.d;
        const xc = d.xc.?;
        const c = &x.m.cfg;
        const H = c.hidden_size;
        const nk = x.n * c.top_k;
        const w = x.words();
        const t0 = Gpu.now();
        {
            if (x.next) |a| if (w[li] == 0) a.start(li, x.m.layers[li].moe.bp.?, xc.s.slot_of[li * x.experts ..][0..x.experts]);
            defer if (x.next) |a| a.stop();
            try B.waitFlag(&w[li], d.gpu.stream);
        }
        const t1 = Gpu.now();
        d.gpu.busy_ns += t1 - t0;
        defer {
            x.p.expert_ns += Gpu.now() - t1;
            x.st.step_prof.moe += Gpu.now() - t1;
        }
        if (fail_layer == li) return error.GpuSyncFailed;
        const log: [*]const u32 = @volatileCast(w + 3 * x.layers + li * stride_w);
        const m: [*]const u32 = @ptrCast(@alignCast(x.mirror.host_ptr.?));
        var mb = x.ch.mb;
        mb.slot_y = @as([*]f32, @ptrCast(@alignCast(x.rows.host_ptr.?)))[0 .. nk * H];
        var slots: [max_rows * mh]u32 = undefined; // the CPU's pairs, in order
        var nm: usize = 0;
        var hits: u64 = 0;
        var misses: [16]u64 = @splat(0); // distinct, one bit an expert
        for (log[0..nk], log[nk..][0..nk], 0..) |v, wb, i| {
            const e = v & 0xffff;
            const wt: f32 = @bitCast(wb);
            mb.sel[i] = e;
            mb.wts[i] = 0;
            if (v >> 16 & 1 == 0) continue; // weight 0
            const sl = xc.lookup(li, e) orelse none;
            if (sl != m[li * x.experts + e] or (sl != none) != (v >> 17 & 1 != 0)) return error.XRoundMismatch;
            if (sl != none) {
                hits += 1;
                continue;
            }
            mb.wts[i] = wt;
            slots[nm] = @intCast(i);
            nm += 1;
            misses[e / 64] |= @as(u64, 1) << @intCast(e % 64);
        }
        if (x.st.routes) |g| g.put(li, x.n, mb.sel, c.top_k);
        x.p.slots += nk;
        x.p.gpu_uses += hits;
        x.p.cached += 1;
        x.p.all_hit += @intFromBool(nm == 0);
        if ((w[li] == 2) != (nm > 0)) return error.XRoundMismatch;
        if (x.next) |a| a.took(li, misses);
        if (nm == 0) return;
        d.gpu.trips += 1;
        const mo = &x.m.layers[li].moe;
        moe.batchSlots(c, x.st, mo, li, &mb, x.n, x.ch.xs[0 .. x.n * H]);
        for (slots[0..nm], 0..) |sl, i| if (sl != i) @memcpy(mb.slot_y[i * H ..][0..H], mb.slot_y[sl * H ..][0..H]);
        if (late_ms > 0) {
            const end = Gpu.now() + late_ms * std.time.ns_per_ms;
            while (Gpu.now() < end) std.atomic.spinLoopHint();
        }
        @atomicStore(u32, @volatileCast(&w[x.layers + li]), 1, .release);
        for (misses, 0..) |set, i| {
            var b = set;
            while (b != 0) : (b &= b - 1) {
                x.p.distinct += 1;
                try xc.missed(li, i * 64 + @ctz(b), mo.bp.?);
            }
        }
    }

    fn beforeWait(ctx: *anyopaque) void {
        const x: *XRound = @ptrCast(@alignCast(ctx));
        x.host() catch |e| {
            x.err = e;
            x.giveAll(); // (the wait behind this call must end)
        };
    }

    /// The segment that waits for the pending layer sent, then that layer's host part. Before
    /// anything that waits on the GPU.
    pub fn drain(x: *XRound) !void {
        if (x.pend != null) {
            try x.d.gpu.segEnd();
            try x.host();
        }
        if (x.err) |e| return e;
    }

    /// After the round's last wait: nothing pending, no gate gave up.
    pub fn finish(x: *XRound) !void {
        B.before_wait = null;
        try x.drain();
        try B.syncStream(x.d.gpu.stream); // (every gate has ended; the round's copies waited already)
        for (x.words()[2 * x.layers .. 3 * x.layers]) |v| if (v != 0) return error.XRoundLate;
    }

    /// Layer li's routed and shared experts for the round's rows (router logits in
    /// d.pf.logits, x in d.pf.x): route, look up, the shared expert, the hits; the segment
    /// goes, the host takes the layer before, and the next segment starts with li's sum.
    pub fn layer(x: *XRound, li: usize, rx: *round_x.Scratch) !void {
        const d = x.d;
        const gpu = d.gpu;
        const xc = d.xc.?;
        const c = &x.m.cfg;
        const mo = &x.m.layers[li].moe;
        const bf = &d.pf;
        const n = x.n;
        if (x.moves != xc.moves) { // slots moved since the map was sent (an allocation refused)
            try x.drain();
            try gpu.segEnd();
            try B.syncStream(gpu.stream); // (an upload may still read the mirror)
            try x.sendMap(gpu, xc);
        }
        xc.note(li, n * c.top_k);
        xc.setLayer(mo.bp.?);
        try xc.routeRows(bf.logits, c.num_experts, c.top_k, c.norm_topk_prob, n);
        const O = off(rx.tw, rx.cap * (1 + mh));
        const W = off(rx.tw, 2 * rx.cap * (1 + mh));
        {
            var tb = xc.table;
            var w = xc.wts;
            var nn: u32 = @intCast(n);
            var k: u32 = @intCast(c.top_k);
            var mp = off(x.map, li * x.experts);
            var pT = rx.tw;
            var pO = O;
            var pW = W;
            var nm = x.nm;
            var log = x.dev(3 * x.layers + li * stride_w);
            var xp = bf.x;
            var hx = x.xs.dev_ptr;
            var H: u32 = @intCast(c.hidden_size);
            var fl = x.dev(li);
            var p = [_]?*anyopaque{ &tb, &w, &nn, &k, &mp, &pT, &pO, &pW, &nm, &log, &xp, &hx, &H, &fl };
            try gpu.launch(x.k[0], .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
        }
        try batch_round.shared(d, bf, c, mo, n, false);
        try round_x.cachedHits(d, xc, rx, c, mo.bp.?, n);
        if (x.moves != xc.moves) return error.XRoundMoved; // (the hits' table names the old slots)
        try gpu.segEnd();
        try x.drain();
        x.pend = li;
        {
            var nm = x.nm;
            var go = x.dev(x.layers + li);
            var late = x.dev(2 * x.layers + li);
            var ns = gate_ns;
            var p = [_]?*anyopaque{ &nm, &go, &late, &ns };
            try gpu.launch(x.k[1], .{ 1, 1, 1 }, .{ 1, 1, 1 }, 0, &p);
        }
        try xc.sumRows(n, O, W, rx.yk, x.rows.dev_ptr, bf.y);
    }

    /// Whether layer li of this round goes through layer (a cached layer, as round_x plans).
    pub fn takes(x: *const XRound, li: usize) bool {
        return round_x.cachedLayer(x.d, &x.m.cfg, x.st, &x.m.layers[li].moe, li);
    }
};

/// Whether an error of this path leaves the round to the CPU's routing (verify_dev.run).
pub fn again(e: anyerror) bool {
    return switch (e) {
        error.XRoundLate, error.XRoundMoved, error.XRoundMismatch => true,
        else => false,
    };
}

/// The round's GPU routing, begun, or null: the CPU routes when something on the host needs
/// its choices or its waits, off CUDA, for trees and for lru2. After the cache's beginToken,
/// outside any segment, the GPU done with the last round. Its layers' prof goes to p.
pub fn begin(d: *Dev, m: *const Model, st: *State, n: usize, segs: usize, ch: *prefill.Chunk, xs: hal.HostRing, p: *Prof) !?*XRound {
    const xc = d.xc orelse return null;
    if (!on or d.xrr_off or hal.metal or hal.hip or hal.api != .cuda or @import("../../text_generation/one_step/handoff.zig").sync) return null;
    if (segs != 1 or n > max_rows or !d.gpu.graphs_on or prof.on or prof.segs) return null;
    if (devstep.cpu_route or devstep.serial_shared or d.dfr != null or moe.routeBiasEps() != 0) return null;
    if (st.trace != null or @import("route_trace.zig").on() or st.route_hist != null or st.calib != null or st.collect != null) return null;
    const c = &m.cfg;
    try d.gpu.segEnd(); // (whatever sendMap does, the round's segments keep their numbers)
    if (xc.s.o.policy != .lfu or xc.quota == 0 or xc.layers != m.layers.len or xc.experts != c.num_experts or c.num_experts > 1024 or c.top_k > mh) return null;
    if (xs.host_ptr == null or @intFromPtr(ch.xs.ptr) != @intFromPtr(xs.host_ptr.?) or xs.bytes < n * c.hidden_size * 4) return null;
    if (d.xrr == null) d.xrr = XRound.init(d.gpa, d.gpu, m.layers.len, c.num_experts, c.hidden_size) catch |e| {
        std.debug.print("gpu routing of rounds: {s}, on the CPU instead\n", .{@errorName(e)});
        d.xrr_off = true;
        return null;
    };
    const x = d.xrr.?;
    if (x.next == null and debug_env.l3Ahead() > 0) if (st.pool) |pl| {
        x.next = xnext.Next.create(d.gpa, pl.io, x.layers, debug_env.l3Ahead()) catch null;
    };
    x.d, x.m, x.st, x.ch, x.p, x.xs, x.n = .{ d, m, st, ch, p, xs, n };
    x.pend = null;
    x.err = null;
    @memset(x.words()[0 .. 3 * x.layers], 0);
    try x.sendMap(d.gpu, xc);
    B.before_wait = .{ .ctx = x, .f = XRound.beforeWait };
    return x;
}
