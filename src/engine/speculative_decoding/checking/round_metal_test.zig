//! A round of several rows on a Mac's GPU (or -Dmetal-sim) at Qwen4's head sizes: every row has the bits a step
//! gives it, and a round cut back leaves the state of the steps it kept. So drafting changes no word.
const std = @import("std");
const testing = std.testing;
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const mz = @import("../../models/qwen4/model.zig");
const devstep = @import("../../text_generation/one_step/devstep.zig");
const verify_dev = @import("verify_dev.zig");
const dt = @import("../../text_generation/one_step/determinism_test.zig");
const pack = @import("../../hardware/trunk_both_test.zig").pack;

fn differ(what: []const u8, n: usize, at: usize, a: []const f32, b: []const f32) usize {
    var d: usize = 0;
    for (a, b) |x, y| d += @intFromBool(@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)));
    var far: f32 = 0;
    var top: f32 = 0;
    for (a, b) |x, y| {
        far = @max(far, @abs(x - y));
        top = @max(top, @abs(x));
    }
    if (d > 0) std.debug.print("{s}, a round of {d}, {d}: {d} of {d} numbers differ, by {e:.2} of {e:.2} at most\n", .{ what, n, at, d, a.len, far, top });
    return d;
}

test "Metal: rounds of 2, 3 and 5 rows on the GPU give the bits of steps, cut back or not" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = testing.allocator;
    dt.Wide.real_heads = true;
    defer dt.Wide.real_heads = false;
    const attn_was = devstep.gpu_attn;
    defer devstep.gpu_attn = attn_was;
    var bad: usize = 0;
    // the attention on the GPU or the processor; the big matrices as stored, or int8 as in a package
    for ([_]bool{ true, false }) |ga| for ([_]bool{ false, true }) |int8| {
        devstep.gpu_attn = ga;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var w: dt.Wide = undefined;
        try w.init();
        defer w.deinit();
        const m = &w.model;
        if (int8) try pack(arena.allocator(), m);
        // (one each: a Gpu has few places for a step's int8 inputs, and without one it takes the floats)
        var gpus: [2]*Gpu = undefined;
        for (&gpus) |*g| {
            g.* = Gpu.init(gpa, 0) catch return error.SkipZigTest;
            _ = try mz.offload.upload(g.*, m, .{ .q8 = false, .reserve = 0 });
        }
        defer for (gpus) |g| g.deinit();
        for ([_]usize{ 2, 3, 5 }) |n| for ([_]usize{ 1, n - 1, n }) |kept| {
            var devs: [2]*devstep.Dev = undefined;
            var sts: [2]mz.State = undefined;
            for (&devs, &sts, gpus) |*d, *st, gpu| {
                d.* = try devstep.Dev.init(gpa, gpu, m);
                st.* = try mz.State.init(gpa, m);
                st.gpu = gpu;
                try d.*.push(st);
                st.dev = d.*;
                for (0..5) |t| _ = try m.step(st, @intCast(31 + 7 * t), false);
            }
            defer for (&devs, &sts) |d, *st| {
                st.deinit();
                d.deinit();
            };
            const V = m.cfg.vocab_size;
            const toks = [_]u32{ 17, 250, 99, 4, 61 };
            const rows = try gpa.alloc(f32, n * V);
            defer gpa.free(rows);
            // two rounds: the second one starts from what the first left
            for (0..2) |r| {
                try verify_dev.run(m, &sts[0], devs[0], toks[0..n], &.{n}, rows, null);
                try verify_dev.keep(m, &sts[0], devs[0], 0, toks[0..n], kept);
                for (toks[0..kept], 0..) |t, i| bad += differ(if (r == 0) "row" else "row of the second", n, i, (try m.step(&sts[1], t, true)).?, rows[i * V ..][0..V]);
            }
            const a = try gpa.dupe(f32, (try m.step(&sts[0], 9, true)).?);
            defer gpa.free(a);
            bad += differ("the step after", n, kept, (try m.step(&sts[1], 9, true)).?, a);
            for (devs, &sts) |d, *st| try d.pull(st);
            for (sts[0].layers, sts[1].layers, 0..) |*x, *y, li| if (x.gdn) |*g| {
                bad += differ("the state of a layer", n, li, y.gdn.?.s, g.s);
                bad += differ("the history of a layer", n, li, y.gdn.?.hist, g.hist);
            };
        };
        for (gpus) |g| try testing.expect(!g.failed);
    };
    try testing.expectEqual(@as(usize, 0), bad);
}
