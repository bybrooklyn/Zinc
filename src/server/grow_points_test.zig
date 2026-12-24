//! A prompt that grows while a tool runs (agent.zig, pfTryBegin) leaves the restore points that one read
//! in one go does.
const std = @import("std");
const testing = std.testing;
const lane = @import("lane.zig");
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const sch = @import("scheduler_test.zig");

fn points(gpa: std.mem.Allocator, s: *Scheduler) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    s.pause();
    defer s.unpause();
    for (s.cache.entries.items) |e| try out.append(gpa, e.len);
    std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
    return out.toOwnedSlice(gpa);
}

test "a prompt that is fed while a tool runs leaves every restore point" {
    const gpa = testing.allocator;
    var p: [2700]u32 = undefined;
    for (&p, 0..) |*t, i| t.* = @intCast((i * 13 + 5) % 250);
    // in one piece, in some, in many (each read before the next comes), and with the slot given back while the
    // tool is silent
    for ([_]struct { piece: usize, park: bool = false, nap: bool = true }{ .{ .piece = 5000 }, .{ .piece = 700, .nap = false }, .{ .piece = 37 }, .{ .piece = 700, .park = true } }) |x| {
        var rig: sch.Rig = undefined;
        try rig.init(gpa, false);
        defer rig.deinit();
        var set = rig.settings();
        set.max_context = 4096;
        set.prefill_chunk = 64;
        var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 32, .prefix_budget = 1 << 40, .prefix_every = 256 });
        defer s.destroy();
        try s.start();
        var one = [_]sch.Client{.{ .prompt = p[0..600], .max = 0 }};
        defer one[0].got.deinit(gpa);
        try sch.runAll(s, &rig.model, &one);
        const t = try gpa.create(lane.Ticket);
        defer gpa.destroy(t);
        const owned0 = try gpa.dupe(u32, p[0..610]);
        defer gpa.free(owned0);
        t.* = .{ .prompt = owned0, .images = &.{}, .max_tokens = 0, .stop_id = null, .params = .{}, .prng = .init(0), .grow_mode = true };
        s.queue.submit(s.queue.ctx, t);
        while (!t.admitted.load(.acquire)) std.Thread.yield() catch {};
        if (x.park) s.releaseGrow(t);
        var at: usize = 610;
        while (at < p.len) {
            const end = @min(p.len, at + x.piece);
            if (x.park) try s.reacquireGrow(t);
            t.take();
            try t.grow.appendSlice(gpa, p[at..end]);
            if (end == p.len) t.grow_done = true;
            t.lock.unlock();
            at = end;
            if (x.nap) while (at < p.len and @atomicLoad(usize, &t.fed, .monotonic) < at) std.Thread.yield() catch {};
            if (x.park and at < p.len) s.releaseGrow(t);
        }
        while (true) {
            t.take();
            const d = t.done;
            t.lock.unlock();
            if (d) break;
            std.Thread.yield() catch {};
        }
        t.out.deinit(gpa);
        const got = try points(gpa, s);
        defer gpa.free(got);
        try testing.expectEqual(@as(?anyerror, null), t.err);
        try testing.expectEqualSlices(usize, &.{ 256, 512, 768, 1024, 1280, 1536, 1792, 2048, 2304, 2560 }, got);
    }
}
