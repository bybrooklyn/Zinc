//! Chats that nobody goes on with ("zinc_once": a subagent, a check): once over they are never
//! written to disk and their slot goes first; between their tool calls they are kept as any other.
const std = @import("std");
const testing = std.testing;
const ConvStore = @import("../../chats/conv_store.zig").Store;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const sch = @import("scheduler_test.zig");

var saves: std.atomic.Value(u32) = .init(0);
fn saved(_: u64, _: u64) void {
    _ = saves.fetchAdd(1, .acq_rel);
}

fn prompt(comptime n: usize, salt: u32) [n]u32 {
    var x: [n]u32 = undefined;
    for (&x, 0..) |*v, i| v.* = @intCast((i * 13 + salt * 17) % 240 + 1);
    return x;
}

test "scheduler: a chat asked once is over with its answer: no file, and its slot goes first" {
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
    var set = rig.settings();
    set.conv = &store;
    set.prefill_chunk = 256;
    set.max_context = 4096;
    var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 512, .prefix_budget = 1 << 40, .prefix_every = 256 });
    defer s.destroy();
    saves.store(0, .release);
    ConvStore.on_save = saved;
    defer ConvStore.on_save = null;
    try s.start();

    const main = prompt(1100, 1);
    const more = main ++ prompt(20, 9);
    const side = [_][500]u32{ prompt(500, 2), prompt(500, 3), prompt(500, 4), prompt(500, 5) };
    _ = try ask(s, &rig, .{ .prompt = &main, .max = 2 }, false); // it waits for its subagents
    for (side[0..2]) |*p| _ = try ask(s, &rig, .{ .prompt = p, .once = true }, true);
    s.saver.wait();
    try testing.expectEqual(@as(u64, 1), slots.evictions); // the second took the first one's
    try testing.expectEqual(@as(u32, 0), saves.load(.acquire));
    try testing.expectEqual(@as(usize, 1), slots.unsaved()); // of the two held, the main chat alone is to be filed
    for (s.cache.entries.items) |e| try testing.expectEqual(e.tokens[0] != main[0], e.aside);

    // a reply that was cut is not its last: that chat is filed when it has to go
    _ = try ask(s, &rig, .{ .prompt = &side[2], .max = 2, .once = true }, false);
    try testing.expect(slots.sessions[1].?.aside == .going);
    _ = try ask(s, &rig, .{ .prompt = &side[3], .once = true }, true);
    s.saver.wait();
    try testing.expectEqual(@as(u32, 1), saves.load(.acquire));

    // the main chat goes on, all of it held; what is asked "once" in it leaves it a chat to be kept
    try testing.expectEqual(@as(usize, 1100), try ask(s, &rig, .{ .prompt = &more, .once = true }, true));
    try testing.expect(slots.sessions[0].?.aside == .no and slots.sessions[1].?.aside == .over);
    // and one that someone goes on with after all is such a chat again
    const on = side[3] ++ prompt(10, 7);
    try testing.expectEqual(@as(usize, 500), try ask(s, &rig, .{ .prompt = &on }, true));
    try testing.expect(slots.sessions[1].?.aside == .no);
}

/// One request; `whole`: its reply ends by itself (at its first token), not at max. What it reused.
fn ask(s: *Scheduler, rig: *sch.Rig, c0: sch.Client, whole: bool) !usize {
    var c = [_]sch.Client{c0};
    defer c[0].got.deinit(testing.allocator);
    if (whole) {
        const first = try sch.aloneOn(testing.allocator, &rig.model, null, null, &.{ .prompt = c0.prompt, .max = 1 });
        defer testing.allocator.free(first);
        c[0].stop_id = first[0];
    }
    try sch.runAll(s, &rig.model, &c);
    try testing.expectEqual(@as(?anyerror, null), c[0].err);
    try testing.expectEqual(!whole, c[0].truncated);
    return c[0].reused;
}

test "scheduler: a chat asked once is not over while it calls a tool" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 32, .prefix_every = 0 });
    defer s.destroy();
    try s.start();
    var salt: u32 = 6;
    const said, const at = while (salt < 40) : (salt += 1) { // a reply with a token to end at past its first
        const r = try sch.aloneOn(gpa, &rig.model, null, null, &.{ .prompt = &prompt(30, salt), .max = 8 });
        const k = for (r, 0..) |x, i| {
            if (std.mem.indexOfScalar(u32, r[0..i], x) == null and i > 0) break i;
        } else 0;
        if (k > 0) break .{ r, k };
        gpa.free(r);
    } else return error.NoSuchReply;
    defer gpa.free(said);
    const p = prompt(30, salt);
    for ([_]bool{ false, true }) |calls| {
        _ = try ask(s, &rig, .{ .prompt = &prompt(30, 90) }, true); // so that it gets a slot of its own
        var c = [_]sch.Client{.{ .prompt = &p, .max = 40, .once = true, .calls = if (calls) said[0] else said[at], .stop_id = said[at] }};
        defer c[0].got.deinit(gpa);
        try sch.runAll(s, &rig.model, &c);
        try testing.expectEqualSlices(u32, said[0..at], c[0].got.items);
        const aside = slots.sessions[0].?.aside;
        try testing.expect(if (calls) aside == .going else aside == .over);
    }
}
