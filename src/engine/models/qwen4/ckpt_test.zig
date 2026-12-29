//! Prefill checkpoints on the tiny model: an edit resumes from the nearest checkpoint with
//! the cold run's reply, another session's prompt finds them by content, evicted ones spill
//! to disk and come back with identical logits, and the budget holds.
const std = @import("std");
const testing = std.testing;
const model_zig = @import("model.zig");
const pc = @import("../../chats/prefix_cache.zig");
const Cache = pc.Cache;
const Store = @import("../../chats/conv_store.zig").Store;

const T = struct {
    ckpt: model_zig.Checkpoint,
    model: model_zig.Model,
    tmp: testing.TmpDir,
    dir: []u8,

    fn init(t: *T) !void {
        t.ckpt = model_zig.Checkpoint.init(testing.allocator);
        try t.ckpt.addSafetensors(model_zig.testdata.model);
        t.model = try model_zig.Model.init(testing.allocator, &t.ckpt, model_zig.testdata.config);
        t.tmp = testing.tmpDir(.{});
        t.dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{t.tmp.sub_path});
    }
    fn deinit(t: *T) void {
        testing.allocator.free(t.dir);
        t.tmp.cleanup();
        t.model.deinit();
        t.ckpt.deinit();
    }
    fn store(t: *T) Store {
        return Store.init(testing.io, testing.allocator, t.dir, 7, 1 << 40);
    }
};

fn prompt(edit: ?usize) [100]u32 {
    var p: [100]u32 = undefined;
    for (&p, 0..) |*x, i| x.* = @intCast((i * 37 + 5) % 250);
    if (edit) |e| p[e] = 249;
    return p;
}

fn session(t: *T, c: *Cache) !model_zig.Session {
    var s = try model_zig.Session.init(testing.allocator, &t.model, null);
    s.prefixes = c;
    return s;
}

fn cache(every: usize) Cache {
    var c = Cache.init(testing.allocator, std.math.maxInt(usize));
    c.every = every;
    c.min_len = 8;
    return c;
}

test "checkpoints: an edit in the middle resumes from the nearest one with the cold run's reply" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const base = prompt(null);
    const edited = prompt(50);
    var c = cache(16);
    defer c.deinit();
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, &base, 6, null, .{}));
    try testing.expect(c.entries.items.len >= 5); // 16, 32, 48, 64, 80, 96
    // another session: the edit is at 50, the nearest checkpoint at or before it is 48
    var b = try session(&t, &c);
    defer b.deinit();
    const got = try b.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 48), b.reused_tokens);
    try testing.expectEqual(pc.Source.shared, b.reuse_src.?);
    // the cold run, same checkpoint cadence
    var cold_c = cache(16);
    defer cold_c.deinit();
    var d = try session(&t, &cold_c);
    defer d.deinit();
    const want = try d.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(want);
    try testing.expectEqual(@as(usize, 0), d.reused_tokens);
    try testing.expectEqualSlices(u32, want, got);
    // and with no cache at all
    var plain = try model_zig.Session.init(testing.allocator, &t.model, null);
    defer plain.deinit();
    const none = try plain.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(none);
    try testing.expectEqualSlices(u32, want, none);
}

test "checkpoints: past wide_from the marks are wider; an edit there resumes from the nearest with the cold run's reply" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const base = prompt(null);
    const edited = prompt(70);
    var c = cache(8);
    defer c.deinit();
    c.wide_from = 32;
    c.wide_every = 32;
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, &base, 6, null, .{}));
    // 8, 16, 24, 32, then 64 and 96: no entry at 40, 48 or 56
    for (c.entries.items) |e| try testing.expect(!(e.tokens.len > 32 and e.tokens.len < 96 and e.tokens.len != 64));
    var b = try session(&t, &c);
    defer b.deinit();
    const got = try b.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 64), b.reused_tokens);
    var cold_c = cache(8);
    defer cold_c.deinit();
    cold_c.wide_from = 32;
    cold_c.wide_every = 32;
    var d = try session(&t, &cold_c);
    defer d.deinit();
    const want = try d.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(want);
    try testing.expectEqual(@as(usize, 0), d.reused_tokens);
    try testing.expectEqualSlices(u32, want, got);
    var plain = try model_zig.Session.init(testing.allocator, &t.model, null);
    defer plain.deinit();
    const none = try plain.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(none);
    try testing.expectEqualSlices(u32, want, none);
}

test "checkpoints: a prompt finds another session's prefix by content, longest first" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var c = cache(32);
    defer c.deinit();
    const base = prompt(null);
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, base[0..70], 3, null, .{}));
    var b = try session(&t, &c);
    defer b.deinit();
    testing.allocator.free(try b.generate(testing.allocator, &base, 3, null, .{}));
    try testing.expectEqual(@as(usize, 64), b.reused_tokens);
    try testing.expectEqual(@as(u64, 1), c.reuse_hits[@backingInt(pc.Source.shared)]);
    try testing.expectEqual(@as(u64, 64), c.reuse_tokens[@backingInt(pc.Source.shared)]);
    // a different first token matches nothing
    var other = base;
    other[0] +%= 1;
    try testing.expect(c.match(&other, &.{}) == null);
}

test "checkpoints: eviction takes unrestored periodic entries, then marked, then restored" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var c = cache(0);
    defer c.deinit();
    const base = prompt(null);
    var st = try model_zig.State.init(testing.allocator, &t.model);
    defer st.deinit();
    _ = try t.model.prefill(&st, base[0..16], false, null);
    try c.putKind(&st, base[0..16], .periodic);
    _ = try t.model.prefill(&st, base[16..32], false, null);
    try c.putKind(&st, base[0..32], .marked);
    _ = try t.model.prefill(&st, base[32..48], false, null);
    try c.putKind(&st, base[0..48], .periodic);
    c.hit(c.match(base[0..40], &.{}).?); // the 32 was restored
    _ = try t.model.prefill(&st, base[48..64], false, null);
    // room for the entries but one: the newest stays, the periodic 16 and 48 go first
    c.budget = c.held;
    try c.putKind(&st, base[0..64], .marked);
    try testing.expect(c.held <= c.budget);
    try testing.expect(c.evictions >= 1);
    var has: [4]bool = @splat(false);
    for (c.entries.items) |e| has[e.len / 16 - 1] = true;
    try testing.expect(!has[0]); // 16: periodic, unrestored
    try testing.expect(has[1]); // 32: restored
    try testing.expect(has[3]); // 64: just made
}

test "checkpoints: a long prompt's points stay past a quarter of the budget, never at a system prompt's cost" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var c = cache(0);
    defer c.deinit();
    var toks: [2560]u32 = undefined;
    for (&toks, 0..) |*x, i| x.* = @intCast((i * 37 + i / 7) % 250);
    var st = try model_zig.State.init(testing.allocator, &t.model);
    defer st.deinit();
    const sys = prompt(null);
    _ = try t.model.prefill(&st, sys[0..64], false, null);
    try c.putKind(&st, sys[0..64], .marked);
    const mark = c.held; // a page of each table and the copies: what 256 tokens more take too
    c.budget = 12 * mark;
    st.reset(&t.model);
    const Put = struct {
        fn at(m: *const model_zig.Model, x: *model_zig.State, k: *pc.Cache, all: []const u32, n: usize) !void {
            _ = try m.prefill(x, all[x.pos..n], false, null);
            try k.putKind(x, all[0..n], .periodic);
        }
    };
    for (1..9) |i| try Put.at(&t.model, &st, &c, &toks, i * 256);
    // the last holds eight pages of each table, over a quarter of the budget, and adds one
    try testing.expectEqual(@as(u64, 0), c.rejected);
    try testing.expectEqual(@as(usize, 9), c.entries.items.len);
    try testing.expectEqual(@as(usize, 2048), c.match(&toks, &.{}).?.len);
    // a byte short for the next: a shorter point goes for it, the system prompt does not
    c.budget = c.held + mark - 1;
    try Put.at(&t.model, &st, &c, &toks, 2304 - 200);
    try testing.expect(c.held <= c.budget);
    try testing.expectEqual(@as(usize, 9), c.entries.items.len);
    try testing.expectEqual(@as(usize, 2304 - 200), c.match(&toks, &.{}).?.len);
    try testing.expect(c.match(&(sys[0..65].*), &.{}) != null);
    // not even with all of them gone: it is dropped, they stay
    const n = c.entries.items.len;
    c.budget = c.held;
    _ = try t.model.prefill(&st, toks[st.pos..2560], false, null);
    try c.putKind(&st, &toks, .periodic);
    try testing.expectEqual(@as(u64, 1), c.rejected);
    try testing.expectEqual(n, c.entries.items.len);
    try testing.expectEqual(@as(usize, 2304 - 200), c.match(&(toks ++ .{1}), &.{}).?.len);
}

test "checkpoints: an evicted entry spills to disk and reloads with identical logits" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var store = t.store();
    var c = cache(0);
    defer c.deinit();
    c.spill = &store;
    const base = prompt(null);
    var st = try model_zig.State.init(testing.allocator, &t.model);
    defer st.deinit();
    _ = try t.model.prefill(&st, base[0..48], false, null);
    try c.put(&st, base[0..48]);
    try testing.expect(c.held > 0);
    c.shrinkTo(0);
    try testing.expectEqual(@as(usize, 0), c.held);
    try testing.expectEqual(@as(usize, 0), c.entries.items.len);
    try testing.expectEqual(@as(u64, 1), c.spilled);
    const want = try testing.allocator.dupe(f32, (try t.model.prefill(&st, base[48..], true, null)).?);
    defer testing.allocator.free(want);
    // from the file
    var b = try model_zig.State.init(testing.allocator, &t.model);
    defer b.deinit();
    const e = store.match(&base, b.kv_codec) orelse return error.NoMatch;
    try testing.expectEqual(@as(u64, 48), e.n);
    try testing.expectEqual(@as(?usize, 48), store.load(&b, &base, e));
    const got = (try t.model.prefill(&b, base[48..], true, null)).?;
    try testing.expectEqualSlices(f32, want, got);
    // a disk too slow to beat prefill is not written to
    c.cost.disk_bps = 1;
    var st2 = try model_zig.State.init(testing.allocator, &t.model);
    defer st2.deinit();
    _ = try t.model.prefill(&st2, base[0..20], false, null);
    c.budget = std.math.maxInt(usize);
    try c.put(&st2, base[0..20]);
    c.shrinkTo(0);
    try testing.expectEqual(@as(u64, 1), c.spilled);
}

fn countConvFiles(dir: []const u8) !usize {
    var d = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(testing.io)) |f| if (std.mem.endsWith(u8, f.name, ".conv")) {
        n += 1;
    };
    return n;
}

test "checkpoints: routine eviction spills prune shorter files of the same tokens (serve-soak)" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var store = t.store();
    var c = cache(16);
    defer c.deinit();
    c.spill = &store;
    const base = prompt(null);
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, &base, 4, null, .{}));
    const one = c.held / @max(1, c.entries.items.len);
    c.budget = @max(one * 4, 1 << 20); // over one entry, under the kept ones: puts past it evict (and spill)
    c.every = 0; // marked puts below, at growing lengths (a growing history's ends)
    var st = try model_zig.State.init(testing.allocator, &t.model);
    defer st.deinit();
    for (16..96) |n| {
        st.reset(&t.model);
        _ = try t.model.prefill(&st, base[0..n], false, null);
        c.putKind(&st, base[0..n], .marked) catch {}; // aTooLarge end is refused, never spilled
    }
    try testing.expect(c.evictions > 0);
    // growing histories spilled at every cadence step: without pruning, files
    // accumulate one per spill; with it, each spill prunes the shorter files
    // of the same tokens (the longest ends stay, bounded by the live entries).
    try testing.expect(c.spilled > 0);
    try testing.expect(try countConvFiles(t.dir) <= 6);
    const kept = try countConvFiles(t.dir);
    c.shrinkTo(0); // an explicit release still keeps the shorter checkpoints
    try testing.expect(try countConvFiles(t.dir) >= kept);
}

test "checkpoints: a session reloads a spilled checkpoint after an edit, same reply as cold" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var store = t.store();
    var c = cache(16);
    defer c.deinit();
    c.spill = &store;
    const base = prompt(null);
    const edited = prompt(50);
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, &base, 4, null, .{}));
    c.shrinkTo(0); // everything spills: a restart's worth
    try testing.expect(c.spilled >= 5);
    var b = try session(&t, &c);
    defer b.deinit();
    b.conv = &store;
    c.budget = std.math.maxInt(usize);
    const got = try b.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 48), b.reused_tokens);
    try testing.expectEqual(pc.Source.disk, b.reuse_src.?);
    var cold_c = cache(16);
    defer cold_c.deinit();
    var d = try session(&t, &cold_c);
    defer d.deinit();
    const want = try d.generate(testing.allocator, &edited, 6, null, .{});
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u32, want, got);
}

test "checkpoints: the budget holds through a long prompt; periodic entries are not made when four would not fit" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var c = cache(16);
    defer c.deinit();
    var probe = try model_zig.State.init(testing.allocator, &t.model);
    defer probe.deinit();
    const pr = prompt(null);
    _ = try t.model.prefill(&probe, pr[0..16], false, null);
    try c.put(&probe, pr[0..16]);
    const one = c.held;
    c.shrinkTo(0);
    c.every = 16;
    c.budget = 3 * one; // three of them
    const base = prompt(null);
    var a = try session(&t, &c);
    defer a.deinit();
    testing.allocator.free(try a.generate(testing.allocator, &base, 3, null, .{}));
    try testing.expectEqual(@as(usize, 0), c.entries.items.len); // 4 x one > budget: none made
    c.budget = 40 * one;
    var b = try session(&t, &c);
    defer b.deinit();
    testing.allocator.free(try b.generate(testing.allocator, &base, 3, null, .{}));
    try testing.expect(c.held <= c.budget);
    try testing.expect(c.entries.items.len >= 5);
}

var fake_free: u64 = 0;
fn fakeFree(_: []const u8) u64 {
    return fake_free;
}

test "conv budget: a tenth of the free space, within 0.5 and 20 GiB, followed as the disk fills" {
    const cs = @import("../../chats/conv_store.zig");
    const g: u64 = 1 << 30;
    try testing.expectEqual(g / 2, cs.autoBudget(0));
    try testing.expectEqual(g / 2, cs.autoBudget(3 * g)); // raised to the floor
    try testing.expectEqual(g, cs.autoBudget(10 * g)); // (a nearly full disk is not filled up with chats)
    try testing.expectEqual(5 * g, cs.autoBudget(50 * g));
    try testing.expectEqual(20 * g, cs.autoBudget(200 * g));
    try testing.expectEqual(20 * g, cs.autoBudget(10_000 * g)); // capped
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const saved = cs.freeBytes;
    defer cs.freeBytes = saved;
    cs.freeBytes = fakeFree;
    fake_free = 120 * g;
    var s = cs.Store.initAuto(testing.io, testing.allocator, t.dir, 7);
    try testing.expectEqual(12 * g, s.budget);
    // a save looks again: the disk filled
    var st = try model_zig.State.init(testing.allocator, &t.model);
    defer st.deinit();
    const base = prompt(null);
    _ = try t.model.prefill(&st, base[0..16], false, null);
    var sn = try @import("../../chats/snapshot.zig").Snapshot.init(testing.allocator, &st);
    defer sn.deinit();
    try sn.save(&st);
    fake_free = 30 * g;
    try s.saveKeep(&sn, base[0..16]);
    try testing.expectEqual(3 * g, s.budget);
    // an explicit budget is never touched
    var e = cs.Store.init(testing.io, testing.allocator, t.dir, 7, 5 * g);
    try e.saveKeep(&sn, base[0..16]);
    try testing.expectEqual(5 * g, e.budget);
}

test "checkpoints: the idle release drops nothing that the writer has no room for yet" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var store = t.store();
    var sv = @import("../../chats/disk_saver.zig").Saver.init(testing.allocator, testing.io);
    defer sv.deinit();
    defer sv.stop();
    sv.store = &store;
    var c = cache(0);
    defer c.deinit();
    c.spill = &store;
    c.saver = &sv;
    c.cost.tps = 1; // (whatever the drive here does, a file is read back sooner than read anew)
    const base = prompt(null);
    var other = base;
    for (&other) |*x| x.* = (x.* + 1) % 250;
    for ([_]*const [100]u32{ &base, &other }) |p| {
        var st = try model_zig.State.init(testing.allocator, &t.model);
        defer st.deinit();
        _ = try t.model.prefill(&st, p[0..48], false, null);
        try c.put(&st, p[0..48]);
    }
    const bytes = c.entries.items[0].bytes;
    try testing.expectEqual(@as(usize, 2), c.entries.items.len);
    sv.spill_max_bytes = bytes + bytes / 2; // room for one of them at a time, though it is not full
    const Gate = struct {
        var hold: std.atomic.Value(bool) = .init(true);
        fn f(_: *anyopaque, _: u64, _: u64) void {
            while (hold.load(.acquire)) std.Thread.yield() catch {};
        }
    };
    Gate.hold.store(true, .release);
    sv.on_spill = .{ .ctx = &c, .f = Gate.f };
    {
        defer Gate.hold.store(false, .release);
        c.releaseIdle();
        try testing.expectEqual(@as(usize, 2), c.entries.items.len);
    }
    sv.wait();
    c.releaseIdle(); // the next sweep: now there is room for the other one
    sv.wait();
    try testing.expectEqual(@as(usize, 0), c.entries.items.len);
    for ([_]*const [100]u32{ &base, &other }) |p| try testing.expectEqual(@as(u64, 48), (store.match(p, .bf16) orelse return error.NoMatch).n);
}
