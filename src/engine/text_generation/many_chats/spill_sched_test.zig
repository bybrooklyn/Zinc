//! The prefix-cache eviction spill runs on the saver's thread, never the scheduler's:
//! an entry evicted by the tiny budget is written by the helper, and stop drains it.
const std = @import("std");
const testing = std.testing;
const Session = @import("../../models/qwen4/model.zig").Session;
const ConvStore = @import("../../chats/conv_store.zig").Store;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const sch = @import("scheduler_test.zig");

const Spy = struct {
    var s: ?*Scheduler = null;
    var saves: std.atomic.Value(u32) = .init(0);
    var on_sched: std.atomic.Value(bool) = .init(false);

    fn hook(_: u64, _: u64) void {
        if (std.Thread.getCurrentId() == s.?.tid.load(.acquire)) on_sched.store(true, .release);
        _ = saves.fetchAdd(1, .acq_rel);
    }
};

test "scheduler: a spilled prefix is written off its thread and survives stop" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
    store.min_tokens = 0;
    var set = rig.settings();
    set.conv = &store;
    set.prefill_chunk = 256;
    set.max_context = 4096;
    var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
    defer slots.deinit();
    // prefix_every=256: prefill leaves periodic entries on the scheduler thread.
    // Shrunk to nothing (the idle sweep's eviction), they spill through the saver.
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 512, .prefix_budget = 1 << 62, .prefix_every = 256, .conv_idle_ns = 0 });
    defer s.destroy();
    // (from before the start: a sweep on a busy machine came before a later line)
    store.min_tokens = 2048; // the sweep's saveConv stays out of this test: only the eviction spill may write
    Spy.s = s;
    Spy.saves.store(0, .release);
    Spy.on_sched.store(false, .release);
    ConvStore.on_save = Spy.hook;
    defer ConvStore.on_save = null;
    try s.start();
    while (s.tid.load(.acquire) == 0) std.Thread.yield() catch {};

    var p: [1202]u32 = undefined;
    for (&p, 0..) |*t, i| t.* = @intCast((i * 13 + 5) % 250);
    var one = [_]sch.Client{.{ .prompt = p[0..600], .max = 2 }};
    defer one[0].got.deinit(gpa);
    try testing.expect(s.cache.min_len <= 600); // the end-of-prompt share is kept
    try sch.runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    // (what it left in the cache a sweep may have taken by now: `spilled` below tells)
    // the idle sweep's eviction, on the scheduler thread (conv_idle_ns=0): it
    // shrinks the cache to nothing when idle; wait for it to spill there.
    // Spy.saves may lag spilled by the helper's write, but on_sched never waits:
    // a synchronous spill would already have set it by the time spilled moves.
    var spun: usize = 0;
    while (s.cache.spilled == 0 and spun < 200_000) : (spun += 1) std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    var two = [_]sch.Client{.{ .prompt = p[0..1200], .max = 2 }};
    defer two[0].got.deinit(gpa);
    try sch.runAll(s, &rig.model, &two);
    try testing.expectEqual(@as(?anyerror, null), two[0].err);
    s.stop(); // stop drains the queued spill before it returns
    try testing.expect(!Spy.on_sched.load(.acquire));
    try testing.expect(Spy.saves.load(.acquire) >= 1);
    try testing.expect(s.cache.spilled >= 1);
    // the files resume a fresh session, as synchronous spills did: the spilled
    // periodic entries cover prompt[0..256] and prompt[0..512]
    var b = try Session.init(gpa, &rig.model, null);
    defer b.deinit();
    b.conv = &store;
    const got = try b.generate(gpa, p[0..1200], 3, null, .{});
    defer gpa.free(got);
    try testing.expect(b.reused_tokens >= 256);
    var fresh = try Session.init(gpa, &rig.model, null);
    defer fresh.deinit();
    const want = try fresh.generate(gpa, p[0..1200], 3, null, .{});
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, got);
}

test "scheduler: a chat pushed out of its slot is written off its thread, and comes back whole" {
    const gpa = testing.allocator;
    const room = @import("../../kv_cache/kv_room.zig");
    const Ram = struct {
        fn plenty() ?u64 {
            return std.math.maxInt(u64) / 4;
        }
    };
    const was = room.avail;
    room.avail = Ram.plenty;
    defer room.avail = was;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
    store.min_tokens = 256;
    var set = rig.settings();
    set.conv = &store;
    set.prefill_chunk = 256;
    var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 512, .prefix_every = 0 });
    defer s.destroy();
    Spy.s = s;
    Spy.saves.store(0, .release);
    Spy.on_sched.store(false, .release);
    ConvStore.on_save = Spy.hook;
    defer ConvStore.on_save = null;
    try s.start();
    while (s.tid.load(.acquire) == 0) std.Thread.yield() catch {};
    var p: [1200]u32 = undefined;
    for (&p, 0..) |*t, i| t.* = @intCast((i * 13 + 5) % 250);
    const other = p[37..200];
    for ([_][]const u32{ p[0..1100], other }) |x| {
        var one = [_]sch.Client{.{ .prompt = x, .max = 2 }};
        defer one[0].got.deinit(gpa);
        try sch.runAll(s, &rig.model, &one);
        try testing.expectEqual(@as(?anyerror, null), one[0].err);
    }
    try testing.expectEqual(@as(u64, 1), slots.evictions);
    s.saver.wait();
    try testing.expectEqual(@as(u32, 1), Spy.saves.load(.acquire));
    try testing.expect(!Spy.on_sched.load(.acquire));
    var back = [_]sch.Client{.{ .prompt = &p, .max = 3 }};
    defer back[0].got.deinit(gpa);
    try sch.runAll(s, &rig.model, &back);
    try testing.expectEqual(@as(usize, 1100), back[0].reused);
    const want = try sch.aloneOn(gpa, &rig.model, null, null, &back[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, back[0].got.items);
}

test "scheduler: a restore point is not written while its chat sits in a slot, nor kept back after" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    // the chat's slot is kept (4) or taken by the next one (1); `pic`: as with a picture in it, never filed itself
    for ([_]struct { n: usize, pic: bool = false, written: bool }{ .{ .n = 4, .written = false }, .{ .n = 1, .written = true }, .{ .n = 4, .pic = true, .written = true } }) |x| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer gpa.free(dir);
        var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
        store.min_tokens = 256;
        var set = rig.settings();
        set.conv = &store;
        set.prefill_chunk = 256;
        set.max_context = 4096;
        set.turn = 251;
        var slots = try Slots.init(gpa, &rig.model, set, x.n, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 512, .prefix_budget = 1 << 40, .prefix_every = 256 });
        defer s.destroy();
        try s.start();
        // turns of [251, role]: a system text of 300 tokens, a long question, the reply's start
        var p: [3][1200]u32 = undefined;
        for (&p, 0..) |*q, k| {
            for (q, 0..) |*t, i| t.* = @intCast((i * 13 + (if (i < 300) 0 else k * 7)) % 240 + 1);
            for ([_]usize{ 0, 300, 1190 }, [_]u32{ 245, 246, 247 }) |at, role| q[at..][0..2].* = .{ 251, role };
        }
        for (p[0..], 0..) |*q, k| {
            var one = [_]sch.Client{.{ .prompt = q, .max = 2 }};
            defer one[0].got.deinit(gpa);
            try sch.runAll(s, &rig.model, &one);
            try testing.expectEqual(@as(?anyerror, null), one[0].err);
            if (k > 0) continue;
            s.pause();
            defer s.unpause();
            try testing.expect(s.cache.entries.items.len >= 4);
            const now = if (x.n == 1) s.cache.held else s.cache.kept(); // (in its slot its pages do not count)
            s.cache.budget = now + now / 4; // the next chats' points push this one's out
            if (x.pic) try slots.sessions[0].?.st.spans.append(slots.sessions[0].?.st.allocator, .{ .start = 1100, .h = 1, .w = 1, .emb = 0 });
        }
        s.saver.wait();
        s.pause();
        defer s.unpause();
        if (x.pic) slots.sessions[0].?.st.spans.clearRetainingCapacity();
        // all of its own are out, but for the last one while its chat is held
        for (s.cache.entries.items) |e| try testing.expect(e.len <= 310 or e.tokens[310] != p[0][310] or (!x.written and e.len == 1024));
        try testing.expect(s.cache.evictions > 0);
        // of chats in their slots at most the last point of each is written, and room was short for two
        try testing.expect(if (x.written) s.cache.spilled > 0 else s.cache.spilled <= 2 and s.cache.evictions > s.cache.spilled);
    }
}

/// How many tokens the files of the store hold, ascending.
fn files(gpa: std.mem.Allocator, dir: []const u8) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(gpa);
    var d = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    while (try it.next(testing.io)) |f| if (@import("../../chats/conv_store.zig").parseName(f.name)) |e| try out.append(gpa, e.n);
    std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
    return out.toOwnedSlice(gpa);
}

test "scheduler: an idle chat leaves its own file, its system text's and the point before the last message" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var store = ConvStore.init(testing.io, gpa, dir, 1, 1 << 40);
    store.min_tokens = 256;
    store.turn = 251;
    var set = rig.settings();
    set.conv = &store;
    set.prefill_chunk = 256;
    set.max_context = 8192;
    set.turn = 251;
    var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 512, .prefix_budget = 1 << 40, .prefix_every = 256 });
    defer s.destroy();
    try s.start();
    // turns of [251, role]: 245 the system text, 246 a person, 247 the model, 248 a tool
    var chat: std.ArrayList(u32) = .empty;
    defer chat.deinit(gpa);
    const Turn = struct {
        fn add(to: *std.ArrayList(u32), role: u32, n: usize) !void {
            try to.appendSlice(testing.allocator, &.{ 251, role });
            for (2..n) |i| try to.append(testing.allocator, @intCast((i * 13 + to.items.len * 7) % 240 + 1));
        }
    };
    try Turn.add(&chat, 245, 300);
    var said: usize = 0;
    var last: usize = 0; // the chat's file from the pause before
    // three pauses: after one message, two more, one more
    for ([_][]const u32{ &.{ 246, 248 }, &.{ 246, 248, 246, 248 }, &.{246} }, 0..) |stage, k| {
        s.pause();
        s.opts.conv_idle_ns = std.math.maxInt(u64) / 4;
        s.unpause();
        for (stage) |role| {
            if (role == 246) said = chat.items.len;
            try Turn.add(&chat, role, 330);
            try chat.appendSlice(gpa, &.{ 251, 247 });
            var one = [_]sch.Client{.{ .prompt = chat.items, .max = 2 }};
            defer one[0].got.deinit(gpa);
            try sch.runAll(s, &rig.model, &one);
            try testing.expectEqual(@as(?anyerror, null), one[0].err);
            try chat.appendSlice(gpa, one[0].got.items);
        }
        const filed = chat.items.len - 2; // (the end of the prompt)
        s.pause();
        var before: usize = 0; // the last point before what the person wrote last
        for (s.cache.entries.items) |e| if (e.len <= said) {
            before = @max(before, e.len);
        };
        const points = s.cache.entries.items.len;
        s.opts.conv_idle_ns = 0;
        s.unpause();
        for (0..20_000) |_| {
            s.pause();
            const left = s.cache.entries.items.len;
            s.unpause();
            if (left == 0) break;
            std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
        } else return error.NotReleased;
        s.saver.wait();
        const got = try files(gpa, dir);
        defer gpa.free(got);
        if (k == 1) try testing.expect(points > 3 and before > last);
        try testing.expectEqualSlices(u64, switch (k) {
            0 => &.{ 300, filed },
            1 => &.{ 300, last, before, filed }, // (the older one goes at the next pause)
            else => &.{ 300, last, filed },
        }, got);
        last = filed;
    }
    s.stop();
    // another question to the same system text, and the last message written anew
    for ([_]usize{ 300, said }, [_]bool{ true, false }) |keep, first| {
        var p: std.ArrayList(u32) = .empty;
        defer p.deinit(gpa);
        try p.appendSlice(gpa, chat.items[0..keep]);
        try p.appendSlice(gpa, &.{ 251, 246, 99, 98, 97, 251, 247 });
        var b = try Session.init(gpa, &rig.model, null);
        defer b.deinit();
        b.conv = &store;
        const got = try b.generate(gpa, p.items, 3, null, .{});
        defer gpa.free(got);
        try testing.expect(if (first) b.reused_tokens == 300 else b.reused_tokens > 300);
        var fresh = try Session.init(gpa, &rig.model, null);
        defer fresh.deinit();
        const want = try fresh.generate(gpa, p.items, 3, null, .{});
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, got);
    }
}
