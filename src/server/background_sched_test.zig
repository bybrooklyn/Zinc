//! "zinc_background" (/superverify): such a request makes no token while another one is
//! answered, and goes on when it is over.
const std = @import("std");
const testing = std.testing;
const Slots = @import("../engine/text_generation/many_chats/slots.zig").Slots;
const Scheduler = @import("../engine/text_generation/many_chats/scheduler.zig").Scheduler;
const sch = @import("../engine/text_generation/many_chats/scheduler_test.zig");

test "scheduler: a background request waits for the other and then ends as any" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 4, .prefix_budget = 1 << 30 });
    defer s.destroy();
    try s.start();

    const p = [_]u32{ 5, 9, 11, 13, 17, 19, 23, 29 };
    var main: sch.Client = .{ .prompt = &p, .max = 200 };
    defer main.got.deinit(gpa);
    var back: sch.Client = .{ .prompt = p[0..5], .max = 4, .background = true };
    defer back.got.deinit(gpa);
    const t1 = try std.Thread.spawn(.{}, sch.Client.run, .{ &main, s, &rig.model });
    while (main.seen.load(.acquire) == 0 and !@atomicLoad(bool, &main.over, .acquire)) try std.Thread.yield();
    const t2 = try std.Thread.spawn(.{}, sch.Client.run, .{ &back, s, &rig.model });
    while (main.seen.load(.acquire) < 100 and !@atomicLoad(bool, &main.over, .acquire)) try std.Thread.yield();
    const early = back.seen.load(.acquire);
    t1.join();
    t2.join();
    try testing.expectEqual(@as(u64, 0), early);
    try testing.expectEqual(@as(?anyerror, null), back.err);
    try testing.expectEqual(@as(usize, 4), back.got.items.len);
}
