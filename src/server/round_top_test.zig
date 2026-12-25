//! Rounds whose rows stay in VRAM (round_top.zig) through the scheduler: the same replies, token for
//! token, greedy and sampled, with drafts right and wrong, and where the best 32 do not settle it.
const std = @import("std");
const testing = std.testing;
const Slots = @import("slots.zig").Slots;
const Scheduler = @import("scheduler.zig").Scheduler;
const devstep = @import("../engine/devstep.zig");
const dash = @import("../tok/dash.zig");
const sampler = @import("../tok/sampler.zig");
const round_top = @import("round_top.zig");
const sch = @import("scheduler_test.zig");

fn reply(gpa: std.mem.Allocator, rig: *sch.Rig, known: []const u32, p: sampler.SampleParams, seed: u64, tops: bool) ![]u32 {
    round_top.force = tops;
    defer round_top.force = null;
    const prompt = sch.long[0..14];
    var o: sch.Oracle = .{ .prompts = &.{prompt}, .replies = &.{known}, .wrong = 2 };
    var set = rig.settings();
    set.speculative = .{ .drafter = o.drafter(), .max_draft = 5 };
    var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 8 });
    defer s.destroy();
    s.bd.?.margin = 0;
    try s.start();
    var one = [_]sch.Client{.{ .prompt = prompt, .max = 60, .params = p, .seed = seed }};
    errdefer one[0].got.deinit(gpa);
    try sch.runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    return one[0].got.toOwnedSlice(gpa);
}

test "scheduler: a round's best tokens in place of its rows give the same replies" {
    const gpa = testing.allocator;
    var rig: sch.Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    var some: [24]u32 = undefined;
    for (&some, 0..) |*x, i| x.* = @intCast(i * 13);
    var most: [280]u32 = undefined;
    for (&most, 0..) |*x, i| x.* = @intCast(i);
    const none = std.math.maxInt(u32);
    defer dash.set(&.{}, &.{}, none, none);
    for ([_]struct { []const u32, sampler.SampleParams }{
        .{ &.{}, .{ .temperature = 0 } },
        .{ &.{}, .{ .temperature = 1, .top_p = 0.95, .top_k = 20 } },
        .{ &some, .{ .temperature = 1, .top_p = 0.95, .top_k = 20, .no_dash = true } },
        .{ &some, .{ .temperature = 0, .no_dash = true } },
        .{ &most, .{ .temperature = 0.7, .top_p = 0.9, .top_k = 20, .min_p = 0.01, .no_dash = true } }, // barred past the 32
    }) |case| {
        dash.set(case[0], &.{}, none, none);
        for (1..4) |seed| {
            const known = try reply(gpa, &rig, &.{}, case[1], seed, false);
            defer gpa.free(known);
            const want = try reply(gpa, &rig, known, case[1], seed, false);
            defer gpa.free(want);
            const n0 = round_top.short;
            const w0 = round_top.whole;
            const got = try reply(gpa, &rig, known, case[1], seed, true);
            defer gpa.free(got);
            try testing.expectEqualSlices(u32, want, got);
            try testing.expect(round_top.short + round_top.whole > n0 + w0);
            if (case[0].len < most.len) try testing.expect(round_top.short > n0) else try testing.expect(round_top.whole > w0);
        }
    }
    try testing.expect(!rig.gpu.?.failed);
}
