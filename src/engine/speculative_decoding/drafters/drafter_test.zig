//! Tests of drafter.zig.
const std = @import("std");
const engine = @import("../../models/qwen4/model.zig");
const math = @import("../../hardware/cpu/math.zig");
const qmat = @import("../../../model_files/quantization/formats/qmat.zig");
const drafter_zig = @import("drafter.zig");
const Dims = drafter_zig.Dims;
const rmsInto = drafter_zig.rmsInto;
const topProb = drafter_zig.topProb;
const Norms = drafter_zig.Norms;
const Drafter = drafter_zig.Drafter;
const parse = drafter_zig.parse;
const writePacked = drafter_zig.writePacked;

const testing = std.testing;

/// Deterministic small weights for dims (norms near 1, matrices shrinking with fan-in).
fn toyWeights(a: std.mem.Allocator, dims: Dims, seed: u64) !struct { norms: Norms, wh: []f32, we: []f32, w1: []f32, w2: []f32, wo: ?[]f32, whd: ?[]f32 } {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const fill = struct {
        fn f(al: std.mem.Allocator, n: usize, scale: f32, r: std.Random) ![]f32 {
            const out = try al.alloc(f32, n);
            for (out) |*v| v.* = (r.float(f32) - 0.5) * 2 * scale;
            return out;
        }
        fn norm(al: std.mem.Allocator, n: usize, r: std.Random) ![]f32 {
            const out = try al.alloc(f32, n);
            for (out) |*v| v.* = 1 + (r.float(f32) - 0.5) * 0.2;
            return out;
        }
    };
    const d = dims.d;
    const h = dims.h;
    const w = dims.w;
    const L = dims.layers;
    return .{
        .norms = .{
            .hidden = try fill.norm(a, w, rng),
            .emb = try fill.norm(a, h, rng),
            .blocks = try fill.norm(a, L * d, rng),
            .out = try fill.norm(a, d, rng),
        },
        .wh = try fill.f(a, d * w, 0.3 / @sqrt(@as(f32, @floatFromInt(w))), rng),
        .we = try fill.f(a, d * h, 0.3 / @sqrt(@as(f32, @floatFromInt(h))), rng),
        .w1 = try fill.f(a, L * d * d, 0.3 / @sqrt(@as(f32, @floatFromInt(d))), rng),
        .w2 = try fill.f(a, L * d * d, 0.3 / @sqrt(@as(f32, @floatFromInt(d))), rng),
        .wo = if (dims.own_head) null else try fill.f(a, h * d, 0.3 / @sqrt(@as(f32, @floatFromInt(d))), rng),
        .whd = if (dims.own_head) try fill.f(a, dims.subset_n * d, 0.3 / @sqrt(@as(f32, @floatFromInt(d))), rng) else null,
    };
}

fn tinyTarget() !struct { ckpt: engine.Checkpoint, model: engine.Model } {
    var ckpt = engine.Checkpoint.init(testing.allocator);
    errdefer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    const model = try engine.Model.init(testing.allocator, &ckpt, engine.testdata.config);
    return .{ .ckpt = ckpt, .model = model };
}

test "drafter: a step matches a scalar reference over the dequantized weights" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 32, .layers = 2, .vocab = c.vocab_size, .subset_n = 64, .own_head = false, .eps = c.rms_norm_eps };
    var subset: [64]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(5 * i);
    const tw = try toyWeights(a, dims, 39);
    var df = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, tw.wo, null, &subset, tgt.model.embed, tgt.model.lm_head);
    defer df.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    const hidden = try a.alloc(f32, dims.w);
    for (hidden) |*v| v.* = rng.floatNorm(f32);

    // scalar reference over the packed (dequantized) weights the drafter actually holds
    const ref = struct {};
    _ = ref;
    // reference: dequantize each used row on the fly
    const d = dims.d;
    const h = dims.h;
    const w = dims.w;
    const L = dims.layers;
    const acc = try a.alloc(f32, d);
    const tmp = try a.alloc(f32, @max(@max(d, h), w));
    const row = try a.alloc(f32, @max(w, d));
    const mvv = struct {
        fn f(q: qmat.QMat, x: []const f32, y: []f32, row_: []f32) void {
            for (0..q.rows) |r| {
                qmat.dequantRow(q, r, row_[0..q.cols]);
                var s: f32 = 0;
                for (row_[0..q.cols], x) |wv, xv| s += wv * xv;
                y[r] = s;
            }
        }
    }.f;
    rmsInto(tmp[0..w], hidden, df.norms.hidden, dims.eps);
    mvv(df.w_hidden, tmp[0..w], acc, row);
    const embrow = try a.alloc(f32, h);
    tgt.model.embed.row(17, embrow);
    rmsInto(tmp[0..h], embrow, df.norms.emb, dims.eps);
    const mid = try a.alloc(f32, d);
    mvv(df.w_emb, tmp[0..h], mid, row);
    for (acc, mid) |*x, v| x.* += v;
    for (0..L) |l| {
        rmsInto(tmp[0..d], acc, df.norms.blocks[l * d ..][0..d], dims.eps);
        mvv(df.w1[l], tmp[0..d], mid, row);
        for (mid) |*v| v.* = math.silu(v.*);
        mvv(df.w2[l], mid, tmp[0..d], row);
        for (acc, tmp[0..d]) |*x, v| x.* += v;
    }
    const want_y = acc;
    const y = try a.alloc(f32, d);
    var idx: usize = 0;
    const tok = df.step(hidden, false, 17, y, &idx);
    for (want_y, y) |wv, gv| try testing.expectApproxEqAbs(wv, gv, 1e-4);
    try testing.expect(idx < subset.len and tok == subset[idx]);
    // chained step: previous y plus the draft's embedding
    const y2 = try a.alloc(f32, d);
    var idx2: usize = 0;
    const tok2 = df.step(y, true, tok, y2, &idx2);
    try testing.expect(tok2 < dims.vocab);
    // confidence of a flat logit row is ~1/n
    const flat = try a.alloc(f32, subset.len);
    @memset(flat, 0);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / @as(f32, @floatFromInt(subset.len))), topProb(flat, 0), 1e-6);
}

test "drafter: a step is the same with the pool and without (h above d: We reads what mid would overwrite)" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 32, .layers = 2, .vocab = c.vocab_size, .subset_n = 64, .own_head = false, .eps = c.rms_norm_eps };
    try testing.expect(dims.h > dims.d);
    var subset: [64]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(5 * i);
    const tw = try toyWeights(a, dims, 39);
    var one = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, tw.wo, null, &subset, tgt.model.embed, tgt.model.lm_head);
    defer one.deinit();
    var many = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, tw.wo, null, &subset, tgt.model.embed, tgt.model.lm_head);
    defer many.deinit();
    const pool = try engine.Pool.create(gpa, testing.io, 0);
    defer pool.destroy();
    many.pool = pool;
    var prng = std.Random.DefaultPrng.init(7);
    const hidden = try a.alloc(f32, dims.w);
    for (hidden) |*v| v.* = prng.random().floatNorm(f32);
    const y1 = try a.alloc(f32, dims.d);
    const y2 = try a.alloc(f32, dims.d);
    var ix1: usize = 0;
    var ix2: usize = 0;
    _ = one.step(hidden, false, 17, y1, &ix1);
    _ = many.step(hidden, false, 17, y2, &ix2);
    try testing.expectEqualSlices(f32, y1, y2);
    try testing.expectEqual(ix1, ix2);
}

test "drafter: a Session with the toy drafter keeps plain greedy output (lossless)" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 32, .layers = 2, .vocab = c.vocab_size, .subset_n = 64, .own_head = false, .eps = c.rms_norm_eps };
    var subset: [64]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(5 * i);
    const tw = try toyWeights(a, dims, 43);
    var df = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, tw.wo, null, &subset, tgt.model.embed, tgt.model.lm_head);
    defer df.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88 };
    var plain = try engine.Session.init(gpa, &tgt.model, null);
    defer plain.deinit();
    const want = try plain.generate(a, &prompt, 24, null, .{});
    var specd = try engine.Session.init(gpa, &tgt.model, null);
    defer specd.deinit();
    specd.speculative = .{ .drafter = df.drafter(), .max_draft = 4 };
    const got = try specd.generate(a, &prompt, 24, null, .{});
    try testing.expectEqualSlices(u32, want, got);
    try testing.expect(specd.spec_stats.drafted >= 24);
}

test "drafter: ZDR1 round-trip through writePacked and parse; bad files refused" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 24, .layers = 1, .vocab = c.vocab_size, .subset_n = 32, .own_head = true, .eps = c.rms_norm_eps };
    var subset: [32]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(7 * i + 1);
    const tw = try toyWeights(a, dims, 41);
    var df = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, null, tw.whd, &subset, tgt.model.embed, tgt.model.lm_head);
    defer df.deinit();
    const bytes = try writePacked(a, dims, df.norms, df.w_hidden, df.w_emb, df.w1, df.w2, null, df.w_head, &subset);
    var df2 = try parse(gpa, bytes, tgt.model.embed, tgt.model.lm_head, c.vocab_size, c.hidden_size, c.hidden_size * c.hc_count);
    defer df2.deinit();
    try testing.expectEqual(df.params(), df2.params());
    var prng = std.Random.DefaultPrng.init(3);
    const rng = prng.random();
    const hidden = try a.alloc(f32, dims.w);
    for (hidden) |*v| v.* = rng.floatNorm(f32);
    const y1 = try a.alloc(f32, dims.d);
    const y2 = try a.alloc(f32, dims.d);
    var i1x: usize = 0;
    var i2x: usize = 0;
    try testing.expectEqual(df.step(hidden, false, 5, y1, &i1x), df2.step(hidden, false, 5, y2, &i2x));
    try testing.expectEqualSlices(f32, y1, y2);
    // refusals: wrong magic, truncated, target mismatch, unsorted subset
    var bad = try a.dupe(u8, bytes);
    bad[0] = 'X';
    try testing.expectError(error.BadDrafterFile, parse(gpa, bad, tgt.model.embed, tgt.model.lm_head, c.vocab_size, c.hidden_size, c.hidden_size * c.hc_count));
    try testing.expectError(error.BadDrafterFile, parse(gpa, bytes[0 .. bytes.len - 1], tgt.model.embed, tgt.model.lm_head, c.vocab_size, c.hidden_size, c.hidden_size * c.hc_count));
    try testing.expectError(error.DrafterTargetMismatch, parse(gpa, bytes, tgt.model.embed, tgt.model.lm_head, c.vocab_size + 1, c.hidden_size, c.hidden_size * c.hc_count));
    var bad2 = try a.dupe(u8, bytes);
    const swapped = bad2[bad2.len - 4 ..][0..4];
    @memcpy(swapped, bad2[bad2.len - 8 ..][0..4]);
    try testing.expectError(error.BadDrafterFile, parse(gpa, bad2, tgt.model.embed, tgt.model.lm_head, c.vocab_size, c.hidden_size, c.hidden_size * c.hc_count));
}

test "drafter: prompt/accept/mark/propose protocol and confidence clipping" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 24, .layers = 1, .vocab = c.vocab_size, .subset_n = 32, .own_head = true, .eps = c.rms_norm_eps };
    var subset: [32]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(7 * i + 1);
    const tw = try toyWeights(a, dims, 41);
    var df = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, null, tw.whd, &subset, tgt.model.embed, tgt.model.lm_head);
    defer df.deinit();
    const dr = df.drafter();
    var out: [8]u32 = undefined;
    // before any prompt: not ready -> propose drafts nothing
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{9}, &out));
    dr.prompt.?(df, &.{ 11, 22, 33 }, false);
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{ 11, 22, 33, 9 }, &out)); // hidden_valid false yet
    // short streams: accept records tokens but cannot serve a first step
    dr.accept.?(df, &.{9}, &.{1});
    try testing.expect(!df.hidden_valid);
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{ 11, 22, 33, 9, 5 }, &out));
    // two-token accept: the LAST stream row is kept
    const streams = try a.alloc(f32, 2 * dims.w);
    for (streams, 0..) |*v, i| v.* = @floatFromInt(i);
    dr.accept.?(df, &.{5}, streams[0..dims.w]); // one row: row 0 values 0..w-1
    try testing.expect(df.hidden_valid);
    try testing.expectEqualSlices(f32, streams[0..dims.w], df.hidden);
    // history must be seen+1 (the pending sample appended)
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{ 11, 22, 33, 9 }, &out));
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{ 11, 22, 33, 9, 5, 99, 100 }, &out));
    // widen to two pending: chunk accept keeps the last row
    dr.accept.?(df, &.{6}, streams); // streams.len == 2*w but tokens.len==1: reads row 0 only
    try testing.expectEqualSlices(f32, streams[0..dims.w], df.hidden);
    const n3 = dr.propose(df, &.{ 11, 22, 33, 9, 5, 6, 77 }, &out);
    try testing.expectEqual(@as(usize, 8), n3); // fills the whole draft buffer
    for (out[0..n3]) |t| {
        try testing.expect(t < dims.vocab);
        var in_subset = false;
        for (subset) |s| if (s == t) {
            in_subset = true;
        };
        try testing.expect(in_subset);
    }
    try testing.expectEqual(@as(usize, 1), df.drafts);
    // confidence: clipped to the caller's buffer, values in (0, 1]
    var conf: [2]f32 = undefined;
    try testing.expectEqual(@as(usize, 2), dr.confidence.?(df, &conf));
    for (conf) |p| try testing.expect(p > 0 and p <= 1);
    // mark + kept-prefix rewind: back to the marked length restores the marked streams
    dr.mark.?(df); // mark_len = 6 (seen = 11,22,33,9,5,6), mark_valid: hidden was valid
    try testing.expect(df.mark_valid);
    const marked = try a.dupe(f32, df.hidden);
    const alt = try a.alloc(f32, dims.w);
    @memset(alt, 7);
    dr.accept.?(df, &.{42}, alt); // moves hidden on, seen grows to 7
    dr.prompt.?(df, df.seen.items[0..6], true); // kept prefix of 6 == mark_len
    try testing.expect(df.hidden_valid);
    try testing.expectEqualSlices(f32, marked, df.hidden);
    // kept prefix at a non-marked length: streams are gone, propose refuses
    dr.prompt.?(df, df.seen.items[0..4], true);
    try testing.expect(!df.hidden_valid);
    try testing.expectEqual(@as(usize, 0), dr.propose(df, &.{ 11, 22, 33, 9, 3 }, &out));
    // kept prefix that is not a prefix of seen: falls to the fresh path (ready, invalid)
    dr.prompt.?(df, &.{ 1, 2 }, true);
    try testing.expect(df.ready and !df.hidden_valid);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, df.seen.items);
    // empty accept is a no-op even when ready
    const seen_len = df.seen.items.len;
    dr.accept.?(df, &.{}, &.{});
    try testing.expectEqual(seen_len, df.seen.items.len);
}

test "drafter: parse refuses every malformed ZDR1; target mode round-trips" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tgt = try tinyTarget();
    defer tgt.model.deinit();
    defer tgt.ckpt.deinit();
    const c = tgt.model.cfg;
    const dims: Dims = .{ .w = c.hidden_size * c.hc_count, .h = c.hidden_size, .d = 24, .layers = 1, .vocab = c.vocab_size, .subset_n = 32, .own_head = false, .eps = c.rms_norm_eps };
    var subset: [32]u32 = undefined;
    for (&subset, 0..) |*v, i| v.* = @intCast(7 * i + 1);
    const tw = try toyWeights(a, dims, 41);
    var df = try Drafter.initF32(gpa, dims, tw.norms, tw.wh, tw.we, tw.w1, tw.w2, tw.wo, null, &subset, tgt.model.embed, tgt.model.lm_head);
    defer df.deinit();
    const bytes = try writePacked(a, dims, df.norms, df.w_hidden, df.w_emb, df.w1, df.w2, df.w_out, null, &subset);
    const V = c.vocab_size;
    const H = c.hidden_size;
    const W = c.hidden_size * c.hc_count;
    var df2 = try parse(gpa, bytes, tgt.model.embed, tgt.model.lm_head, V, H, W);
    defer df2.deinit();
    try testing.expect(!df2.dims.own_head);
    try testing.expectEqual(df.params(), df2.params());
    try testing.expectEqual(df.bytes(), df2.bytes());
    var prng = std.Random.DefaultPrng.init(3);
    const rng = prng.random();
    const hidden = try a.alloc(f32, dims.w);
    for (hidden) |*v| v.* = rng.floatNorm(f32);
    const y1 = try a.alloc(f32, dims.d);
    const y2 = try a.alloc(f32, dims.d);
    var ix1: usize = 0;
    var ix2: usize = 0;
    try testing.expectEqual(df.step(hidden, false, 5, y1, &ix1), df2.step(hidden, false, 5, y2, &ix2));
    try testing.expectEqualSlices(f32, y1, y2);
    // truncated header / trailing junk / empty
    try testing.expectError(error.BadDrafterFile, parse(gpa, bytes[0..7], tgt.model.embed, tgt.model.lm_head, V, H, W));
    try testing.expectError(error.BadDrafterFile, parse(gpa, &.{}, tgt.model.embed, tgt.model.lm_head, V, H, W));
    const trail = try a.alloc(u8, bytes.len + 1);
    @memcpy(trail[0..bytes.len], bytes);
    trail[bytes.len] = 0;
    try testing.expectError(error.BadDrafterFile, parse(gpa, trail, tgt.model.embed, tgt.model.lm_head, V, H, W));
    // bad mode, zero/too-many dims, subset larger than the vocab: rebuilt headers
    const swapMode = struct {
        fn f(alloc: std.mem.Allocator, orig: []const u8, from: []const u8, to: []const u8) ![]u8 {
            const at = std.mem.indexOf(u8, orig, from) orelse unreachable;
            const out = try alloc.dupe(u8, orig);
            @memcpy(out[at..][0..to.len], to);
            return out;
        }
    }.f;
    try testing.expectError(error.BadDrafterFile, parse(gpa, try swapMode(a, bytes, "\"target\"", "\"targeX\""), tgt.model.embed, tgt.model.lm_head, V, H, W));
    try testing.expectError(error.BadDrafterFile, parse(gpa, try swapMode(a, bytes, "\"d\":24", "\"d\":0 "), tgt.model.embed, tgt.model.lm_head, V, H, W));
    try testing.expectError(error.BadDrafterFile, parse(gpa, try swapMode(a, bytes, "\"layers\":1", "\"layers\":0"), tgt.model.embed, tgt.model.lm_head, V, H, W));
    try testing.expectError(error.BadDrafterFile, parse(gpa, try swapMode(a, bytes, "\"subset_n\":32", "\"subset_n\":33"), tgt.model.embed, tgt.model.lm_head, V, H, W));
    // mismatched target shapes
    try testing.expectError(error.DrafterTargetMismatch, parse(gpa, bytes, tgt.model.embed, tgt.model.lm_head, V, H + 1, W));
    try testing.expectError(error.DrafterTargetMismatch, parse(gpa, bytes, tgt.model.embed, tgt.model.lm_head, V, H, W + 1));
    // subset id out of range (last id := vocab)
    var bad = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, bad[bad.len - 4 ..][0..4], @intCast(V), .little);
    try testing.expectError(error.BadDrafterFile, parse(gpa, bad, tgt.model.embed, tgt.model.lm_head, V, H, W));
}
