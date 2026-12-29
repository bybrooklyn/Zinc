//! Rounds with each kind of drafter give plain decoding's words.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const model_zig = @import("../../models/qwen4/model.zig");
const devstep = @import("../../text_generation/one_step/devstep.zig");
const verify_dev = @import("verify_dev.zig");
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const session_zig = @import("../../chats/session.zig");
const pc = @import("../../../operating_systems/pc.zig");
const verify_test = @import("verify_test.zig");
pub const testing = verify_test.testing;
pub const Session = verify_test.Session;
const saveEvict = verify_test.saveEvict;
const restoreEvict = verify_test.restoreEvict;
const Rig = verify_test.Rig;
const expectSameState = verify_test.expectSameState;
const near = verify_test.near;
const expectMirror = verify_test.expectMirror;

test "the MTP head's runner-up as a second branch: two-branch rounds, plain decoding's tokens" {
    const saved = saveEvict();
    defer restoreEvict(saved);
    _ = pc.setenv("ZINC_SPEC_EVICT", "0", 1);
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    mtp.head.useGpu(rig.gpu);
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const cont = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(cont);
    for ([_]usize{ 1, 3 }) |len| for ([_]bool{ false, true }) |adapt| {
        mtp.drafter.sib_len = len;
        var s = try rig.session(gpa, dev);
        defer s.deinit();
        s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3, .alt = mtp.drafter.sibling(), .adapt = adapt };
        const got = try s.generate(gpa, &prompt, 24, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, cont, got);
        if (!adapt) {
            if (dev.ad == null or dev.ad_failed) return error.SkipZigTest; // no mirror: chains only
            try testing.expect(s.spec_stats.tree_rounds > 0);
        }
    };
    mtp.drafter.sib_len = 0;
}

test "the MTP head on its own device step: after truncations, a straight-fed head's drafts" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    for ([_]bool{ false, true }) |ga| {
        devstep.gpu_attn = ga;
        var heads: [2]session_zig.TinyMtp = undefined;
        try heads[0].init(gpa, &rig.model);
        defer heads[0].deinit(gpa);
        try heads[1].init(gpa, &rig.model);
        defer heads[1].deinit(gpa);
        for (&heads) |*h| {
            h.head.useGpu(rig.gpu);
            // another process holding the VRAM leaves the head on the host: nothing to test
            if (h.head.dev == null) return error.SkipZigTest;
        }
        const ds = [2]@import("../spec.zig").Drafter{ heads[0].drafter.drafter(), heads[1].drafter.drafter() };
        var st = try model_zig.State.init(gpa, &rig.model);
        defer st.deinit();
        const W = st.streams.len;
        var history: std.ArrayList(u32) = .empty;
        defer history.deinit(gpa);
        var rows: std.ArrayList(f32) = .empty; // every consumed position's streams
        defer rows.deinit(gpa);
        for (ds) |d| d.prompt.?(d.ctx, &.{}, false);
        // head 0: rounds of 1..3 tokens, each after a proposal of 3 (chained, then cut)
        var last: u32 = 3;
        for (0..24) |i| {
            try history.append(gpa, last);
            var out: [3]u32 = undefined;
            const want: usize = if (i == 0) 0 else 3; // nothing seen yet in round 0
            try testing.expectEqual(want, ds[0].propose(ds[0].ctx, history.items, &out));
            _ = history.pop();
            const n = 1 + i % 3;
            var toks: [3]u32 = undefined;
            toks[0] = last;
            for (1..n) |j| toks[j] = @intCast((i * 13 + 5 * j) % 320);
            for (toks[0..n]) |x| {
                _ = try rig.model.step(&st, x, false);
                try rows.appendSlice(gpa, st.streams);
            }
            ds[0].accept.?(ds[0].ctx, toks[0..n], rows.items[rows.items.len - n * W ..]);
            try history.appendSlice(gpa, toks[0..n]);
            last = @intCast((i * 29 + 7) % 320);
        }
        // head 1: the same positions one at a time, never drafting
        for (history.items, 0..) |x, t| ds[1].accept.?(ds[1].ctx, &.{x}, rows.items[t * W ..][0..W]);
        try history.append(gpa, last);
        var out: [2][3]u32 = undefined;
        for (ds, &out) |d, *o| try testing.expectEqual(@as(usize, 3), d.propose(d.ctx, history.items, o));
        try testing.expectEqualSlices(u32, &out[1], &out[0]);
        try testing.expectEqualSlices(f32, heads[1].head.state.logits, heads[0].head.state.logits);
    }
    try testing.expect(!rig.gpu.failed);
}

test "indexed lookup gives plain greedy tokens on the device trunk" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    defer devstep.gpu_attn = false;

    // The tiny checkpoint continues this run with token 305, giving lookup
    // a matching suffix and a correct draft from the first round.
    const prompt: [60]u32 = @splat(305);
    for ([_]bool{ false, true }) |gpu_attn| {
        devstep.gpu_attn = gpu_attn;
        const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
        defer dev.deinit();
        var plain = try rig.session(gpa, dev);
        defer plain.deinit();
        const want = try plain.generate(gpa, &prompt, 24, null, .{});
        defer gpa.free(want);

        var s = try rig.session(gpa, dev);
        defer s.deinit();
        s.lookup = try @import("../spec.zig").Lookup.init(gpa, 4, .{});
        const got = try s.generate(gpa, &prompt, 24, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
        try testing.expect(s.spec_stats.drafted > 0);
        try testing.expect(s.spec_stats.accepted > 0);
        try testing.expect(dev.vf != null or dev.vfw != null);
    }
    try testing.expect(!rig.gpu.failed);
}

test "long rounds over copied text give plain greedy tokens" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    const prompt: [60]u32 = @splat(305); // (goes on with 305, as above)
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, 90, null, .{});
    defer gpa.free(want);
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    for ([_]bool{ false, true }) |head| { // prompt lookup; the MTP head, which takes the round's streams
        var s = try rig.session(gpa, dev);
        defer s.deinit();
        if (head) s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 } else s.lookup = try @import("../spec.zig").Lookup.init(gpa, 4, .{});
        const got = try s.generate(gpa, &prompt, 90, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
        try testing.expect(s.spec_stats.long_rounds > 0);
        if (head) try testing.expectEqualSlices(u32, s.history.items, mtp.drafter.seen.items);
    }
    try testing.expect(!rig.gpu.failed);
}

test "a long round cut back at any row leaves the state of short rounds of the kept tokens" {
    if (hal.metal) return error.SkipZigTest; // (longRows gives none there)
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const m = &rig.model;
    const V = m.cfg.vocab_size;
    var toks: [70]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((17 + 29 * i) % 300);
    for ([_]usize{ 1, 9, 16, 33, 70 }) |kept| { // one attention pass and several, whole and cut
        var devs: [2]*devstep.Dev = undefined;
        var sts: [2]model_zig.State = undefined;
        for (&devs, &sts) |*d, *st| {
            d.* = try devstep.Dev.init(gpa, rig.gpu, m);
            st.* = try model_zig.State.init(gpa, m);
            st.gpu = rig.gpu;
            st.trunk = d.*;
            st.prefill_chunk = 4;
            _ = try m.prefill(st, &.{ 31, 38, 45, 52, 59, 66, 73, 80, 87 }, false, null);
            try d.*.push(st);
            st.dev = d.*;
            _ = try m.step(st, 5, false); // builds the attention mirror
        }
        defer for (&devs, &sts) |d, *st| {
            st.deinit();
            d.deinit();
        };
        try testing.expectEqual(toks.len, verify_dev.longRows(m, &sts[0], devs[0], toks.len));
        try verify_dev.runLong(m, &sts[0], devs[0], &toks);
        var long: [320]f32 = undefined;
        var short: [16 * 320]f32 = undefined;
        try verify_dev.head(m, devs[0], kept - 1, 1, long[0..V]);
        try verify_dev.keep(m, &sts[0], devs[0], 0, &toks, kept);
        const step = verify_dev.Verify.maxTokens(&sts[1]);
        var i: usize = 0;
        var n: usize = 0;
        while (i < kept) : (i += n) {
            n = @min(step, kept - i);
            try verify_dev.run(m, &sts[1], devs[1], toks[i..][0..n], &.{n}, short[0 .. n * V], null);
            try verify_dev.keep(m, &sts[1], devs[1], 0, toks[i..][0..n], n);
        }
        try near(long[0..V], short[(n - 1) * V ..][0..V], false);
        try expectSameState(&sts[0], &sts[1], devs, false);
        try expectMirror(&sts[0], devs[0]);
        const la = try gpa.dupe(f32, (try m.step(&sts[0], 9, true)).?);
        defer gpa.free(la);
        try near(la, (try m.step(&sts[1], 9, true)).?, false);
    }
    try testing.expect(!rig.gpu.failed);
}

/// Proposes the known greedy continuation: wrong from its second token every third round,
/// from its first every fourth (then the other branch must win); with `prefix`, only its
/// first token (a prefix of a right draft: the branches fold into one chain).
const Oracle = struct {
    continuation: []const u32,
    prompt_len: usize,
    prefix: bool = false,
    round: usize = 0,

    pub fn drafter(self: *Oracle) @import("../spec.zig").Drafter {
        return .{ .ctx = self, .propose = propose };
    }
    fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *Oracle = @ptrCast(@alignCast(ctx));
        defer self.round += 1;
        const offset = history.len - self.prompt_len;
        const n = @min(if (self.prefix) 1 else out.len, self.continuation.len -| offset);
        for (out[0..n], self.continuation[offset..][0..n], 0..) |*id, want, i| {
            const wrong = !self.prefix and ((self.round % 3 == 2 and i >= 1) or self.round % 4 == 3);
            id.* = if (wrong) (want + 7) % 320 else want;
        }
        return n;
    }
};

test "two-branch rounds (MTP and a second drafter) give plain device decoding's tokens" {
    const saved = saveEvict();
    defer restoreEvict(saved);
    _ = pc.setenv("ZINC_SPEC_EVICT", "0", 1);
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    const prompts = [_][]const u32{ &.{ 11, 22, 33, 44, 55 }, &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 } };
    var printed = false;
    // GPU attention off: no tree (the round needs the mirror), chains only, same tokens
    defer gdn_round.snap = null;
    for ([_]bool{ false, true }) |old| for ([_]bool{ true, false }) |ga| {
        gdn_round.snap = old;
        devstep.gpu_attn = ga;
        for (prompts) |prompt| {
            var plain = try rig.session(gpa, dev);
            defer plain.deinit();
            const free_run = try plain.generate(gpa, prompt, 24, null, .{});
            defer gpa.free(free_run);
            for ([_]?u32{ null, free_run[2] }) |stop| for ([_]usize{ 2, 3, 24 }) |max_tokens| {
                const want = try plain.generate(gpa, prompt, max_tokens, stop, .{});
                defer gpa.free(want);
                for (1..4) |depth| for ([_]bool{ false, true }) |prefix| for (0..2) |turn| {
                    const rr = rig.gpu.rerecords;
                    var o: Oracle = .{ .continuation = free_run, .prompt_len = prompt.len, .prefix = prefix };
                    var om: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = free_run, .prompt_len = prompt.len, .vocab = 320 };
                    var s = try rig.session(gpa, dev);
                    defer s.deinit();
                    s.st.prefill_chunk = 5;
                    // first branch: the random head, or (prefix case) the head's oracle
                    const first = if (prefix) om.drafter() else mtp.drafter.drafter();
                    s.speculative = .{ .drafter = first, .max_draft = depth, .alt = o.drafter() };
                    const got = try s.generate(gpa, prompt, max_tokens, stop, .{});
                    defer gpa.free(got);
                    try testing.expectEqualSlices(u32, want, got);
                    try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
                    try testing.expectEqual(plain.truncated, s.truncated);
                    try testing.expectEqual(s.history.items.len - 1, mtp.head.state.pos);
                    const ss = s.spec_stats;
                    try testing.expect(ss.accepted <= ss.drafted and ss.alt_wins <= ss.tree_rounds);
                    if (!ga) try testing.expectEqual(@as(u64, 0), ss.tree_rounds);
                    if (ga and max_tokens == 24 and stop == null and !prefix) {
                        // (a mirror that cannot be built, e.g. no VRAM, leaves chains only)
                        if (dev.ad == null or dev.ad_failed) return error.SkipZigTest;
                        try testing.expect(ss.tree_rounds > 0 and ss.alt_wins > 0 and ss.alt_wins < ss.tree_rounds);
                        // the same turn again replays the round shapes the first recorded
                        if (turn == 1 and rig.gpu.graphs_on) try testing.expect(rig.gpu.rerecords - rr <= 2);
                        if (turn == 1 and depth == 3 and !printed) {
                            printed = true;
                            std.debug.print("tiny, two branches of up to 4 tokens: {d} rounds, {d} with two branches ({d} won by the second), {d:.2} tokens a round\n", .{ ss.rounds, ss.tree_rounds, ss.alt_wins, ss.tokensPerRound() });
                        }
                    }
                };
            };
            // the real pair: MTP first, the session's prompt lookup the second branch
            var s = try rig.session(gpa, dev);
            defer s.deinit();
            s.lookup = try @import("../spec.zig").Lookup.init(gpa, 3, .{ .min_match = 1 });
            s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
            var rep: [40]u32 = undefined; // the prompt and its continuation twice: lookup has matches
            for (&rep, 0..) |*t, i| t.* = if (i < 20) prompt[i % prompt.len] else free_run[(i - 20) % free_run.len];
            const got = try s.generate(gpa, &rep, 16, null, .{});
            defer gpa.free(got);
            var ref = try rig.session(gpa, dev);
            defer ref.deinit();
            const ref_out = try ref.generate(gpa, &rep, 16, null, .{});
            defer gpa.free(ref_out);
            try testing.expectEqualSlices(u32, ref_out, got);
        }
    };
    try testing.expect(!rig.gpu.failed);
}

test "two-branch rounds cut or swapped by spec_sel (its pick or random) give plain decoding's tokens" {
    const gpa = testing.allocator;
    const spec_sel = @import("../spec_sel.zig");
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    const prompt = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 };
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, 32, null, .{});
    defer gpa.free(want);
    var prng = std.Random.DefaultPrng.init(31);
    defer spec_sel.chaos = null;
    for ([_]bool{ false, true }) |random_pick| {
        spec_sel.chaos = if (random_pick) prng.random() else null;
        var o: Oracle = .{ .continuation = want, .prompt_len = prompt.len };
        var s = try rig.session(gpa, dev);
        defer s.deinit();
        s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 4, .alt = o.drafter(), .adapt = true };
        for (&s.spec_depth.ms, 0..) |*m, n| m.* = 10 + 0.01 * @as(f64, @floatFromInt(n)); // drafts pay
        @memset(&s.spec_depth.seen, 2);
        const got = try s.generate(gpa, &prompt, 32, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
        try testing.expectEqual(s.history.items.len - 1, mtp.head.state.pos);
        try testing.expect(s.spec_sel.?.rounds > 0);
        if (random_pick) try testing.expect(s.spec_sel.?.trimmed > 0);
    }
    try testing.expect(!rig.gpu.failed);
}

test "long greedy runs: speculative rounds give plain decoding's tokens, on the CPU and the device" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    const prompt = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79 };
    for ([_]bool{ false, true }) |on_dev| for ([_]bool{ false, true }) |ga| {
        devstep.gpu_attn = ga;
        var plain = if (on_dev) try rig.session(gpa, dev) else try Session.init(gpa, &rig.model, null);
        defer plain.deinit();
        const want = try plain.generate(gpa, &prompt, 300, null, .{});
        defer gpa.free(want);
        for (1..5) |depth| for ([_]bool{ false, true }) |oracle| {
            var o: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = want, .prompt_len = prompt.len, .vocab = @intCast(rig.model.cfg.vocab_size) };
            var s = if (on_dev) try rig.session(gpa, dev) else try Session.init(gpa, &rig.model, null);
            defer s.deinit();
            s.speculative = .{ .drafter = if (oracle) o.drafter() else mtp.drafter.drafter(), .max_draft = depth };
            const got = try s.generate(gpa, &prompt, 300, null, .{});
            defer gpa.free(got);
            try testing.expectEqualSlices(u32, want, got);
            if (oracle and depth > 1) try testing.expect(s.spec_stats.accepted > 100 and s.spec_stats.accepted < s.spec_stats.drafted);
        };
    };
}

// A lookup round with no draft runs exactly plain greedy's path: the device
// argmax step, no logits row copied down (st.logits stays the stale prefill
// row, as under plain stepArgmax), no host sampling (sample_ns 0 with a
// profile clock), and the same round trips a token as plain.
test "lookup with no draft: plain greedy's device step, nothing copied down" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    var pprof: model_zig.DecodeProfile = .{};
    plain.decode_profile = &pprof;
    const want = try plain.generate(gpa, &prompt, 40, null, .{});
    defer gpa.free(want);
    const g = rig.gpu;
    gpa.free(try plain.generate(gpa, &prompt, 40, null, .{})); // graphs recorded
    var t0 = g.trips;
    gpa.free(try plain.generate(gpa, &prompt, 40, null, .{}));
    const pt = g.trips - t0;
    const plain_logits = try gpa.dupe(f32, plain.st.logits);
    defer gpa.free(plain_logits);

    var s = try rig.session(gpa, dev);
    defer s.deinit();
    var sprof: model_zig.DecodeProfile = .{};
    s.decode_profile = &sprof;
    s.lookup = try @import("../spec.zig").Lookup.init(gpa, 4, .{}); // no match on this prompt
    gpa.free(try s.generate(gpa, &prompt, 40, null, .{})); // warm the graphs
    t0 = g.trips;
    const got = try s.generate(gpa, &prompt, 40, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
    std.debug.print("no-draft lookup turn: {d} trips (plain {d}); drafted {d}; no_draft sample_ns {d}; st.logits == plain's: {}\n", .{ g.trips - t0, pt, s.spec_stats.drafted, s.spec_stats.no_draft.sample_ns, std.mem.eql(f32, plain_logits, s.st.logits) });
    // lookup drafted nothing (probes are cost-gated off, spec.zig Depth)
    try testing.expectEqual(@as(u64, 0), s.spec_stats.drafted);
    try testing.expectEqual(@as(u64, 0), s.spec_stats.no_draft.sample_ns);
    try testing.expectEqualSlices(f32, plain_logits, s.st.logits); // no row copied down
    try testing.expectEqual(pt, g.trips - t0); // same trips a token as plain
    try testing.expect(!g.failed);
}

// A draft round does not force the plain step's graphs to re-record afterwards:
// after a drafted turn, plain steps replay what they recorded (rerecords ~0).
test "a draft round leaves plain steps' graphs replaying" {
    // CUDA graphs: Vulkan and Metal record no graphs, so there is nothing to keep replaying
    if (@import("../../hardware/hal.zig").vulkan() or @import("../../hardware/hal.zig").metal) return error.SkipZigTest;
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const prompt: [60]u32 = @splat(305);
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    gpa.free(try plain.generate(gpa, &prompt, 24, null, .{})); // plain graphs recorded
    var s = try rig.session(gpa, dev);
    defer s.deinit();
    s.lookup = try @import("../spec.zig").Lookup.init(gpa, 4, .{});
    gpa.free(try s.generate(gpa, &prompt, 24, null, .{}));
    try testing.expect(s.spec_stats.drafted > 0 and s.spec_stats.accepted > 0);
    const g = rig.gpu;
    const rr = g.rerecords;
    const rp = g.replays;
    gpa.free(try plain.generate(gpa, &prompt, 24, null, .{}));
    std.debug.print("plain after a draft round: {d} replays, {d} re-records\n", .{ g.replays - rp, g.rerecords - rr });
    if (g.graphs_on) {
        try testing.expect(g.rerecords - rr <= 2);
        try testing.expect(g.replays > rp);
    }
    try testing.expect(!g.failed);
}

// Where the output copies the prompt (a repeat), lookup still drafts and
// accepts, at the measured costs: the repeat prompt is the draft source.
test "lookup on a repeat prompt still drafts and accepts at measured costs" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    // the known repeat: the tiny checkpoint continues a run of 305s with 305
    // (verify_test's indexed-lookup test), so the output copies the prompt
    const prompt: [60]u32 = @splat(305);
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, 40, null, .{});
    defer gpa.free(want);
    var s = try rig.session(gpa, dev);
    defer s.deinit();
    s.lookup = try @import("../spec.zig").Lookup.init(gpa, 8, .{ .min_match = 1 });
    const got = try s.generate(gpa, &prompt, 40, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
    std.debug.print("repeat prompt: drafted {d}, accepted {d}, rounds {d}\n", .{ s.spec_stats.drafted, s.spec_stats.accepted, s.spec_stats.rounds });
    try testing.expect(s.spec_stats.drafted > 0 and s.spec_stats.accepted > 0);
    try testing.expect(s.spec_stats.tokensPerRound() > 1.0);
    try testing.expect(!rig.gpu.failed);
}
