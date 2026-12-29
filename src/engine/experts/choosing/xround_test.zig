//! A round's cached layers routed on the GPU (xround.zig) against the CPU's routing: the same
//! rounds from the same state, prompt, placement and cache down both paths. Logits, streams,
//! counts, slots and fills are the same bits.
const std = @import("std");
const t = std.testing;
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const offload = @import("../loading/offload.zig");
const model_zig = @import("../../models/qwen4/model.zig");
const devstep = @import("../../text_generation/one_step/devstep.zig");
const verify_dev = @import("../../speculative_decoding/checking/verify_dev.zig");
const round_dev = @import("../../speculative_decoding/checking/round_dev.zig");
const xcache = @import("../vram_cache/xcache.zig");
const xround = @import("xround.zig");
const bpx = @import("../loading/bpx.zig");
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const det = @import("../../text_generation/one_step/determinism_test.zig");

const prompt = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79 };
const rounds = 12;

const Cfg = struct {
    on: bool,
    n: usize, // rows a round; 0: 1 to 5 in turn
    slots: usize,
    seed: bool = false, // every slot filled before the first round
    res: ?usize = null, // this layer's experts resident
    keep_all: bool = true,
    streams: bool = true,
};

const Got = struct {
    a: std.heap.ArenaAllocator,
    logits: std.ArrayList(u32) = .empty,
    streams: std.ArrayList(u32) = .empty,
    cache: std.ArrayList(u32) = .empty, // after each round: counts, their tokens, slots, owners, places, fills
    stats: [3]u64 = undefined, // hits, lookups, fills
    cached: u64 = 0,
    all_hit: u64 = 0,
    slots: u64 = 0,
    gpu_uses: u64 = 0,
    distinct: u64 = 0,
    trips: u64 = 0,
    routed: bool = false, // xround ran
    reruns: u64 = 0,
    replays: u64 = 0,
    rerecords: u64 = 0,
};

fn cudaGpu() !*Gpu {
    const gpu = Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    if (hal.api == .cuda and !hal.hip and !hal.metal) return gpu;
    gpu.deinit();
    return @import("../../../tests/testkit.zig").skip("xround's kernels are CUDA only", .{});
}

/// The widest half a slot takes.
var widest_bits: [2]u8 = .{ 4, 4 };

/// The cache's slots filled with each layer's first experts, as fills would leave them.
fn seedSlots(d: *devstep.Dev, m: *const model_zig.Model) !void {
    const x = d.xc.?;
    for (m.layers, 0..) |*l, li| {
        const bp = l.moe.bp.?;
        if (!bpx.cacheable(bp)) continue;
        for (x.s.base[li]..x.s.base[li + 1], 0..) |sl, e| {
            try x.fillSlot(li, e, sl, bp);
            x.s.owner[sl] = @intCast(e);
            x.s.slot_of[li * x.experts + e] = @intCast(sl);
        }
    }
}

fn make(gpu: *Gpu, m: *model_zig.Model, slots: usize) !*devstep.Dev {
    const c = &m.cfg;
    const d = try devstep.Dev.init(t.allocator, gpu, m);
    errdefer d.deinit();
    if (d.xc) |x| x.deinit();
    d.xc = null;
    const sb = xcache.XCache.slotBytesBits(c.hidden_size, c.moe_inter, widest_bits);
    d.xc = (try xcache.XCache.init(t.allocator, gpu, m.layers.len, c.num_experts, c.hidden_size, c.moe_inter, slots * m.layers.len * sb, c.top_k, .{ .bits = widest_bits })).?;
    try d.xc.?.takeModel(m.layers);
    if (m.layers[0].moe.bp.?.rot != null) d.xc.?.rot = try @import("../vram_cache/xrot.zig").XRot.init(t.allocator, gpu, c.hidden_size, c.moe_inter) orelse return error.SkipZigTest;
    return d;
}

/// `rounds` rounds after the prompt, each cut back to some of its rows (or kept whole).
fn play(gpu: *Gpu, m: *model_zig.Model, pool: ?*Pool, cfg: Cfg) !Got {
    const c = &m.cfg;
    const V = c.vocab_size;
    var g: Got = .{ .a = .init(t.allocator) };
    errdefer g.a.deinit();
    const a = g.a.allocator();
    const on = xround.on;
    defer xround.on = on;
    xround.on = cfg.on;
    const d = try make(gpu, m, cfg.slots);
    defer d.deinit();
    if (cfg.seed) try seedSlots(d, m);
    if (cfg.res) |li| try d.xc.?.makeResident(li, m.layers[li].moe.bp.?, .experts);
    var st = try model_zig.State.init(t.allocator, m);
    defer st.deinit();
    st.gpu = gpu;
    st.pool = pool;
    _ = try m.prefill(&st, &prompt, false, null);
    try d.push(&st);
    st.dev = d;
    var r0: [2]u64 = undefined; // graphs once each size's segments are recorded
    var prng = std.Random.DefaultPrng.init(0x90 + cfg.n);
    const rnd = prng.random();
    const H4 = st.streams.len;
    for (0..rounds) |i| {
        if (i == 3) r0 = .{ gpu.replays, gpu.rerecords };
        const n = if (cfg.n == 0) 1 + i % 5 else cfg.n;
        var toks: [5]u32 = undefined;
        for (&toks) |*v| v.* = rnd.uintLessThan(u32, 320);
        const lg = try a.alloc(f32, n * V);
        const sm = try a.alloc(f32, n * H4);
        try verify_dev.run(m, &st, d, toks[0..n], &.{n}, lg, if (cfg.streams) sm else null);
        try g.logits.appendSlice(a, @ptrCast(lg));
        if (cfg.streams) try g.streams.appendSlice(a, @ptrCast(sm));
        const x = d.xc.?;
        try g.cache.appendSlice(a, @ptrCast(x.s.cnt));
        try g.cache.appendSlice(a, x.s.at);
        try g.cache.appendSlice(a, @ptrCast(x.s.slot_of));
        try g.cache.appendSlice(a, @ptrCast(x.s.owner));
        try g.cache.appendSlice(a, x.phys);
        try g.cache.append(a, @intCast(x.s.fills));
        try verify_dev.keep(m, &st, d, 0, toks[0..n], if (cfg.keep_all) n else 1 + rnd.uintLessThan(usize, n));
    }
    const p = d.vf.?.prof;
    g.stats = .{ d.xc.?.s.hits, d.xc.?.s.lookups, d.xc.?.s.fills };
    g.cached, g.all_hit, g.slots, g.gpu_uses, g.distinct, g.trips = .{ p.cached, p.all_hit, p.slots, p.gpu_uses, p.distinct, p.trips };
    g.routed = d.xrr != null;
    g.reruns = if (d.xrr) |r| r.reruns else 0;
    g.replays = gpu.replays - r0[0];
    g.rerecords = gpu.rerecords - r0[1];
    try t.expect(hal.Backend.before_wait == null);
    try t.expect(!gpu.failed);
    return g;
}

fn sameRun(a: *const Got, b: *const Got) !void {
    try t.expectEqualSlices(u32, a.logits.items, b.logits.items);
    try t.expectEqualSlices(u32, a.streams.items, b.streams.items);
    try t.expectEqualSlices(u32, a.cache.items, b.cache.items);
    try t.expectEqual(a.stats, b.stats);
    try t.expectEqual(.{ a.cached, a.all_hit, a.slots, a.gpu_uses, a.distinct }, .{ b.cached, b.all_hit, b.slots, b.gpu_uses, b.distinct });
}

/// Both paths; the GPU-routed run.
fn both(gpu: *Gpu, m: *model_zig.Model, pool: ?*Pool, cfg_: Cfg) !Got {
    var cfg = cfg_;
    cfg.on = false;
    var a = try play(gpu, m, pool, cfg);
    defer a.a.deinit();
    try t.expect(!a.routed);
    cfg.on = true;
    var b = try play(gpu, m, pool, cfg);
    errdefer b.a.deinit();
    try t.expect(b.routed);
    try t.expectEqual(0, b.reruns);
    try sameRun(&a, &b);
    try t.expect(b.trips < a.trips);
    return b;
}

const Rig = struct {
    gpu: *Gpu,
    w: det.Wide,
    pool: *Pool,

    fn init(r: *Rig) !void {
        r.gpu = try cudaGpu();
        errdefer r.gpu.deinit();
        try r.w.init();
        errdefer r.w.deinit();
        _ = try offload.upload(r.gpu, &r.w.model, .{ .reserve = 0 });
        r.pool = try Pool.create(t.allocator, t.io, 4);
        devstep.gpu_attn = true;
    }

    fn deinit(r: *Rig) void {
        devstep.gpu_attn = false;
        r.pool.destroy();
        r.w.deinit();
        r.gpu.deinit();
    }
};

fn sweep(r: *Rig) !void {
    const E = r.w.model.cfg.num_experts;
    var some_hit = false;
    var some_miss = false;
    for (0..6) |n| {
        // every expert in VRAM: no layer waits for the CPU, nothing filled
        var hit = try both(r.gpu, &r.w.model, r.pool, .{ .on = true, .n = n, .slots = E, .seed = true });
        defer hit.a.deinit();
        try t.expect(hit.cached > 0);
        try t.expectEqual(hit.cached, hit.all_hit);
        try t.expectEqual(0, hit.stats[2]);
        // from an empty cache (the first round is all misses), filling and evicting
        for ([_]usize{ 1, 3, E - 1 }) |slots| {
            var g = try both(r.gpu, &r.w.model, r.pool, .{ .on = true, .n = n, .slots = slots, .keep_all = slots == 3, .streams = slots != 1 });
            defer g.a.deinit();
            try t.expect(g.stats[2] > slots); // fills between the rounds
            some_hit = some_hit or g.all_hit > 0;
            some_miss = some_miss or g.all_hit < g.cached;
        }
    }
    try t.expect(some_hit and some_miss);
}

test "rounds routed on the GPU are the CPU routing's, bit for bit: 1 to 5 rows, hits, misses, fills between" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try sweep(&r);
}

test "rounds routed on the GPU with rotated experts are the CPU routing's, bit for bit" {
    det.rotate_seed = 0x5eed;
    defer det.rotate_seed = null;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try sweep(&r);
}

test "rounds routed on the GPU with tcq3r and tcq4 experts in every layer are the CPU routing's, bit for bit" {
    const one = xcache.one_size;
    defer xcache.one_size = one;
    xcache.one_size = true; // (every slot filled by hand: seedSlots)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try @import("../vram_cache/xmix_test.zig").trellisFile(&r.w, null, 7);
    try sweep(&r);
}

test "rounds routed on the GPU with halves of every format in every layer are the CPU routing's, bit for bit" {
    const xmix = @import("../vram_cache/xmix_test.zig");
    const one = xcache.one_size;
    defer {
        xcache.one_size = one;
        widest_bits = .{ 4, 4 };
    }
    widest_bits = .{ 8, 8 };
    xcache.one_size = true; // (every slot filled by hand: seedSlots)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try xmix.kindsFile(&r.w, null, 7, &xmix.wide_kinds, &(xmix.wide_kinds ++ .{ .tcq3r, .tcq4 }));
    for (r.w.model.layers) |*l| try t.expect(bpx.isWide(l.moe.bp.?));
    try sweep(&r);
    // slots filled by the rounds themselves, and a layer resident, packed. (The tiny model's pool is one slab of the
    // driver's 2 MiB, so one slot size: xmix_test.zig has the several sizes.)
    xcache.one_size = false;
    for ([_]usize{ 3, r.w.model.cfg.num_experts }) |slots| {
        var g = try both(r.gpu, &r.w.model, r.pool, .{ .on = true, .n = 0, .slots = slots, .res = 2 });
        defer g.a.deinit();
        try t.expect(g.cached > 0 and g.stats[2] > 0);
    }
}

test "rounds routed on the GPU: layers the cache cannot take, and resident ones, between the routed ones" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const m = &r.w.model;
    var l = bpx.Layout.forModel(m);
    for (0..l.layers) |li| {
        l.plan.gu[li] = if (li % 3 == 1) .q8 else .q4;
        l.plan.dn[li] = if (li % 3 == 1) .q8 else .bp3;
    }
    const bytes = try r.w.arena.allocator().alignedAlloc(u8, .@"64", l.fileBytes());
    var sink: bpx.MemSink = .{ .bytes = bytes };
    _ = try bpx.fillPlan(t.allocator, null, m, null, null, &l.plan, false, &sink, null);
    try bpx.attach(m, bytes);
    var g = try both(r.gpu, m, r.pool, .{ .on = true, .n = 0, .slots = 3, .res = 2 });
    defer g.a.deinit();
    // layer 1 (and 4) on the CPU, 2 resident, the others through the cache
    var want: usize = 0;
    for (m.layers, 0..) |*y, li| want += @intFromBool(li != 2 and bpx.cacheable(y.moe.bp.?));
    try t.expect(want >= 2 and want < m.layers.len - 1);
    try t.expectEqual(rounds * want, g.cached);
}

test "rounds routed on the GPU replay their graphs whatever hits" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var g = try both(r.gpu, &r.w.model, r.pool, .{ .on = true, .n = 4, .slots = 3 });
    defer g.a.deinit();
    try t.expectEqual(0, g.rerecords);
    try t.expect(g.replays >= (rounds - 3) * r.w.model.layers.len);
}

test "a host part that fails gives every gate its go: the round fails, the GPU is free, the next round is right" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const m = &r.w.model;
    const V = m.cfg.vocab_size;
    const toks = [_]u32{ 17, 250, 99, 4, 61 };
    const lg = try t.allocator.alloc(f32, 2 * toks.len * V);
    defer t.allocator.free(lg);
    defer xround.fail_layer = null;
    defer xround.on = true;
    for (0..2) |mode| {
        xround.on = mode == 1;
        const d = try make(r.gpu, m, 2);
        defer d.deinit();
        var st = try model_zig.State.init(t.allocator, m);
        defer st.deinit();
        st.gpu = r.gpu;
        st.pool = r.pool;
        _ = try m.prefill(&st, &prompt, false, null);
        try d.push(&st);
        st.dev = d;
        const out = lg[mode * toks.len * V ..][0 .. toks.len * V];
        if (mode == 1) for (0..m.layers.len) |li| {
            xround.fail_layer = li;
            var v0 = try model_zig.State.init(t.allocator, m); // (a state of its own: a failed round's is lost)
            defer v0.deinit();
            v0.gpu = r.gpu;
            v0.pool = r.pool;
            _ = try m.prefill(&v0, &prompt, false, null);
            try d.push(&v0);
            v0.dev = d;
            const t0 = Gpu.now();
            try t.expectError(error.GpuSyncFailed, verify_dev.run(m, &v0, d, &toks, &.{toks.len}, out, null));
            try hal.Backend.syncStream(r.gpu.stream);
            try t.expect(Gpu.now() - t0 < xround.gate_ns / 2); // released, not timed out
            try t.expect(hal.Backend.before_wait == null);
        };
        xround.fail_layer = null;
        try d.push(&st);
        try verify_dev.run(m, &st, d, &toks, &.{toks.len}, out, null);
    }
    try t.expectEqualSlices(u32, @ptrCast(lg[0 .. toks.len * V]), @ptrCast(lg[toks.len * V ..]));
}

test "a gate the host is late for gives up, and the round runs again on the CPU's routing" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const m = &r.w.model;
    var a = try play(r.gpu, m, r.pool, .{ .on = false, .n = 3, .slots = 2 });
    defer a.a.deinit();
    const ns = xround.gate_ns;
    defer xround.gate_ns, xround.late_ms = .{ ns, 0 };
    xround.gate_ns = 1_000_000;
    xround.late_ms = 5;
    var b = try play(r.gpu, m, r.pool, .{ .on = true, .n = 3, .slots = 2 });
    defer b.a.deinit();
    try t.expect(b.reruns > 0);
    // (the counts are not the same: a rerun counts its experts again)
    try t.expectEqualSlices(u32, a.logits.items, b.logits.items);
    try t.expectEqualSlices(u32, a.streams.items, b.streams.items);
}

/// Mid-round, with a layer pending: this thread blocks on the GPU, and at one layer the slots
/// move (as xadapt's shrink on a refused allocation does).
const Mid = struct {
    var slots: usize = 0;
    var at: usize = 0;
    var calls: usize = 0;
    fn f(d: *devstep.Dev, li: usize) anyerror!void {
        calls += 1;
        try d.gpu.segEnd(); // the gate is on the GPU now
        try hal.Backend.syncStream(d.gpu.stream);
        if (li == at) {
            try d.xc.?.setQuota(0, slots);
            slots = if (slots == 2) 3 else 2;
        }
    }
};

test "a wait in the middle of a round runs the pending layer first; slots that move send a new map" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const m = &r.w.model;
    defer round_dev.test_mid = null;
    round_dev.test_mid = Mid.f;
    for (0..m.layers.len) |at| {
        var g: [2]Got = undefined;
        for (&g, 0..) |*o, mode| {
            Mid.slots, Mid.at, Mid.calls = .{ 2, at, 0 };
            o.* = play(r.gpu, m, r.pool, .{ .on = mode == 1, .n = 4, .slots = 3 }) catch |e| {
                if (mode == 1) g[0].a.deinit();
                return e;
            };
        }
        defer for (&g) |*o| o.a.deinit();
        try t.expect(Mid.calls > 0 and g[1].routed);
        try t.expectEqual(0, g[1].reruns);
        try sameRun(&g[0], &g[1]);
    }
}

test "rounds the CPU must route stay on its path: lru2, a tree, a trace of the routes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const m = &r.w.model;
    const V = m.cfg.vocab_size;
    const toks = [_]u32{ 17, 250, 99, 4 };
    const lg = try t.allocator.alloc(f32, toks.len * V);
    defer t.allocator.free(lg);
    const hist = try t.allocator.alloc(u32, m.layers.len * m.cfg.num_experts);
    defer t.allocator.free(hist);
    @memset(hist, 0);
    for (0..4) |kind| {
        const d = try make(r.gpu, m, 2);
        defer d.deinit();
        if (kind == 0) d.xc.?.s.o.policy = .lru2;
        var st = try model_zig.State.init(t.allocator, m);
        defer st.deinit();
        st.gpu = r.gpu;
        _ = try m.prefill(&st, &prompt, false, null);
        try d.push(&st);
        st.dev = d;
        if (kind == 2) st.route_hist = hist;
        defer st.route_hist = null;
        try verify_dev.run(m, &st, d, &toks, if (kind == 1) &.{ 2, 2 } else &.{toks.len}, lg, null);
        try t.expectEqual(kind == 3, d.xrr != null);
    }
}
