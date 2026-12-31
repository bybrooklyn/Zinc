//! Prompts that break off, come back from disk, or hold pictures.
const std = @import("std");
const model_zig = @import("../models/qwen4/model.zig");
const prefix_cache = @import("prefix_cache.zig");
const testdata = @import("../../tests/testdata.zig");
const session_test = @import("session_test.zig");
const session_drafts_test = @import("session_drafts_test.zig");
pub const PrefixCache = session_test.PrefixCache;
pub const Image = session_test.Image;
pub const Session = session_test.Session;
pub const testing = session_test.testing;
pub const TinyMtp = session_test.TinyMtp;
const tinySession = session_test.tinySession;
const expectStepwiseHead = session_drafts_test.expectStepwiseHead;

test "a prefill cut off by a departed client resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 100 };
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    s.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 2 };
    const Gone = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.ClientDisconnected;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Gone.f };
    try testing.expectError(error.ClientDisconnected, s.generate(gpa, &prompt, 4, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len); // the first chunk stayed
    s.st.chunk_hook = null;

    const got = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
    // the head took the kept chunk before the hook failed, so the retry extended it
    try testing.expectEqual(@as(usize, 0), mtp.drafter.base);
    try expectStepwiseHead(gpa, &model, &mtp, s.history.items, got[got.len - 1]);
}

test "a prefill cut off by an explicit cancel resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55, 66, 77, 88, 99, 100 };
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    const Cancel = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.RequestCancelled;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Cancel.f };
    try testing.expectError(error.RequestCancelled, s.generate(gpa, &prompt, 4, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len);
    s.st.chunk_hook = null;
    const got = try s.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
}

test "a cut-off prefill with an image still ahead resumes on the retry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const prompt = [_]u32{ 11, 22, 33, 44, 7, 7, 55, 66 }; // the image at 4, past the first chunk
    const emb = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb);
    for (emb, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    const img = [_]Image{.{ .start = 4, .h = 1, .w = 2, .emb = emb, .hash = 1 }};

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.prefill_chunk = 3;
    const Gone = struct {
        fn f(_: *anyopaque) anyerror!void {
            return error.ClientDisconnected;
        }
    };
    var dummy: u8 = 0;
    s.st.chunk_hook = .{ .ctx = &dummy, .f = Gone.f };
    s.images = &img;
    try testing.expectError(error.ClientDisconnected, s.generate(gpa, &prompt, 3, null, .{}));
    try testing.expectEqual(@as(usize, 3), s.history.items.len);
    s.st.chunk_hook = null;

    s.images = &img;
    const got = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 3), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    fresh.images = &img;
    const want = try fresh.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
}

test "a long prompt's state comes back from disk in a fresh session" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);

    var prompt: [1102]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7 + 3) % 320);
    const head = prompt[0..1100];

    var a = try Session.init(gpa, &model, null);
    defer a.deinit();
    a.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    gpa.free(try a.generate(gpa, head, 2, null, .{}));

    var b = try Session.init(gpa, &model, null);
    defer b.deinit();
    b.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    const got = try b.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(u64, 1), b.disk_loads);
    try testing.expectEqual(@as(usize, 1100), b.reused_tokens);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);

    // with MTP: the loaded prefix has no streams, so the head starts at its end
    var mtp: TinyMtp = undefined;
    try mtp.init(gpa, &model);
    defer mtp.deinit(gpa);
    var m = try Session.init(gpa, &model, null);
    defer m.deinit();
    m.disk = .{ .io = testing.io, .dir = dir, .variant = 42 };
    m.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    const got_mtp = try m.generate(gpa, &prompt, 4, null, .{});
    defer gpa.free(got_mtp);
    try testing.expectEqualSlices(u32, want, got_mtp);
    try testing.expectEqual(@as(usize, 1100), mtp.drafter.base);
    try testing.expectEqual(m.history.items.len - 1 - 1100, mtp.head.state.pos);

    // other weights (another variant) never load it
    var c = try Session.init(gpa, &model, null);
    defer c.deinit();
    c.disk = .{ .io = testing.io, .dir = dir, .variant = 7 };
    gpa.free(try c.generate(gpa, &prompt, 1, null, .{}));
    try testing.expectEqual(@as(u64, 0), c.disk_loads);
}

test "images: the same image reuses the state, a different one with the same tokens does not" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    // a 1 x 2 image (two pad tokens at indices 2 and 3) between text tokens
    const prompt = [_]u32{ 11, 22, 7, 7, 33 };
    const emb_a = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb_a);
    const emb_b = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb_b);
    for (emb_a, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    for (emb_b, 0..) |*e, i| e.* = @cos(@as(f32, @floatFromInt(i)) * 0.91);
    const img_a = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = emb_a, .hash = 1 }};
    const img_b = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = emb_b, .hash = 2 }};

    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.images = &img_a;
    const a = try s.generate(gpa, &prompt, 3, null, .{});
    defer gpa.free(a);
    var longer: [prompt.len + 3 + 1]u32 = undefined;
    @memcpy(longer[0..prompt.len], &prompt);
    @memcpy(longer[prompt.len..][0..3], a);
    longer[longer.len - 1] = 44;
    // same image: the state carries on
    s.images = &img_a;
    const a2 = try s.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(a2);
    try testing.expect(s.reused_tokens > 0);
    // a different image with the same tokens: no reuse, and the answer of a fresh session
    s.images = &img_b;
    const b = try s.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(b);
    try testing.expectEqual(@as(usize, 0), s.reused_tokens);
    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    fresh.images = &img_b;
    const want = try fresh.generate(gpa, &longer, 2, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, b);
    // and the image matters at all: without it the logits differ
    var st_img = try model_zig.State.init(gpa, &model);
    defer st_img.deinit();
    var st_txt = try model_zig.State.init(gpa, &model);
    defer st_txt.deinit();
    try st_img.addImage(2, 1, 2, emb_a);
    var la: []const f32 = &.{};
    var lt: []const f32 = &.{};
    for (prompt) |t| {
        la = (try model.step(&st_img, t, true)).?;
        lt = (try model.step(&st_txt, t, true)).?;
    }
    var differ = false;
    for (la, lt) |x, y| differ = differ or @abs(x - y) > 1e-4;
    try testing.expect(differ);
}

test "images: a prefix entry filed before the image does not lend it to the next prompt" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const H = model.cfg.hidden_size;
    const emb = try gpa.alloc(f32, 2 * H);
    defer gpa.free(emb);
    for (emb, 0..) |*e, i| e.* = @sin(@as(f32, @floatFromInt(i)) * 0.37);
    // mark at 4 (every 4, min_len 4); A's image at 6 sits past it
    const img = [_]Image{.{ .start = 6, .h = 1, .w = 2, .emb = emb, .hash = 1 }};
    const prompt_a = [_]u32{ 11, 22, 33, 44, 55, 66, 7, 7, 77, 88, 99 };
    // B: A's tokens up to the mark, then plain text running past the image's place
    const prompt_b = [_]u32{ 11, 22, 33, 44, 101, 102, 103, 104, 105, 106, 107 };

    var cache = PrefixCache.init(gpa, std.math.maxInt(usize));
    defer cache.deinit();
    cache.min_len = 4;
    cache.every = 4;
    var s = try Session.init(gpa, &model, null);
    defer s.deinit();
    s.prefixes = &cache;
    s.images = &img;
    const a = try s.generate(gpa, &prompt_a, 2, null, .{});
    defer gpa.free(a);
    try testing.expect(cache.match(&prompt_b, &.{}).?.len >= 4);
    try testing.expect(cache.match(&prompt_b, &.{}).?.len < 6);

    s.images = &.{};
    const got = try s.generate(gpa, &prompt_b, 10, null, .{});
    defer gpa.free(got);
    try testing.expectEqual(@as(usize, 4), s.reused_tokens);
    try testing.expectEqual(@as(?prefix_cache.Source, .shared), s.reuse_src);
    const got_logits = try gpa.dupe(f32, s.st.logits);
    defer gpa.free(got_logits);

    var fresh = try Session.init(gpa, &model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, &prompt_b, 10, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
    try testing.expectEqualSlices(f32, fresh.st.logits, got_logits);
}

test "Session prefix geometry: lcp, near, marks and nextMark placement" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    var s = try tinySession(gpa, &model);
    defer s.deinit();
    // lcp edges: empty, short-prefix, equal, diverged
    try testing.expectEqual(@as(usize, 0), Session.lcp(&.{}, &.{1}));
    try testing.expectEqual(@as(usize, 0), Session.lcp(&.{ 1, 2 }, &.{}));
    try testing.expectEqual(@as(usize, 2), Session.lcp(&.{ 1, 2, 3 }, &.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 3), Session.lcp(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }));
    try testing.expectEqual(@as(usize, 2), Session.lcp(&.{ 1, 2 }, &.{ 1, 2, 3 }));
    // near is the max over history and the snapshot's tokens
    try s.history.appendSlice(gpa, &.{ 1, 2, 3, 4 });
    try s.snap_tokens.appendSlice(gpa, &.{ 1, 2, 9, 9, 9 });
    try testing.expectEqual(@as(usize, 3), s.near(&.{ 1, 2, 9 }));
    try testing.expectEqual(@as(usize, 4), s.near(&.{ 1, 2, 3, 4, 5 }));
    try testing.expectEqual(@as(usize, 0), s.near(&.{7}));
    const prompt = [_]u32{ 9, 1, 5, 9, 1, 6, 9, 2, 7 };
    // no prefix cache: marks are all zero, nextMark is the first fixed mark past `from`
    try testing.expectEqual([3]usize{ 0, 0, 0 }, s.marks(&prompt, 0, 5));
    try testing.expectEqual(@as(usize, 5), s.nextMark(&prompt, 0, .{ 0, 5, 0 }, null));
    try testing.expectEqual(@as(usize, 3), s.nextMark(&prompt, 0, .{ 7, 3, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 5, .{ 5, 0, 0 }, null));
    // with a cache: turn marks at 3 and 6, the parting mark at 5
    var cache = PrefixCache.init(gpa, std.math.maxInt(usize));
    defer cache.deinit();
    cache.min_len = 4;
    cache.every = 4;
    s.prefixes = &cache;
    s.turn = 9;
    try testing.expectEqual([3]usize{ 0, 5, 6 }, s.marks(&prompt, 0, 5)); // 3 < min_len drops out
    try testing.expectEqual([3]usize{ 0, 0, 6 }, s.marks(&prompt, 5, 5)); // at/past `from` drops out
    try testing.expectEqual([3]usize{ 0, 0, 6 }, s.marks(&prompt, 0, 9)); // parting mark past the end drops out
    s.turn = null;
    try testing.expectEqual([3]usize{ 0, 0, 4 }, s.marks(&prompt, 0, 4));
    // a mark at or after the first image's start is not shareable
    const imgs = [_]Image{.{ .start = 2, .h = 1, .w = 2, .emb = &.{}, .hash = 1 }};
    s.images = &imgs;
    try testing.expectEqual([3]usize{ 0, 0, 0 }, s.marks(&prompt, 0, 5));
    s.images = &.{};
    // a long prompt: where it parts, down to a block, and no cut for it; a turn's end is a cut still
    s.kv_base = s.st.kv_codec;
    cache.every = 1024;
    s.turn = 9;
    var long: [2273]u32 = @splat(1);
    long[0], long[70] = .{ 9, 9 };
    try testing.expectEqual([3]usize{ 70, 70, 1984 }, s.marks(&long, 0, 2000));
    try testing.expectEqual(@as(usize, 70), s.nextCut(&long, 0, s.marks(&long, 0, 2000), null));
    try testing.expectEqual(@as(usize, 0), s.nextCut(&long, 70, s.marks(&long, 0, 2000), null));
    try testing.expectEqual(@as(usize, 2240), s.marks(&long, 70, 2257)[2]);
    // fewer tokens behind it than a chunk may end in: a block before
    try testing.expectEqual(@as(usize, 2176), s.marks(long[0..2250], 70, 2245)[2]);
    // a short one is cut there, as before
    try testing.expectEqual(@as(usize, 2257), s.marks(&long, 1984, 2257)[2]);
    var in: Session.Inside = .{ .ss = &s, .prompt = &long, .img = null, .fixed = s.marks(&long, 70, 2000) };
    const w = in.want().?;
    try testing.expectEqual(@as(usize, 1024), w.next(w.ctx, 70));
    try testing.expectEqual(@as(usize, 1984), w.next(w.ctx, 1024));
    try testing.expectEqual(@as(usize, 2048), w.next(w.ctx, 1984));
    s.turn = null;
    cache.every = 4;
    // periodic marks at multiples of `every`, short of the end and the first image
    try testing.expectEqual(@as(usize, 4), s.nextMark(&prompt, 0, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 8), s.nextMark(&prompt, 4, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 8, .{ 0, 0, 0 }, null));
    try testing.expectEqual(@as(usize, 0), s.nextMark(&prompt, 0, .{ 0, 0, 0 }, 3));
    try testing.expectEqual(@as(usize, 4), s.nextMark(&prompt, 0, .{ 6, 0, 0 }, null));
}
