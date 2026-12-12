//! The warm start (xfreq.zig) on the GPU: chunks land the right bytes, the budget and a
//! failed chunk end it, a resize between chunks keeps the map true, greedy output is the
//! cold cache's, and the governor's poll seeds the cache with no request.
const std = @import("std");
const t = std.testing;
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const bpx = @import("bpx.zig");
const xcache = @import("xcache.zig");
const XCache = xcache.XCache;
const xfreq = @import("xfreq.zig");
const xadapt = @import("xadapt.zig");
const xat = @import("xadapt_test.zig");
const qwen4 = @import("model.zig");
const offload = @import("offload.zig");
const placement = @import("placement.zig");
const gov = @import("../gov/governor.zig");
const Wide = @import("determinism_test.zig").Wide;
const code = xat.code;

/// Arm x's warm start as serve does (load, with a variant set).
fn arm(x: *XCache, layers: []const ?bpx.Layer) !*xfreq.Warm {
    xfreq.variant = 1;
    defer xfreq.variant = null;
    xfreq.load(x, layers);
    return xfreq.active orelse error.NotArmed;
}

/// Slots holding an expert; none left busy (a -2 is never admitted again).
fn mapped(x: *const XCache) !usize {
    var n: usize = 0;
    for (x.s.owner) |o| {
        try t.expect(o >= -1);
        n += @intFromBool(o >= 0);
    }
    for (x.s.slot_of) |v| try t.expect(v >= -1);
    return n;
}

/// L layers of E made-up experts (BP3 gate_up, Q4 down) at hidden hs, inter is; every tile
/// byte of (li, e) is 1 + li*16 + e, so a slot's first byte says which expert landed.
const Syn = struct {
    xm: []bpx.XMat,
    layers: []?bpx.Layer,
    mem: []align(64) u8,

    fn init(L: usize, E: usize, hs: usize, is: usize) !Syn {
        const a = t.allocator;
        const gb = 2 * is / 8 * (hs / 128) * 3 * 128;
        const db = hs / 8 * (is / 128) * 4 * 128;
        const gs = 2 * is * (hs / 128);
        const per = gb + db + 2 * (gs + hs * (is / 128));
        const s: Syn = .{ .xm = try a.alloc(bpx.XMat, 2 * L * E), .layers = try a.alloc(?bpx.Layer, L), .mem = try a.alignedAlloc(u8, .@"64", L * E * per) };
        for (0..L * E) |k| {
            const p = s.mem[k * per ..][0..per];
            const m: u8 = @truncate(1 + k / E * 16 + k % E);
            @memset(p[0..gb], m);
            @memset(p[gb..][0..db], m +% 100);
            @memset(p[gb + db ..], 0);
            const sc: [*]u16 = @ptrCast(@alignCast(p[gb + db ..].ptr));
            s.xm[k] = .init(.bp3, 2 * is, hs, p.ptr, sc);
            s.xm[L * E + k] = .init(.q4, hs, is, p[gb..].ptr, sc + gs);
        }
        for (s.layers, 0..) |*l, li| l.* = .{ .gu = s.xm[li * E ..][0..E], .dn = s.xm[L * E + li * E ..][0..E] };
        return s;
    }

    fn deinit(s: Syn) void {
        t.allocator.free(s.xm);
        t.allocator.free(s.layers);
        t.allocator.free(s.mem);
    }
};

/// Every mapped slot's first byte is its expert's marker (Syn), and slot_of agrees.
fn expectMarkers(x: *XCache) !void {
    const back = try t.allocator.alloc(u8, x.slot_bytes);
    defer t.allocator.free(back);
    for (0..x.layers) |li| for (x.s.base[li]..x.s.base[li + 1]) |sl| {
        const o = x.s.owner[sl];
        if (o < 0) continue;
        try hal.Backend.download(back, x.pool + x.phys[sl] * x.stride, x.gpu.stream);
        try hal.Backend.syncStream(x.gpu.stream);
        try t.expectEqual(@as(u8, @truncate(1 + li * 16 + @as(usize, @intCast(o)))), back[0]);
        try t.expectEqual(@as(i32, @intCast(sl)), x.s.slot_of[li * x.experts + @as(usize, @intCast(o))]);
    };
}

test "warm start: load uploads nothing; chunks land the right bytes; the budget and a failed chunk end it, their slots empty" {
    const gpu = Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const s = try Syn.init(2, 4, 128, 128);
    defer s.deinit();
    const sb = XCache.slotBytes(128, 128);
    const saved = xfreq.step_bytes;
    xfreq.step_bytes = sb; // a slot a decode step: the fill is seen chunk by chunk
    defer xfreq.step_bytes = saved;
    { // heat: layer 0's expert 3 hottest, then layer 1's expert 2; the rest spread
        const x = (try XCache.init(t.allocator, gpu, 2, 4, 128, 128, 4 * sb, 3, .{})).?;
        defer x.deinit();
        x.s.cnt[3] = 30;
        x.s.cnt[4 + 2] = 20;
        @memset(x.s.at, x.s.token);
        const held = x.heldBytes();
        _ = try arm(x, s.layers);
        try t.expectEqual(@as(usize, 0), try mapped(x)); // 'ready' waits for none of it
        try x.flushFills(); // a decode step
        try t.expectEqual(@as(usize, 1), try mapped(x));
        try t.expectEqual(@as(i32, 0), x.s.slot_of[3]);
        while (xfreq.active != null) try x.flushFills();
        try t.expectEqual(@as(usize, 4), try mapped(x));
        try t.expectEqual(@as(i32, 2), x.s.slot_of[4 + 2]);
        try t.expectEqual(held, x.heldBytes()); // no VRAM of its own
        try expectMarkers(x);
    }
    { // no heat, driven by the governor's tick: expert 0 then 1 of every layer
        const x = (try XCache.init(t.allocator, gpu, 2, 4, 128, 128, 4 * sb, 3, .{})).?;
        defer x.deinit();
        _ = try arm(x, s.layers);
        while (xfreq.idleTick()) {}
        for (0..2) |li| {
            try t.expectEqual(@as(i32, @intCast(x.s.base[li])), x.s.slot_of[li * 4 + 0]);
            try t.expectEqual(@as(i32, @intCast(x.s.base[li] + 1)), x.s.slot_of[li * 4 + 1]);
        }
        try expectMarkers(x);
    }
    { // a 30 s gap (a prefill held the gate) spends little of the budget; spent, it ends
        const x = (try XCache.init(t.allocator, gpu, 2, 4, 128, 128, 4 * sb, 3, .{})).?;
        defer x.deinit();
        const w = try arm(x, s.layers);
        try x.flushFills();
        w.last -|= 30 * std.time.ns_per_s;
        try x.flushFills();
        try t.expect(xfreq.active == w and w.spent < 1 * std.time.ns_per_s);
        try t.expectEqual(@as(usize, 2), try mapped(x));
        w.budget_ns = w.spent;
        try x.flushFills();
        try t.expect(xfreq.active == null and x.warm_hook == null);
        try x.flushFills();
        try t.expectEqual(@as(usize, 2), try mapped(x)); // what landed stays
    }
    { // a failed chunk: it ends, its slot left empty, not mapped
        const x = (try XCache.init(t.allocator, gpu, 2, 4, 128, 128, 4 * sb, 3, .{})).?;
        defer x.deinit();
        _ = try arm(x, s.layers);
        try x.flushFills();
        xfreq.test_fail_chunk = 1; // chunk 1 (layer 1, expert 0) fails
        defer xfreq.test_fail_chunk = null;
        try x.flushFills();
        try t.expect(xfreq.active == null and x.warm_hook == null);
        try t.expectEqual(@as(usize, 1), try mapped(x));
        try t.expectEqual(@as(i32, -1), x.s.owner[x.s.base[1]]);
        try t.expectEqual(@as(i32, -1), x.s.slot_of[4 + 0]);
        try expectMarkers(x);
    }
}

/// The widened tiny model's experts, as makeCache hands them to load.
fn layersOf(m: *const qwen4.Model, buf: []?bpx.Layer) []?bpx.Layer {
    for (buf[0..m.layers.len], m.layers) |*b, *l| b.* = l.moe.bp;
    return buf[0..m.layers.len];
}

/// The widened tiny model's cache, `slots` a layer, `fills` admissions a token.
fn cacheOf(gpu: *Gpu, m: *const qwen4.Model, slots: usize, fills: usize) !*XCache {
    const c = &m.cfg;
    const sb = XCache.slotBytes(c.hidden_size, c.moe_inter);
    return (try XCache.init(t.allocator, gpu, m.layers.len, c.num_experts, c.hidden_size, c.moe_inter, slots * m.layers.len * sb, c.top_k, .{ .fills = fills })).?;
}

/// Tests' knobs: a 2 MB slab a rank of slots (every resize maps or unmaps), budgets as
/// codes (xadapt_test), a slot a chunk. Restored by deinit.
const Knobs = struct {
    saved: struct { usize, usize, usize, bool },

    fn set(sb: usize) Knobs {
        const k: Knobs = .{ .saved = .{ xfreq.step_bytes, xfreq.idle_bytes, xcache.slab_bytes, xcache.keep_empty } };
        xadapt.policy = xat.codes;
        xcache.slot_stride = 419328;
        xcache.slab_bytes = 2 << 20;
        xfreq.step_bytes = sb;
        xfreq.idle_bytes = sb;
        return k;
    }

    fn deinit(k: Knobs) void {
        xadapt.policy = placement.split;
        xcache.slot_stride = null;
        xfreq.step_bytes, xfreq.idle_bytes, xcache.slab_bytes, xcache.keep_empty = k.saved;
    }
};

test "warm start mid-fill: a shrink, a grow, a layer going resident, an idle release and wake, a cache built empty: the map stays true" {
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.Backend.vmmGranularity() == 0) return error.SkipZigTest;
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    var lbuf: [8]?bpx.Layer = undefined;
    const lays = layersOf(m, &lbuf);
    const c = &m.cfg;
    const sb = XCache.slotBytes(c.hidden_size, c.moe_inter);
    const k = Knobs.set(sb);
    defer k.deinit();
    const Case = struct { built: usize, to: u64 };
    const cases = [_]Case{
        .{ .built = 2, .to = code(0, 1) }, // shrink
        .{ .built = 2, .to = code(0, 8) }, // grow: every expert
        .{ .built = 2, .to = code(1, 2) }, // layer 0 resident, filled 4 experts a work
        .{ .built = 2, .to = code(0, 0) }, // an idle release's end (no slots), then a wake
        .{ .built = 0, .to = code(0, 2) }, // built empty (adaptive), then grown
    };
    for (cases) |cs| {
        xcache.keep_empty = cs.built == 0;
        const x = try cacheOf(gpu, m, cs.built, 3);
        defer x.deinit();
        const a = try xadapt.Adapt.create(gpa, x, m, 0, .{});
        defer a.destroy();
        const wm = try arm(x, lays);
        if (cs.built > 0) { // a slot lands before the resize
            try t.expectEqual(xfreq.Got.more, xfreq.chunk(wm, sb));
            try t.expectEqual(@as(usize, 1), try mapped(x));
        } else try t.expectEqual(xfreq.Got.wait, xfreq.chunk(wm, sb));
        a.setBudget(cs.to);
        while (true) { // the controller's work, a chunk between each of its steps
            const left = a.work(false);
            if (xfreq.active) |v| {
                try t.expect(v == wm);
                const held = x.heldBytes();
                _ = xfreq.chunk(v, sb);
                try t.expectEqual(held, x.heldBytes()); // chunks take no VRAM
            }
            if (!left) break;
        }
        if (cs.to == code(0, 0)) {
            try t.expect(x.s.total() == 0 and xfreq.active == wm);
            try t.expectEqual(xfreq.Got.wait, xfreq.chunk(wm, sb));
            a.setBudget(code(0, 2));
            while (a.work(false)) {}
        }
        while (xfreq.active) |v| _ = xfreq.chunk(v, sb);
        // every slot filled, with its expert's bytes; nothing left busy
        try t.expectEqual(x.s.total(), try mapped(x));
        try xat.expectIntact(x, m);
    }
    // a failed chunk ends it with its slot empty; a resize after it is safe
    xcache.keep_empty = false;
    const x = try cacheOf(gpu, m, 2, 3);
    defer x.deinit();
    const a = try xadapt.Adapt.create(gpa, x, m, 0, .{});
    defer a.destroy();
    const wm = try arm(x, lays);
    try t.expectEqual(xfreq.Got.more, xfreq.chunk(wm, sb));
    xfreq.test_fail_chunk = 1;
    defer xfreq.test_fail_chunk = null;
    try t.expectEqual(xfreq.Got.ended, xfreq.chunk(wm, sb));
    try t.expect(xfreq.active == null and x.warm_hook == null);
    try t.expectEqual(@as(usize, 1), try mapped(x));
    a.setBudget(code(0, 1));
    while (a.work(false)) {}
    try t.expectEqual(@as(usize, 1), try mapped(x));
    try xat.expectIntact(x, m);
}

const n_tok = 64;
const Run = struct { logits: []f32, toks: [n_tok]u32, landed: usize, met: usize, fill: [n_tok]u64, on: [n_tok]bool };

/// Greedy decode from an 8-token prompt, a 2-slot cache (a fill a token) and its adapter;
/// `sched`: at step [0], budget code [1] (the resize lands after that step's fills). warm:
/// the warm start armed, moved by the decode steps a slot each; `met` counts the resizes
/// it was still running across.
fn gen(w: *Wide, gpu: *Gpu, sched: []const [2]u64, warm: bool) !Run {
    const gpa = t.allocator;
    const m = &w.model;
    const V = m.cfg.vocab_size;
    var st = try qwen4.State.init(gpa, m);
    defer st.deinit();
    st.gpu = gpu;
    const d = try qwen4.devstep.Dev.init(gpa, gpu, m);
    defer d.deinit();
    if (d.xc) |x| x.deinit();
    d.xc = try cacheOf(gpu, m, 2, 1);
    try d.push(&st);
    st.dev = d;
    const a = try xadapt.Adapt.create(gpa, d.xc.?, m, 0, .{});
    defer a.destroy();
    var lbuf: [8]?bpx.Layer = undefined;
    if (warm) _ = try arm(d.xc.?, layersOf(m, &lbuf));
    var r: Run = .{ .logits = try gpa.alloc(f32, n_tok * V), .toks = undefined, .landed = 0, .met = 0, .fill = undefined, .on = undefined };
    errdefer gpa.free(r.logits);
    var prng = std.Random.DefaultPrng.init(0xada);
    var tok: u32 = 1;
    for (0..n_tok) |i| {
        var resize = false;
        for (sched) |s| if (s[0] == i) {
            if (warm and s[0] == sched[0][0]) r.landed = (xfreq.active orelse return error.FillEnded).filled;
            a.setBudget(s[1]);
            resize = true;
        };
        if (i < 8) tok = prng.random().uintLessThan(u32, 320);
        r.on[i] = xfreq.active != null;
        const f0 = st.step_prof.fill;
        const l = (try m.step(&st, tok, true)).?;
        r.fill[i] = st.step_prof.fill - f0;
        if (warm and resize and xfreq.active != null) r.met += 1;
        @memcpy(r.logits[i * V ..][0..V], l);
        tok = @intCast(std.mem.indexOfMax(f32, l));
        r.toks[i] = tok;
    }
    try t.expect(!gpu.failed);
    return r;
}

test "warm start: greedy decode with the fill and resizes mid-fill gives the tokens and logits of ZINC_WARM_S=0" {
    const xr = @import("xroute.zig");
    const xr_saved = .{ xr.on, xr.pipe, xr.loop };
    defer xr.on, xr.pipe, xr.loop = xr_saved;
    const gpu = Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.Backend.vmmGranularity() == 0) return error.SkipZigTest;
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const c = &w.model.cfg;
    const k = Knobs.set(XCache.slotBytes(c.hidden_size, c.moe_inter));
    defer k.deinit();
    // grow, a layer resident, shrink (the layer dropped), release, wake, grow: all while
    // the fill runs (a slot a step beside a fill a token)
    const sched = [_][2]u64{ .{ 1, code(0, 8) }, .{ 3, code(1, 8) }, .{ 6, code(0, 6) }, .{ 8, code(0, 0) }, .{ 10, code(0, 4) }, .{ 13, code(0, 8) } };
    const cold = try gen(&w, gpu, &sched, false);
    defer t.allocator.free(cold.logits);
    const warm = try gen(&w, gpu, &sched, true);
    defer t.allocator.free(warm.logits);
    try t.expect(warm.landed > 0); // the first resize met a fill with slots landed
    try t.expectEqual(sched.len, warm.met); // and so did every other
    try t.expectEqualSlices(u32, &cold.toks, &warm.toks);
    try t.expectEqualSlices(u32, @ptrCast(cold.logits), @ptrCast(warm.logits));
}

test "warm start with no request: the governor's poll seeds the cache within seconds; a request holding the gate holds it" {
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    var lbuf: [8]?bpx.Layer = undefined;
    const c = &m.cfg;
    const sb = XCache.slotBytes(c.hidden_size, c.moe_inter);
    const saved = xfreq.idle_bytes;
    xfreq.idle_bytes = sb; // a slot a chunk: many chunks, many polls
    defer xfreq.idle_bytes = saved;
    const x = try cacheOf(gpu, m, 2, 3); // no adapter: the poll needs none
    defer x.deinit();
    _ = try arm(x, layersOf(m, &lbuf));
    var g = gov.Governor.init(t.io, .{ .warm_fill = xfreq.idleTick, .psi_trigger = false, .root = "/nonexistent", .period_ms = 3_600_000 });
    g.enter(); // a request runs
    g.start();
    defer g.deinit();
    std.Io.sleep(t.io, .fromMilliseconds(600), .awake) catch {};
    try t.expectEqual(@as(usize, 0), try mapped(x)); // its steps move the fill, not the poll
    g.leave();
    const t0 = std.Io.Timestamp.now(t.io, .awake).nanoseconds;
    var ms: i96 = 0;
    while (ms < 5000) : (ms = @divTrunc(std.Io.Timestamp.now(t.io, .awake).nanoseconds - t0, std.time.ns_per_ms)) {
        g.enter(); // (the gate orders our read after the governor's writes)
        const done = xfreq.active == null;
        g.leave();
        if (done) break;
        std.Io.sleep(t.io, .fromMilliseconds(10), .awake) catch {};
    }
    std.debug.print("warm start with no request: {d} slots seeded {d} ms after the gate freed\n", .{ x.s.total(), ms });
    try t.expect(xfreq.active == null);
    try t.expectEqual(x.s.total(), try mapped(x));
    try xat.expectIntact(x, m);
}

test "ZINC_WARM_BENCH=1: a warm chunk's cost at the 35B's slot size (BP3 2048x1024 gate_up, Q4 down)" {
    if (std.c.getenv("ZINC_WARM_BENCH") == null) return error.SkipZigTest;
    const gpa = t.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const L = 2;
    const E = 64;
    const s = try Syn.init(L, E, 2048, 512);
    defer s.deinit();
    const sb = XCache.slotBytesBits(2048, 512, .{ 3, 4 });
    const reps = 5;
    var first: [reps]u64 = undefined; // the first chunk: the pinned ring is made there
    var step: [reps * 64]u64 = undefined;
    var idle: [reps * 4]u64 = undefined;
    var ns: usize = 0;
    var ni: usize = 0;
    var stage_ns: u64 = 0;
    for (0..2 * reps) |r| {
        const x = (try XCache.init(gpa, gpu, L, E, 2048, 512, L * E * sb, 8, .{ .bits = .{ 3, 4 } })).?;
        defer x.deinit();
        const w = try arm(x, s.layers);
        const by = if (r < reps) xfreq.step_bytes else xfreq.idle_bytes;
        var n: usize = 0;
        while (true) : (n += 1) { // whole chunks only (not the last, shorter one)
            const f0 = w.filled;
            const t0 = Gpu.now();
            const got = xfreq.chunk(w, by);
            const dt = Gpu.now() - t0;
            if (got != .more) break; // ended: w is gone
            if (n == 0) {
                if (r < reps) first[r] = dt;
            } else if (w.filled - f0 == @max(1, by / sb)) {
                if (r < reps) {
                    step[ns] = dt;
                    ns += 1;
                } else {
                    idle[ni] = dt;
                    ni += 1;
                }
            }
        }
        if (r == 0) { // the stage alone (a memcpy): a step chunk's 3 slots, across the experts
            const buf = try gpa.alloc(u8, 3 * sb);
            defer gpa.free(buf);
            var v: [40]u64 = undefined;
            for (&v, 0..) |*dt, j| {
                const t0 = Gpu.now();
                for (0..3) |q| {
                    const e = (3 * j + q) % (L * E);
                    x.stage(&s.layers[e / E].?.gu[e % E], &s.layers[e / E].?.dn[e % E], buf[q * sb ..][0..sb]);
                }
                dt.* = Gpu.now() - t0;
            }
            std.mem.sort(u64, &v, {}, std.sort.asc(u64));
            stage_ns = v[v.len / 2];
        }
    }
    const Med = struct {
        fn of(v: []u64) f64 {
            std.mem.sort(u64, v, {}, std.sort.asc(u64));
            return @as(f64, @floatFromInt(v[v.len / 2])) / 1e6;
        }
    };
    const per = @max(1, xfreq.step_bytes / sb);
    const per_idle = @max(1, xfreq.idle_bytes / sb);
    // the tiny model's decode steps (a slot a step): their fills' time with the warm start
    // running, against the same steps cold
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const c = &w.model.cfg;
    const tsb = XCache.slotBytes(c.hidden_size, c.moe_inter);
    const kn = Knobs.set(tsb);
    defer kn.deinit();
    const cold = try gen(&w, gpu, &.{}, false);
    defer gpa.free(cold.logits);
    const warm = try gen(&w, gpu, &.{}, true);
    defer gpa.free(warm.logits);
    var on: u64 = 0;
    var fw: u64 = 0;
    var fc: u64 = 0;
    for (warm.on, warm.fill, cold.fill) |o, a, b| if (o) {
        on += 1;
        fw += a;
        fc += b;
    };
    std.debug.print("tiny model, {d} B a slot, a slot a step: {d} steps with the fill running, their fills {d:.1} us a step warm, {d:.1} us cold\n", .{ tsb, on, @as(f64, @floatFromInt(fw)) / @as(f64, @floatFromInt(@max(1, on))) / 1e3, @as(f64, @floatFromInt(fc)) / @as(f64, @floatFromInt(@max(1, on))) / 1e3 });
    std.debug.print("warm chunk at {d} B a slot: a decode step's ({d} slots, {d:.1} MB) {d:.3} ms median (its stage alone {d:.3} ms); an idle chunk ({d} slots, {d:.1} MB) {d:.2} ms; first chunk with the pinned ring {d:.2} ms\n", .{ sb, per, @as(f64, @floatFromInt(per * sb)) / 1e6, Med.of(step[0..ns]), @as(f64, @floatFromInt(stage_ns)) / 1e6, per_idle, @as(f64, @floatFromInt(per_idle * sb)) / 1e6, Med.of(idle[0..ni]), Med.of(&first) });
}
