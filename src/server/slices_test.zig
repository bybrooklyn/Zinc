//! Even slices (slices.zig) through the scheduler: the same reply, the same restart points, none short.
const std = @import("std");
const testing = std.testing;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const slices = @import("slices.zig");
const sch = @import("scheduler_test.zig");

/// The copy hides behind the kernels from 1,200 tokens on.
fn cost(n: usize) f64 {
    return @floatFromInt(@max(1200, n));
}

test "slices: a prompt a little past a full slice goes in two even ones, with the points the usual ones leave" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    defer slices.force, slices.cost = .{ null, null };
    slices.cost = cost;
    var prompt: [2300]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 37 + i / 7) % 250);
    var replies: [2][8]u32 = undefined;
    var points: [2]std.ArrayList(usize) = .{ .empty, .empty };
    defer for (&points) |*p| p.deinit(gpa);
    for ([_]bool{ false, true }, &replies, &points) |even, *r, *at| {
        slices.force = even;
        const n0 = slices.taken;
        var set = rig.settings();
        set.prefill_chunk = 256; // slices of 2,048
        var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 64 });
        defer s.destroy();
        s.cache.every = 512;
        s.cache.wide_every = 2048;
        try s.start();
        var one = [_]sch.Client{.{ .prompt = &prompt, .max = r.len }};
        defer one[0].got.deinit(gpa);
        try sch.runAll(s, &rig.model, &one);
        try testing.expectEqual(@as(?anyerror, null), one[0].err);
        try testing.expectEqual(r.len, one[0].got.items.len);
        @memcpy(r, one[0].got.items);
        try testing.expectEqual(@as(usize, @intFromBool(even)), slices.taken - n0);
        for (s.cache.entries.items) |e| try at.append(gpa, e.snap.pos);
        std.mem.sort(usize, at.items, {}, std.sort.asc(usize));
    }
    try testing.expectEqualSlices(u32, &replies[0], &replies[1]);
    try testing.expect(points[0].items.len >= 4);
    try testing.expectEqualSlices(usize, points[0].items, points[1].items);
}
