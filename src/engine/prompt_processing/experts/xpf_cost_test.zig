//! What the streamer measures, and which experts the processor takes for it.
const std = @import("std");
const bpx = @import("../../experts/loading/bpx.zig");
const moe = @import("../../experts/choosing/moe.zig");
pub const xpf = @import("xpf.zig");
const xhot = @import("xhot.zig");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const xcache = @import("../../experts/vram_cache/xcache.zig");
const xpf_test = @import("xpf_test.zig");
pub const testing = xpf_test.testing;
pub const H = xpf_test.H;
pub const I = xpf_test.I;
pub const E = xpf_test.E;
const K = xpf_test.K;
pub const L = xpf_test.L;
const N = xpf_test.N;
const rig = xpf_test.rig;
const Chunk = xpf_test.Chunk;
const chunk = xpf_test.chunk;
const cpuRef = xpf_test.cpuRef;
const relErr = xpf_test.relErr;
const run = xpf_test.run;
const cacheOf = xpf_test.cacheOf;

// The streamer's cost credit counts only experts a slot actually holds (landed,
// Slots.peek), resident layers included — not the slot quota. An empty but large
// cache credits 0 (the split is no cache's); k landed experts credit k/E.
test "the cost credit is occupancy: empty slots credit nothing, landed experts credit k" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(23);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const saved_slab = xcache.slab_bytes;
    xcache.slab_bytes = 1 << 16;
    defer xcache.slab_bytes = saved_slab;
    const sb = xcache.XCache.slotBytesBits(H, I, .{ 3, 4 });
    // quota 6 a layer, frontend layers 1-2, nothing landed yet
    const xcch = (try xcache.XCache.init(gpa, gpu, L, E, H, I, 2 * L * sb, K, .{ .bits = .{ 3, 4 } })).?;
    defer xcch.deinit();
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = true, .mb = 64 })).?;
    defer x.deinit();
    const none = x.autoEg(N);
    x.attachCache(cacheOf(xcch));
    defer x.attachCache(null);
    try testing.expectEqual(@as(f32, 0), x.heldMean());
    try testing.expectEqual(none, x.autoEg(N));
    // land two experts in layer 0 through the cache's own miss/fill path
    try xcch.missed(0, 1, r.layers[0].?);
    try xcch.missed(0, 3, r.layers[0].?);
    _ = xcch.decide();
    try xcch.flushFills();
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0 / @as(f32, @floatFromInt(E))), x.heldMean(), 1e-6); // (2/E + 0 + 0)/3
}

test "init refuses experts past max_experts" {
    const gpu = Gpu.init(std.testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    try testing.expect((try xpf.XPf.init(std.testing.allocator, gpu, null, &.{}, 1025, H, I, K, 80, .{})) == null);
}

test "init times the pinned copy once: the measured rate lands in the cost model" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(11);
    const r = try rig(arena.allocator(), prng.random());
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .mb = 64 })).?;
    defer x.deinit();
    const rate = xpf.measured_copy_gbs orelse return error.SkipZigTest;
    try testing.expect(rate >= 26 / @as(f64, 16) and rate <= 104); // the sanity band around 26 GB/s
    try testing.expectApproxEqAbs(rate, x.cost.copy_gbs, 1e-9);
}

test "an injected copy rate drives the cost model" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(12);
    const r = try rig(arena.allocator(), prng.random());
    const slow6 = struct {
        fn probe() ?f64 {
            return 6.5;
        }
    }.probe;
    const was = xpf.measured_copy_gbs;
    defer if (was) |w| {
        xpf.measured_copy_gbs = w;
    } else {
        xpf.measured_copy_gbs = null;
    };
    xpf.copy_probe = slow6;
    defer xpf.copy_probe = null;
    xpf.measured_copy_gbs = null; // (an earlier test in this process may have measured)
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .mb = 64 })).?;
    defer x.deinit();
    try testing.expectEqual(@as(f64, 6.5), xpf.measured_copy_gbs.?);
    try testing.expectEqual(@as(f64, 6.5), x.cost.copy_gbs);
}

test "a copy rate measured low is measured again at the next prompts, the best kept" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(13);
    const r = try rig(arena.allocator(), prng.random());
    const P = struct {
        var n: usize = 0;
        var seq: []const f64 = &.{};
        fn probe() ?f64 {
            n += 1;
            return seq[@min(n, seq.len) - 1];
        }
    };
    const was = xpf.measured_copy_gbs;
    const tries = xpf.copy_tries;
    defer {
        xpf.measured_copy_gbs = was;
        xpf.copy_tries = tries;
        xpf.copy_probe = null;
    }
    xpf.copy_probe = P.probe;
    // busy at the first probe and the third; a slow slot; a rate that was right at once
    const Case = struct { seq: []const f64, rates: []const f64, probes: usize };
    for ([_]Case{
        .{ .seq = &.{ 6.8, 9, 7, 26.8, 3 }, .rates = &.{ 6.8, 9, 9, 26.8, 26.8, 26.8 }, .probes = 4 },
        .{ .seq = &.{6.5}, .rates = &.{ 6.5, 6.5, 6.5, 6.5, 6.5, 6.5, 6.5 }, .probes = 5 },
        .{ .seq = &.{ 26, 3 }, .rates = &.{ 26, 26, 26 }, .probes = 1 },
    }) |c| {
        P.n = 0;
        P.seq = c.seq;
        xpf.measured_copy_gbs = null;
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .mb = 64 })).?;
        defer x.deinit();
        for (c.rates, 0..) |want, i| {
            if (i > 0) x.recheckCopy();
            try testing.expectEqual(want, x.cost.copy_gbs);
        }
        try testing.expectEqual(c.probes, P.n);
        x.cost.copy_gbs = 5; // set by hand (ZINC_XPF_COST): left alone
        x.recheckCopy();
        try testing.expectEqual(@as(f64, 5), x.cost.copy_gbs);
    }
}

test "the CPU's share by chunk at the real shape: half at 256, 3/8 at 512, a quarter at 1024, none from 2048" {
    var x: xpf.XPf = undefined;
    x.E = 256;
    x.H = 2048;
    x.I = 512;
    x.k = 8;
    x.pe = 32;
    x.per = .{ 2 * 512 / 8 * 16 * 384, 2 * 512 * 16 * 2, 2048 / 8 * 4 * 512, 2048 * 4 * 2 };
    x.hsc = &.{};
    x.rank = &.{};
    x.order = .auto;
    x.eg = 0; // (no current share to keep)
    x.xb = 0; // (the bytes an expert from `per`)
    x.cost = .{};
    x.cpu_k = 1;
    x.cache = null; // (partial streamer: no VRAM cache attached)
    for ([_]usize{ 256, 512, 1024, 1536, 2048, 4096 }, [_]usize{ 128, 160, 192, 224, 256, 256 }) |n, eg| {
        try testing.expectEqual(eg, x.autoEg(n));
    }
    // the CPU's share measured twice the model's time: cpu_k moves half way, and
    // a CPU that slow gets fewer experts
    var id: [256]u16 = undefined;
    for (&id, 0..) |*v, e| v.* = @intCast(e);
    var lix = [_]i32{0};
    x.ids = &id;
    x.lix = &lix;
    x.eg = 128;
    var start: [257]u32 = undefined;
    for (&start, 0..) |*v, e| v.* = @intCast(16 * e); // 512 tokens, 16 slots an expert
    var b: moe.Batch = undefined;
    b.start = &start;
    x.cpu_t = .{ 0, 0 };
    x.noteCpu(0, &b, 2 * 128 * 40e-3); // the model: 128 experts read-bound at 40 us
    x.settle();
    try testing.expectApproxEqAbs(@as(f64, 1.5), x.cpu_k, 1e-9);
    // a CPU measured 40x the model's time (a slow AVX2 box): the factor must follow
    // it well past the old 4x clamp, or the split keeps experts on that CPU too long
    x.cpu_t = .{ 4000, 100 };
    x.settle();
    try testing.expectApproxEqAbs(@as(f64, 20.75), x.cpu_k, 1e-9);
    x.eg = 0;
    x.cpu_k = 2;
    try testing.expect(x.autoEg(512) > 160);
}

test "a route profile: the CPU takes the cold experts, all on the GPU is bit-identical" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(6);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    var h = try xhot.Hot.init(a, L, E);
    for (h.counts, 0..) |*c, i| c.* = if (i % E == 2) 1000 else rnd.uintLessThan(u32, 100);
    var cs: [L]Chunk = undefined;
    for (&cs) |*c| c.* = try chunk(a, rnd, N);
    for ([_]bool{ true, false }) |pin| {
        const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 3, .pin = pin, .cpu = 0, .mb = 64, .adapt = false, .order = .hot })).?;
        defer x.deinit();
        var base: [L][]f32 = undefined;
        try testing.expect(try x.begin(N));
        for (0..L) |li| base[li] = try run(gpu, x, a, r, cs[li], N, li);
        try x.setHot(&h);
        try testing.expect(try x.begin(N));
        for (0..L) |li| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(base[li]), std.mem.sliceAsBytes(try run(gpu, x, a, r, cs[li], N, li)));
        try x.share(E - 3);
        try testing.expect(try x.begin(N));
        for (0..L) |li| {
            var rank: [E]u16 = undefined;
            h.rank(li, &rank);
            var cold = rank[E - 3 ..].*;
            std.mem.sort(u16, &cold, {}, std.sort.asc(u16));
            try testing.expectEqualSlices(u16, &cold, x.cpuIds(li));
            const want = try cpuRef(a, r.layers[li].?, cs[li], N, null);
            const e = relErr(want, try run(gpu, x, a, r, cs[li], N, li));
            try testing.expect(e < 0.03);
        }
    }
}

test "skip: late pieces wait for routing and copy only routed experts, bit-identical" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    var h = try xhot.Hot.init(a, L, E);
    for (h.counts, 0..) |*c, i| c.* = if (i % E == 5) 0 else 1 + rnd.uintLessThan(u32, 100); // 5: late
    var cs: [2][L]Chunk = undefined;
    for (&cs) |*ch| for (ch) |*c| {
        c.* = try chunk(a, rnd, N); // expert 5 unrouted
    };
    for ([_]bool{ true, false }) |pin| for ([_]xpf.Opts{ .{ .order = .id }, .{ .order = .hot } }) |ord| {
        var base: [2][L][]f32 = undefined;
        for ([_]bool{ false, true }) |skip| {
            var o = ord;
            o.piece = 3;
            o.pin = pin;
            o.cpu = 0;
            o.mb = 64;
            o.adapt = false;
            o.skip = skip;
            o.early = 1;
            const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, o)).?;
            defer x.deinit();
            if (ord.order == .hot) try x.setHot(&h);
            for (0..2) |round| {
                try testing.expect(try x.begin(N));
                // skip: layer 0's first piece alone before its routing
                if (skip and round == 0) try testing.expectEqual(@as(u64, 1), x.issued);
                const c0 = x.copied;
                for (0..L) |li| {
                    const got = try run(gpu, x, a, r, cs[round][li], N, li);
                    if (!skip) {
                        base[round][li] = got;
                        continue;
                    }
                    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(base[round][li]), std.mem.sliceAsBytes(got));
                }
                if (!skip) continue;
                // a layer's early piece, then its routed late experts (layer 0's early piece
                // went up before c0, the next chunk's during layer 2)
                var want: usize = 0;
                for (0..L) |li| {
                    for (x.ids[li * E ..][0..E], 0..) |e, p| {
                        if (p < 3 or cs[round][li].b.start[e + 1] > cs[round][li].b.start[e]) want += 1;
                    }
                }
                try testing.expect(want < L * E);
                try testing.expectEqual(want * (x.slot_bytes / x.pe), x.copied - c0);
            }
        }
    };
}

test "the CPU takes what the prompt's last chunk used least; a new prompt starts in id order" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    const x = (try xpf.XPf.init(gpa, gpu, testing.io, &r.layers, E, H, I, K, N, .{ .piece = 5, .cpu = 0.5, .mb = 64, .order = .hot })).?;
    defer x.deinit();
    try testing.expectEqualSlices(u16, &.{ 4, 5, 6, 7 }, x.cpuIds(0));
    for (0..2) |_| {
        try testing.expect(try x.begin(N));
        for (0..L) |li| {
            const c = try chunk(a, rnd, N);
            const want = try cpuRef(a, r.layers[li].?, c, N, null);
            try testing.expect(relErr(want, try run(gpu, x, a, r, c, N, li)) < 0.03);
            // next: the 3 least used (expert 5 none, then the fewest; ties by id)
            var cnt: [E]u32 = undefined;
            for (&cnt, 0..) |*v, e| v.* = c.b.start[e + 1] - c.b.start[e];
            var rank: [E]u16 = undefined;
            xhot.rankOf(&cnt, &rank);
            var cold = rank[E - 4 ..].*;
            std.mem.sort(u16, &cold, {}, std.sort.asc(u16));
            try testing.expectEqualSlices(u16, &cold, x.cpuIds(li));
        }
    }
    x.release();
    try testing.expectEqualSlices(u16, &.{ 4, 5, 6, 7 }, x.cpuIds(1));
}

test "the CPU's batched experts over a scattered set match one by one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    const r = try rig(a, rnd);
    var c = try chunk(a, rnd, N);
    var cfg: @import("../../models/qwen4/config.zig").Config = undefined;
    cfg.hidden_size = H;
    cfg.top_k = K;
    cfg.moe_inter = I;
    cfg.num_experts = E;
    var st: @import("../../models/qwen4/model.zig").State = undefined;
    st.pool = null;
    c.b.aqx = try a.alignedAlloc(i8, .fromByteUnits(64), N * H);
    c.b.sumx = try a.alloc(i32, N * bpx.actGroups(H));
    c.b.scx = try a.alloc(f32, N * bpx.actGroups(H));
    c.b.slot_y = try a.alloc(f32, N * K * H);
    for (0..L) |li| {
        const ids = [_]u16{ 1, 3, 4, 6 };
        const want = try cpuRef(a, r.layers[li].?, c, N, &ids);
        const got = try a.alloc(f32, N * H);
        @memset(got, 0);
        moe.bpBatchIds(&cfg, &st, r.layers[li].?, &c.b, N, c.x, got, &ids);
        try testing.expect(relErr(want, got) < 1e-6);
    }
}
