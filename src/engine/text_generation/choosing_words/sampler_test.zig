//! Tests of sampler.zig.
const std = @import("std");
const scan = @import("scan.zig");
const dash = @import("dash.zig");
const sampler = @import("sampler.zig");
const SampleParams = sampler.SampleParams;
const modelDefaults = sampler.modelDefaults;
const effective = sampler.effective;
const effectiveOver = sampler.effectiveOver;
const effectiveClient = sampler.effectiveClient;
const Counts = sampler.Counts;
const applyPenalty = sampler.applyPenalty;
const penaliseRow = sampler.penaliseRow;
const restoreRow = sampler.restoreRow;
const applyPenaltyIds = sampler.applyPenaltyIds;
const argmaxPenalised = sampler.argmaxPenalised;
const argmax = sampler.argmax;
const sample = sampler.sample;
const sampleC = sampler.sampleC;
const sampleInnerAlloc = sampler.sampleInnerAlloc;
const drawWhole = sampler.drawWhole;
const sampleSorted = sampler.sampleSorted;
const wholeVocabHead = sampler.wholeVocabHead;
const Candidate = sampler.Candidate;
const weights = sampler.weights;
const selectTop = sampler.selectTop;
const insert = sampler.insert;
const verify = sampler.verify;
const verifyPenalised = sampler.verifyPenalised;
const verifyAt = sampler.verifyAt;
const verifyWhole = sampler.verifyWhole;
const Drawn = sampler.Drawn;
const drawOwn = sampler.drawOwn;
const verifySampled = sampler.verifySampled;
const verifyTop = sampler.verifyTop;

test "temperature alone: draws and verification without the full sort give its tokens" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const logits = try a.alloc(f32, 20_000);
    defer a.free(logits);
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(a);
    var fast: [2]usize = @splat(0);
    for ([_]f32{ 0.5, 1.5, 3 }) |spread| for ([_]f32{ 0, 0.001 }) |min_p| {
        for (logits) |*v| v.* = spread * rnd.floatNorm(f32);
        logits[7] = 5 * spread;
        logits[9] = -std.math.inf(f32);
        const params: SampleParams = .{ .temperature = 0.8, .top_p = 1, .top_k = 0, .min_p = min_p };
        var full: std.ArrayList(Candidate) = .empty;
        defer full.deinit(a);
        const mass = try weights(a, logits, params, &full);
        // every kept token in the same order: weights' f32 sums cut the far tail
        var all: std.ArrayList(Candidate) = .empty;
        defer all.deinit(a);
        try selectTop(a, logits, @intCast(logits.len), if (min_p > 0) scan.max(logits) + @log(min_p) * 0.8 else -std.math.inf(f32), &all);
        for (all.items) |*c| c.p = @exp((c.p - scan.max(logits)) * (1.0 / params.temperature));
        for (0..200) |i| {
            const x = rnd.float(f32);
            cands.clearRetainingCapacity();
            if (try drawWhole(a, logits, params, x, &cands)) |id| {
                fast[0] += 1;
                var r = x * mass;
                const want = for (full.items) |c| {
                    r -= c.p;
                    if (r <= 0) break c.id;
                } else full.items[0].id;
                try std.testing.expectEqual(want, id);
            }
            const prop: u32 = if (i % 3 == 0) 9 else if (i % 3 == 1) 7 else rnd.uintLessThan(u32, 20_000);
            const u = rnd.float(f64);
            cands.clearRetainingCapacity();
            if (try verifyWhole(a, logits, params, prop, u, &cands)) |id| {
                fast[1] += 1;
                var pm: f64 = 0;
                var rm: f64 = 0;
                for (all.items) |c| if (c.id == prop) {
                    pm = c.p;
                } else {
                    rm += c.p;
                };
                var r = u * (pm + rm) - pm;
                const want = if (r < 0) prop else for (all.items) |c| {
                    if (c.id == prop) continue;
                    r -= c.p;
                    if (r < 0) break c.id;
                } else return error.TestUnexpectedResult;
                try std.testing.expectEqual(want, id);
            }
        }
    };
    try std.testing.expect(fast[0] > 100 and fast[1] > 300);
}

test "point-mass verification distribution is exact under a uniform sweep" {
    const a = std.testing.allocator;
    const logits = [_]f32{ 5.0, 4.2, 3.6, 3.0, 2.4, 1.8, 1.2, 0.6, 0, -0.6, -1.2, -2, -3, -4, -6, -10 };
    const params: SampleParams = .{ .temperature = 1.3, .top_k = 6, .top_p = 0.85, .min_p = 0.04 };
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(a);
    const mass = try weights(a, &logits, params, &cands);
    try std.testing.expect(cands.items.len >= 3);
    var outside: u32 = 6;
    for (cands.items) |c| if (c.id == outside) {
        outside = @intCast(logits.len - 1);
    };
    try std.testing.expect(outside < logits.len);
    for (cands.items) |c| try std.testing.expect(c.id != outside);
    const n = 100_000;
    const proposals = [_]?u32{ cands.items[0].id, cands.items[1].id, cands.items[2].id, outside };
    for (proposals) |proposal| {
        var hist: [logits.len]usize = @splat(0);
        for (0..n) |i| {
            const u = (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, n);
            hist[try verifyAt(a, &logits, null, params, proposal, u)] += 1;
        }
        for (cands.items) |c| {
            const want = @as(f64, c.p) / @as(f64, mass);
            const got = @as(f64, @floatFromInt(hist[c.id])) / @as(f64, n);
            try std.testing.expect(@abs(got - want) <= 2e-5);
        }
        for (logits, 0..) |_, id| {
            var kept = false;
            for (cands.items) |c| kept = kept or c.id == id;
            if (!kept) try std.testing.expectEqual(@as(usize, 0), hist[id]);
        }
        // the outside proposal never appears; its histogram is sample's
        // distribution (weights() is the distribution sample() draws from)
        try std.testing.expectEqual(@as(usize, 0), hist[outside]);
        var total: usize = 0;
        for (hist) |h| total += h;
        try std.testing.expectEqual(@as(usize, n), total);
    }
}

test "own dice: a token drafted from q and checked against p keeps p's chances" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x0d1ce);
    const rnd = prng.random();
    const logits = [_]f32{ 1.2, 0.3, -0.5, 2.0, 0.9, -1.1, 1.6, -3.0 };
    const qv = [_]f32{ 0.05, 0.4, 0.1, 0.02, 0.2, 0.1, 0.1, 0.03 };
    const qi = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const cases = [_]SampleParams{
        .{ .temperature = 1.0, .top_p = 1, .top_k = 0, .min_p = 0 },
        .{ .temperature = 0.8, .top_p = 1, .top_k = 3, .min_p = 0 },
        .{ .temperature = 1.0, .top_p = 0.85, .top_k = 0, .min_p = 0.05 },
        .{ .temperature = 0.9, .top_p = 0.9, .top_k = 5, .min_p = 0 },
    };
    const n: usize = 200_000;
    for (cases) |params| {
        // p by hand: min_p against the best, then top_k, then top_p over what is left
        var p: [8]f64 = @splat(0);
        var mx: f64 = -std.math.inf(f64);
        for (logits) |v| mx = @max(mx, @as(f64, v));
        var keep: [8]bool = @splat(false);
        for (logits, 0..) |v, i| keep[i] = params.min_p <= 0 or @exp((@as(f64, v) - mx) / @as(f64, params.temperature)) >= params.min_p;
        if (params.top_k > 0) {
            var order = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 };
            std.mem.sort(usize, &order, &logits, struct {
                fn gt(l: *const [8]f32, x: usize, y: usize) bool {
                    return l[x] > l[y];
                }
            }.gt);
            var rank: usize = 0;
            for (order) |i| {
                if (!keep[i]) continue;
                rank += 1;
                if (rank > params.top_k) keep[i] = false;
            }
        }
        var total: f64 = 0;
        for (logits, 0..) |v, i| if (keep[i]) {
            p[i] = @exp((@as(f64, v) - mx) / @as(f64, params.temperature));
            total += p[i];
        };
        if (params.top_p < 1) {
            var order = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 };
            std.mem.sort(usize, &order, &p, struct {
                fn gt(w: *const [8]f64, x: usize, y: usize) bool {
                    return w[x] > w[y];
                }
            }.gt);
            var cum: f64 = 0;
            var stop: usize = 0;
            for (order) |i| {
                if (p[i] == 0) continue;
                cum += p[i];
                stop += 1;
                if (cum >= params.top_p * total) break;
            }
            for (order[stop..]) |i| p[i] = 0;
        }
        total = 0;
        for (p) |w| total += w;
        for (&p) |*w| w.* /= total;

        var direct: [8]usize = @splat(0);
        var drafted: [8]usize = @splat(0);
        var few: [8]usize = @splat(0); // a q over some ids only, as the drafter keeps it
        const few_i = [_]u32{ 6, 3, 1 };
        const few_v = [_]f32{ 2.0, 1.0, 1.0 };
        var qsum: f64 = 0;
        for (qv) |v| qsum += v;
        for (0..n) |_| {
            direct[try sample(a, &logits, params, rnd)] += 1;
            // the draft: a token from q, then the check against p
            var u = rnd.float(f64) * qsum;
            var x: u32 = 7;
            for (qv, 0..) |v, i| {
                u -= v;
                if (u < 0) {
                    x = @intCast(i);
                    break;
                }
            }
            drafted[try verifySampled(a, &logits, params, x, &qi, &qv, rnd)] += 1;
            var sc: [3]f32 = undefined;
            var fi: [3]i32 = undefined;
            for (&sc, &fi, few_v, few_i) |*v, *id, w, i| {
                v.* = @log(w);
                id.* = @intCast(i);
            }
            var di: [3]u32 = undefined;
            var dv: [3]f32 = undefined;
            const d = drawOwn(&sc, &fi, .{ .temperature = 1, .top_p = 1, .top_k = 0 }, rnd.int(u64), &di, &dv).?;
            few[try verifySampled(a, &logits, params, d.x, d.ids, d.w, rnd)] += 1;
        }
        for (p, 0..) |pi, i| {
            for ([_]usize{ direct[i], drafted[i], few[i] }) |c| {
                const f = @as(f64, @floatFromInt(c)) / @as(f64, @floatFromInt(n));
                if (pi == 0) {
                    try std.testing.expectEqual(@as(usize, 0), c);
                } else {
                    const bound = 5 * @sqrt(pi * (1 - pi) / @as(f64, @floatFromInt(n)));
                    try std.testing.expect(@abs(f - pi) <= bound);
                }
            }
        }
    }
}

test "penalties: presence once, frequency per count, repetition multiplicative" {
    const a = std.testing.allocator;
    var c: Counts = .{};
    defer c.deinit(a);
    try c.add(a, 0);
    try c.add(a, 0);
    try c.add(a, 1);
    var lg = [_]f32{ 4, -2, 10 };
    applyPenalty(&lg, .{ .presence_penalty = 1.5, .frequency_penalty = 0.25 }, &c);
    try std.testing.expectEqual(@as(f32, 4 - 1.5 - 0.5), lg[0]);
    try std.testing.expectEqual(@as(f32, -2 - 1.5 - 0.25), lg[1]);
    try std.testing.expectEqual(@as(f32, 10), lg[2]);
    var lg2 = [_]f32{ 4, -2, 10 };
    applyPenalty(&lg2, .{ .repetition_penalty = 2.0, .presence_penalty = 0 }, &c);
    try std.testing.expectEqual(@as(f32, 2), lg2[0]);
    try std.testing.expectEqual(@as(f32, -4), lg2[1]);
    // greedy: a strong presence penalty dethrones the seen token
    var prng = std.Random.DefaultPrng.init(7);
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 0);
    var lg3 = [_]f32{ 5, 1 };
    try std.testing.expectEqual(@as(u32, 1), try sampleC(a, &lg3, .{ .presence_penalty = 10 }, &counts, prng.random()));
    try std.testing.expectEqualSlices(f32, &.{ 5, 1 }, &lg3); // restored
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&.{ 5, 1 }, .{ .presence_penalty = 10 }, &counts));
    // compact rows: ids map to full token ids
    var compact = [_]f32{ 5, 1 };
    applyPenaltyIds(&compact, &.{ 7, 9 }, .{ .presence_penalty = 2 }, &counts);
    try std.testing.expectEqual(@as(f32, 5), compact[0]);
    try counts.add(a, 7);
    applyPenaltyIds(&compact, &.{ 7, 9 }, .{ .presence_penalty = 2 }, &counts);
    try std.testing.expectEqual(@as(f32, 3), compact[0]);
}

test "model defaults follow Qwen guidance; explicit fields win" {
    const on = modelDefaults(true, false);
    try std.testing.expectEqual(@as(f32, 1.0), on.temperature);
    try std.testing.expectEqual(@as(f32, 0.95), on.top_p);
    try std.testing.expectEqual(@as(u32, 20), on.top_k);
    try std.testing.expectEqual(@as(f32, 0), on.presence_penalty);
    try std.testing.expectEqual(@as(f32, 0), modelDefaults(true, true).presence_penalty);
    const off = modelDefaults(false, false);
    try std.testing.expectEqual(@as(f32, 0.7), off.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), off.top_p);
    try std.testing.expectEqual(@as(f32, 1.5), off.presence_penalty);
    // thinking off with tools: presence 0 in both branches (never penalise tool args)
    try std.testing.expectEqual(@as(f32, 0), modelDefaults(false, true).presence_penalty);
    try std.testing.expectEqual(@as(f32, 0.7), modelDefaults(false, true).temperature);
    const req: SampleParams = .{ .temperature = 0, .given = SampleParams.given_temperature };
    try std.testing.expectEqual(@as(f32, 0), effective(req, true, false).temperature);
    try std.testing.expectEqual(@as(f32, 0.95), effective(req, true, false).top_p);
}

test "generation_config under mode defaults; any client field disables injection" {
    // a checkpoint field (given in default_sample) survives every mode
    const gen: SampleParams = .{ .temperature = 0.6, .given = SampleParams.given_temperature };
    const over = effectiveOver(gen, modelDefaults(false, true));
    try std.testing.expectEqual(@as(f32, 0.6), over.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), over.top_p); // not set: mode default
    try std.testing.expectEqual(@as(f32, 0), over.presence_penalty); // tools present
    // /v1 rule: sending ANY field -> no injected penalties or mode defaults for the rest
    const sent: SampleParams = .{ .temperature = 0.3, .given = SampleParams.given_temperature };
    const got = effectiveClient(sent, modelDefaults(true, false));
    try std.testing.expectEqual(@as(f32, 0.3), got.temperature);
    try std.testing.expectEqual(@as(f32, 1.0), got.top_p); // neutral, not injected 0.95
    try std.testing.expectEqual(@as(f32, 0), got.presence_penalty);
    try std.testing.expectEqual(@as(f32, 1.0), got.repetition_penalty);
    // sending none -> the defaults verbatim
    const none: SampleParams = .{};
    try std.testing.expectEqual(modelDefaults(true, false), effectiveClient(none, modelDefaults(true, false)));
}

test "penaliseRow/restoreRow round-trips touched ids only" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 0);
    try counts.add(a, 2);
    var lg = [_]f32{ 5, 1, 3 };
    const saved = try penaliseRow(a, &lg, .{ .presence_penalty = 2 }, &counts);
    defer if (saved.len > 0) a.free(saved);
    try std.testing.expectEqual(@as(f32, 3), lg[0]);
    try std.testing.expectEqual(@as(f32, 1), lg[1]); // untouched
    try std.testing.expectEqual(@as(f32, 1), lg[2]);
    restoreRow(&lg, saved);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
    // no penalties / no counts: empty save, row untouched
    const none = try penaliseRow(a, &lg, .{}, &counts);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
}

test "penaliseRow: a counted id past the row is skipped and the result frees cleanly (#140)" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 1);
    try counts.add(a, 99);
    var lg = [_]f32{ 5, 1, 3 };
    const saved = try penaliseRow(a, &lg, .{ .presence_penalty = 2 }, &counts);
    defer a.free(saved);
    try std.testing.expectEqual(@as(usize, 1), saved.len);
    restoreRow(&lg, saved);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
}

test "Sampler: greedy argmax and top-p/min-p sampling" {
    const logits = [_]f32{ -1.0, 0.2, 4.5, 1.1, -3.0 };
    try std.testing.expectEqual(@as(u32, 2), argmax(&logits));

    var prng = std.Random.DefaultPrng.init(0x5A39_1E01);
    const id = try sample(std.testing.allocator, &logits, .{ .temperature = 0.7, .top_p = 0.9, .min_p = 0.05 }, prng.random());
    try std.testing.expect(id < logits.len);

    // top_k = 2 can only ever return the two largest logits
    for (0..200) |_| {
        const k = try sample(std.testing.allocator, &logits, .{ .temperature = 5.0, .top_p = 1.0, .top_k = 2 }, prng.random());
        try std.testing.expect(k == 2 or k == 3);
    }
}

test "NaN is masked, +inf wins, all-masked and tiny temperatures stay in range" {
    const a = std.testing.allocator;
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try std.testing.expectEqual(@as(u32, 2), argmax(&.{ nan, 1, 5 }));
    try std.testing.expectEqual(@as(u32, 0), argmax(&.{ -inf, nan }));
    var prng = std.Random.DefaultPrng.init(1);
    // NaN never drawn, and does not freeze the draw on one token
    for ([_]SampleParams{
        .{ .temperature = 1, .top_p = 1, .top_k = 3 },
        .{ .temperature = 1, .top_p = 1 },
        .{ .temperature = 1, .top_p = 0.99 },
    }) |p| {
        var seen = [_]bool{ false, false, false };
        for (0..200) |_| {
            const id = try sample(a, &.{ 0, nan, 0 }, p, prng.random());
            try std.testing.expect(id != 1);
            seen[id] = true;
        }
        try std.testing.expect(seen[0] and seen[2]);
        try std.testing.expect(try verify(a, &.{ 0, nan, 0 }, p, 1, prng.random()) != 1);
    }
    for ([_]SampleParams{ .{ .temperature = 1, .top_p = 1 }, .{ .temperature = 1, .top_p = 0.9 }, .{ .temperature = 1, .top_k = 2 } }) |p| {
        try std.testing.expectEqual(@as(u32, 1), try sample(a, &.{ 3, inf, inf }, p, prng.random()));
        try std.testing.expectEqual(@as(u32, 0), try sample(a, &.{ -inf, nan, -inf }, p, prng.random()));
        try std.testing.expectEqual(@as(u32, 1), try verify(a, &.{ 3, inf, 0 }, p, 0, prng.random()));
    }
    try std.testing.expectError(error.EmptyLogits, sample(a, &.{}, .{}, prng.random()));
    try std.testing.expectError(error.EmptyLogits, verify(a, &.{}, .{ .temperature = 1 }, 0, prng.random()));
    // a denormal temperature makes 1/t infinite: greedy
    try std.testing.expectEqual(@as(u32, 1), try sample(a, &.{ 0, 5, 1 }, .{ .temperature = 1e-45, .top_p = 0.9 }, prng.random()));
}

test "compact sampling matches full masked sampling with the same seed" {
    const ids = [_]u32{ 1, 3, 4, 7, 10 };
    const compact = [_]f32{ 0.7, 1.5, 1.5, 0.6, -8 };
    var masked: [13]f32 = @splat(-std.math.inf(f32));
    for (ids, compact) |id, logit| masked[id] = logit;
    for ([_]SampleParams{
        .{ .temperature = 0 },
        .{ .temperature = 0.7, .top_p = 1 },
        .{ .temperature = 0.7, .top_p = 0.8 },
        .{ .temperature = 0.7, .top_p = 1, .min_p = 0.35 },
        .{ .temperature = 2.0, .top_p = 1, .top_k = 2 },
        .{ .temperature = 2.0, .top_p = 0.9, .top_k = 8 },
        .{ .temperature = 1.5, .top_p = 0.85, .min_p = 0.3, .top_k = 3 },
    }) |params| {
        var compact_prng = std.Random.DefaultPrng.init(123);
        var masked_prng = std.Random.DefaultPrng.init(123);
        for (0..200) |_| {
            const index = try sample(std.testing.allocator, &compact, params, compact_prng.random());
            const expected = try sample(std.testing.allocator, &masked, params, masked_prng.random());
            try std.testing.expectEqual(expected, ids[index]);
        }
    }
}

test "compact row penalties hit by token id, not by slot index" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 7);
    const p: SampleParams = .{ .presence_penalty = 10 };
    const ids = [_]u32{ 3, 7, 9 };
    // by id: token 7 (slot 1) drops to -5, so argmax picks slot 2 (token 9)
    var lg = [_]f32{ 1.0, 5.0, 4.0 };
    applyPenaltyIds(&lg, &ids, p, &counts);
    try std.testing.expectEqual(@as(u32, 2), argmax(&lg));
    // by slot index (the old compact path): slot 1 is checked against counts{1},
    // so token 7 keeps its logit and wins
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&.{ 1.0, 5.0, 4.0 }, p, &counts));
}

test "top-k selection without a full sort keeps the same candidates and weights" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(9);
    const logits = try a.alloc(f32, 5000);
    defer a.free(logits);
    for (logits) |*v| v.* = prng.random().floatNorm(f32) * 3;
    for ([_]u32{ 1, 20, 300 }) |k| {
        var fast: std.ArrayList(Candidate) = .empty;
        defer fast.deinit(a);
        const pa = SampleParams{ .temperature = 0.8, .top_p = 0.9, .top_k = k, .presence_penalty = 0 };
        const sa = try weights(a, logits, pa, &fast);
        var slow_k: std.ArrayList(Candidate) = .empty;
        defer slow_k.deinit(a);
        const sc = try weightsSorted(a, logits, pa, &slow_k);
        try std.testing.expectEqual(slow_k.items.len, fast.items.len);
        for (slow_k.items, fast.items) |x, y| try std.testing.expectEqual(x.id, y.id);
        try std.testing.expectApproxEqRel(sc, sa, 1e-5);
    }
}

/// The original full-sort selection, for the test above.
fn weightsSorted(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, cands: *std.ArrayList(Candidate)) !f32 {
    const k = params.top_k;
    // top_k above 1024 takes the sorting branch; then cut to k and apply top_p by hand
    _ = try weights(alloc, logits, .{ .temperature = params.temperature, .top_p = 1.0, .min_p = params.min_p, .top_k = 4096 }, cands);
    if (cands.items.len > k) cands.shrinkRetainingCapacity(k);
    var sum: f32 = 0;
    for (cands.items) |c| sum += c.p;
    const thresh = params.top_p * sum;
    var cum: f32 = 0;
    var keep: usize = 0;
    for (cands.items, 0..) |c, i| {
        cum += c.p;
        keep = i + 1;
        if (cum >= thresh) break;
    }
    cands.shrinkRetainingCapacity(keep);
    return cum;
}

test "top_p without top_k keeps the same tokens and mass as sorting the whole vocabulary" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(3);
    const logits = try alloc.alloc(f32, 6000);
    defer alloc.free(logits);
    for (0..20) |round| {
        for (logits) |*v| v.* = prng.random().floatNorm(f32) * @as(f32, @floatFromInt(1 + round % 5));
        const p: SampleParams = .{ .temperature = 0.8, .top_p = if (round % 2 == 0) 0.9 else 0.995, .top_k = 0, .presence_penalty = 0 };
        var fast: std.ArrayList(Candidate) = .empty;
        defer fast.deinit(alloc);
        var full: std.ArrayList(Candidate) = .empty;
        defer full.deinit(alloc);
        const mf = try weights(alloc, logits, p, &fast);
        var pf = p;
        pf.top_k = 100000; // forces the sort of everything
        const ms = try weights(alloc, logits, pf, &full);
        try std.testing.expectEqual(full.items.len, fast.items.len);
        for (fast.items, full.items) |a, b| try std.testing.expectEqual(b.id, a.id);
        try std.testing.expectApproxEqRel(ms, mf, 1e-5);
    }
}

test "vector top-k scan keeps the scalar scan's candidates and order" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(17);
    const r = prng.random();
    var xs: [700]f32 = undefined;
    for (0..300) |round| {
        const n = 1 + r.uintLessThan(usize, xs.len);
        for (xs[0..n]) |*v| v.* = switch (r.uintLessThan(u8, 10)) {
            0 => std.math.nan(f32),
            1 => -std.math.inf(f32),
            2, 3 => @floatFromInt(r.uintLessThan(u8, 4)), // ties
            else => r.floatNorm(f32) * 2,
        };
        const k: u32 = 1 + r.uintLessThan(u32, 40);
        const lo: f32 = if (round % 3 == 0) 0.5 else -std.math.inf(f32);
        var got: std.ArrayList(Candidate) = .empty;
        defer got.deinit(a);
        try selectTop(a, xs[0..n], k, lo, &got);
        var want: std.ArrayList(Candidate) = .empty;
        defer want.deinit(a);
        try want.ensureTotalCapacity(a, k);
        for (xs[0..n], 0..) |v, i| insert(&want, k, lo, v, i);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.items), std.mem.sliceAsBytes(got.items));
    }
}

test {
    _ = scan;
}

test "the nucleus from the band is the one from the best 1024, weights and all" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(23);
    const r = prng.random();
    const xs = try a.alloc(f32, 3000);
    defer a.free(xs);
    var compared: usize = 0;
    for (0..200) |round| {
        for (xs) |*v| v.* = if (r.uintLessThan(u8, 9) == 0) @floatFromInt(r.uintLessThan(u8, 3)) else r.floatNorm(f32) * 2;
        for (0..1 + round % 20) |_| xs[r.uintLessThan(usize, xs.len)] = 6 + r.float(f32) * 10 * @as(f32, @floatFromInt(round % 3));
        const p: SampleParams = .{ .temperature = 0.3 + r.float(f32) * 1.2, .top_p = 0.5 + r.float(f32) * 0.49, .min_p = if (round % 4 == 0) 0.01 else 0, .top_k = 0, .presence_penalty = 0 };
        var got: std.ArrayList(Candidate) = .empty;
        defer got.deinit(a);
        const mg = try weights(a, xs, p, &got);
        // the selection before the band: the best 1024, cut where the mass reaches top_p
        const inv_t = 1 / p.temperature;
        const mx = scan.max(xs);
        const lo = if (p.min_p > 0) mx + @log(p.min_p) / inv_t else -std.math.inf(f32);
        var want: std.ArrayList(Candidate) = .empty;
        defer want.deinit(a);
        try selectTop(a, xs, 1024, lo, &want);
        var total: f32 = 0;
        for (xs) |v| if (v >= lo) {
            total += @exp((v - mx) * inv_t);
        };
        var cum: f32 = 0;
        const n = for (want.items, 0..) |*c, i| {
            c.p = @exp((c.p - mx) * inv_t);
            cum += c.p;
            if (cum >= p.top_p * total) break i + 1;
        } else continue; // past 1024: the full sort, as before
        try std.testing.expectEqual(cum, mg);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.items[0..n]), std.mem.sliceAsBytes(got.items));
        compared += 1;
    }
    try std.testing.expect(compared >= 150);
}

test "top_p 1 draws the same token as the full sort, for many seeds" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(41);
    const r = prng.random();
    const xs = try a.alloc(f32, 20000);
    defer a.free(xs);
    var fast_rows: usize = 0;
    for (0..24) |round| {
        const scale: f32 = 1 + @as(f32, @floatFromInt(round % 8)) * 2; // flat to peaked
        for (xs) |*v| v.* = r.floatNorm(f32) * scale;
        if (round % 5 == 0) for (0..300) |_| {
            xs[r.uintLessThan(usize, xs.len)] = -std.math.inf(f32);
        };
        if (round % 7 == 0) for (0..2000) |_| {
            xs[r.uintLessThan(usize, xs.len)] = 3.5; // ties
        };
        const p: SampleParams = .{ .temperature = 0.4 + r.float(f32) * 1.4, .top_p = 1.0, .min_p = if (round % 4 == 0) 0.001 else 0, .top_k = if (round % 3 == 0) 1 << 20 else 0 };
        var heads: std.ArrayList(Candidate) = .empty;
        defer heads.deinit(a);
        if (try wholeVocabHead(a, xs, p, &heads) != null) fast_rows += 1;
        for (0..40) |seed| {
            var r1 = std.Random.DefaultPrng.init(seed * 7919 + round);
            var r2 = std.Random.DefaultPrng.init(seed * 7919 + round);
            const got = try sampleInnerAlloc(a, xs, p, r1.random());
            const want = try sampleSorted(a, xs, p, r2.random());
            try std.testing.expectEqual(want, got);
            try std.testing.expectEqual(r2.random().int(u64), r1.random().int(u64)); // same draws consumed
        }
    }
    try std.testing.expect(fast_rows >= 6);
}

test "no_dash: a banned token is never picked, the row is whole again after, and code may have it" {
    const gpa = std.testing.allocator;
    defer dash.set(&.{}, &.{}, std.math.maxInt(u32), std.math.maxInt(u32));
    dash.set(&.{ 1, 4 }, &.{}, 6, 7);
    var c: Counts = .{};
    defer c.deinit(gpa);
    var rng = std.Random.DefaultPrng.init(3);
    var row = [_]f32{ 1, 9, 2, 1, 8, 0, 0, 0 };
    const was = row;
    for ([_]SampleParams{ .{ .temperature = 1, .no_dash = true }, .{ .temperature = 1, .no_dash = true, .presence_penalty = 0.5 } }) |p| {
        for (0..200) |_| {
            const id = try sampleC(gpa, &row, p, &c, rng.random());
            try std.testing.expect(id != 1 and id != 4);
            try std.testing.expectEqualSlices(f32, &was, &row);
        }
        try std.testing.expectEqual(@as(u32, 2), argmaxPenalised(&row, p, &c));
        try c.add(gpa, 3);
    }
    var few = [_]f32{ 9, 2, 8 };
    applyPenaltyIds(&few, &.{ 1, 2, 4 }, .{ .no_dash = true }, &c);
    try std.testing.expectEqual(@as(u32, 1), argmax(&few));
    try c.add(gpa, 6); // a tool call begins
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&row, .{ .no_dash = true }, &c));
}

test "a row cut to its best logits gives the whole row's tokens from the same random numbers" {
    const a = std.testing.allocator;
    const V = 3000;
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const row = try a.alloc(f32, V);
    defer a.free(row);
    var trials: usize = 0;
    for ([_]u32{ 1, 2, 20, 64 }) |k| for ([_]f32{ 0.3, 0.95, 1 }) |top_p| for ([_]f32{ 0, 0.2 }) |min_p| {
        const params: SampleParams = .{ .temperature = 1, .top_k = k, .top_p = top_p, .min_p = min_p };
        for (0..40) |round| {
            // steps of a quarter: ties at the top and at the k-th
            for (row) |*v| v.* = @round(rnd.floatNorm(f32) * 4) / 4;
            if (round == 0) @memset(row[3..], -std.math.inf(f32)); // fewer than k
            var order: [V]u32 = undefined;
            var m: usize = 0;
            for (row, 0..) |v, id| if (v != -std.math.inf(f32)) {
                order[m] = @intCast(id);
                m += 1;
            };
            std.mem.sort(u32, order[0..m], row, struct {
                fn better(r: []f32, x: u32, y: u32) bool {
                    return r[x] > r[y] or (r[x] == r[y] and x < y);
                }
            }.better);
            const n = @min(m, k);
            std.mem.sort(u32, order[0..n], {}, std.sort.asc(u32));
            var cut: [64]f32 = undefined;
            for (order[0..n], cut[0..n]) |id, *v| v.* = row[id];
            // a draft among the best, one far off, none; then a drawn one
            const q: Drawn = .{ .x = order[rnd.uintLessThan(usize, n)], .ids = &.{ 1, 2, order[0] }, .w = &.{ 3, 2, 5 } };
            const drawn: Drawn = .{ .x = if (round % 2 == 0) order[0] else 1, .ids = q.ids, .w = q.w };
            for ([_]?u32{ q.x, 0, null }) |draft| for ([_]?Drawn{ null, drawn }) |d| {
                var one = std.Random.DefaultPrng.init(trials);
                var two = std.Random.DefaultPrng.init(trials);
                trials += 1;
                const want = if (d) |g| try verifySampled(a, row, params, g.x, g.ids, g.w, one.random()) else try verifyPenalised(a, row, params, draft, one.random());
                try std.testing.expectEqual(want, try verifyTop(a, cut[0..n], order[0..n], params, draft, d, two.random()));
                try std.testing.expectEqual(one.random().int(u64), two.random().int(u64));
            };
        }
    };
}
