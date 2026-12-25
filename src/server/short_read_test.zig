//! Short reads as rounds of decode (short_read.zig) in a chat: the replies are those of prompt chunks.
const std = @import("std");
const testing = std.testing;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const devstep = @import("../engine/devstep.zig");
const batch_dev = @import("../engine/batch_dev.zig");
const short_read = @import("short_read.zig");
const sch = @import("scheduler_test.zig");

/// New tokens of each turn after the first: steps' kernels up to 16, a chunk's past them.
const news = [_]usize{ 3, 16, 40, 2, 17 };

/// A chat of news.len + 1 turns, reads of up to `most` tokens as rounds; every reply, in order.
fn chat(gpa: std.mem.Allocator, rig: *sch.Rig, drafts: bool, most: usize) ![]u32 {
    short_read.force = most;
    defer short_read.force = null;
    batch_dev.keep_mirrors = true;
    defer batch_dev.keep_mirrors = null;
    var mtp: @import("../engine/session.zig").TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    mtp.head.useGpu(rig.gpu.?);
    var set = rig.settings();
    if (drafts) set.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 8, .prefix_every = 0, .mtp = if (drafts) &mtp.head else null });
    defer s.destroy();
    s.bd.?.margin = 0;
    try s.start();
    var all: std.ArrayList(u32) = .empty;
    errdefer all.deinit(gpa);
    var prompt: std.ArrayList(u32) = .empty;
    defer prompt.deinit(gpa);
    try prompt.appendSlice(gpa, sch.long[0..20]);
    for (0..news.len + 1) |turn| {
        var one = [_]sch.Client{.{ .prompt = prompt.items, .max = 12 }};
        defer one[0].got.deinit(gpa);
        try sch.runAll(s, &rig.model, &one);
        try testing.expectEqual(@as(?anyerror, null), one[0].err);
        if (turn > 0) try testing.expect(one[0].reused >= prompt.items.len - news[turn - 1] - 1);
        try all.appendSlice(gpa, one[0].got.items);
        try prompt.appendSlice(gpa, one[0].got.items);
        if (turn < news.len) for (0..news[turn]) |i| try prompt.append(gpa, @intCast((i * 53 + 11 * turn + 3) % 250));
    }
    if (drafts) try testing.expect(s.drafted > 0);
    return all.toOwnedSlice(gpa);
}

test "scheduler: short reads as rounds give the replies of prompt chunks, with drafts too" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    for ([_]bool{ false, true }) |drafts| {
        const n0 = short_read.taken;
        const want = try chat(gpa, &rig, drafts, 0);
        defer gpa.free(want);
        try testing.expectEqual(n0, short_read.taken);
        // (a turn's read is its new tokens and the last reply's last one, never fed)
        for ([_]usize{ 64, 10 }, [_]usize{ news.len, 2 }) |most, rounds| {
            const n1 = short_read.taken;
            const got = try chat(gpa, &rig, drafts, most);
            defer gpa.free(got);
            try testing.expectEqualSlices(u32, want, got);
            try testing.expectEqual(rounds, short_read.taken - n1);
        }
    }
    try testing.expect(!rig.gpu.?.failed);
}
