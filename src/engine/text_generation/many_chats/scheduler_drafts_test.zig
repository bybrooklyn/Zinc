//! Drafts for several chats in one batch.
const debug_env = @import("debug_env");
const std = @import("std");
const engine = @import("../../models/qwen4/model.zig");
pub const Slots = @import("slots.zig").Slots;
pub const Scheduler = @import("scheduler.zig").Scheduler;
const devstep = @import("../one_step/devstep.zig");
const scheduler_test = @import("scheduler_test.zig");
pub const testing = scheduler_test.testing;
pub const Session = scheduler_test.Session;
pub const together = scheduler_test.together;
const Rig = scheduler_test.Rig;
const Client = scheduler_test.Client;
const alone = scheduler_test.alone;
const runAll = scheduler_test.runAll;
const long = scheduler_test.long;

/// Greedy replies with drafts in the batch (MTP heads per slot, lookup as a second branch,
/// or lookup alone): each request's reply is plain greedy decoding's.
fn checkSpec(on_gpu: bool, mtp_on: bool, lookup: usize) !void {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, on_gpu);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = on_gpu;
    var mtp: @import("../../chats/session.zig").TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    if (on_gpu and mtp_on) mtp.head.useGpu(rig.gpu.?); // its own device step, shared by the slots
    var set = rig.settings();
    if (mtp_on) set.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 3 };
    set.lookup_depth = lookup;
    var slots = try Slots.init(gpa, &rig.model, set, 4, std.math.maxInt(usize));
    defer slots.deinit();
    const drafts = @import("../../memory_planner/mem.zig").ram.getPtrConst(.drafts);
    const d0 = drafts.get();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5, .mtp = if (mtp_on) &mtp.head else null });
    defer s.destroy();
    if (s.bd) |*b| b.margin = 0; // other users of the GPU leave little free
    try s.start();
    // repetitive prompts, so lookup finds drafts; long replies, so rounds batch
    var rep: [24]u32 = undefined;
    for (&rep, 0..) |*t, i| t.* = @intCast(10 + i % 6);
    var cs = [_]Client{
        .{ .prompt = &rep, .max = 40 },
        .{ .prompt = long[0..14], .max = 36 },
        .{ .prompt = &.{ 11, 22, 33, 11, 22, 33, 11, 22 }, .max = 30 },
        .{ .prompt = &.{200}, .max = 24 },
    };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    // and one alone (Session's rounds: two branches on the device)
    var one = [_]Client{.{ .prompt = &rep, .max = 30 }};
    defer one[0].got.deinit(gpa);
    try runAll(s, &rig.model, &one);
    const want = try alone(gpa, &rig, &one[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    try testing.expect(s.drafted > 0);
    try testing.expect(s.max_batch >= 2);
    if (on_gpu) try testing.expect(s.bd.?.steps > 0);
    // the ledger: the slots' heads' drafter buffers and, past them, their tails are `drafts`
    var bufs: u64 = 0;
    for (s.drafts.slots) |x| if (x) |sl| {
        bufs += 3 * sl.md.hidden.len * @sizeOf(f32);
    };
    if (mtp_on) try testing.expect(bufs > 0 and drafts.get() - d0 > bufs) else try testing.expectEqual(d0, drafts.get());
}

test "scheduler: drafts inside the batch keep greedy replies (host; MTP, MTP + lookup, lookup)" {
    try checkSpec(false, true, 0);
    try checkSpec(false, true, 3);
    try checkSpec(false, false, 3);
}

test "scheduler: drafts inside the batch on the GPU trunk keep greedy replies" {
    if (!together) return error.SkipZigTest; // (no drafts there either)
    try checkSpec(true, true, 0);
    try checkSpec(true, true, 3);
    try checkSpec(true, false, 3);
}

/// Drafts from the known replies (some right, some wrong): keeps no state, so every slot
/// can share it.
pub const Oracle = struct {
    prompts: []const []const u32,
    replies: []const []const u32,
    wrong: usize, // a draft at this index is spoiled every few rounds

    pub fn drafter(o: *Oracle) @import("../../speculative_decoding/spec.zig").Drafter {
        return .{ .ctx = o, .propose = propose };
    }

    fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
        const o: *Oracle = @ptrCast(@alignCast(ctx));
        for (o.prompts, o.replies) |p, r| {
            if (history.len <= p.len or !std.mem.eql(u32, p, history[0..p.len])) continue;
            const at = history.len - p.len; // replies so far, the pending one included
            if (at > r.len or !std.mem.eql(u32, r[0..at], history[p.len..])) continue;
            const n = @min(out.len, r.len - at);
            @memcpy(out[0..n], r[at..][0..n]);
            if (at % 3 == 1 and o.wrong < n) out[o.wrong] = (out[o.wrong] + 1) % 320;
            return n;
        }
        return 0;
    }
};

test "scheduler: drafts kept and cut per request in the batch, two branches alone, as plain greedy" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |on_gpu| {
        if (on_gpu and !together) continue;
        var rig: Rig = undefined;
        rig.init(gpa, on_gpu) catch |e| {
            if (e == error.SkipZigTest) continue;
            return e;
        };
        defer rig.deinit();
        defer devstep.gpu_attn = false;
        devstep.gpu_attn = on_gpu;
        var cs = [_]Client{
            .{ .prompt = long[0..14], .max = 40 },
            .{ .prompt = &.{ 11, 22, 33, 44, 55 }, .max = 36 },
            .{ .prompt = &.{200}, .max = 30 },
            .{ .prompt = &.{ 3, 141, 59, 26, 5, 35 }, .max = 33 },
        };
        defer for (&cs) |*c| c.got.deinit(gpa);
        var ps: [cs.len][]const u32 = undefined;
        var rs: [cs.len][]u32 = undefined;
        for (&cs, &ps, &rs) |*c, *p, *r| {
            p.* = c.prompt;
            r.* = try alone(gpa, &rig, c);
        }
        defer for (rs) |r| gpa.free(r);
        var first: Oracle = .{ .prompts = &ps, .replies = &rs, .wrong = 1 };
        var second: Oracle = .{ .prompts = &ps, .replies = &rs, .wrong = 0 };
        var set = rig.settings();
        set.speculative = .{ .drafter = first.drafter(), .max_draft = 3, .alt = second.drafter() };
        var slots = try Slots.init(gpa, &rig.model, set, 4, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0; // other users of the GPU leave little free
        try s.start();
        try runAll(s, &rig.model, &cs);
        for (&cs, rs) |*c, r| {
            try testing.expectEqual(@as(?anyerror, null), c.err);
            try testing.expectEqualSlices(u32, r, c.got.items);
        }
        try testing.expect(s.accepted > 0 and s.accepted < s.drafted); // kept and cut
        try testing.expect(s.max_batch >= 2);
        // alone: on the device, the two drafters' branches in one round
        for (&cs, rs) |*c, r| {
            var one = [_]Client{.{ .prompt = c.prompt, .max = c.max }};
            defer one[0].got.deinit(gpa);
            try runAll(s, &rig.model, &one);
            try testing.expectEqualSlices(u32, r, one[0].got.items);
        }
        if (on_gpu) try testing.expect(s.trees > 0 and s.bd.?.steps > 0);
        if (!on_gpu) continue;
        // streams without a VRAM slot beside one with: each round alone, kept in turn
        var slots2 = try Slots.init(gpa, &rig.model, set, 4, std.math.maxInt(usize));
        defer slots2.deinit();
        const s2 = try Scheduler.create(gpa, testing.io, &slots2, .{ .chunk = 5 });
        defer s2.destroy();
        s2.bd.?.margin = 0;
        try s2.start();
        var first_one = [_]Client{.{ .prompt = cs[0].prompt, .max = 4 }};
        defer first_one[0].got.deinit(gpa);
        try runAll(s2, &rig.model, &first_one);
        s2.bd.?.margin = std.math.maxInt(u64);
        var again: [cs.len]Client = undefined;
        for (&again, &cs) |*a, c| a.* = .{ .prompt = c.prompt, .max = c.max };
        defer for (&again) |*c| c.got.deinit(gpa);
        try runAll(s2, &rig.model, &again);
        for (&again, rs) |*c, r| try testing.expectEqualSlices(u32, r, c.got.items);
        try testing.expect(s2.bd.?.on_host > 0 and s2.accepted > 0);
    }
}

test "scheduler: adaptive rounds alone pick drafts by expert cost (spec_sel), as plain greedy" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |on_gpu| {
        if (on_gpu and !together) continue;
        var rig: Rig = undefined;
        rig.init(gpa, on_gpu) catch |e| {
            if (e == error.SkipZigTest) continue;
            return e;
        };
        defer rig.deinit();
        defer devstep.gpu_attn = false;
        devstep.gpu_attn = on_gpu;
        var c: Client = .{ .prompt = long[0..14], .max = 40 };
        defer c.got.deinit(gpa);
        const want = try alone(gpa, &rig, &c);
        defer gpa.free(want);
        var ps = [_][]const u32{c.prompt};
        var rs = [_][]u32{want};
        var first: Oracle = .{ .prompts = &ps, .replies = &rs, .wrong = 1 };
        var second: Oracle = .{ .prompts = &ps, .replies = &rs, .wrong = 0 };
        var set = rig.settings();
        set.speculative = .{ .drafter = first.drafter(), .max_draft = 3, .alt = second.drafter(), .adapt = true };
        var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0;
        try s.start();
        var one = [_]Client{c};
        one[0].got = .empty;
        defer one[0].got.deinit(gpa);
        try runAll(s, &rig.model, &one);
        try testing.expectEqualSlices(u32, want, one[0].got.items);
        var logged: u64 = 0; // solo rounds logged their rows' routing
        for (slots.sessions) |*o| if (o.*) |*ss| if (ss.spec_sel) |sl| {
            logged += sl.recall.rows;
        };
        try testing.expect(logged > 0);
    }
}

test "scheduler: tokens a second for 1, 2, 4 streams (ZINC_BENCH_BATCH=1)" {
    if (!debug_env.benchBatch()) return error.SkipZigTest;
    const gpa = testing.allocator;
    const names = [_][]const u8{ "host", "gpu", "gpu+mirrors" };
    defer devstep.gpu_attn = false;
    for ([_]u8{ 0, 1, 2 }) |mode| { // host, GPU, GPU with attention mirrors
        const on_gpu = mode > 0;
        devstep.gpu_attn = mode == 2;
        var rig: Rig = undefined;
        rig.init(gpa, on_gpu) catch continue;
        defer rig.deinit();
        // every token but EOS: each stream runs its 400
        var ids: [319]u32 = undefined;
        for (&ids, 0..) |*x, i| x.* = @intCast(if (i < 7) i else i + 1);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var set = rig.settings();
        set.output = try engine.RestrictedOutput.init(arena.allocator(), &ids);
        var slots = try Slots.init(gpa, &rig.model, set, 4, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{});
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0; // other users of the GPU leave little free
        try s.start();
        for (0..2) |rep| { // the session alone, without the scheduler (once to warm up)
            var x = try Session.init(gpa, &rig.model, null);
            defer x.deinit();
            x.st.gpu = rig.gpu;
            x.st.dev = rig.dev;
            x.st.trunk = rig.dev;
            x.output = set.output;
            const t0 = std.Io.Timestamp.now(testing.io, .awake).nanoseconds;
            const out = try x.generate(gpa, long[0..8], 400, null, .{});
            defer gpa.free(out);
            const ns: f64 = @floatFromInt(std.Io.Timestamp.now(testing.io, .awake).nanoseconds - t0);
            if (rep == 1) std.debug.print("{s} session alone: {d} tokens, {d:.0} tok/s\n", .{ names[mode], out.len, @as(f64, @floatFromInt(out.len)) / ns * 1e9 });
        }
        for ([_]usize{ 1, 2, 4 }) |n| {
            var cs: [4]Client = undefined;
            for (cs[0..n], 0..) |*c, i| c.* = .{ .prompt = long[i .. i + 8], .max = 400 };
            defer for (cs[0..n]) |*c| c.got.deinit(gpa);
            const t0 = std.Io.Timestamp.now(testing.io, .awake).nanoseconds;
            try runAll(s, &rig.model, cs[0..n]);
            const ns: f64 = @floatFromInt(std.Io.Timestamp.now(testing.io, .awake).nanoseconds - t0);
            var toks: usize = 0;
            for (cs[0..n]) |*c| toks += c.got.items.len;
            std.debug.print("{s} {d} streams: {d} tokens, {d:.0} tok/s\n", .{ names[mode], n, toks, @as(f64, @floatFromInt(toks)) / ns * 1e9 });
        }
    }
}
