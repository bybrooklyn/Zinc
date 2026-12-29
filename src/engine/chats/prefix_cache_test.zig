//! Tests of prefix_cache.zig.
const std = @import("std");
const State = @import("../models/qwen4/state.zig").State;
const Snapshot = @import("snapshot.zig").Snapshot;
const Image = @import("session.zig").Image;
const mem = @import("../memory_planner/mem.zig");
const testdata = @import("../../tests/testdata.zig");
const model_zig = @import("../models/qwen4/model.zig");
const prefix_cache = @import("prefix_cache.zig");
const Kind = prefix_cache.Kind;
const turnMarks = prefix_cache.turnMarks;
const bases = prefix_cache.bases;
const Cache = prefix_cache.Cache;
const bytesOf = prefix_cache.bytesOf;

const testing = std.testing;

test "prefix cache: periodic marks every `every` up to wide_from, every `wide_every` past it, absolute" {
    var c = Cache.init(std.testing.allocator, 1 << 20);
    defer c.deinit();
    c.min_len = 1;
    c.every = 4;
    c.wide_from = 16;
    c.wide_every = 8;
    const want = [_][2]usize{ .{ 0, 4 }, .{ 4, 8 }, .{ 12, 16 }, .{ 15, 16 }, .{ 16, 24 }, .{ 17, 24 }, .{ 24, 32 }, .{ 31, 32 } };
    for (want) |w| try std.testing.expectEqual(w[1], c.nextPeriodic(w[0], 100, null));
    try std.testing.expectEqual(@as(usize, 0), c.nextPeriodic(24, 32, null)); // short of end
    try std.testing.expectEqual(@as(usize, 0), c.nextPeriodic(16, 100, 20)); // past the first image
    // of those, the ones that end a slice: multiples of wide_every
    for ([_][2]usize{ .{ 0, 8 }, .{ 4, 0 }, .{ 2, 8 }, .{ 8, 16 }, .{ 16, 24 }, .{ 96, 0 } }) |w| try std.testing.expectEqual(w[1], c.nextEnd(w[0], 100, null));
    try std.testing.expectEqual(@as(usize, 0), c.nextEnd(0, 7, null)); // the last, at 4: inside the chunk
    try std.testing.expectEqual(@as(usize, 0), c.nextEnd(8, 15, null));
    try std.testing.expectEqual(@as(usize, 0), c.nextEnd(4, 12, null)); // one slice reads it all
    try std.testing.expectEqual(@as(usize, 8), c.nextEnd(4, 13, null));
    try std.testing.expectEqual(@as(usize, 0), c.nextEnd(4, 20, null)); // two slices, not three
    try std.testing.expectEqual(@as(usize, 0), c.nextEnd(12, 20, null)); // and its second
    try std.testing.expectEqual(@as(usize, 8), c.nextEnd(4, 24, null)); // three either way
    try std.testing.expectEqual(@as(usize, 8), c.nextEnd(0, 15, null));
    c.wide_from = 18; // not a multiple of `every`: still a function of the position alone
    try std.testing.expectEqual(@as(usize, 16), c.nextPeriodic(12, 100, null));
    try std.testing.expectEqual(@as(usize, 24), c.nextPeriodic(16, 100, null));
    c.wide_from = 0; // off: `every` throughout
    try std.testing.expectEqual(@as(usize, 20), c.nextPeriodic(16, 100, null));
    c.wide_from = 16;
    c.every = 8; // ZINC_PREFIX_EVERY at or past wide_every: plain `every`
    try std.testing.expectEqual(@as(usize, 24), c.nextPeriodic(17, 100, null));
}

test "prefix cache: a longest proper prefix restores; past the budget unrestored entries go first" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var m = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer m.deinit();
    var toks: [40]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    var st = try State.init(gpa, &m);
    defer st.deinit();
    _ = try m.prefill(&st, toks[0..16], false, null);
    var c = Cache.init(gpa, std.math.maxInt(usize));
    defer c.deinit();
    c.min_len = 8;
    try c.put(&st, toks[0..16]);
    const one = c.held;
    try c.put(&st, toks[0..16]); // held already
    try testing.expectEqual(@as(u64, 1), c.puts);
    _ = try m.prefill(&st, toks[16..24], false, null);
    try c.put(&st, toks[0..24]);
    // shared KV pages count once: the second entry adds less than the first
    try testing.expect(c.held - one < one);
    try testing.expectEqual(@as(usize, 24), c.match(&toks, &.{}).?.len);
    try testing.expectEqual(@as(usize, 16), c.match(toks[0..20], &.{}).?.len);
    try testing.expect(c.match(toks[0..16], &.{}) == null); // not a proper prefix
    var other = toks;
    other[3] +%= 1;
    try testing.expect(c.match(&other, &.{}) == null);
    const img = [_]Image{.{ .start = 20, .h = 1, .w = 1, .emb = &.{}, .hash = 0 }};
    try testing.expectEqual(@as(usize, 16), c.match(&toks, &img).?.len);
    // the restored state continues as the original did
    var a = try State.init(gpa, &m);
    defer a.deinit();
    try c.match(toks[0..30], &.{}).?.snap.restore(&a);
    const want = try gpa.dupe(f32, (try m.prefill(&st, toks[24..30], true, null)).?);
    defer gpa.free(want);
    const got = (try m.prefill(&a, toks[24..30], true, null)).?;
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4);
    // the budget: entries never restored go first (the 16 was, the 24 not), the newest stays
    c.hit(c.match(toks[0..20], &.{}).?);
    _ = try m.prefill(&st, toks[30..36], false, null);
    c.budget = c.held + (c.held - one) / 2; // no room for a third
    try c.put(&st, toks[0..36]);
    try testing.expect(c.held <= c.budget);
    try testing.expectEqual(@as(u64, 1), c.evictions);
    try testing.expectEqual(@as(usize, 36), c.match(&toks, &.{}).?.len);
    try testing.expectEqual(@as(usize, 16), c.match(toks[0..30], &.{}).?.len);
    // pinned (serve's warmed prefix): passed over by eviction, kept by shrinkTo
    try testing.expect(c.pin(toks[0..36]) and !c.pin(toks[0..35]));
    _ = try m.prefill(&st, toks[36..40], false, null);
    try c.put(&st, &toks); // over budget: the restored 16 goes, not the pinned 36
    try testing.expectEqual(@as(u64, 2), c.evictions);
    try testing.expectEqual(@as(usize, 36), c.match(toks[0..38], &.{}).?.len);
    c.shrinkTo(0);
    try testing.expectEqual(@as(usize, 1), c.entries.items.len);
    try testing.expectEqual(Kind.pinned, c.entries.items[0].kind);
}

test "ledger: the prefix cache's notes on kv and states follow held; deinit gives them back" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var m = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer m.deinit();
    var toks: [24]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    var st = try State.init(gpa, &m);
    defer st.deinit();
    const k0 = mem.prefix_kv.get();
    const s0 = mem.prefix_states.get();
    var c = Cache.init(gpa, std.math.maxInt(usize));
    c.min_len = 8;
    _ = try m.prefill(&st, toks[0..16], false, null);
    try c.put(&st, toks[0..16]);
    _ = try m.prefill(&st, toks[16..24], false, null);
    try c.put(&st, &toks);
    try testing.expect(c.copies > 0 and c.held > c.copies);
    try testing.expectEqual(s0 + c.copies, mem.prefix_states.get());
    try testing.expectEqual(k0 + c.held - c.copies, mem.prefix_kv.get());
    c.budget = c.held - 1; // one entry goes
    c.shrinkTo(c.budget);
    try testing.expectEqual(@as(u64, 1), c.evictions);
    try testing.expectEqual(s0 + c.copies, mem.prefix_states.get());
    try testing.expectEqual(k0 + c.held - c.copies, mem.prefix_kv.get());
    c.deinit(); // the other entry, never evicted
    try testing.expectEqual(s0, mem.prefix_states.get());
    try testing.expectEqual(k0, mem.prefix_kv.get());
}

test "prefix cache: a periodic entry over a quarter of the budget is refused before any copy" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var m = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer m.deinit();
    var toks: [16]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    var st = try State.init(gpa, &m);
    defer st.deinit();
    _ = try m.prefill(&st, &toks, false, null);
    var ref = try Snapshot.init(gpa, &st);
    defer ref.deinit();
    try ref.save(&st);
    // no allocation may happen: the refusal comes first (small RAM: past ~7K tokens)
    var none = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var c = Cache.init(none.allocator(), bytesOf(&ref) * 3);
    defer c.deinit();
    c.min_len = 8;
    try testing.expectError(error.TooLarge, c.putKind(&st, &toks, .periodic));
    try testing.expectEqual(@as(u64, 1), c.rejected);
    try testing.expectEqual(@as(usize, 0), none.allocations);
    // a marked entry of that size fits
    c.gpa = gpa;
    try c.putKind(&st, &toks, .marked);
    try testing.expectEqual(bytesOf(&ref), c.held);
}

test "prefix cache: a marked put of tokens a periodic put made first marks the entry" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var m = try model_zig.Model.init(gpa, &ckpt, testdata.config);
    defer m.deinit();
    var toks: [16]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    var st = try State.init(gpa, &m);
    defer st.deinit();
    _ = try m.prefill(&st, &toks, false, null);
    var c = Cache.init(gpa, 1 << 30);
    defer c.deinit();
    c.min_len = 8;
    try c.putKind(&st, &toks, .periodic);
    try testing.expectEqual(Kind.periodic, c.find(&toks).?.kind);
    try c.putKind(&st, &toks, .marked);
    try testing.expectEqual(Kind.marked, c.find(&toks).?.kind);
    // an allocation failure in the length index leaves nothing half published
    var d = Cache.init(gpa, 1 << 30);
    defer d.deinit();
    d.min_len = 8;
    var fa = std.testing.FailingAllocator.init(gpa, .{});
    d.gpa = fa.allocator();
    fa.fail_index = fa.alloc_index + 0;
    var k: usize = 0;
    while (k < 40) : (k += 1) {
        var f2 = std.testing.FailingAllocator.init(gpa, .{ .fail_index = k });
        d.gpa = f2.allocator();
        d.putKind(&st, &toks, .marked) catch {
            try testing.expectEqual(@as(usize, 0), d.entries.items.len);
            try testing.expectEqual(@as(usize, 0), d.by_key.count());
            continue;
        };
        break;
    }
    try testing.expect(k < 40 and d.entries.items.len == 1 and d.lens.items.len == 1);
    d.gpa = gpa;
}

test "prefix cache: turn marks end the first and the leading system turns" {
    const t = 9; // <|im_start|>; 1: system, 2: user
    try testing.expectEqual([2]usize{ 4, 8 }, turnMarks(&.{ t, 1, 5, 6, t, 1, 5, 6, t, 2, 7 }, t));
    try testing.expectEqual([2]usize{ 3, 3 }, turnMarks(&.{ t, 1, 5, t, 2, 7, t, 1 }, t));
    try testing.expectEqual([2]usize{ 0, 0 }, turnMarks(&.{ 1, 5, t, 2 }, t)); // no chat
    try testing.expectEqual([2]usize{ 0, 0 }, turnMarks(&.{ t, 1, 5 }, t));
    // tools, a text for every folder, one of the chat's own
    const own = [_]u32{ t, 1, 5, 6, t, 1, 5, 6, 6, t, 1, 7, t, 2, 7 };
    try testing.expectEqual([2]usize{ 9, 12 }, turnMarks(&own, t));
    try testing.expectEqual([2]usize{ 12, 9 }, bases(&own, t));
    try testing.expectEqual([2]usize{ 8, 0 }, bases(&.{ t, 1, 5, 6, t, 1, 5, 6, t, 2, 7 }, t)); // the tools alone are none
    try testing.expectEqual([2]usize{ 3, 0 }, bases(&.{ t, 1, 5, t, 2, 7 }, t));
    try testing.expectEqual([2]usize{ 0, 0 }, bases(&.{}, t));
}

test {
    _ = @import("../models/qwen4/ckpt_test.zig");
}
