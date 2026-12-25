//! `ZINC_BENCH_HITS=5,38,85 zn bench step`: the routing on the GPU (xroute.zig) against
//! the CPU's at set cache hit rates. The router's logits come from a synthetic trace: each
//! of a layer's experts is a cached one with that probability (ZINC_BENCH_ALLHIT=f: also a
//! share f of layers with every expert cached). Fills are frozen after a warm-up, so the
//! rate holds. Rounds alternate the two modes; medians and the paired difference.
const debug_env = @import("debug_env");
const std = @import("std");
const engine = @import("../engine/model.zig");
const xroute = @import("../engine/xroute.zig");
const Gpu = engine.Gpu;

const Trace = struct {
    rnd: std.Random,
    logits: []f32, // [L][E]
    uses: u64 = 0,
    hit: u64 = 0,
    layers: u64 = 0,
    all: u64 = 0, // layers with every expert cached

    /// One token's logits: k experts a layer, each cached with probability p.
    fn token(t: *Trace, xc: *const engine.xcache.XCache, k: usize, p: f32, allhit: f32) void {
        const E = xc.experts;
        for (0..xc.layers) |li| {
            const l = t.logits[li * E ..][0..E];
            for (l) |*v| v.* = t.rnd.float(f32) * 2 - 1;
            const so = xc.s.slot_of[li * E ..][0..E];
            const every = t.rnd.float(f32) < allhit;
            const q = if (allhit < 1) std.math.clamp((p - allhit) / (1 - allhit), 0, 1) else 1;
            var n_hit: usize = 0;
            for (0..k) |_| {
                const want = every or t.rnd.float(f32) < q;
                var e = t.rnd.uintLessThan(usize, E);
                var tries: usize = 0;
                while ((l[e] > 2 or (so[e] >= 0) != want) and tries < 64 * E) : (tries += 1) e = (e + 1) % E;
                l[e] = 4 + t.rnd.float(f32);
                n_hit += @intFromBool(so[e] >= 0);
            }
            t.uses += k;
            t.hit += n_hit;
            t.layers += 1;
            t.all += @intFromBool(n_hit == k);
        }
    }
};

fn median(x: []f64) f64 {
    std.mem.sort(f64, x, {}, std.sort.asc(f64));
    return x[x.len / 2];
}

pub fn run(gpa: std.mem.Allocator, model: *const engine.Model, st: *engine.State, spec: []const u8, reps: usize, out: *std.Io.Writer) !u8 {
    const xr_saved = .{ xroute.on, xroute.pipe }; // run leaves the routing flags as it found them
    defer xroute.on, xroute.pipe = xr_saved;
    const c = &model.cfg;
    const d = st.dev.?;
    const gpu = d.gpu;
    const xc = d.xc orelse {
        try out.writeAll("zn bench step: no expert cache\n");
        return 1;
    };
    const L = model.layers.len;
    const E = c.num_experts;
    const buf = try gpu.allocF32(L * E);
    defer gpu.freeDev(buf);
    engine.devstep.bench_logits = buf;
    defer engine.devstep.bench_logits = null;
    var prng = std.Random.DefaultPrng.init(0x417);
    var tr: Trace = .{ .rnd = prng.random(), .logits = try gpa.alloc(f32, L * E) };
    defer gpa.free(tr.logits);
    const allhit: f32 = debug_env.benchAllhit() orelse 0;
    // warm-up: misses only, until every slot is filled; then no more fills
    for (0..xc.quota * L / @max(1, xc.s.o.fills) + 16) |i| {
        tr.token(xc, c.top_k, 0, 0);
        try gpu.put(buf, tr.logits);
        _ = try model.step(st, @intCast(i % c.vocab_size), true);
    }
    xc.s.o.fills = 0;
    try out.print("cache: {d} slots a layer, fills frozen; {d} layers; ms a token, CPU routing vs GPU routing (flags taken at once, or a layer behind) ({d} tokens a round)\n", .{ xc.quota, L, reps });
    const n = debug_env.benchRounds();
    const names = [_][]const u8{ "CPU routing", "GPU, flags at once", "GPU, a layer behind" };
    const ts = try gpa.alloc(f64, 3 * reps);
    defer gpa.free(ts);
    const diff = try gpa.alloc(f64, 2 * n * reps); // CPU minus each GPU mode, token by token
    defer gpa.free(diff);
    const tot = try gpa.alloc(f64, 3 * n);
    defer gpa.free(tot);
    var it = std.mem.tokenizeScalar(u8, spec, ',');
    while (it.next()) |s| {
        const pct = std.fmt.parseFloat(f32, s) catch continue;
        const p = pct / 100;
        var cpu: [3]u64 = .{ 0, 0, 0 }; // CPU experts: the same work in each mode
        var rec: [3]u64 = .{ 0, 0, 0 }; // graphs recorded again while timed
        tr.uses = 0;
        tr.hit = 0;
        tr.layers = 0;
        tr.all = 0;
        for (0..n) |r| {
            for (0..3) |j| { // the modes in turn, each first in a third of the rounds
                const m = (r + j) % 3;
                xroute.on = m > 0;
                xroute.pipe = m == 2;
                for (0..4) |i| _ = try tok(model, st, &tr, buf, p, allhit, 1000 + i); // its graphs again
                prng = std.Random.DefaultPrng.init(0x5eed + r); // every mode: the same tokens
                const p0 = st.step_prof.moe;
                const r0 = gpu.rerecords;
                for (0..reps) |i| ts[m * reps + i] = try tok(model, st, &tr, buf, p, allhit, r * reps + i);
                cpu[m] += st.step_prof.moe - p0;
                rec[m] += gpu.rerecords - r0;
                var sum: f64 = 0;
                for (ts[m * reps ..][0..reps]) |x| sum += x;
                tot[m * n + r] = sum / @as(f64, @floatFromInt(reps));
            }
            for (0..reps) |i| for (0..2) |g| {
                diff[(g * n + r) * reps + i] = ts[i] - ts[(g + 1) * reps + i];
            };
        }
        xroute.on = true;
        xroute.pipe = true;
        const fl: f64 = @floatFromInt(L);
        try out.print("  hits {d:.1}% (asked {d:.0}), all-hit layers {d:.1}%:\n", .{
            100 * @as(f64, @floatFromInt(tr.hit)) / @as(f64, @floatFromInt(@max(1, tr.uses))),
            pct,
            100 * @as(f64, @floatFromInt(tr.all)) / @as(f64, @floatFromInt(@max(1, tr.layers))),
        });
        for (0..3) |m| {
            const idle = try idleOf(model, st, &tr, buf, p, allhit, m, reps);
            try out.print("    {s:<20} {d:.3} ms a token (GPU idle {d:.3}), CPU experts {d:.3} ms, {d} graphs recorded again", .{ names[m], median(tot[m * n ..][0..n]), idle, @as(f64, @floatFromInt(cpu[m])) / 1e6 / @as(f64, @floatFromInt(n * reps)), rec[m] });
            if (m > 0) {
                const sv = median(diff[(m - 1) * n * reps ..][0 .. n * reps]);
                try out.print("; saved {d:.3} ms ({d:.1} us a layer, {d:.2} ms at 40 layers)", .{ sv, sv * 1e3 / fl, sv * 40 / fl });
            }
            try out.writeAll("\n");
        }
    }
    try flagLatency(gpu, d, out);
    // the routing's kernels, timed with events (graphs off), at the last rate
    const prof = @import("../engine/gpu_prof.zig");
    for (0..2) |m| {
        xroute.on = m == 1;
        prof.on = true;
        prof.reset();
        for (0..8) |i| {
            tr.token(xc, c.top_k, 0.85, allhit);
            try gpu.put(buf, tr.logits);
            _ = try model.step(st, @intCast(i), true);
        }
        prof.on = false;
        prof.collect();
        const rows = try prof.entries(gpa);
        defer gpa.free(rows);
        try out.print("  {s} routing, us a call:", .{if (m == 1) "GPU" else "CPU"});
        for (rows) |e| if (e.t.n > 0 and (std.mem.startsWith(u8, e.k, "k_x") or std.mem.startsWith(u8, e.k, "k_handoff") or std.mem.startsWith(u8, e.k, "k_fetch") or std.mem.startsWith(u8, e.k, "k_add "))) {
            try out.print(" {s} {d:.1},", .{ e.k, e.t.ms * 1e3 / @as(f64, @floatFromInt(e.t.n)) });
        };
        try out.writeAll("\n");
    }
    xroute.on = true;
    return 0;
}

/// One token of the trace; ms.
fn tok(model: *const engine.Model, st: *engine.State, tr: *Trace, buf: anytype, p: f32, allhit: f32, i: usize) !f64 {
    const c = &model.cfg;
    tr.token(st.dev.?.xc.?, c.top_k, p, allhit);
    try st.dev.?.gpu.put(buf, tr.logits);
    const t0 = Gpu.now();
    _ = try model.step(st, @intCast((i * 104729) % c.vocab_size), true);
    return @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6;
}

/// Mode m's GPU idle time, ms a token: its wall time less its segments' GPU time.
fn idleOf(model: *const engine.Model, st: *engine.State, tr: *Trace, buf: anytype, p: f32, allhit: f32, m: usize, reps: usize) !f64 {
    const prof = @import("../engine/gpu_prof.zig");
    const saved = .{ xroute.on, xroute.pipe }; // restore what was there, not "on"
    defer xroute.on, xroute.pipe = saved;
    xroute.on = m > 0;
    xroute.pipe = m == 2;
    for (0..4) |i| _ = try tok(model, st, tr, buf, p, allhit, i);
    prof.segs = true;
    prof.reset();
    var wall: f64 = 0;
    for (0..reps) |i| wall += try tok(model, st, tr, buf, p, allhit, i);
    prof.segs = false;
    prof.collect();
    const segs = try prof.entries(st.dev.?.gpa);
    defer st.dev.?.gpa.free(segs);
    var busy: f64 = 0;
    for (segs) |e| busy += e.t.ms;
    return (wall - busy) / @as(f64, @floatFromInt(reps));
}

/// From launch to the host seeing the flag (median of 400, graphs on): k_xroute (routing,
/// lookup, x down) against the CPU routing's handoff (x and the logits down).
fn flagLatency(gpu: *Gpu, d: anytype, out: *std.Io.Writer) !void {
    const r = d.xr orelse return;
    const xc = d.xc.?;
    const H = xc.hidden;
    var t: [2][400]f64 = undefined;
    for (0..400) |i| for (0..2) |m| {
        gpu.stepBeginAt(30 + m);
        const t0 = Gpu.now();
        if (m == 0) try gpu.get(d.host_xl[0 .. H + r.experts], d.xl) else {
            r.clear();
            try r.lookup(gpu, xc, 0, d.xl + H * 4, 8, true, d.xl, d.pinned[0].dev_ptr, H);
            try gpu.segEnd();
            _ = try r.wait(gpu, 0);
        }
        t[m][i] = @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3;
    };
    try hal_sync(gpu);
    try out.print("  launch to flag (median): handoff {d:.1} us, k_xroute {d:.1} us\n", .{ median(&t[0]), median(&t[1]) });
}

fn testXc(a: std.mem.Allocator, layers: usize, experts: usize, slot_of: []i32) !engine.xcache.XCache {
    return .{
        .gpa = a,
        .gpu = undefined,
        .layers = layers,
        .experts = experts,
        .hidden = 2048,
        .inter = 512,
        .quota = 0,
        .slot_bytes = 0,
        .pool = 0,
        .stride = 0,
        .region = .{ .gpa = a, .slab = 1 << 20 },
        .s = .{ .layers = layers, .experts = experts, .o = .{}, .base = &.{}, .slot_of = slot_of, .owner = &.{}, .used = &.{}, .misses = &.{}, .cnt = &.{}, .at = &.{}, .cand = &.{}, .vic = &.{}, .vsc = &.{}, .vok = &.{} },
        .lbp = &.{},
        .table = 0,
        .wts = 0,
        .gu = 0,
        .aq = 0,
        .as = 0,
        .yk = 0,
        .yg = 0,
        .xq = 0,
        .xs = 0,
        .mix = 0,
        .rowbuf = &.{},
        .k = @splat(null),
    };
}

test "trace token at p=0 stamps only misses, at p=1 only hits, counters exact" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const L = 2;
    const E = 8;
    const k = 2;
    const slot = try a.alloc(i32, L * E);
    @memset(slot, -1);
    var xc = try testXc(a, L, E, slot);
    var prng = std.Random.DefaultPrng.init(0x417);
    const logits = try a.alloc(f32, L * E);
    var tr: Trace = .{ .rnd = prng.random(), .logits = logits };
    tr.token(&xc, k, 0, 0);
    try testing.expectEqual(@as(u64, L * k), tr.uses);
    try testing.expectEqual(@as(u64, 0), tr.hit);
    try testing.expectEqual(@as(u64, L), tr.layers);
    try testing.expectEqual(@as(u64, 0), tr.all);
    for (logits) |v| try testing.expect(v <= 2 or v >= 4); // chosen experts are stamped >= 4, the rest stay in (-1, 1)
    // all cached, p = 1: every pick a hit, every layer all-hit
    for (slot) |*s| s.* = 0;
    tr.uses = 0;
    tr.hit = 0;
    tr.layers = 0;
    tr.all = 0;
    tr.token(&xc, k, 1, 0);
    try testing.expectEqual(@as(u64, L * k), tr.uses);
    try testing.expectEqual(@as(u64, L * k), tr.hit);
    try testing.expectEqual(@as(u64, L), tr.layers);
    try testing.expectEqual(@as(u64, L), tr.all);
    // allhit = 1 forces whole all-hit layers even when p = 0
    for (slot) |*s| s.* = @as(i32, 3);
    tr.uses = 0;
    tr.hit = 0;
    tr.layers = 0;
    tr.all = 0;
    tr.token(&xc, k, 0, 1);
    try testing.expectEqual(@as(u64, L * k), tr.hit);
    try testing.expectEqual(@as(u64, L), tr.all);
}

test "trace token: hit layer with mixed cache takes the all-hit share from allhit, counters stay consistent" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const L = 4;
    const E = 16;
    const k = 3;
    const slot = try a.alloc(i32, L * E);
    for (slot, 0..) |*s, i| s.* = if (i % 2 == 0) 1 else -1; // half the experts cached
    var xc = try testXc(a, L, E, slot);
    var prng = std.Random.DefaultPrng.init(99);
    const logits = try a.alloc(f32, L * E);
    var tr: Trace = .{ .rnd = prng.random(), .logits = logits };
    for (0..50) |_| tr.token(&xc, k, 0.5, 0);
    try testing.expectEqual(@as(u64, 50 * L * k), tr.uses);
    try testing.expectEqual(@as(u64, 50 * L), tr.layers);
    try testing.expect(tr.hit <= tr.uses);
    try testing.expect(tr.all <= tr.layers);
    const rate = @as(f64, @floatFromInt(tr.hit)) / @as(f64, @floatFromInt(tr.uses));
    try testing.expect(rate > 0.3 and rate < 0.7); // ~p, with the 64-try scan fallback absorbing misses
    // the stamps: picked experts sit at >= 4, everything else in (-1, 1)
    for (logits) |v| try testing.expect(v <= 2 or v >= 4);
}

test "hits median takes the middle element and sorts in place" {
    const testing = std.testing;
    var x = [_]f64{ 3, 1, 2 };
    try testing.expectEqual(@as(f64, 2), median(&x));
    try testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, &x);
    var y = [_]f64{ 9, 1, 5, 3 };
    try testing.expectEqual(@as(f64, 5), median(&y)); // the upper middle, as every median here
    var z = [_]f64{7};
    try testing.expectEqual(@as(f64, 7), median(&z));
}

fn hal_sync(gpu: *Gpu) !void {
    try @import("../gpu/hal.zig").Backend.syncStream(gpu.stream);
}
