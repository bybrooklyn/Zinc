//! Tests of spec.zig.
const std = @import("std");
const Mtp = @import("../models/qwen4/mtp.zig").Mtp;
const spec = @import("spec.zig");
const mtp_prior = spec.mtp_prior;
const adaptDefault = spec.adaptDefault;
const Depth = spec.Depth;
const MtpDrafter = spec.MtpDrafter;
const topProb = spec.topProb;

/// Rounds of the measured cost table: drafts hold with per-position acceptance `a` (given the
/// ones before them); the controller from `mtp_prior` (or cold); tokens a ms. Fixed depth
/// `fixed` (0..4) instead when given. The costs jitter +-5% from a fixed generator.
fn simulate(accept: []const []const f64, per: usize, fixed: ?usize, seeded: bool) f64 {
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    var d: Depth = .{};
    if (seeded) d.seed(&mtp_prior);
    var toks: f64 = 0;
    var ms: f64 = 0;
    for (accept) |a| for (0..per) |_| {
        const k = fixed orelse d.pick(4);
        var acc: usize = 0;
        while (acc < k and rnd.float(f64) < a[@min(acc, a.len - 1)]) acc += 1;
        const v = Depth.tableMs(k + 1) * (0.95 + 0.1 * rnd.float(f64));
        const t = v + 0.6 * @as(f64, @floatFromInt(k));
        d.timed(k + 1, @intFromFloat(v * 1e6), @intFromFloat(0.6e6 * @as(f64, @floatFromInt(k))), k, null);
        d.observe(acc, k);
        toks += @floatFromInt(acc + 1);
        ms += t;
    };
    return toks / ms;
}

fn bestFixed(accept: []const []const f64, per: usize) f64 {
    var best: f64 = 0;
    for (0..5) |k| best = @max(best, simulate(accept, per, k, true));
    return best;
}

test "Depth: simulated rounds on the measured costs, within 3% of the best fixed depth, never below plain" {
    const code = [_]f64{ 0.785, 0.80, 0.805, 0.82 };
    const chat = [_]f64{ 0.69, 0.65, 0.63, 0.58 };
    const junk = [_]f64{ 0.05, 0.05 };
    const plain = 1 / Depth.table_ms[0];
    for ([_][]const []const f64{ &.{&code}, &.{&chat} }) |seq| {
        const ad = simulate(seq, 6000, null, true);
        try std.testing.expect(ad >= 0.97 * bestFixed(seq, 6000));
    }
    // code, then a chat reply, then code again: the controller follows (800 rounds each)
    const swing: []const []const f64 = &.{ &code, &chat, &code };
    try std.testing.expect(simulate(swing, 800, null, true) >= 0.97 * bestFixed(swing, 800));
    // drafts that never hold: close to plain steps
    try std.testing.expect(simulate(&.{&junk}, 6000, null, true) >= 0.97 * plain);
    // cold start on a short reply is no worse than plain either
    try std.testing.expect(simulate(&.{&chat}, 150, null, true) >= plain);
}

test "Depth: a prior seeds acceptance before the first round only" {
    var d: Depth = .{};
    d.seed(&mtp_prior);
    try std.testing.expectEqual(@as(f64, 0.69), d.p[0]);
    try std.testing.expectEqual(@as(f64, 0.58), d.p[7]);
    _ = d.pick(4);
    d.observe(0, 1);
    const p0 = d.p[0];
    d.seed(&.{0.9});
    try std.testing.expectEqual(p0, d.p[0]);
}

test "Depth: round costs by context, each bucket kept, a new one starting from the last" {
    var d: Depth = .{};
    for (0..3) |_| for (1..4) |n| d.timed(n, 10 * n * std.time.ns_per_ms, 0, 0, null);
    const short = d.ms;
    d.atContext(20000);
    try std.testing.expectEqual(short, d.ms); // the start
    for (0..20) |_| for (1..4) |n| d.timed(n, 30 * n * std.time.ns_per_ms, 0, 0, null);
    try std.testing.expect(d.ms[2] > 50);
    const long = d.ms;
    d.atContext(100);
    try std.testing.expectEqual(short, d.ms);
    d.atContext(17000);
    try std.testing.expectEqual(long, d.ms);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try d.table(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "context < 4K: 1 rows 10.0 ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "context < 64K:") != null);
}

test "Depth: deep while drafts hold, plain once they miss, back after" {
    var d: Depth = .{};
    for (0..2) |_| for (1..10) |n| d.timed(n, (10 + n) * std.time.ns_per_ms, 0, 0, null); // cheap rows
    for (0..60) |_| {
        const k = d.pick(8);
        d.observe(k, k); // every draft holds
    }
    try std.testing.expect(d.usual(16) >= 6);
    for (0..60) |_| {
        const k = d.pick(8);
        d.observe(0, k);
    }
    try std.testing.expectEqual(0, d.usual(16));
    for (0..200) |_| {
        const k = d.pick(8);
        d.observe(k, k);
    }
    try std.testing.expect(d.usual(16) >= 4);
    // dear rows: shallower
    var e: Depth = .{};
    for (0..2) |_| for (1..10) |n| e.timed(n, 10 * n * std.time.ns_per_ms, 0, 0, null);
    @memset(&e.p, 0.7);
    try std.testing.expect(e.usual(16) <= 1);
}

test "Depth: no draft ever holds: it drops to plain steps, and drafts only to probe" {
    var d: Depth = .{};
    var drafted: usize = 0;
    for (0..160) |_| {
        const k = d.pick(4);
        d.timed(k + 1, (10 + k) * std.time.ns_per_ms, k * std.time.ns_per_ms / 2, k, null);
        if (k > 0) d.observe(0, k);
        drafted += k;
    }
    try std.testing.expect(d.p[0] < 0.1);
    try std.testing.expectEqual(0, d.usual(4));
    // after the first ones, rounds draft only as probes (1 in 4 to 64)
    try std.testing.expect(drafted < 40);
}

test "Depth: measured argmax-step costs gate drafting - misses back off, repeat prompts draft" {
    // measured shape of the real-model run (n-lookup-2.out): a plain argmax step
    // 15 ms, a round of 2 rows 35 ms. Expected accepted x plain ms must cover the
    // round's extra ms for a draft to be worth it.
    var d: Depth = .{};
    for (0..2) |_| {
        d.timed(1, 15 * std.time.ns_per_ms, 0, 0, null);
        d.timed(2, 35 * std.time.ns_per_ms, 0, 0, null);
    }
    @memset(&d.p, 0.0); // drafts that never hold
    for (0..64) |_| try std.testing.expectEqual(@as(usize, 0), d.usual(1));
    // expected accepted 0.4 of the 1 extra row the 35 ms round buys over 15 ms:
    // 0.4 * 15 = 6 < 35 ms: the regular pick stays plain (probes aside, <= 1 in 32)
    @memset(&d.p, 0.4);
    var probes: usize = 0;
    for (0..64) |_| probes += @intFromBool(d.pick(8) > 0);
    try std.testing.expect(probes * 16 <= 64); // at most 1 in 16 rounds is a probe
    try std.testing.expectEqual(@as(usize, 0), d.usual(16));
    // a repeat prompt: drafts hold (0.9): expected 0.9 * 15 > 35 - 15 pays
    @memset(&d.p, 0.9);
    var drafted: usize = 0;
    for (0..64) |_| if (d.pick(8) > 0) {
        drafted += 1;
    };
    try std.testing.expect(drafted > 0);
    // cheap rounds (the tiny model): drafts pay at modest acceptance
    var e: Depth = .{};
    for (0..2) |_| for (1..10) |n| e.timed(n, (10 + n) * std.time.ns_per_ms, 0, 0, null);
    @memset(&e.p, 0.9);
    try std.testing.expect(e.usual(64) >= 1);
}

test "topProb and the confidence calibration" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), topProb(&.{ 0, 0, -std.math.inf(f32) }, 0), 1e-6);
    var d: Depth = .{};
    for (0..40) |_| d.observeConf(&.{ 0.95, 0.15 }, 1); // sure drafts hold, unsure miss
    try std.testing.expect(d.confAccept(0, 0.97) > 0.85 and d.confAccept(1, 0.1) < 0.15);
    try std.testing.expectApproxEqAbs(0.5, d.confAccept(0, 0.5), 1e-9); // no data: position's
}

test "MTP drafter: a long prompt's head is one started `window` entries before its end" {
    const gpa = std.testing.allocator;
    const engine = @import("../models/qwen4/model.zig");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var mckpt = engine.Checkpoint.init(gpa);
    defer mckpt.deinit();
    try mckpt.addSafetensors(try @import("../models/qwen4/mtp.zig").tinyMtpFile(arena.allocator(), model.cfg));
    var tokens: [40]u32 = undefined;
    for (&tokens, 0..) |*t, i| t.* = @intCast(3 + 7 * i % 90);
    const W = model.cfg.hc_count * model.cfg.hidden_size;
    const rows = try arena.allocator().alloc(f32, tokens.len * W);
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    for (tokens, 0..) |t, i| {
        _ = try model.step(&st, t, false);
        @memcpy(rows[i * W ..][0..W], st.streams);
    }
    const seen = try arena.allocator().alloc(f32, rows.len);
    const rows0 = Mtp.fuse_rows;
    defer Mtp.fuse_rows = rows0;
    Mtp.fuse_rows = 4; // a batched feed crosses blocks
    // chunks shorter and longer than the window, single tokens between them; then all in one
    for ([_][]const usize{ &.{ 5, 9, 1, 3, 4, 2 }, &.{ 14, 10 }, &.{24}, &.{ 3, 3 }, &.{ 20, 1, 1, 6, 6, 5 } }) |chunks| {
        var ha = try Mtp.init(gpa, &model, &mckpt);
        defer ha.deinit();
        var a = try MtpDrafter.init(gpa, &ha);
        defer a.deinit(gpa);
        a.window = 6;
        a.late_min = 2;
        const da = a.drafter();
        da.prompt.?(da.ctx, &.{}, false);
        var n: usize = 0;
        for (chunks) |c| {
            @memcpy(seen[0 .. c * W], rows[n * W ..][0 .. c * W]);
            @memset(seen[0 .. (c -| da.tail) * W], std.math.nan(f32)); // never read
            da.accept.?(da.ctx, tokens[n..][0..c], seen[0 .. c * W]);
            n += c;
        }
        try std.testing.expect(a.ready and a.seen.items.len == n);
        try std.testing.expect(a.base <= n - 1 and n - 1 - a.base == ha.state.pos + a.late_t.items.len);
        var hb = try Mtp.init(gpa, &model, &mckpt); // told to start there, one token at a time
        defer hb.deinit();
        var b = try MtpDrafter.init(gpa, &hb);
        defer b.deinit(gpa);
        const db = b.drafter();
        db.prompt.?(db.ctx, tokens[0..a.base], false);
        for (a.base..n) |i| db.accept.?(db.ctx, tokens[i..][0..1], rows[i * W ..][0..W]);
        var history = tokens;
        history[n] = 17;
        var x: [3]u32 = undefined;
        var y: [3]u32 = undefined;
        try std.testing.expectEqual(@as(usize, 3), da.propose(da.ctx, history[0 .. n + 1], &x));
        try std.testing.expectEqual(@as(usize, 3), db.propose(db.ctx, history[0 .. n + 1], &y));
        try std.testing.expectEqualSlices(u32, &y, &x);
        for (ha.state.logits, hb.state.logits) |p, q| try std.testing.expectApproxEqAbs(q, p, 1e-3);
        try std.testing.expectEqual(hb.state.pos, ha.state.pos);
    }
}

test "MTP drafter: after rounds that accept 0..k drafts, it drafts as a teacher-forced head" {
    const gpa = std.testing.allocator;
    const engine = @import("../models/qwen4/model.zig");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var mckpt = engine.Checkpoint.init(gpa);
    defer mckpt.deinit();
    try mckpt.addSafetensors(try @import("../models/qwen4/mtp.zig").tinyMtpFile(arena.allocator(), model.cfg));
    var heads: [2]Mtp = undefined;
    var drafters: [2]MtpDrafter = undefined;
    for (&heads, &drafters) |*h, *d| {
        h.* = try Mtp.init(gpa, &model, &mckpt);
        d.* = try MtpDrafter.init(gpa, h);
    }
    defer for (&heads, &drafters) |*h, *d| {
        d.deinit(gpa);
        h.deinit();
    };
    const da = drafters[0].drafter(); // fed verify-batch rows, rounds restored on rejection
    const db = drafters[1].drafter(); // a fresh head fed one step at a time
    var st = try engine.State.init(gpa, &model);
    defer st.deinit();
    var ref = try engine.State.init(gpa, &model);
    defer ref.deinit();
    var snap = try @import("../chats/snapshot.zig").Snapshot.init(gpa, &st);
    defer snap.deinit();
    const V = model.cfg.vocab_size;
    const W = st.streams.len;
    const logits = try arena.allocator().alloc(f32, 5 * V);
    const rows = try arena.allocator().alloc(f32, 5 * W);

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var history: std.ArrayList(u32) = .empty;
    defer history.deinit(gpa);
    try history.appendSlice(gpa, &prompt);
    // the prompt: chunks of 2 into one head, single steps into the other
    da.prompt.?(da.ctx, &.{}, false);
    db.prompt.?(db.ctx, &.{}, false);
    st.prefill_chunk = 2;
    _ = try model.prefillFed(&st, &prompt, false, null, .{ .ctx = da.ctx, .f = da.accept.? });
    for (prompt) |t| {
        _ = try model.step(&ref, t, false);
        db.accept.?(db.ctx, &.{t}, ref.streams);
    }
    try std.testing.expectEqual(prompt.len - 1, heads[0].state.pos);
    var last: u32 = 100;
    var accepted_counts: [5]usize = @splat(0);
    for (0..16) |r| {
        const k = 1 + r % 4;
        const a = (r * 3) % (k + 1);
        accepted_counts[a] += 1;
        var tokens: [5]u32 = undefined;
        var other: [4]u32 = undefined;
        try history.append(gpa, last);
        try std.testing.expectEqual(k, da.propose(da.ctx, history.items, tokens[1..][0..k]));
        try std.testing.expectEqual(k, db.propose(db.ctx, history.items, other[0..k]));
        _ = history.pop();
        try std.testing.expectEqualSlices(u32, other[0..k], tokens[1..][0..k]);
        for (heads[0].state.logits, heads[1].state.logits) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-3);
        try std.testing.expectEqual(heads[1].state.pos, heads[0].state.pos);

        // verify all k drafts in one batch, as Session does, but accept only a of them
        tokens[0] = last;
        try snap.save(&st);
        try model.decodeBatchStreams(&st, tokens[0 .. k + 1], logits[0 .. (k + 1) * V], rows[0 .. (k + 1) * W]);
        const consumed = a + 1;
        if (consumed < k + 1) {
            try snap.restore(&st);
            try model.decodeBatch(&st, tokens[0..consumed], null);
        }
        da.accept.?(da.ctx, tokens[0..consumed], rows[0 .. consumed * W]);
        for (tokens[0..consumed]) |t| {
            _ = try model.step(&ref, t, false);
            db.accept.?(db.ctx, &.{t}, ref.streams);
        }
        try history.appendSlice(gpa, tokens[0..consumed]);
        last = @intCast((tokens[a] + 1 + r) % V); // a replacement unlike the draft
    }
    for (accepted_counts) |n| try std.testing.expect(n > 0);
    try std.testing.expectEqual(history.items.len - 1, heads[0].state.pos);

    // min_p: nothing passes 2, everything passes the smallest float; the cache is the same
    var cut: [4]u32 = undefined;
    var full: [4]u32 = undefined;
    try history.append(gpa, last);
    drafters[0].min_p = 2;
    try std.testing.expectEqual(0, da.propose(da.ctx, history.items, &cut));
    drafters[0].min_p = std.math.floatMin(f32);
    const got = da.propose(da.ctx, history.items, &cut);
    try std.testing.expectEqual(db.propose(db.ctx, history.items, &full), 4);
    try std.testing.expectEqualSlices(u32, full[0..got], cut[0..got]);
    try std.testing.expect(got > 0);
    try std.testing.expectEqual(heads[1].state.pos, heads[0].state.pos);
}

test "ZINC_SPEC_FIXED=0 or empty leaves the depth adaptive" {
    const pc = @import("../../operating_systems/pc.zig");
    const un = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer _ = un.unsetenv("ZINC_SPEC_FIXED");
    _ = pc.setenv("ZINC_SPEC_FIXED", "1", 1);
    try std.testing.expect(!adaptDefault());
    _ = pc.setenv("ZINC_SPEC_FIXED", "0", 1);
    try std.testing.expect(adaptDefault());
    _ = pc.setenv("ZINC_SPEC_FIXED", "", 1);
    try std.testing.expect(adaptDefault());
}
