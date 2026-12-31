//! The tier of file pages: what stays, what goes back and when, and the same tokens as without it.
const std = @import("std");
const testing = std.testing;
const mz = @import("../../../models/qwen4/model.zig");
const xtier = @import("../small_ram/xtier.zig");
const xpaged = @import("xpaged.zig");
const filemap = @import("../../../hardware/filemap.zig");
const Fix = @import("../small_ram/xtier_round_test.zig").Fix;

const windows = @import("builtin").os.tag == .windows;

/// Notes which experts are given back, in order.
const Rec = struct {
    var t: *const xtier.Tiers = undefined;
    var got: [64]usize = undefined;
    var n: usize = 0;
    fn give(b: []const u8) void {
        const ne = t.layers[0].gu.len;
        for (t.layers, 0..) |l, li| for (l.gu, 0..) |g, e| if (g.data == b.ptr and n < got.len) {
            got[n] = li * ne + e;
            n += 1;
        };
    }
};

fn paged(f: *Fix, share: u64) !*xpaged.Paged {
    try f.init();
    errdefer f.deinit();
    try xpaged.Paged.attach(f.t, testing.allocator, share);
    f.t.budget.store(share, .release);
    const p = f.t.paged.?;
    Rec.t = f.t;
    Rec.n = 0;
    return p;
}

test "paged tier: the window only grows when it is widened" {
    if (windows or std.c.getenv("ZINC_DEV_WINDOW") != null) return error.SkipZigTest;
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const was = p.cap;
    p.widen(was / 2);
    try testing.expectEqual(was, p.cap);
    p.widen(2 * was);
    try testing.expectEqual(2 * was, p.cap);
}

test "paged tier: the longest unused goes back first, the tier's own never" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    const one = t.expert_bytes[0];
    p.give = Rec.give;
    for (0..3) |i| try testing.expect(p.touch(i, t.expert_bytes[i])); // to be read
    try testing.expect(!p.touch(1, one)); // again: counted once, and in memory
    try testing.expectEqual(3 * one, p.cold.load(.monotonic));
    p.cap = 2 * one;
    try testing.expect(p.over());
    xpaged.sweep(t, p, p.cap);
    try testing.expectEqualSlices(usize, &.{0}, Rec.got[0..Rec.n]);
    try testing.expect(!p.over());
    _ = p.touch(1, one); // used since the hand passed: 2 goes before it
    _ = p.touch(3, t.expert_bytes[3]);
    xpaged.sweep(t, p, p.cap);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, Rec.got[0..Rec.n]);
    // 1 joins the tier: out of the window, and a late touch does not send it back
    try testing.expect(xpaged.apply(t, p, 1, true));
    try testing.expectEqual(t.expert_bytes[3], p.cold.load(.monotonic));
    _ = p.touch(1, one);
    xpaged.sweep(t, p, 0);
    try testing.expectEqualSlices(usize, &.{ 0, 2, 3 }, Rec.got[0..Rec.n]);
    try testing.expectEqual(@as(u64, 0), p.cold.load(.monotonic));
    // it leaves the tier: its pages go at once
    try testing.expect(xpaged.apply(t, p, 1, false));
    try testing.expectEqualSlices(usize, &.{ 0, 2, 3, 1 }, Rec.got[0..Rec.n]);
    try testing.expectEqual(@as(u64, 0), t.resident.load(.acquire));
}

test "paged tier: the kernel is asked for an expert when it comes from the file, not at every use" {
    if (windows) return error.SkipZigTest;
    const Asked = struct {
        var n: usize = 0;
        fn f(_: []const u8) void {
            n += 1;
        }
    };
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    p.give = Rec.give;
    t.willneed = true;
    t.willneed_shards = &@as([64]bool, @splat(true));
    t.advise_hook = Asked.f;
    defer t.advise_hook = null;
    Asked.n = 0;
    for (0..3) |_| t.note(t.layers[0], &.{ 1, 2 });
    t.notePrefill(t.layers[0], 2, 1);
    try testing.expectEqual(@as(usize, 2 * 4), Asked.n); // (four pieces an expert)
    p.cap = 0;
    xpaged.sweep(t, p, 0); // given back: the next use reads it again
    t.notePrefill(t.layers[0], 2, 1);
    try testing.expectEqual(@as(usize, 3 * 4), Asked.n);
    // into the tier: from its use nothing is to be read; without one (last session's), once
    _ = xpaged.apply(t, p, 2, true);
    _ = xpaged.apply(t, p, 3, true);
    for (0..2) |_| t.note(t.layers[0], &.{ 2, 3 });
    try testing.expectEqual(@as(usize, 4 * 4), Asked.n);
}

test "paged tier: what is about to be used is read by other threads, once, and is in memory then" {
    if (windows) return error.SkipZigTest;
    const xahead = @import("../small_ram/xahead.zig");
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    t.willneed = true;
    t.willneed_shards = &@as([64]bool, @splat(true));
    t.ahead = xahead.Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
    p.give = Rec.give;
    const done = struct {
        fn wait(a: *xahead.Ahead, bytes: u64) !void {
            for (0..10_000) |_| {
                if (a.read.load(.monotonic) >= bytes) break;
                std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
            }
            try testing.expectEqual(bytes, a.read.load(.monotonic));
        }
    }.wait;
    var size: u64 = 0; // an expert's bytes, all four pieces
    var rs: [4][]const u8 = undefined;
    _ = @import("../prefetch.zig").ranges(t.layers[1], &.{2}, &rs);
    for (rs) |r| size += r.len;
    for (0..3) |_| t.note(t.layers[1], &.{ 2, 5 });
    try done(t.ahead.?, 2 * size);
    for (rs) |r| if (filemap.inMemory(testing.allocator, r)) |k| try testing.expect(k * std.heap.pageSize() >= r.len);
    // a long piece of a prompt: the layer's others, not those two again nor the tier's own
    _ = xpaged.apply(t, p, t.layers[0].gu.len + 5, true);
    t.soon(t.layers[1]);
    try done(t.ahead.?, t.layers[0].gu.len * size);
    for (0..2) |_| t.soon(t.layers[1]);
    t.note(t.layers[0], &.{1});
    try done(t.ahead.?, (t.layers[0].gu.len + 1) * size);
    // the tier's own at a start: those that nothing has read yet
    _ = xpaged.apply(t, p, 7, true);
    t.ahead.?.fillFrom(try testing.allocator.dupe(u32, &.{ 7, @intCast(t.layers[0].gu.len + 5), 6 }));
    try done(t.ahead.?, (t.layers[0].gu.len + 2) * size);
    t.note(t.layers[0], &.{7});
    try testing.expectEqual((t.layers[0].gu.len + 2) * size, t.ahead.?.read.load(.monotonic));
}

test "paged tier: the next layer is read ahead only when asked for, and only where two layers fit the window" {
    if (windows) return error.SkipZigTest;
    const next = @import("../../../pf_next.zig");
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    t.ahead = @import("../small_ram/xahead.zig").Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
    xtier.current = t;
    defer xtier.current = null;
    const l = f.model.layers[1].moe.bp.?;
    var bytes: u64 = 0;
    for (t.expert_bytes[l.gu.len..][0..l.gu.len]) |b| bytes += b;
    defer next.forced = null;
    next.forced = false;
    next.ask(l, 1000, 4);
    next.forced = true;
    next.ask(l, 1, 4); // too short a piece to use the whole layer
    const was = p.cap;
    p.cap = bytes; // two of them do not fit
    next.ask(l, 1000, 4);
    try testing.expectEqual(@as(u64, 0), p.cold.load(.monotonic));
    p.cap = was;
    next.ask(l, 1000, 4);
    try testing.expectEqual(bytes, p.cold.load(.monotonic));
    for (0..10_000) |_| {
        if (t.ahead.?.read.load(.monotonic) >= bytes) break;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expectEqual(bytes, t.ahead.?.read.load(.monotonic));
}

test "paged tier: a prompt's experts are taken in memory first, and the result is the same" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    const pool = try @import("../../../hardware/cpu/pool.zig").Pool.create(testing.allocator, testing.io, 3);
    defer pool.destroy();
    const prompt = [_]u32{ 3, 9, 4, 1, 7, 2, 8, 5, 6, 11, 3, 12, 9, 4 };
    var out: [2][]f32 = undefined;
    for (&out) |*o| o.* = try testing.allocator.alloc(f32, prompt.len * f.model.cfg.vocab_size);
    defer for (out) |o| testing.allocator.free(o);
    for (&out, 0..) |o, round| {
        xtier.current = if (round == 0) null else t;
        defer xtier.current = null;
        if (round == 1) {
            t.ahead = @import("../small_ram/xahead.zig").Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
            _ = xpaged.apply(t, p, 5, true);
            // as the layers' work lists: those with work, 5 first
            const start = [_]u32{ 0, 0, 2, 2, 3, 3, 4 } ++ @as([58]u32, @splat(4));
            var buf: [1024]u16 = undefined;
            const got = xtier.inOrder(t.layers[0], start[0 .. t.layers[0].gu.len + 1], &buf).?;
            try testing.expectEqualSlices(u16, &.{ 5, 1, 3 }, got);
        }
        var st = try mz.State.init(testing.allocator, &f.model);
        defer st.deinit();
        st.pool = pool;
        try @import("../../../prompt_processing/prefill.zig").run(&f.model, &st, &prompt, 9, o, null, null);
    }
    try testing.expectEqualSlices(f32, out[0], out[1]);
}

test "paged tier: a window that is always over its size does not keep the tier from changing" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    p.give = struct {
        fn give(_: []const u8) void {}
    }.give;
    t.hyst = 0;
    p.cap = 1;
    const ne = t.layers[0].gu.len;
    for (0..2) |i| _ = xpaged.apply(t, p, i, true); // full, with what nobody asks for
    p.share.store(2 * t.expert_bytes[0], .release);
    xtier.current = t;
    defer xtier.current = null;
    xtier.startDriver(100);
    defer xtier.stopDriver();
    var i: usize = 0;
    while (i < 4000 and !(@atomicLoad(bool, &t.hot[ne - 1], .monotonic) and @atomicLoad(bool, &t.hot[ne - 2], .monotonic))) : (i += 1) {
        t.note(t.layers[0], &.{ @intCast(ne - 1), @intCast(ne - 2), @intCast(2 + i % (ne - 4)) });
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(i < 4000);
}

test "paged tier: its budget follows what other programs leave, and idle stays idle" {
    if (windows) return error.SkipZigTest;
    const Now = struct {
        var room: u64 = 0; // with the first window
        var first: u64 = 0;
        fn f(share: u64, win: u64) u64 {
            return @min(share, room -| (win -| first));
        }
    };
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    const one = t.expert_bytes[0];
    p.give = Rec.give;
    p.room = Now.f;
    p.cap = one;
    Now.first = one;
    Now.room = 6 * one;
    t.setBudget(4 * one);
    for (0..8) |i| {
        f.route(i, @intCast(20 - i));
        _ = p.touch(i, one);
    }
    xpaged.tick(t, p, true);
    try testing.expectEqual(@as(usize, 4), f.nhot()); // the share, not all that is free
    try testing.expect(t.hot[0] and t.hot[3] and !t.hot[4]);
    try testing.expect(p.cold.load(.monotonic) <= p.cap); // the rest went back
    Now.room = 2 * one; // another program takes memory: the coldest of the tier go
    xpaged.tick(t, p, true);
    try testing.expectEqual(@as(usize, 2), f.nhot());
    try testing.expect(t.hot[0] and t.hot[1]);
    Now.room = 6 * one; // it is free again
    xpaged.tick(t, p, true);
    try testing.expectEqual(@as(usize, 4), f.nhot());
    if (std.c.getenv("ZINC_DEV_WINDOW") == null) {
        Now.room = 4 * one; // enough, until the window takes two more
        xpaged.tick(t, p, true);
        try testing.expectEqual(@as(usize, 4), f.nhot());
        p.widen(3 * one);
        xpaged.tick(t, p, true);
        try testing.expectEqual(@as(usize, 2), f.nhot());
    }
    t.setBudget(0); // idle release and pause
    xpaged.tick(t, p, true);
    try testing.expectEqual(@as(usize, 0), f.nhot());
    try testing.expectEqual(@as(u64, 0), t.budget.load(.acquire));
}

test "paged tier: tokens as without it, and what it gave back is out of memory" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    const p = try paged(&f, 0);
    defer f.deinit();
    const t = f.t;
    var pb: [160]u8 = undefined; // on the disk, or no page of it can be dropped
    const fd = std.c.open(try std.fmt.bufPrintSentinel(&pb, ".zig-cache/tmp/{s}/x.q4x", .{f.tmp.sub_path}, 0), .{ .ACCMODE = .RDONLY });
    try testing.expect(fd >= 0);
    _ = std.c.fsync(fd);
    _ = std.c.close(fd);
    xtier.current = null;
    var want: [12]u32 = undefined;
    try greedy(&f.model, &want, null);
    xtier.current = t;
    defer xtier.current = null;
    t.ahead = @import("../small_ram/xahead.zig").Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
    p.cap = 2 * t.expert_bytes[0];
    t.setBudget(t.total / 3);
    var got: [12]u32 = undefined;
    try greedy(&f.model, &got, p);
    try testing.expectEqualSlices(u32, &want, &got);
    try testing.expect(f.nhot() > 0 and t.drops + t.moves > 0);
    try testing.expect(t.resident.load(.acquire) <= t.total / 3);
    t.setBudget(0);
    const left = filemap.inMemory(testing.allocator, t.span) orelse return;
    try testing.expect(left * 4 < t.span.len / std.heap.pageSize());
    try greedy(&f.model, &got, p);
    try testing.expectEqualSlices(u32, &want, &got);
}

/// Greedy tokens; with a tier, the driver's tick after each.
fn greedy(m: *const mz.Model, out: []u32, p: ?*xpaged.Paged) !void {
    var st = try mz.State.init(testing.allocator, m);
    defer st.deinit();
    var tok: u32 = 7;
    for (out) |*o| {
        tok = @intCast(std.mem.indexOfMax(f32, (try m.step(&st, tok, true)).?));
        o.* = tok;
        if (p) |x| {
            xpaged.tick(xtier.current.?, x, true);
            try testing.expect(!x.over());
        }
    }
}

test "paged tier: beside a long prompt what written tokens used keeps its say (ZINC_WARM_WRITE)" {
    if (windows) return error.SkipZigTest;
    const keep = @import("../small_ram/xtier_keep.zig");
    defer keep.warm_test = null;
    for ([_]f32{ 0, 1 }) |k| {
        keep.warm_test = k;
        var f: Fix = undefined;
        _ = try paged(&f, 0);
        defer f.deinit();
        const t = f.t;
        t.long = try std.heap.page_allocator.alloc(f32, t.score.len); // (the tier frees it)
        @memset(t.long, 0);
        t.long[1] = 8; // written tokens used expert 1
        for (0..100) |_| t.notePrefill(t.layers[0], 2, 1); // the prompt uses expert 2
        t.fold();
        try testing.expectApproxEqAbs(@as(f32, 10), t.score[2], 0.01);
        try testing.expectApproxEqAbs(10 * k, t.score[1], 0.01);
    }
}
