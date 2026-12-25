//! Slots of our own: the same tokens as from the file, who comes and goes, and memory that is given back.
const std = @import("std");
const testing = std.testing;
const mz = @import("model.zig");
const xtier = @import("xtier.zig");
const xpaged = @import("xpaged.zig");
const xown = @import("xown.zig");
const xahead = @import("xahead.zig");
const prefetch = @import("prefetch.zig");
const Fix = @import("xtier_round_test.zig").Fix;
const windows = @import("builtin").os.tag == .windows;

pub const Slotted = struct { // (xown_gpu_test.zig too)
    f: Fix,
    o: *xown.Own,

    pub fn init(s: *Slotted) !void {
        try s.f.init();
        errdefer s.f.deinit();
        const t = s.f.t;
        try xpaged.Paged.attach(t, testing.allocator, 0);
        t.ahead = xahead.Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
        s.o = try xown.Own.attach(t, testing.allocator, s.f.model.cfg.top_k);
    }

    pub fn deinit(s: *Slotted) void {
        const t = s.f.t;
        t.destroy(testing.allocator); // (before the file is unmapped)
        s.f.model.deinit();
        s.f.ck.deinit();
        s.f.tmp.cleanup();
        s.f.arena.deinit();
    }

    /// All that were sent for are read.
    pub fn settle(s: *Slotted) !void {
        for (0..10_000) |_| {
            for (s.o.state) |*x| {
                if (x.load(.acquire) == .filling) break;
            } else return;
            std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.NeverFilled;
    }

    /// A token that uses `sel` of layer 0, and nothing else.
    fn token(s: *Slotted, sel: []const u32) !void {
        s.o.passed();
        if (s.o.grace > 0) s.o.note(0, sel) else s.f.t.note(s.f.model.layers[0].moe.bp.?, sel);
        s.o.done();
        try s.settle();
    }
};

test "slots: an expert that is used gets one with the file's bytes, and the model reads it there" {
    if (windows) return error.SkipZigTest;
    var s: Slotted = undefined;
    try s.init();
    defer s.deinit();
    const t = s.f.t;
    const l = s.f.model.layers[0].moe.bp.?;
    const from = t.layers[0].gu[3].data;
    try testing.expectEqual(from, l.gu[3].data);
    try testing.expect(!s.o.budget(s.o.chunkBytes())); // one chunk holds all of this model
    for (0..3) |_| try s.token(&.{ 3, 5 });
    const at = s.o.slot_of[3].load(.acquire);
    try testing.expect(at >= 0 and t.hot[3] and t.hot[5] and !t.hot[4]);
    try testing.expectEqual(s.o.slot(@intCast(at)).ptr, l.gu[3].data);
    var want: [4][]const u8 = undefined;
    var got: [4][]const u8 = undefined;
    _ = prefetch.ranges(t.layers[0], &.{3}, &want);
    _ = prefetch.ranges(l, &.{3}, &got);
    for (want, got) |w, g| {
        try testing.expect(w.ptr != g.ptr);
        try testing.expectEqualSlices(u8, w, g);
    }
    // a pause: no step runs, all of it is given back, and the model reads the file again
    var gone: usize = 0;
    s.o.dropChunk = .{ .ctx = @ptrCast(&gone), .f = struct {
        fn f(ctx: *anyopaque, i: usize) void {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += i + 1;
        }
    }.f };
    t.setBudget(0);
    s.o.dropChunk = null;
    try testing.expectEqual(@as(usize, 1), gone); // chunk 0, once
    try testing.expectEqual(@as(usize, 0), s.o.ready.load(.acquire));
    try testing.expectEqual(from, l.gu[3].data);
    try testing.expect(!t.hot[3] and s.o.slot_of[3].load(.acquire) == -1);
    try testing.expectEqual(@as(u64, 0), t.resident.load(.acquire));
    // while a step runs the memory stays until the next one; without one it goes at once
    t.setBudget(s.o.chunkBytes());
    s.o.passed();
    _ = s.o.budget(0);
    try testing.expectEqual(@as(usize, 1), s.o.ready.load(.acquire));
    s.o.done();
    _ = s.o.budget(0);
    try testing.expectEqual(@as(usize, 0), s.o.ready.load(.acquire));
    // and back: who was there comes in without being used
    t.setBudget(s.o.chunkBytes());
    try s.settle();
    s.o.passed();
    s.o.done();
    try testing.expect(t.hot[3] and t.hot[5]);
}

test "slots: full, the least wanted goes for one with a clear lead, and its slot rests while Metal may read it" {
    if (windows) return error.SkipZigTest;
    for ([_]u64{ 0, 2 }) |grace| {
        var s: Slotted = undefined;
        try s.init();
        defer s.deinit();
        const t = s.f.t;
        _ = s.o.budget(s.o.chunkBytes());
        s.o.grace = grace;
        s.o.owner = s.o.owner[0..2]; // two slots
        defer s.o.owner = s.o.owner.ptr[0..xown.slots_per_chunk];
        for (0..4) |_| try s.token(&.{ 1, 2 });
        try s.token(&.{1});
        try testing.expect(t.hot[1] and t.hot[2]);
        const two = s.o.slot_of[2].load(.acquire);
        // seen once: no lead yet
        try s.token(&.{6});
        try s.token(&.{1});
        try testing.expect(t.hot[1] and t.hot[2] and !t.hot[6]);
        var left: u64 = 0;
        for (0..12) |_| {
            try s.token(&.{ 1, 6 });
            if (left == 0 and !t.hot[2]) left = s.o.token;
            if (t.hot[6]) break;
        }
        try testing.expect(t.hot[1] and !t.hot[2] and t.hot[6]);
        try testing.expectEqual(two, s.o.slot_of[6].load(.acquire));
        try testing.expect(grace == 0 or s.o.token > left + grace);
    }
}

test "slots: tokens as from the file, while experts come and go" {
    if (windows) return error.SkipZigTest;
    var s: Slotted = undefined;
    try s.init();
    defer s.deinit();
    const t = s.f.t;
    var want: [24]u32 = undefined;
    try greedy(&s.f.model, &want);
    xtier.current = t;
    defer xtier.current = null;
    _ = s.o.budget(s.o.chunkBytes());
    s.o.owner = s.o.owner[0 .. t.hot.len / 3];
    defer s.o.owner = s.o.owner.ptr[0..xown.slots_per_chunk];
    for (0..2) |_| {
        var got: [24]u32 = undefined;
        try greedy(&s.f.model, &got);
        try testing.expectEqualSlices(u32, &want, &got);
    }
    try testing.expect(s.o.filled.load(.monotonic) > 0 and std.mem.count(bool, t.hot, &.{true}) > 0);
    try testing.expectEqual(@as(u32, 0), s.o.busy.load(.monotonic));
}

/// A prompt, and greedy tokens behind it.
fn greedy(m: *const mz.Model, out: []u32) !void {
    var st = try mz.State.init(testing.allocator, m);
    defer st.deinit();
    const prompt = [_]u32{ 3, 9, 4, 1, 7, 2, 8, 5, 6 };
    try @import("prefill.zig").run(m, &st, &prompt, 4, null, null, null);
    var tok: u32 = 7;
    for (out) |*o| {
        tok = @intCast(std.mem.indexOfMax(f32, (try m.step(&st, tok, true)).?));
        o.* = tok;
    }
}
