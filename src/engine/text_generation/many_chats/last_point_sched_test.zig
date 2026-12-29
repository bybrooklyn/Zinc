//! The last restore point of a chat that sits in its slot outlives the points of other chats: the same
//! text with another ending goes on from it (the chat's own file ends where the chat ends).
const std = @import("std");
const testing = std.testing;
const ConvStore = @import("../../chats/conv_store.zig").Store;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const sch = @import("scheduler_test.zig");

const len = 1200; // points at 256, 512, 768 and 1024
const Text = [len]u32;

fn text(k: usize) Text {
    var t: Text = undefined;
    for (&t, 0..) |*x, i| x.* = @intCast((i * 13 + k * 31 + i / 240 * (k + 1)) % 240 + 1);
    return t;
}

/// A server of `n` slots on the tiny model that files chats in a folder of its own.
const Server = struct {
    rig: sch.Rig,
    tmp: testing.TmpDir,
    dir: []const u8,
    store: ConvStore,
    slots: Slots,
    s: *Scheduler,

    fn init(v: *Server, n: usize) !void {
        const gpa = testing.allocator;
        try v.rig.init(gpa, false);
        errdefer v.rig.deinit();
        v.tmp = testing.tmpDir(.{});
        errdefer v.tmp.cleanup();
        v.dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{v.tmp.sub_path});
        errdefer gpa.free(v.dir);
        v.store = ConvStore.init(testing.io, gpa, v.dir, 1, 1 << 40);
        v.store.min_tokens = 256;
        v.store.turn = 251;
        var set = v.rig.settings();
        set.conv = &v.store;
        set.prefill_chunk = 256;
        set.max_context = 8192;
        set.turn = 251;
        v.slots = try Slots.init(gpa, &v.rig.model, set, n, std.math.maxInt(usize));
        errdefer v.slots.deinit();
        v.s = try Scheduler.create(gpa, testing.io, &v.slots, .{ .chunk = 512, .prefix_budget = 1 << 40, .prefix_every = 256 });
        try v.s.start();
    }

    fn deinit(v: *Server) void {
        v.s.destroy();
        v.slots.deinit();
        testing.allocator.free(v.dir);
        v.tmp.cleanup();
        v.rig.deinit();
    }

    /// How many tokens of `prompt` were there already.
    fn ask(v: *Server, prompt: []const u32, once: bool) !usize {
        var one = [_]sch.Client{.{ .prompt = prompt, .max = 2, .once = once }};
        defer one[0].got.deinit(testing.allocator);
        try sch.runAll(v.s, &v.rig.model, &one);
        try testing.expectEqual(@as(?anyerror, null), one[0].err);
        v.s.saver.wait();
        return one[0].reused;
    }

    /// Room for what is kept now and the last points of `chats` more like it, from here on: of chats that sit
    /// in slots (a point costs its copies) or not (its pages too).
    fn tight(v: *Server, chats: usize) void {
        v.s.pause();
        defer v.s.unpause();
        var most: usize = 0;
        for (v.s.cache.entries.items) |e| most = @max(most, if (v.slots.sessions.len > 2) e.snap.copy_bytes else e.bytes);
        v.s.cache.budget = v.s.cache.kept() + chats * most;
    }

    fn spilled(v: *Server) u64 {
        v.s.pause();
        defer v.s.unpause();
        return v.s.cache.spilled;
    }

    /// The points of `t` that are held, ascending.
    fn points(v: *Server, t: []const u32, out: *[32]usize) []const usize {
        v.s.pause();
        defer v.s.unpause();
        var n: usize = 0;
        for (v.s.cache.entries.items) |e| if (std.mem.startsWith(u32, t, e.tokens)) {
            out[n] = e.len;
            n += 1;
        };
        std.mem.sort(usize, out[0..n], {}, std.sort.asc(usize));
        return out[0..n];
    }
};

test "scheduler: the same text with another ending goes on from its last point, whatever was read between" {
    var v: Server = undefined;
    try v.init(4);
    defer v.deinit();
    var a = text(0);
    _ = try v.ask(&a, false);
    v.tight(2);
    for (1..3) |k| _ = try v.ask(&text(k), false);
    try testing.expectEqual(@as(u64, 0), v.spilled()); // it is in RAM
    a[len - 5] = 250;
    try testing.expectEqual(@as(usize, 1024), try v.ask(&a, false));
}

test "scheduler: more chats than points fit: the oldest one's last is written and read back" {
    for ([_]usize{ 10, 2 }) |slots| { // every chat in a slot of its own; or the oldest pushed out of theirs
        var v: Server = undefined;
        try v.init(slots);
        defer v.deinit();
        var a = text(0);
        _ = try v.ask(&a, false);
        v.tight(1);
        for (1..8) |k| _ = try v.ask(&text(k), false);
        var at: [32]usize = undefined;
        try testing.expectEqual(@as(usize, 0), v.points(&a, &at).len);
        try testing.expect(v.spilled() > 0 and v.spilled() < 8);
        a[len - 5] = 250;
        try testing.expectEqual(@as(usize, 1024), try v.ask(&a, false));
    }
}

test "scheduler: a history that is edited early goes on from the nearest of the chat's latest points" {
    var long: [2 * len]u32 = undefined;
    @memcpy(long[0..len], &text(0));
    @memcpy(long[len..], &text(9));
    var alone: usize = 0;
    var other: usize = 0;
    var room: usize = 1 << 40; // first: what its nine points take
    for ([_]bool{ false, false, true }) |beside| { // alone; with another chat in a slot
        var v: Server = undefined;
        try v.init(4);
        defer v.deinit();
        v.s.pause();
        v.s.cache.budget = if (beside) room + other else room;
        v.s.unpause();
        if (beside) _ = try v.ask(&text(1), false);
        try testing.expectEqual(@as(usize, 0), try v.ask(&long, false));
        var at: [32]usize = undefined;
        const p = v.points(&long, &at);
        if (room == 1 << 40) {
            try testing.expectEqual(@as(usize, 9), p.len);
            v.s.pause();
            defer v.s.unpause();
            other = v.s.cache.entries.items[0].snap.copy_bytes; // as much as the other chat's last point: it sits in a slot
            room = v.s.cache.kept() - 4 * other;
            continue;
        }
        // the other chat's last point takes its own room, and no more
        if (beside) try testing.expect(p.len + 1 >= alone) else alone = p.len;
        try testing.expect(p.len >= 4 and p.len < 9);
        try testing.expectEqual(@as(usize, 2304), p[p.len - 1]);
        const near = p[p.len / 2];
        var edited = long;
        edited[near + 100] = 250;
        try testing.expectEqual(near, try v.ask(&edited, false));
    }
}

test "scheduler: chats asked once beside a long one have nothing written" {
    var v: Server = undefined;
    try v.init(4);
    defer v.deinit();
    var long: [3 * len]u32 = undefined;
    for (0..3) |k| @memcpy(long[k * len ..][0..len], &text(20 + k));
    _ = try v.ask(long[0..2000], false);
    v.tight(2);
    for (0..4) |k| {
        for (0..2) |i| _ = try v.ask(&text(1 + 2 * k + i), true);
        try testing.expect(try v.ask(long[0 .. 2000 + 300 * (k + 1)], false) >= 2000 + 300 * k);
    }
    try testing.expectEqual(@as(u64, 0), v.spilled());
}

/// `more` said in `chat` and answered in two tokens, which join it: how much of it was there already.
fn turn(v: *Server, chat: *std.ArrayList(u32), more: []const u32) !usize {
    const gpa = testing.allocator;
    try chat.appendSlice(gpa, more);
    var one = [_]sch.Client{.{ .prompt = chat.items, .max = 2 }};
    defer one[0].got.deinit(gpa);
    try sch.runAll(v.s, &v.rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    v.s.saver.wait();
    try chat.appendSlice(gpa, one[0].got.items);
    return one[0].reused;
}

test "a stopped reply that the next prompt leaves out: it goes on where the message before started, in a chat longer than the points' room" {
    const gpa = testing.allocator;
    var v: Server = undefined;
    try v.init(1);
    defer v.deinit();
    var chat: std.ArrayList(u32) = .empty;
    defer chat.deinit(gpa);
    { // room for the copies of a few points, not for the chat's own pages
        var st = try @import("../../models/qwen4/state.zig").State.init(gpa, &v.rig.model);
        defer st.deinit();
        var sn = try @import("../../chats/snapshot.zig").Snapshot.init(gpa, &st);
        defer sn.deinit();
        v.s.pause();
        v.s.cache.budget = 6 * sn.copy_bytes;
        v.s.unpause();
    }
    const long = text(0) ++ text(1) ++ text(2);
    _ = try turn(&v, &chat, &long);
    for (1..5) |k| _ = try turn(&v, &chat, &.{ 251, @intCast(k), 7, 252, 253 });
    const before = chat.items.len;
    _ = try turn(&v, &chat, &.{ 251, 40, 7, 252, 253 });
    {
        v.s.pause();
        defer v.s.unpause();
        var most: usize = 0;
        for (v.s.cache.entries.items) |e| most = @max(most, e.bytes);
        try testing.expect(most > v.s.cache.budget); // the chat alone is more than the room
        try testing.expect(v.s.cache.copies <= v.s.cache.budget);
    }
    chat.shrinkRetainingCapacity(before + 3); // stopped: the message stays, its reply does not
    const reused = try turn(&v, &chat, &.{ 251, 41, 7, 252, 253 });
    std.testing.expect(reused + 2 >= before) catch |e| {
        std.debug.print("reused {d} of {d}\n", .{ reused, before });
        return e;
    };

    // another chat takes the slot: what the points hold alone is back within the room
    var other: std.ArrayList(u32) = .empty;
    defer other.deinit(gpa);
    _ = try turn(&v, &other, &text(9));
    _ = try turn(&v, &other, &.{ 251, 3, 7, 252, 253 });
    v.s.pause();
    defer v.s.unpause();
    var alone: usize = v.s.cache.copies;
    var it = v.s.cache.pages.iterator();
    while (it.next()) |g| if (@import("../../kv_cache/pages.zig").refs(@ptrFromInt(g.key_ptr.*)) <= g.value_ptr.n) {
        alone += g.value_ptr.bytes;
    };
    try testing.expect(alone <= v.s.cache.budget);
}
