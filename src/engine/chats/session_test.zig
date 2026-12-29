//! Tests of session.zig.
const std = @import("std");
const model_zig = @import("../models/qwen4/model.zig");
const spec = @import("../speculative_decoding/spec.zig");
const sampler = @import("../text_generation/choosing_words/sampler.zig");
pub const Snapshot = @import("snapshot.zig").Snapshot;
const gdn_round = @import("../attention/linear/gdn_round.zig");
pub const prefill = @import("../prompt_processing/prefill.zig");
const prefix_cache = @import("prefix_cache.zig");
const kv_room = @import("../kv_cache/kv_room.zig");
const ConvStore = @import("conv_store.zig").Store;
const testdata = @import("../../tests/testdata.zig");
const session_zig = @import("session.zig");
pub const PrefixCache = session_zig.PrefixCache;
pub const Image = session_zig.Image;
pub const Session = session_zig.Session;
pub const testing = session_zig.testing;
pub const TinyMtp = session_zig.TinyMtp;
pub const OracleMtp = session_zig.OracleMtp;

pub fn tinySession(gpa: std.mem.Allocator, model: *const model_zig.Model) !Session {
    return Session.init(gpa, model, null);
}

test "streamed prefill matches one-shot: tokens, next logits, rollback" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var plain = try tinySession(gpa, &model);
    defer plain.deinit();
    var streamed = try tinySession(gpa, &model);
    defer streamed.deinit();

    const base = [_]u32{ 11, 22, 33, 44, 55 };
    const words = try plain.generate(gpa, &base, 8, null, .{});
    defer gpa.free(words);
    // plain's history is now base + words; give streamed the same history
    const got0 = try streamed.generate(gpa, &base, 8, null, .{});
    defer gpa.free(got0);
    try testing.expectEqualSlices(u32, words, got0);

    // stream a long extension in stable chunks, end it, and generate on
    var ext: std.ArrayList(u32) = .empty;
    defer ext.deinit(gpa);
    for (0..600) |i| try ext.append(gpa, @intCast(3 + (i * 37) % 300));
    const full = try std.mem.concat(gpa, u32, &.{ plain.history.items, ext.items });
    defer gpa.free(full);
    _ = try streamed.beginStream(full[0..plain.history.items.len]);
    var at = streamed.stream.start;
    while (at < full.len) {
        const n = @min(full.len, at + 97);
        try streamed.feedStream(full[at..n]);
        at = n;
    }
    try streamed.endStream(full);
    const a = try plain.generate(gpa, full, 12, null, .{});
    defer gpa.free(a);
    const b = try streamed.generate(gpa, full, 12, null, .{});
    defer gpa.free(b);
    try testing.expectEqualSlices(u32, a, b);
    try testing.expectEqualSlices(u32, plain.history.items, streamed.history.items);

    // next-token logits after the streamed prompt equal the one-shot ones, bit for bit
    var s1 = try tinySession(gpa, &model);
    defer s1.deinit();
    var s2 = try tinySession(gpa, &model);
    defer s2.deinit();
    _ = try s1.model.prefillFed(&s1.st, full, true, null, null);
    _ = try s2.beginStream(&.{1});
    s2.rollbackStream();
    _ = try s2.beginStream(full[0..10]);
    var j: usize = s2.stream.start;
    while (j < full.len) {
        const n = @min(full.len, j + 131);
        try s2.feedStream(full[j..n]);
        j = n;
    }
    try s2.endStream(full);
    const l1 = (try s1.model.step(&s1.st, 42, true)).?;
    const l2 = (try s2.model.step(&s2.st, 42, true)).?;
    try testing.expectEqualSlices(u32, @ptrCast(l1), @ptrCast(l2));

    // rollback mid-stream leaves the state the one-shot path left at begin
    var s3 = try tinySession(gpa, &model);
    defer s3.deinit();
    const warm3 = try s3.generate(gpa, &base, 5, null, .{});
    defer gpa.free(warm3);
    const hist = try gpa.dupe(u32, s3.history.items);
    defer gpa.free(hist);
    const grown = try std.mem.concat(gpa, u32, &.{ hist, ext.items[0..10] });
    defer gpa.free(grown);
    _ = try s3.beginStream(grown); // extends history strictly, so reuse keeps all of it
    try s3.feedStream(ext.items[0..200]);
    try testing.expect(s3.st.pos > hist.len);
    s3.rollbackStream();
    try testing.expectEqualSlices(u32, hist, s3.history.items);
    try testing.expectEqual(hist.len, s3.st.pos);
    const c = try s3.generate(gpa, hist, 6, null, .{});
    defer gpa.free(c);
    var s4 = try tinySession(gpa, &model);
    defer s4.deinit();
    const warm4 = try s4.generate(gpa, &base, 5, null, .{}); // same history as s3's hist
    defer gpa.free(warm4);
    const e = try s4.generate(gpa, hist, 6, null, .{});
    defer gpa.free(e);
    try testing.expectEqualSlices(u32, e, c);
}

test "Session: streamPlain leaves counts null and restores a previous map" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(a);
    try testing.expect(a.len > 0);
    // no dangling pointer to the freed stack local; second generation works too
    try testing.expect(s.counts == null);
    const b = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(b);
    try testing.expectEqualSlices(u32, a, b);
    try testing.expect(s.counts == null);
    // a previous counts map (think_budget's bridge) survives by pointer, untouched
    var prev: sampler.Counts = .{};
    defer prev.deinit(gpa);
    try prev.add(gpa, 7);
    s.counts = &prev;
    const c = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(c);
    try testing.expect(s.counts == &prev);
    try testing.expectEqual(@as(u32, 1), prev.map.get(7).?);
}

test "Session: a strong presence penalty changes greedy output; off matches argmax" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try Session.init(gpa, &model, null);
    defer plain.deinit();
    const off = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(off);
    var penalised = try Session.init(gpa, &model, null);
    defer penalised.deinit();
    const on = try penalised.generate(gpa, &prompt, 24, null, .{ .temperature = 0, .presence_penalty = 100 });
    defer gpa.free(on);
    try testing.expect(!std.mem.eql(u32, off, on));
    // first token identical (no counts yet); penalised tokens never repeat that one
    try testing.expectEqual(off[0], on[0]);
    try std.testing.expect(std.mem.indexOfScalar(u32, on[1..], off[0]) == null);
}

test "Session: greedy output is the argmax chain, and an extended prompt reuses state" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(a);
    try testing.expectEqual(@as(usize, 0), s.reused_tokens);

    {
        var profiled = try Session.init(gpa, &model, null);
        defer profiled.deinit();
        var profile: model_zig.DecodeProfile = .{};
        profiled.decode_profile = &profile;
        const timed = try profiled.generate(gpa, &prompt, 6, null, .{});
        defer gpa.free(timed);
        try testing.expectEqualSlices(u32, a, timed);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(s.st.logits), std.mem.sliceAsBytes(profiled.st.logits));
        try testing.expectEqual(@as(usize, 5), profile.samples);
        try testing.expect(profiled.st.decode_profile == null);
    }

    // reference: feed prompt + a[0..n] from scratch; the argmax after each must be a[n]
    var st = try model_zig.State.init(gpa, &model);
    defer st.deinit();
    var logits: []const f32 = &.{};
    for (prompt) |t| logits = (try model.step(&st, t, true)).?;
    for (a) |want| {
        try testing.expectEqual(want, sampler.argmax(logits));
        logits = (try model.step(&st, want, true)).?;
    }

    // same conversation continued: only the new tokens are fed, and the result is unchanged
    var longer: [5 + 5 + 2]u32 = undefined;
    @memcpy(longer[0..5], &prompt);
    @memcpy(longer[5..10], a[0..5]);
    longer[10] = 7;
    longer[11] = 99;
    const b = try s.generate(gpa, &longer, 4, null, .{});
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, 10), s.reused_tokens);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const c = try fresh.generate(gpa, &longer, 4, null, .{});
    defer gpa.free(c);
    try testing.expectEqualSlices(u32, c, b);

    // the next turn repeats the last prompt but renders the reply differently: the state
    // comes back from the snapshot at the end of that prompt, and the answer is unchanged
    var next: [12 + 3]u32 = undefined;
    @memcpy(next[0..12], &longer);
    next[12] = 5;
    next[13] = 6;
    next[14] = 8;
    const d = try s.generate(gpa, &next, 4, null, .{});
    defer gpa.free(d);
    try testing.expectEqual(@as(usize, 12), s.reused_tokens);
    var fresh2 = try Session.init(gpa, &model, null);
    defer fresh2.deinit();
    const e = try fresh2.generate(gpa, &next, 4, null, .{});
    defer gpa.free(e);
    try testing.expectEqualSlices(u32, e, d);

    try testing.expectError(error.ContextTooLong, blk: {
        s.max_context = 8;
        break :blk s.generate(gpa, &longer, 4, null, .{});
    });
    s.max_context = 1 << 20;
    // an exact retry of the last prompt (an agent resending after a timeout or a
    // dropped connection) reuses the snapshot whole instead of re-prefilling it;
    // the reply is the one a fresh session gives
    const r = try s.generate(gpa, &next, 4, null, .{});
    defer gpa.free(r);
    try testing.expectEqual(@as(usize, next.len), s.reused_tokens);
    try testing.expectEqualSlices(u32, e, r);
}

test "Session: an exact retry with a qch head does not apply the correction twice" {
    // headLogits applies qch in place on st.x; the snapshot saved at endPrompt holds the
    // raw x, so a retry that restores it and samples the head must give the fresh reply.
    // Without the guard the restored x is corrected again and the reply can drift.
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const r = 4;
    const ab = try gpa.alloc(f32, 2 * r * H);
    defer gpa.free(ab);
    for (ab, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i % 7)) * 0.03 - 0.09;
    model.qch = .{ .H = H, .r = r, .act = false, .a = ab[0 .. r * H], .b = ab[r * H ..] };
    defer model.qch = null;
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 7, 99, 3, 141, 59, 26, 5, 35, 89, 79, 250, 17 };
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const want = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(want);
    // exact retry: the state is restored from the snapshot (it holds the raw x)
    const got = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, prompt.len), s.reused_tokens);
    try testing.expectEqualSlices(u32, want, got);
    // and a third retry: each head call must still see the raw x
    const got2 = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got2);
    try testing.expectEqualSlices(u32, want, got2);
    // logits level: the head over the snapshot-restored x equals the fresh prefill's
    var fresh = try model_zig.State.init(gpa, &model);
    defer fresh.deinit();
    const want_logits = (try model.prefill(&fresh, &prompt, true, null)).?;
    const saved = try gpa.alloc(f32, want_logits.len);
    defer gpa.free(saved);
    @memcpy(saved, want_logits);
    var st2 = try model_zig.State.init(gpa, &model);
    defer st2.deinit();
    // as in a real turn: the head runs (correcting st.x in place), then endPrompt saves
    _ = try model.prefill(&st2, &prompt, true, null);
    var snap = try Snapshot.init(gpa, &st2);
    defer snap.deinit();
    try snap.save(&st2);
    try snap.restore(&st2);
    try testing.expectEqualSlices(f32, saved, model.headLogits(&st2, null));
    // restoring again must still give the same row (no compounding correction)
    try snap.restore(&st2);
    try testing.expectEqualSlices(f32, saved, model.headLogits(&st2, null));
}

test "Session: a released snapshot is not reused whole" {
    // toNvfp4Now/forget release the snapshot's KV pages but keep snap_tokens;
    // an exact retry must not trust that husk (its x no longer matches pos).
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 7, 99, 3 };
    const want = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(want);
    try testing.expect(s.snap != null);
    s.snap.?.release(); // as toNvfp4Now does, leaving snap_tokens behind
    const got = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
}

test "Session: forgetting a conversation frees its KV pages, the snapshot's too" {
    const gpa = testing.allocator;
    const pages = @import("../kv_cache/pages.zig");
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const base = pages.live_bytes.load(.monotonic);
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const a = try s.generate(gpa, &prompt, 6, null, .{});
    defer gpa.free(a);
    try testing.expect(pages.live_bytes.load(.monotonic) > base);
    s.forget();
    try testing.expectEqual(base, pages.live_bytes.load(.monotonic));
}

test "restricted tiny model matches full logits and masked greedy generation" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    const pool = try model_zig.Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    var session = try Session.init(gpa, &model, pool);
    defer session.deinit();
    var full = try model_zig.State.init(gpa, &model);
    defer full.deinit();

    var ids: [107]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i * 3);
    var compact: [ids.len]f32 = undefined;
    const output: model_zig.RestrictedOutput = .{ .ids = &ids, .logits = &compact };
    session.output = output;

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var logits: []const f32 = undefined;
    for (prompt) |id| {
        logits = (try model.step(&full, id, true)).?;
        _ = try model.stepWithOutput(&session.st, id, true, output);
        for (ids, compact) |row, value| {
            try testing.expectEqual(@as(u32, @bitCast(logits[row])), @as(u32, @bitCast(value)));
        }
    }

    var expected: [6]u32 = undefined;
    for (&expected) |*id| {
        var masked: [320]f32 = @splat(-std.math.inf(f32));
        for (ids) |row| masked[row] = logits[row];
        id.* = sampler.argmax(&masked);
        try testing.expect(id.* != model.cfg.eos_token_id);
        logits = (try model.step(&full, id.*, true)).?;
    }
    const generated = try session.generate(gpa, &prompt, expected.len, null, .{});
    defer gpa.free(generated);
    try testing.expectEqualSlices(u32, &expected, generated);

    const stopped = try session.generate(gpa, &prompt, expected.len, expected[0], .{});
    defer gpa.free(stopped);
    try testing.expectEqual(@as(usize, 0), stopped.len);

    const eos = [_]u32{model.cfg.eos_token_id};
    session.output = .{ .ids = &eos, .logits = compact[0..1] };
    const eos_stopped = try session.generate(gpa, &prompt, expected.len, null, .{});
    defer gpa.free(eos_stopped);
    try testing.expectEqual(@as(usize, 0), eos_stopped.len);

    // A regular step still fills the entire state.logits array.
    session.st.reset(&model);
    full.reset(&model);
    for (prompt) |id| {
        _ = try model.step(&session.st, id, true);
        _ = try model.step(&full, id, true);
    }
    try testing.expectEqualSlices(f32, full.logits, session.st.logits);
}

test "restricted output: penalties hit tokens by id (plain decode and sampleFirst)" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();

    // restricted to every tiny-vocab id except EOS (7), ascending
    var ids: [319]u32 = undefined;
    var n: usize = 0;
    for (0..320) |i| {
        if (i == model.cfg.eos_token_id) continue;
        ids[n] = @intCast(i);
        n += 1;
    }
    var compact: [319]f32 = undefined;
    const output: model_zig.RestrictedOutput = .{ .ids = ids[0..n], .logits = compact[0..n] };

    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const gen = struct {
        fn run(g: std.mem.Allocator, m: *const model_zig.Model, out: model_zig.RestrictedOutput, params: sampler.SampleParams) ![]u32 {
            var s = try Session.init(g, m, null);
            defer s.deinit();
            s.output = out;
            return s.generate(g, &prompt, 24, null, params);
        }
    };
    const off = try gen.run(gpa, &model, output, .{ .temperature = 0 });
    defer gpa.free(off);
    try testing.expectEqual(@as(usize, 24), off.len);
    const on = try gen.run(gpa, &model, output, .{ .temperature = 0, .presence_penalty = 100 });
    defer gpa.free(on);
    try testing.expectEqual(@as(usize, 24), on.len);
    // penalties by id: the first pick is context-free, later picks never repeat a seen token
    try testing.expectEqual(off[0], on[0]);
    for (on, 0..) |tok, i| for (on[0..i]) |prev| try testing.expect(tok != prev);
    try testing.expect(!std.mem.eql(u32, off, on));

    // sampleFirst (the speculative entry) with a pre-filled counts map:
    // greedy presence 10 on {1,5,4} over ids {3,7,9} picks token 9, restored row
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    var cids = [_]u32{ 3, 7, 9 };
    var clogits = [_]f32{ 1.0, 5.0, 4.0 };
    s.output = .{ .ids = &cids, .logits = &clogits };
    var counts: sampler.Counts = .{};
    defer counts.deinit(gpa);
    try counts.add(gpa, 7);
    s.counts = &counts;
    const picked = try s.sampleFirst(gpa, &clogits, .{ .temperature = 0, .presence_penalty = 10 }, null);
    try testing.expectEqual(@as(u32, 9), picked);
    try testing.expectEqual(@as(u32, 1), counts.map.get(9).?);
    // counts now {7:1, 9:1}; presence 100 leaves only token 3 unpenalised
    var clog2 = [_]f32{ 1.0, 5.0, 4.0 };
    const picked_hot = try s.sampleFirst(gpa, &clog2, .{ .temperature = 1, .top_p = 1, .presence_penalty = 100 }, null);
    try testing.expectEqual(@as(u32, 3), picked_hot);
}

test "GenerationUsage: ttft null before begin/first token, decode span from record" {
    var u: Session.GenerationUsage = .{};
    try testing.expect(u.ttftNs() == null); // no begin, no tokens
    u.begin_ns = 1_000;
    try testing.expect(u.ttftNs() == null); // begun, but nothing recorded yet
    u.record(1_500);
    try testing.expectEqual(@as(?u64, 500), u.ttftNs());
    try testing.expectEqual(@as(u64, 0), u.decodeNs());
    u.record(2_500);
    try testing.expectEqual(@as(usize, 2), u.tokens);
    try testing.expectEqual(@as(u64, 1_000), u.decodeNs());
    try testing.expectEqual(@as(?u64, 500), u.ttftNs()); // first token's stamp stands
    u.begin_ns = 0;
    try testing.expect(u.ttftNs() == null);
    u.begin_ns = 9_999; // clock behind the first token: saturates, never wraps
    try testing.expectEqual(@as(?u64, 0), u.ttftNs());
}

var room_fake: ?u64 = null;

fn roomFakeAvail() ?u64 {
    return room_fake;
}

test "Session.room: fits, context cut, saturating arithmetic, refusal below the reply floor" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const saved = .{ .avail = kv_room.avail, .margin = kv_room.margin, .after = kv_room.nvfp4_after, .horizon = kv_room.reply_horizon };
    defer {
        kv_room.avail = saved.avail;
        kv_room.margin = saved.margin;
        kv_room.nvfp4_after = saved.after;
        kv_room.reply_horizon = saved.horizon;
    }
    kv_room.avail = roomFakeAvail;
    kv_room.margin = 0;
    kv_room.nvfp4_after = std.math.maxInt(usize); // never switch: BF16 or refuse
    kv_room.reply_horizon = 32768;
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const per: u64 = kv_room.tokenBytes(&model, .bf16) + kv_room.groupBytes(&model) / model.cfg.idx_group;
    s.max_context = 60;
    room_fake = std.math.maxInt(u64) - 1;
    // ample RAM: the reply is cut to the context (60 - 50), no more
    try testing.expectEqual(@as(usize, 10), try s.room(50, 100));
    try testing.expectEqual(@as(usize, 10), s.replyCap(100));
    try testing.expectEqual(@as(usize, 3), s.replyCap(3));
    // max_tokens at the ceiling: the horizon addition saturates instead of wrapping
    try testing.expectEqual(@as(usize, 10), try s.room(50, std.math.maxInt(usize)));
    // a prompt past the context grants a zero reply (callers refuse it earlier)
    try testing.expectEqual(@as(usize, 0), try s.room(70, 100));
    // RAM for 50 tokens but a 100-token reply floor: refused, and last_fit saturates to 0
    kv_room.last_fit = null;
    room_fake = 50 * per;
    try testing.expectError(error.ContextTooLargeForMemory, s.room(10, 100));
    try testing.expectEqual(@as(?usize, 0), kv_room.last_fit);
    // RAM for 5010 tokens with a huge reply asked: admitted past the 4096 floor, cut to reach
    s.max_context = 1 << 20;
    room_fake = 5010 * per;
    try testing.expectEqual(@as(usize, 5000), try s.room(10, 100_000));
    try testing.expectEqual(@as(usize, 5000), s.replyCap(100_000));
    try testing.expectEqual(@as(?usize, 5000), s.granted);
}

test "Session.convPending/saveConv: pending until filed, gated by length and snapshot shape" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
    store.min_tokens = 8;
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expect(!s.convPending()); // no store, no snapshot
    s.conv = &store;
    try testing.expect(!s.convPending()); // no snapshot yet
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 122, 133 };
    gpa.free(try s.generate(gpa, &prompt, 1, null, .{}));
    try testing.expect(s.convPending());
    // a snapshot holding images, or f32 KV, is not filed (conv_store lengths differ)
    s.snap.?.spans_len = 1;
    try testing.expect(!s.convPending());
    s.snap.?.spans_len = 0;
    s.snap.?.kv_f32 = true;
    try testing.expect(!s.convPending());
    s.snap.?.kv_f32 = false;
    try testing.expect(s.convPending());
    store.min_tokens = 4096;
    try testing.expect(!s.convPending());
    store.min_tokens = 8;
    s.saveConv();
    try testing.expectEqual(@as(u64, 1), store.saves.load(.monotonic));
    try testing.expect(!s.convPending());
    // a longer prompt's new end-of-prompt snapshot is pending again
    var longer: [13]u32 = undefined;
    @memcpy(longer[0..prompt.len], &prompt);
    longer[prompt.len] = 44;
    gpa.free(try s.generate(gpa, &longer, 1, null, .{}));
    try testing.expect(s.convPending());
    s.saveConv();
    try testing.expectEqual(@as(u64, 2), store.saves.load(.monotonic));
    try testing.expect(!s.convPending());
}

test "Session.imagesMatch: hashes and span starts must line up before the reuse point" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    const imgs = [_]Image{
        .{ .start = 2, .h = 1, .w = 2, .emb = &.{}, .hash = 1 },
        .{ .start = 10, .h = 1, .w = 1, .emb = &.{}, .hash = 3 },
    };
    s.images = &imgs;
    try testing.expect(!s.imagesMatch(5)); // the state holds no image yet
    try s.img_hashes.append(gpa, 1);
    try s.st.spans.append(gpa, .{ .start = 2, .h = 1, .w = 2 });
    try testing.expect(s.imagesMatch(5)); // the second image starts past the reuse point
    try testing.expect(s.imagesMatch(2)); // at its start: not required to match yet
    try testing.expect(!s.imagesMatch(11)); // past the second image: the state lacks it
    s.img_hashes.items[0] = 9;
    try testing.expect(!s.imagesMatch(5)); // a different image at the same tokens
    s.img_hashes.items[0] = 1;
    s.st.spans.items[0].start = 3;
    try testing.expect(!s.imagesMatch(5)); // the same image at the wrong place
    s.st.spans.items[0].start = 2;
    try testing.expect(s.imagesMatch(5));
    // a text-only prompt does not match a state that already fed an image before the point
    s.images = &.{};
    try testing.expect(!s.imagesMatch(5));
    try testing.expect(s.imagesMatch(2));
}

test "Session stream guards: empty/too-long prompts, feed/end without begin, double begin rolls back" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    try testing.expectError(error.EmptyPrompt, s.beginStream(&.{}));
    try testing.expectError(error.EmptyPrompt, s.generate(gpa, &.{}, 1, null, .{}));
    s.max_context = 4;
    try testing.expectError(error.ContextTooLong, s.beginStream(&.{ 1, 2, 3, 4 }));
    s.max_context = 1 << 20;
    try testing.expectError(error.NotStreaming, s.feedStream(&.{1}));
    try testing.expectError(error.NotStreaming, s.endStream(&.{1}));
    s.rollbackStream(); // not streaming: a no-op, not a crash
    try testing.expect(!s.stream.active);
    _ = try s.beginStream(&.{ 1, 2, 3 });
    try testing.expect(s.stream.active);
    try s.feedStream(&.{ 4, 5, 6 });
    _ = try s.beginStream(&.{ 1, 2, 3 }); // an abandoned stream is rolled back, not stacked
    try testing.expect(s.stream.active);
    s.rollbackStream();
    try testing.expect(!s.stream.active);
    try testing.expectError(error.NotStreaming, s.feedStream(&.{1}));
}

test "Session.front: generateStream delegates to the runner, empty prompt included" {
    const gpa = testing.allocator;
    const Run = struct {
        calls: usize = 0,
        prompt_len: usize = 0,
        max_tokens: usize = 0,
        stop: ?u32 = null,
        hook_null: bool = false,
        fn f(ctx: *anyopaque, s: *Session, _: std.mem.Allocator, prompt: []const u32, max_tokens: usize, stop_id: ?u32, _: sampler.SampleParams, cb_ctx: *anyopaque, cb: *const fn (*anyopaque, u32) anyerror!void) anyerror!usize {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.calls += 1;
            r.prompt_len = prompt.len;
            r.max_tokens = max_tokens;
            r.stop = stop_id;
            r.hook_null = s.st.chunk_hook == null;
            for ([_]u32{ 11, 22, 33 }) |id| try cb(cb_ctx, id);
            return 3;
        }
    };
    var rec: Run = .{};
    var f = Session.front(gpa, undefined, .{ .ctx = &rec, .f = Run.f }, 4096);
    try testing.expectEqual(@as(usize, 4096), f.max_context);
    try testing.expect(f.st.chunk_hook == null);
    const got = try f.generate(gpa, &.{ 5, 6 }, 9, 77, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, &.{ 11, 22, 33 }, got);
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqual(@as(usize, 2), rec.prompt_len);
    try testing.expectEqual(@as(usize, 9), rec.max_tokens);
    try testing.expectEqual(@as(?u32, 77), rec.stop);
    try testing.expect(rec.hook_null);
    // the runner branch runs before the empty-prompt refusal: a front session delegates anyway
    const empty = try f.generate(gpa, &.{}, 9, null, .{});
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 2), rec.calls);
    try testing.expectEqual(@as(usize, 0), rec.prompt_len);
}

test {
    _ = @import("session_drafts_test.zig");
    _ = @import("session_prompts_test.zig");
}
