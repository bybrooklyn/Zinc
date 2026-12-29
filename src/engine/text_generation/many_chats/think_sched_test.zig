//! The thinking cap in the scheduler (engine/text_generation/thinking/think_cap.zig): the same reply as a session's two legs,
//! in one request, and the next turn finds the prompt's end.
const std = @import("std");
const testing = std.testing;
const engine = @import("../../models/qwen4/model.zig");
const Budget = @import("../thinking/think_budget.zig").Budget;
const Scheduler = @import("scheduler.zig").Scheduler;
const Slots = @import("slots.zig").Slots;
const Rig = @import("scheduler_test.zig").Rig;
const Session = engine.Session;

const Rec = struct {
    ids: std.ArrayList(u32) = .empty,
    ask: ?*std.atomic.Value(bool) = null, // "Answer now" once `at` tokens came
    at: usize = 0,

    fn on(r: *Rec, id: u32) !void {
        try r.ids.append(testing.allocator, id);
        if (r.ask) |f| if (r.ids.items.len == r.at) f.store(true, .release);
    }
};

const n_prompt = 400;
const prompt = blk: {
    @setEvalBranchQuota(4000);
    var p: [n_prompt + 20]u32 = undefined; // and a next turn's 20, the reply without its thinking
    for (&p, 0..) |*t, i| t.* = @intCast((i * 31 + 7 + i / 400 * 5) % 250);
    break :blk p;
};
const bridge = [_]u32{ 5, 6, 8, 12, 5, 6 };

/// A </think> the model does not say by itself in its first 300 tokens.
fn endTok(m: *const engine.Model) !u32 {
    var s = try Session.init(testing.allocator, m, null);
    defer s.deinit();
    const free = try s.generate(testing.allocator, prompt[0..n_prompt], 300, null, .{});
    defer testing.allocator.free(free);
    var end: u32 = 20;
    while (std.mem.indexOfScalar(u32, free, end) != null) end += 1;
    return end;
}

const Case = struct { limit: usize, answer: usize = std.math.maxInt(usize), max: usize = 300 };

test "a thinking cap in serve: one request, nothing read twice, the reply a session alone gives" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    const end = try endTok(&rig.model);
    for ([_]usize{ 0, 3 }) |lookup| { // without drafts, and with
        for ([_]Case{ .{ .limit = 200, .answer = 8 }, .{ .limit = 200 }, .{ .limit = 0, .answer = 4 }, .{ .limit = 500, .max = 60 }, .{ .limit = 30, .answer = 50, .max = 36 } }) |c| {
            var set = rig.settings();
            set.lookup_depth = lookup;
            var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
            defer slots.deinit();
            const s = try Scheduler.create(gpa, testing.io, &slots, .{ .prefix_every = 0 });
            defer s.destroy();
            try s.start();
            var alone = try Session.init(gpa, &rig.model, null);
            defer alone.deinit();
            var got: [2]Rec = .{ .{}, .{} };
            defer for (&got) |*r| r.ids.deinit(gpa);
            var bs: [2]Budget = @splat(.{ .limit = c.limit, .end = end, .bridge = &bridge, .answer = c.answer });
            var front = Session.front(gpa, &rig.model, s.runner(), 4096);
            const ended = s.ended;
            for ([_]*Session{ &alone, &front }, &got, &bs) |ss, *r, *b| {
                ss.think = b;
                _ = try ss.generateStream(gpa, prompt[0..n_prompt], c.max, null, .{}, r, Rec.on);
                ss.think = null;
            }
            try testing.expectEqualSlices(u32, got[0].ids.items, got[1].ids.items);
            try testing.expectEqual(alone.truncated, front.truncated);
            try testing.expectEqual(bs[0].thought, bs[1].thought);
            try testing.expectEqual(bs[0].answered, bs[1].answered);
            try testing.expectEqual(bs[0].cut, bs[1].cut);
            try testing.expectEqual(ended + 1, s.ended); // no second request for the answer
            // the next turn without the thinking goes on from the prompt's end ...
            var next: Rec = .{};
            defer next.ids.deinit(gpa);
            _ = try front.generateStream(gpa, &prompt, 2, null, .{}, &next, Rec.on);
            try testing.expectEqual(@as(usize, n_prompt), front.reused_tokens);
        }
    }
}

test "a thinking cap in serve: a turn that sends the whole reply back reads only what is new" {
    try wholeBack(false);
}

test "a thinking cap in serve, on the GPU: the same" {
    defer @import("../one_step/devstep.zig").gpu_attn = false;
    try wholeBack(true);
}

fn wholeBack(on_gpu: bool) !void {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, on_gpu);
    defer rig.deinit();
    const end = try endTok(&rig.model);
    var set = rig.settings();
    set.lookup_depth = 3;
    var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .prefix_every = 0 });
    defer s.destroy();
    if (s.bd) |*x| x.margin = 0;
    try s.start();
    var front = Session.front(gpa, &rig.model, s.runner(), 4096);
    var flag: std.atomic.Value(bool) = .init(false);
    // "Answer now" while it thinks: the bridge comes soon after
    var b: Budget = .{ .limit = 5000, .end = end, .bridge = &bridge, .answer = 6, .answer_now = &flag };
    var r: Rec = .{ .ask = &flag, .at = 20 };
    defer r.ids.deinit(gpa);
    front.think = &b;
    _ = try front.generateStream(gpa, prompt[0..n_prompt], 3000, null, .{}, &r, Rec.on);
    front.think = null;
    try testing.expect(b.cut and b.asked and b.thought >= 20 and b.answered == 6);
    const at = std.mem.indexOfScalar(u32, r.ids.items, end).?;
    try testing.expectEqualSlices(u32, &bridge, r.ids.items[at - bridge.len .. at]);
    try testing.expectEqual(b.thought + bridge.len, at);
    const next = try std.mem.concat(gpa, u32, &.{ prompt[0..n_prompt], r.ids.items, prompt[n_prompt..] });
    defer gpa.free(next);
    var r2: Rec = .{};
    defer r2.ids.deinit(gpa);
    _ = try front.generateStream(gpa, next, 2, null, .{}, &r2, Rec.on);
    try testing.expectEqual(n_prompt + r.ids.items.len - 1, front.reused_tokens); // (its last token was never fed)
}

test "a thought that repeats itself ends as at the cap, and the answer follows" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    const end = try endTok(&rig.model);
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .prefix_every = 0 });
    defer s.destroy();
    try s.start();
    var front = Session.front(gpa, &rig.model, s.runner(), 4096);
    front.guard_repeat = true;
    var b: Budget = .{ .limit = 900, .end = end, .bridge = &bridge, .answer = 8 };
    var r: Rec = .{};
    defer r.ids.deinit(gpa);
    front.think = &b;
    _ = try front.generateStream(gpa, @import("scheduler_test.zig").long[0..24], 1000, null, .{ .temperature = 0, .frequency_penalty = -2 }, &r, Rec.on);
    front.think = null;
    try testing.expect(b.cut and !b.asked and b.thought < 400);
    try testing.expectEqual(@as(usize, 8), b.answered);
    try testing.expect(!front.looping);
    try testing.expectEqualSlices(u32, &bridge, r.ids.items[b.thought..][0..bridge.len]);
}

test "a thought that says the same few sentences in turns ends as at the cap, too" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    var t: @import("lane.zig").Ticket = .{ .prompt = &.{}, .images = &.{}, .max_tokens = 5000, .stop_id = null, .params = .{}, .prng = .init(1), .budget = 5000 };
    defer t.counts.deinit(gpa);
    defer t.circle.deinit(gpa);
    t.think = .init(.{ .limit = 4000, .end = 1, .bridge = &bridge });
    var rng = std.Random.DefaultPrng.init(7);
    var said: [5][20]u32 = undefined;
    for (&said) |*l| for (l) |*id| {
        id.* = rng.random().uintLessThan(u32, 200) + 30; // (none of the bridge's)
    };
    const at = for (0..2000) |i| {
        const n = i / 20;
        if (try s.choose(&t, said[(n * n + n / 5) % 5][i % 20]) == bridge[0]) break i;
    } else 2000;
    try testing.expect(at < 1000 and t.think.?.b.thought == at);
    for (bridge[1..] ++ [_]u32{1}) |id| try testing.expectEqual(id, try s.choose(&t, 40));
    try testing.expectEqual(@as(u32, 40), try s.choose(&t, 40)); // the answer
}
