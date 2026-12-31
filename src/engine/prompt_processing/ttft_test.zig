//! ZINC_TTFT_PROF's breakdown on the tiny model: the CPU prefill path (backend-neutral,
//! no GPU needed) and the GPU-resident trunk (skipped without one).
const std = @import("std");
const testing = std.testing;
const mz = @import("../models/qwen4/model.zig");
const tiny = @import("../../tests/testdata.zig");
const ttft = @import("ttft.zig");

test "TTFT lookup phase measures the prefix lookup, not prefill" {
    const was = ttft.enabled;
    defer ttft.enabled = was;
    ttft.enabled = true;
    ttft.begin();
    try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    ttft.add(.lookup, ttft.lookupStart());
    try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    try testing.expect(ttft.acc[@backingInt(ttft.Phase.lookup)] < 40 * std.time.ns_per_ms);
}

test "TTFT guards: off, or no clock started, every accumulator stays put" {
    const t = testing;
    const was = ttft.enabled;
    defer ttft.enabled = was;
    // off: begin/ensure/add/addInner/experts/note are all no-ops (a disabled
    // begin does not even clear the previous test's clock, so snapshot first)
    var before = ttft.acc;
    var before_inner = ttft.inner;
    ttft.enabled = false;
    ttft.begin();
    ttft.ensure();
    ttft.add(.parse, ttft.lookupStart());
    ttft.addInner(.attn, 123);
    ttft.experts(2, 3, 100);
    ttft.note(5, 6, 7, "x");
    ttft.report();
    try t.expectEqualSlices(u64, &before, &ttft.acc);
    try t.expectEqualSlices(u64, &before_inner, &ttft.inner);
    // on, then report stops the clock; after that add/addInner stay gated on t0 != 0
    ttft.enabled = true;
    ttft.report();
    before = ttft.acc;
    before_inner = ttft.inner;
    ttft.add(.parse, ttft.now());
    ttft.addInner(.attn, 123);
    ttft.experts(2, 3, 100);
    try t.expectEqualSlices(u64, &before, &ttft.acc);
    try t.expectEqualSlices(u64, &before_inner, &ttft.inner);
}

test "TTFT note: new/chunks accumulate, reused is set only when > 0, path overwritten" {
    const t = testing;
    const was = ttft.enabled;
    defer ttft.enabled = was;
    ttft.enabled = true;
    ttft.begin();
    defer ttft.report();
    ttft.note(3, 0, 2, "first");
    ttft.note(4, 9, 1, "second");
    ttft.note(0, 0, 0, "third");
    const info = ttft.info;
    try t.expectEqual(@as(usize, 7), info.new); // sum of both notes
    try t.expectEqual(@as(usize, 9), info.reused); // the 0s did not clobber it
    try t.expectEqual(@as(usize, 3), info.chunks);
    try t.expectEqualStrings("third", info.path);
}

test "TTFT addProf: saturating deltas, busy 0 without a GPU" {
    const t = testing;
    const was = ttft.enabled;
    defer ttft.enabled = was;
    ttft.enabled = true;
    ttft.begin();
    defer ttft.report();
    const prof = .{ .attn = 100, .gdn = 50, .ple = 0, .hyper = 30, .moe = 80 };
    // every `then` ahead of prof: saturates to 0, nothing wraps
    ttft.addProf(.{ 10, 200, 200, 200, 200, 200 }, prof, 0);
    // then behind prof (and a busy delta): lands exactly
    ttft.addProf(.{ 10, 40, 20, 0, 10, 30 }, prof, 25);
    const got = [_]u64{ 15, 50, 60, 0, 30, 0, 20 }; // gpu_wait, experts, attn, attn_prep, gdn, ple, hyper
    for (std.enums.values(ttft.Inner), got) |p, want| {
        try t.expectEqual(want, ttft.inner[@backingInt(p)]);
    }
}

test "TTFT phases on the tiny model: a short turn, then one that reuses it" {
    const gpa = testing.allocator;
    const gpu = mz.Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try mz.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    var s = try mz.Session.init(gpa, &model, null);
    defer s.deinit();
    s.st.gpu = gpu;
    s.st.trunk = dev;
    s.st.dev = dev;
    const was = ttft.enabled;
    defer ttft.enabled = was;
    ttft.enabled = true;
    var prompt: [30]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast(7 + i * 5);
    for ([_]usize{ 23, 30 }) |n| {
        ttft.begin();
        const out = try s.generate(gpa, prompt[0..n], 3, null, .{});
        gpa.free(out);
    }
    try testing.expectEqual(@as(usize, 23), s.reused_tokens);
}
