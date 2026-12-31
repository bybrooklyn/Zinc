//! A restart point saved inside a chunk is the state a prefill that stopped there leaves.
const std = @import("std");
const testing = std.testing;
const Gpu = @import("../hardware/gpu.zig").Gpu;
const mz = @import("../models/qwen4/model.zig");
const tiny = @import("../../tests/testdata.zig");
const Snapshot = @import("../chats/snapshot.zig").Snapshot;
const Want = @import("pf_marks.zig").Want;

/// Wants `at` (ascending) and keeps what it is given.
const Keep = struct {
    at: []const usize,
    got: std.ArrayList(Snapshot) = .empty,

    fn want(k: *Keep) Want {
        return .{ .ctx = k, .next = next, .put = put };
    }

    fn next(p: *anyopaque, from: usize) usize {
        const k: *Keep = @ptrCast(@alignCast(p));
        for (k.at) |a| if (a > from) return a;
        return 0;
    }

    fn put(p: *anyopaque, snap: Snapshot) void {
        const k: *Keep = @ptrCast(@alignCast(p));
        k.got.append(testing.allocator, snap) catch unreachable;
    }

    fn deinit(k: *Keep) void {
        for (k.got.items) |*s| s.deinit();
        k.got.deinit(testing.allocator);
    }
};

fn near(want: []const f32, got: []const f32, tol: f32) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, y| try testing.expectApproxEqAbs(x, y, tol * (1 + @abs(x)));
}

/// `got` against a snapshot of a prefill that stopped at the same place.
fn same(want: *const Snapshot, got: *const Snapshot, tol: f32) !void {
    try testing.expectEqual(want.pos, got.pos);
    try testing.expectEqual(want.codec, got.codec);
    try testing.expect(got.intact());
    for (want.layers, got.layers) |a, b| {
        try near(a.gdn_s, b.gdn_s, tol);
        try near(a.gdn_hist, b.gdn_hist, tol);
        try testing.expectEqual(a.tail_n, b.tail_n);
        try near(a.tail, b.tail, 0);
        try testing.expectEqualSlices(u32, a.ple_hist, b.ple_hist);
        try testing.expectEqual(a.ple_next, b.ple_next);
        if (a.kv) |ka| for (ka, b.kv.?) |ra, rb| try testing.expectEqual(ra.len, rb.len);
        if (a.ple_ring.len > 0) try near(a.ple_ring, b.ple_ring, tol);
    }
}

const Tiny = struct {
    ckpt: mz.Checkpoint,
    model: mz.Model,

    fn init(t: *Tiny) !void {
        t.ckpt = mz.Checkpoint.init(testing.allocator);
        errdefer t.ckpt.deinit();
        try t.ckpt.addSafetensors(tiny.model);
        t.model = try mz.Model.init(testing.allocator, &t.ckpt, tiny.config);
    }

    fn deinit(t: *Tiny) void {
        t.model.deinit();
        t.ckpt.deinit();
    }

    fn tokens(t: *const Tiny, out: []u32) void {
        var prng = std.Random.DefaultPrng.init(9);
        for (out) |*x| x.* = prng.random().uintLessThan(u32, @intCast(t.model.cfg.vocab_size));
    }
};

/// Prefill toks[from..] (after the ones before it) with points at `at`, then check each against a prefill that stopped there and
/// that the rest of the prompt read from it ends in the same logits.
fn check(t: *Tiny, gpu: ?*Gpu, dev: ?*mz.devstep.Dev, chunk: usize, toks: []const u32, from: usize, at: []const usize, tol: f32) !void {
    const gpa = testing.allocator;
    var k: Keep = .{ .at = at };
    defer k.deinit();
    var st = try mz.State.init(gpa, &t.model);
    defer st.deinit();
    st.gpu = gpu;
    st.trunk = dev;
    st.prefill_chunk = chunk;
    if (from > 0) _ = try t.model.prefill(&st, toks[0..from], false, null);
    st.pf_want = k.want();
    const whole = try gpa.dupe(f32, (try t.model.prefill(&st, toks[from..], true, null)).?);
    defer gpa.free(whole);
    st.pf_want = null;
    try testing.expectEqual(at.len, k.got.items.len);
    for (at, k.got.items) |m, *got| {
        var cut = try mz.State.init(gpa, &t.model);
        defer cut.deinit();
        cut.gpu = gpu;
        cut.trunk = dev;
        cut.prefill_chunk = chunk;
        _ = try t.model.prefill(&cut, toks[0..m], false, null);
        var want = try Snapshot.init(gpa, &cut);
        defer want.deinit();
        try want.save(&cut);
        try same(&want, got, tol);
        // the live state goes back to the point (its later rows dropped) and reads on
        try got.restore(&st);
        const after = (try t.model.prefill(&st, toks[m..], true, null)).?;
        try near(whole, after, tol);
    }
}

test "restart points inside a chunk, host prefill: the state of a prefill cut there" {
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    const g = t.model.cfg.idx_group;
    var toks: [200]u32 = undefined;
    t.tokens(&toks);
    for ([_]usize{ 0, g - 1 }) |from| try check(&t, null, null, 512, &toks, from, &.{ g, 8 * g, 24 * g }, 2e-3);
}

test "restart points inside a chunk, GPU prefill: the state of a prefill cut there" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var t: Tiny = undefined;
    try t.init();
    defer t.deinit();
    _ = try mz.offload.upload(gpu, &t.model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(testing.allocator, gpu, &t.model);
    defer dev.deinit();
    const pd = @import("prefill_dev.zig");
    defer pd.pin = null;
    const g = t.model.cfg.idx_group;
    const toks = try testing.allocator.alloc(u32, 2600);
    defer testing.allocator.free(toks);
    t.tokens(toks);
    // from g - 1 the first is one token in: nearer the start than the PLE ring is long
    const at = [_]usize{ g, 512 / g * g, 1024 / g * g, 2048 / g * g };
    for ([_]usize{ 1024, 4096 }) |chunk| {
        pd.pin = chunk;
        for ([_]usize{ 0, g - 1 }) |from| try check(&t, gpu, dev, chunk, toks, from, &at, 2e-3);
    }
    try testing.expect(!gpu.failed);
}
