//! Replies written with drafts are the replies written without.
const std = @import("std");
const model_zig = @import("../models/qwen4/model.zig");
const spec = @import("../speculative_decoding/spec.zig");
const sampler = @import("../text_generation/choosing_words/sampler.zig");
pub const Snapshot = @import("snapshot.zig").Snapshot;
const gdn_round = @import("../attention/linear/gdn_round.zig");
pub const prefill = @import("../prompt_processing/prefill.zig");
const verify_dev = @import("../speculative_decoding/checking/verify_dev.zig");
const testdata = @import("../../tests/testdata.zig");
const session_test = @import("session_test.zig");
pub const Session = session_test.Session;
pub const testing = session_test.testing;
pub const TinyMtp = session_test.TinyMtp;
pub const OracleMtp = session_test.OracleMtp;
pub const tinySession = session_test.tinySession;

const TestDrafter = struct {
    continuation: []const u32,
    prompt: []const u32,
    vocab: u32,
    mode: enum { right, wrong, random, partial },
    rng: std.Random.DefaultPrng = .init(9431),

    pub fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const self: *TestDrafter = @ptrCast(@alignCast(ctx));
        const offset = history.len - self.prompt.len;
        testing.expectEqualSlices(u32, self.prompt, history[0..self.prompt.len]) catch unreachable;
        testing.expectEqualSlices(u32, self.continuation[0..offset], history[self.prompt.len..]) catch unreachable;
        const n = @min(out.len, self.continuation.len - offset);
        for (out[0..n], self.continuation[offset..][0..n], 0..) |*id, want, i| {
            id.* = switch (self.mode) {
                .right => want,
                .wrong => (want + 1) % self.vocab,
                .random => self.rng.random().uintLessThan(u32, self.vocab),
                .partial => if (i < 2) want else (want + 1) % self.vocab,
            };
        }
        return n;
    }
};

test "speculative greedy matches plain output and next logits across drafter quality and stops" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const continuation = try plain.generate(gpa, &prompt, 20, null, .{});
    defer gpa.free(continuation);
    try testing.expect(continuation.len >= 9);

    defer gdn_round.snap = null;
    for ([_]bool{ false, true }) |old| for ([_]?u32{ null, continuation[3] }) |stop| {
        gdn_round.snap = old;
        const expected = try plain.generate(gpa, &prompt, 20, stop, .{});
        defer gpa.free(expected);
        try testing.expect(expected.len > 0);
        const next_input = expected[expected.len - 1];
        for ([_]@FieldType(TestDrafter, "mode"){ .right, .wrong, .random, .partial }) |mode| {
            var session = try Session.init(gpa, &model, null);
            defer session.deinit();
            session.st.prefill_chunk = 5;
            var profile: model_zig.DecodeProfile = .{};
            session.decode_profile = &profile;
            var draft: TestDrafter = .{ .continuation = continuation, .prompt = &prompt, .vocab = @intCast(model.cfg.vocab_size), .mode = mode };
            session.speculative = .{ .drafter = .{ .ctx = &draft, .propose = TestDrafter.propose } };

            var usage: Session.GenerationUsage = .{};
            session.generation_usage = &usage;
            const got = try session.generate(gpa, &prompt, 20, stop, .{});
            defer gpa.free(got);
            try testing.expectEqual(got.len, usage.tokens);
            try testing.expect(usage.decodeNs() > 0);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got));
            try testing.expectEqualSlices(u32, plain.history.items, session.history.items);
            try testing.expectEqual(plain.st.pos, session.st.pos);
            for (plain.st.layers, session.st.layers) |reference, verified| {
                if (reference.attn) |cache| {
                    const actual = verified.attn.?;
                    try testing.expectEqual(cache.k.len, actual.k.len);
                    try testing.expectEqual(cache.v.len, actual.v.len);
                    try testing.expectEqual(cache.groups.len, actual.groups.len);
                    try testing.expectEqual(cache.tail_n, actual.tail_n);
                }
            }

            const stats = session.spec_stats;
            try testing.expectEqual(expected.len - 1, stats.tokens);
            const terminal: usize = @intFromBool(stop != null);
            try testing.expectEqual(got.len - 1 + terminal, profile.samples);
            try testing.expect(stats.rounds > 0);
            try testing.expect(stats.drafted > 0);
            try testing.expectEqual(stats.rounds, stats.draft.rounds + stats.no_draft.rounds);
            try testing.expect(stats.save_bytes > 0);
            switch (mode) {
                .right => try testing.expect(stats.tokensPerRound() > 1),
                .wrong => {
                    try testing.expectEqual(@as(u64, 0), stats.accepted);
                    try testing.expect(stats.restore_bytes <= stats.save_bytes); // (host_keep; a round longer than the n-gram ring is run again)
                },
                .partial => try testing.expect(stats.accepted > 0 and stats.accepted < stats.drafted),
                .random => {},
            }

            var snapshot = try Snapshot.init(gpa, &plain.st);
            defer snapshot.deinit();
            try snapshot.save(&plain.st);
            const want = (try model.step(&plain.st, next_input, true)).?;
            const actual = (try model.step(&session.st, next_input, true)).?;
            for (want, actual) |x, y| try testing.expectApproxEqAbs(x, y, 2e-4);
            try snapshot.restore(&plain.st);
        }
    };
}

test "point-mass verification samples the filtered distribution of a tiny model step" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var session = try Session.init(gpa, &model, null);
    defer session.deinit();

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const first = sampler.argmax((try model.prefill(&session.st, &prompt, true, null)).?);
    var snap = try Snapshot.init(gpa, &session.st);
    defer snap.deinit();
    try snap.save(&session.st);
    const logits = try gpa.dupe(f32, (try model.step(&session.st, first, true)).?);
    defer gpa.free(logits);
    const best = sampler.argmax(logits);
    var second: u32 = if (best == 0) 1 else 0;
    for (logits, 0..) |value, id| {
        if (id != best and value > logits[second]) second = @intCast(id);
    }

    try snap.restore(&session.st);
    var batch_logits: [2 * 320]f32 = undefined;
    try model.decodeBatch(&session.st, &.{ first, second }, &batch_logits);

    const params: sampler.SampleParams = .{ .temperature = 1.3, .top_k = 6, .top_p = 0.85, .min_p = 0.04 };
    var baseline: [320]usize = @splat(0);
    var verified: [320]usize = @splat(0);
    const trials = 20_000;
    var rng = std.Random.DefaultPrng.init(147);
    for (0..trials) |_| {
        baseline[try sampler.sample(gpa, logits, params, rng.random())] += 1;
        verified[try session.sampleVerified(gpa, batch_logits[0..320], params, second, null)] += 1;
    }
    try testing.expect(verified[second] > trials / 20 and verified[second] < trials / 2);
    for (baseline, verified) |want, got| {
        if (want == 0) try testing.expectEqual(want, got);
        try testing.expect(@max(want, got) - @min(want, got) <= trials / 50);
    }
}

test "the prompt-lookup drafter leaves greedy output unchanged" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    // every token id once (7 is coprime with the 320-token vocabulary), so each step's
    // last token has an earlier occurrence and the drafter always proposes something
    var prompt: [320]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7) % 320);
    try testing.expectEqual(@as(usize, 320), model.cfg.vocab_size);
    const rows = prefill.Sink.rows_out;
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    plain.st.prefill_chunk = 64;
    const expected = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(expected);

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.lookup = try spec.Lookup.init(gpa, 4, .{ .min_match = 1 });
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, expected, got);
    try testing.expect(s.spec_stats.drafted > 0);
    // without an MTP drafter no prefill hands out its streams
    try testing.expectEqual(rows, prefill.Sink.rows_out);
}

test "a client stop string ends speculative generation normally, as it does plain generation" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const Stop = struct {
        seen: usize = 0,
        at: usize,
        fn on(self: *@This(), _: u32) !void {
            self.seen += 1;
            if (self.seen == self.at) return error.StopSequence;
        }
    };
    var prompt: [320]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7) % 320);
    // the 1st token goes out before any round, the 3rd from a verified round
    for ([_]usize{ 1, 3 }) |at| {
        var plain = try Session.init(gpa, &model, null);
        defer plain.deinit();
        var plain_stop: Stop = .{ .at = at };
        const want = try plain.generateStream(gpa, &prompt, 12, null, .{}, &plain_stop, Stop.on);
        try testing.expectEqual(at - 1, want);

        var s = try Session.init(gpa, &model, null);
        defer s.deinit();
        s.lookup = try spec.Lookup.init(gpa, 4, .{ .min_match = 1 });
        var stop: Stop = .{ .at = at };
        try testing.expectEqual(want, try s.generateStream(gpa, &prompt, 12, null, .{}, &stop, Stop.on));
        try testing.expectEqual(at, stop.seen);
    }
}

test "copied text fills the processor's draft rounds, plain decoding's tokens" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt: [60]u32 = @splat(305); // (the tiny model goes on with 305)
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(want);
    Session.copy_short_test = true;
    defer Session.copy_short_test = null;
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    var draft: TestDrafter = .{ .continuation = want, .prompt = &prompt, .vocab = @intCast(model.cfg.vocab_size), .mode = .wrong };
    s.speculative = .{ .drafter = .{ .ctx = &draft, .propose = TestDrafter.propose, .long = true } };
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
    try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
    try testing.expect(s.spec_stats.accepted > 0); // (the drafter's own are all wrong)
}

test "copied text fills a Mac GPU's usual rounds unless ZINC_COPY_SHORT=0, elsewhere only when asked" {
    try testing.expect(Session.copyShortOn(null, true) and !Session.copyShortOn(null, false));
    try testing.expect(!Session.copyShortOn(false, true) and Session.copyShortOn(true, false));
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    var h: [120]u32 = undefined; // 80 words, then the first 40 of them again
    for (&h, 0..) |*x, i| x.* = @intCast((i % 80) * 3 + 1);
    var out: [3]u32 = undefined;
    const was = verify_dev.metal_rounds;
    defer verify_dev.metal_rounds = was;
    defer Session.copy_short_test = null;
    for ([_]bool{ false, true }) |drafted| {
        verify_dev.metal_rounds = drafted;
        for ([_]?bool{ false, true }) |asked| {
            Session.copy_short_test = asked;
            try testing.expectEqual(asked.?, s.copyFill(&h, &out));
        }
    }
    try testing.expectEqualSlices(u32, h[40..43], &out);
}

test "MTP sibling branch: the first draft's runner-up and its chain, once, for its history" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    gpa.free(try s.generate(gpa, &.{ 11, 22, 33, 44, 55 }, 12, null, .{}));
    const d = &mtp.drafter;
    const hist = try std.mem.concat(gpa, u32, &.{ d.seen.items, &.{7} });
    defer gpa.free(hist);
    var out: [3]u32 = undefined;
    var alt: [3]u32 = undefined;
    const main = d.drafter();
    try testing.expectEqual(@as(usize, 3), main.propose(main.ctx, hist, &out));
    const pos = mtp.head.state.pos;
    const sib = d.sibling();
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist, &alt)); // off
    d.sib_len = 3;
    try testing.expectEqual(@as(usize, 3), main.propose(main.ctx, hist, &out));
    try testing.expectEqual(pos, mtp.head.state.pos); // only the teacher-forced entry stays
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist[0 .. hist.len - 1], &alt)); // not its history
    try testing.expectEqual(@as(usize, 3), sib.propose(sib.ctx, hist, &alt));
    try testing.expect(alt[0] != out[0] and alt[0] < model.cfg.vocab_size);
    try testing.expectEqual(@as(usize, 0), sib.propose(sib.ctx, hist, &alt)); // once
}


test "MTP drafts leave greedy output, stops and max_tokens unchanged at depths 1..4" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompts = [_][]const u32{ &.{ 11, 22, 33, 44, 55 }, &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, &.{200} };
    for (prompts) |prompt| {
        var plain = try Session.init(gpa, &model, null);
        defer plain.deinit();
        const free_run = try plain.generate(gpa, prompt, 20, null, .{});
        defer gpa.free(free_run);
        try testing.expect(free_run.len >= 4);
        for ([_]?u32{ null, free_run[2] }) |stop| {
            for ([_]usize{ 2, 3, 20 }) |max_tokens| {
                const expected = try plain.generate(gpa, prompt, max_tokens, stop, .{});
                defer gpa.free(expected);
                for (1..5) |depth| {
                    var s = try Session.init(gpa, &model, null);
                    defer s.deinit();
                    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = depth };
                    s.st.prefill_chunk = 5; // the 12-token prompt reaches the head in 3 chunks
                    const got = try s.generate(gpa, prompt, max_tokens, stop, .{});
                    defer gpa.free(got);
                    try testing.expectEqualSlices(u32, expected, got);
                    try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
                    try testing.expectEqual(plain.st.pos, s.st.pos);
                    try testing.expectEqual(plain.truncated, s.truncated);
                    const stats = s.spec_stats;
                    try testing.expectEqual(expected.len -| 1, stats.tokens);
                    try testing.expect(stats.accepted <= stats.drafted and stats.drafted <= stats.rounds * depth);
                    if (expected.len >= 2) try testing.expect(stats.rounds > 0);
                    // one teacher-forced MTP entry per consumed position but the last, prompt included
                    try testing.expectEqual(s.history.items.len - 1, mtp.head.state.pos);
                    if (max_tokens > 2 and expected.len > 2) try testing.expect(stats.drafted > 0);
                }
            }
        }
    }
}

test "MTP over a draft vocabulary without the likely tokens: greedy output unchanged, no draft accepted" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    const prompt = [_]u32{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const expected = try plain.generate(gpa, &prompt, 160, null, .{});
    defer gpa.free(expected);
    // every id but those greedy decoding emits: no draft can be accepted
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    for (0..model.cfg.vocab_size) |t| if (std.mem.indexOfScalar(u32, expected, @intCast(t)) == null) try ids.append(gpa, @intCast(t));
    try mtp.head.setVocab(ids.items);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 4, .adapt = true };
    // round times given, not measured: on a loaded machine the clock's decided how often it
    // drafted, and so whether the two bounds below held
    s.spec_depth.fixed_times = true;
    s.spec_sel_tried = true; // and no expert pricing, which drops drafts before Depth sees them
    const got = try s.generate(gpa, &prompt, 160, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, expected, got);
    try testing.expectEqual(@as(u64, 0), s.spec_stats.accepted);
    // (how often it still drafts hangs on the times of this computer: spec.zig has that with times of its own)
    try testing.expect(s.spec_stats.drafted > 0 and s.spec_depth.p[0] < 0.5);
}

test "after accepted and rejected rounds the MTP cache matches a fresh teacher-forced head" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const continuation = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(continuation);
    try testing.expect(continuation.len >= 12);

    var oracle: OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = continuation, .prompt_len = prompt.len, .vocab = @intCast(model.cfg.vocab_size) };
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.speculative = .{ .drafter = oracle.drafter(), .max_draft = 4 };
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, continuation, got);
    const stats = s.spec_stats;
    try testing.expect(stats.accepted > 0 and stats.accepted < stats.drafted);

    try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
}

test "the MTP head sees the prompt: its first drafts are a stepwise-fed head's" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const prompts = [_][]const u32{ &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, &.{ 11, 22 }, &.{200} };
    for (prompts) |prompt| {
        for ([_]usize{ 1, 3, 64 }) |chunk| {
            var s = try Session.init(gpa, &model, null);
            defer s.deinit();
            s.st.prefill_chunk = chunk;
            s.speculative = .{ .drafter = mtp.drafter.drafter() };
            const rows = prefill.Sink.rows_out;
            // one token: the reply is the first sample, nothing decoded after the prompt
            const got = try s.generate(gpa, prompt, 1, null, .{});
            defer gpa.free(got);
            try testing.expectEqual(prompt.len, prefill.Sink.rows_out - rows);
            try testing.expectEqual(@as(usize, 1), got.len);
            try expectStepwiseHead(gpa, &model, &mtp, prompt, got[0]);
        }
    }
}

test "MTP over reused prompts: the cache matches a fresh head after extends and restores" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    const pool = try model_zig.Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    mtp.head.setPool(pool); // as gen and serve run it
    var s = try Session.init(gpa, &model, pool);
    defer s.deinit();
    s.st.prefill_chunk = 5; // 4 head entries a chunk: attention's batched path
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();

    var prompt: std.ArrayList(u32) = .empty;
    defer prompt.deinit(gpa);
    try prompt.appendSlice(gpa, &.{ 11, 22, 33, 44, 55, 66, 77 });
    var reuse: usize = 0;
    // 0: fresh; 1: extends the history (reply included); 2: repeats prompt 1 with another
    // rendering of the reply (snapshot restore); 3: traced, so stepped and not speculated;
    // 4: max_tokens 1; 5 extends it
    var trace: model_zig.Trace = .{};
    for (0..6) |turn| {
        const max_tokens: usize = if (turn == 4) 1 else 9;
        s.st.trace = if (turn == 3) &trace else null;
        const got = try s.generate(gpa, prompt.items, max_tokens, null, .{});
        defer gpa.free(got);
        const want = try plain.generate(gpa, prompt.items, max_tokens, null, .{});
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expect(got.len >= @min(max_tokens, 2)); // a reply consumed, so restores cut back
        try testing.expectEqual(reuse, s.reused_tokens);
        try testing.expectEqual(@as(usize, 0), mtp.drafter.base);
        try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
        if (turn == 1) {
            reuse = prompt.items.len;
            try prompt.appendSlice(gpa, &.{ 5, 6, 8 }); // not the reply: the snapshot's prefix
        } else {
            reuse = s.history.items.len;
            try prompt.resize(gpa, s.history.items.len);
            @memcpy(prompt.items, s.history.items);
            try prompt.appendSlice(gpa, &.{ got[got.len - 1], 99, 7 });
        }
    }
}

/// `mtp`'s cache and its next 4 drafts equal those of a fresh head fed `consumed` one
/// main-model step at a time; `pending` is the sample not yet consumed.
pub fn expectStepwiseHead(gpa: std.mem.Allocator, model: *const model_zig.Model, mtp: *TinyMtp, consumed: []const u32, pending: u32) !void {
    var fresh: TinyMtp = undefined;
    try fresh.init(gpa, model);
    defer fresh.deinit(gpa);
    var st = try model_zig.State.init(gpa, model);
    defer st.deinit();
    const ref = fresh.drafter.drafter();
    ref.prompt.?(ref.ctx, &.{}, false);
    for (consumed) |t| {
        _ = try model.step(&st, t, false);
        ref.accept.?(ref.ctx, &.{t}, st.streams);
    }
    try testing.expectEqual(consumed.len - 1, fresh.head.state.pos);
    try testing.expectEqual(fresh.head.state.pos, mtp.head.state.pos);
    var history: std.ArrayList(u32) = .empty;
    defer history.deinit(gpa);
    try history.appendSlice(gpa, consumed);
    try history.append(gpa, pending);
    var want: [4]u32 = undefined;
    var have: [4]u32 = undefined;
    const d = mtp.drafter.drafter();
    try testing.expectEqual(@as(usize, 4), ref.propose(ref.ctx, history.items, &want));
    try testing.expectEqual(@as(usize, 4), d.propose(d.ctx, history.items, &have));
    try testing.expectEqualSlices(u32, &want, &have);
    for (fresh.head.state.logits, mtp.head.state.logits) |x, y| try testing.expectApproxEqAbs(x, y, 1e-3);
}

test "session ngram proposals match a fresh search across history reuse and replacement" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var session = try Session.init(gpa, &model, null);
    defer session.deinit();
    session.lookup = try spec.Lookup.init(gpa, 4, .{});

    const Check = struct {
        fn proposal(ctx: *anyopaque, history: []const u32, out: []u32) usize {
            const lookup: *spec.Lookup = @ptrCast(@alignCast(ctx));
            const drafter = lookup.specOptions().drafter;
            const count = drafter.propose(drafter.ctx, history, out);
            var expected: [4]u32 = undefined;
            const limit = @min(out.len, lookup.depth.suggest());
            const expected_count = @import("../speculative_decoding/copying/spec_ngram.zig").bruteForce(history, expected[0..limit], .{});
            testing.expectEqualSlices(u32, history, lookup.index.tokens.items) catch unreachable;
            testing.expectEqualSlices(u32, expected[0..expected_count], out[0..count]) catch unreachable;
            return count;
        }

        fn run(s: *Session, prompt: []const u32, reused: usize) !void {
            const got = try s.generate(s.gpa, prompt, 12, null, .{});
            defer s.gpa.free(got);
            try testing.expectEqual(reused, s.reused_tokens);
            var out: [4]u32 = undefined;
            _ = proposal(&s.lookup.?, s.history.items, &out);
        }
    };

    var options = session.lookup.?.specOptions();
    options.drafter.propose = Check.proposal;
    session.speculative = options;

    const prompt: [60]u32 = @splat(120);
    try Check.run(&session, &prompt, 0);
    try testing.expect(session.spec_stats.drafted > session.spec_stats.accepted);
    const reused = session.history.items.len;
    const extended = try std.mem.concat(gpa, u32, &.{ session.history.items, &.{ 11, 22, 33, 11, 22 } });
    defer gpa.free(extended);
    try Check.run(&session, extended, reused);
    try testing.expect(session.history.items.len > extended.len);

    const replacement = try std.mem.concat(gpa, u32, &.{ extended, &.{ 33, 11, 22, 33, 11, 22 } });
    defer gpa.free(replacement);
    try testing.expect(!Session.extends(session.history.items, replacement));
    try Check.run(&session, replacement, extended.len);
    try Check.run(&session, &.{ 44, 55, 44, 55, 44, 55 }, 0);
}

test {
    _ = @import("../text_generation/answer_format/constrained_test.zig");
    _ = @import("../text_generation/thinking/think_budget.zig");
    _ = @import("../text_generation/thinking/think_budget_test.zig");
    _ = @import("../text_generation/thinking/think_cap.zig");
}

test "walkTree: one sample a position, from the target at temperature > 0" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const V = model.cfg.vocab_size;
    // root row: 101 and 103 likely; after either, its branch's next draft certain
    const nodes = [_]u32{ 100, 101, 102, 100, 103, 104 };
    const lg = try gpa.alloc(f32, nodes.len * V);
    defer gpa.free(lg);
    @memset(lg, 0);
    for ([_]usize{ 0, 3 }) |r| { // ~45% each: walking each branch alone gives the second ~25%
        lg[r * V + 101] = 7.3;
        lg[r * V + 103] = 7.2;
    }
    lg[1 * V + 102] = 60;
    lg[4 * V + 104] = 60;
    const p: sampler.SampleParams = .{ .temperature = 1, .top_p = 1 };
    var seen: [3]f64 = @splat(0);
    const trials = 4000;
    for (0..trials) |_| {
        const t = try s.walkTree(gpa, p, null, &nodes, 3, lg, null, null);
        const i: usize = if (t.w.accepted == 0) 2 else @intFromBool(t.b);
        if (t.w.accepted > 0) try testing.expectEqual(2, t.w.accepted); // the sure draft too
        seen[i] += 1;
    }
    const z = @exp(7.3) + @exp(7.2) + @as(f64, @floatFromInt(V - 2));
    try testing.expectApproxEqAbs(@exp(7.3) / z, seen[0] / trials, 0.03);
    try testing.expectApproxEqAbs(@exp(7.2) / z, seen[1] / trials, 0.03);
}

test "Session spec scoring helpers: leading accepted prefix and the pause gate" {
    try testing.expectEqual(@as(usize, 0), Session.leading(&.{}, &.{1}));
    try testing.expectEqual(@as(usize, 0), Session.leading(&.{1}, &.{}));
    try testing.expectEqual(@as(usize, 2), Session.leading(&.{ 1, 2, 3 }, &.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 3), Session.leading(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }));
    try testing.expectEqual(@as(usize, 2), Session.leading(&.{ 1, 2 }, &.{ 1, 2, 3 }));
    const Noop = struct {
        fn propose(_: *anyopaque, _: []const u32, _: []u32) usize {
            return 0;
        }
    };
    var dummy: u32 = 0;
    const opts: spec.Options = .{ .drafter = .{ .ctx = &dummy, .propose = Noop.propose }, .min_accept = 0.5, .pause = 3 };
    var gate: Session.Gate = .{};
    try testing.expectEqual(@as(f32, 1), gate.rate);
    gate.score(opts, 0, 4); // rate 0.7: above the floor, no pause
    try testing.expectApproxEqAbs(@as(f32, 0.7), gate.rate, 1e-6);
    try testing.expectEqual(@as(u32, 0), gate.paused);
    gate.score(opts, 0, 4); // rate 0.49 < 0.5: pause, and the rate resets to the floor
    try testing.expectEqual(@as(u32, 3), gate.paused);
    try testing.expectApproxEqAbs(@as(f32, 0.5), gate.rate, 1e-6);
    gate.score(opts, 4, 4); // a full round lifts the rate again; the pause count is the caller's to drain
    try testing.expectApproxEqAbs(@as(f32, 0.65), gate.rate, 1e-6);
    try testing.expectEqual(@as(u32, 3), gate.paused);
}

test "Session.specOptions: lookup drafts become alt only when no alt is set" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expect(s.specOptions() == null);
    const Noop = struct {
        fn propose(_: *anyopaque, _: []const u32, _: []u32) usize {
            return 0;
        }
    };
    var dummy: u32 = 0;
    var dummy2: u32 = 0;
    const main: spec.Drafter = .{ .ctx = &dummy, .propose = Noop.propose };
    const alt: spec.Drafter = .{ .ctx = &dummy2, .propose = Noop.propose };
    s.speculative = .{ .drafter = main };
    try testing.expect(s.specOptions().?.alt == null);
    s.lookup = try spec.Lookup.init(gpa, 4, .{});
    // with no alt of its own, the lookup drafter is the second branch
    var got = s.specOptions().?;
    try testing.expect(got.alt != null);
    try testing.expect(got.alt.?.ctx == @as(*anyopaque, &s.lookup.?));
    // an explicit alt stands (the lookup does not replace it)
    s.speculative = .{ .drafter = main, .alt = alt };
    got = s.specOptions().?;
    try testing.expect(got.alt.?.ctx == @as(*anyopaque, &dummy2));
    // lookup alone: its options, with no alt inside them
    s.speculative = null;
    got = s.specOptions().?;
    try testing.expect(got.alt == null);
    try testing.expectEqual(@as(usize, 4), got.max_draft);
}

test "Session verifyRound (host, greedy): accepts the matching draft, cuts back at the mismatch" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const V = model.cfg.vocab_size;
    const k = 2;
    var tokens = try gpa.alloc(u32, k + 2);
    defer gpa.free(tokens);
    // the drafts are the reference session's own argmax chain, with the last one wrong:
    // row 0's argmax accepts it, row 1's argmax rejects the bogus draft
    var ref = try model_zig.State.init(gpa, &model);
    defer ref.deinit();
    _ = try model.step(&ref, 9, true);
    const first = sampler.argmax(ref.logits);
    _ = try model.step(&ref, first, true);
    const second = sampler.argmax(ref.logits);
    tokens[0] = 9;
    tokens[1] = first;
    tokens[2] = if (second == 7) 8 else 7; // a wrong draft (7 is eos, never the argmax here)
    const lg = try gpa.alloc(f32, (k + 1) * V);
    defer gpa.free(lg);
    @memset(lg, 0); // verifyRound fills the rows itself (decodeBatchStreams)
    var snapshot: ?Snapshot = null;
    defer if (snapshot) |*sn| sn.deinit();
    const pos0 = s.st.pos;
    const round = try s.verifyRound(gpa, .{ .temperature = 0 }, null, tokens, k, lg, &.{}, &snapshot, &.{}, &.{}, null);
    try testing.expectEqual(@as(usize, 2), round.consumed); // pending + accepted draft
    try testing.expectEqual(@as(usize, 1), round.accepted);
    try testing.expect(round.verified_draft);
    try testing.expectEqual(first, tokens[1]);
    try testing.expectEqual(second, tokens[2]); // the replacement sample
    try testing.expectEqual(pos0 + 2, s.st.pos); // cut back, then replayed only what was kept
}
