//! A piece given up partway leaves the state of the piece before it, bit for bit.
const std = @import("std");
const testing = std.testing;
const engine = @import("models/qwen4/model.zig");
const State = @import("models/qwen4/state.zig").State;
const testdata = @import("../tests/testdata.zig");
const pf_stop = @import("pf_stop.zig");

const Count = struct {
    looks: usize = 0,
    at: usize,

    fn chunk(_: *anyopaque) anyerror!void {}
    fn stop(p: *anyopaque) anyerror!void {
        const c: *Count = @ptrCast(@alignCast(p));
        if (c.looks == c.at) return error.ClientDisconnected;
        c.looks += 1;
    }
};

test "a piece given up at any layer: reading on gives the bits of a run never stopped" {
    const gpa = testing.allocator;
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, testdata.config);
    defer model.deinit();
    const was = pf_stop.above;
    defer pf_stop.above = was;
    pf_stop.above = 0;
    const prompt = [_]u32{ 3, 9, 27, 81, 5, 15, 45, 7, 21, 63, 11, 33, 99, 13, 39, 17, 51, 19, 57, 23 };
    const per = 6;
    var a = try State.init(gpa, &model);
    defer a.deinit();
    a.prefill_chunk = per;
    const want = try gpa.dupe(f32, (try model.prefill(&a, &prompt, true, null)).?);
    defer gpa.free(want);
    // every layer of the second piece and of the third, and the first of all
    var at: usize = 0;
    while (at < 3 * model.layers.len) : (at += 1) {
        if (at > 0 and at < model.layers.len) continue;
        var b = try State.init(gpa, &model);
        defer b.deinit();
        b.prefill_chunk = per;
        var count: Count = .{ .at = at };
        b.chunk_hook = .{ .ctx = &count, .f = Count.chunk, .stop = Count.stop };
        try testing.expectError(error.ClientDisconnected, model.prefill(&b, &prompt, true, null));
        const done = per * (at / model.layers.len);
        try testing.expectEqual(done, b.pos);
        b.chunk_hook = null;
        const got = (try model.prefill(&b, prompt[done..], true, null)).?;
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want), std.mem.sliceAsBytes(got));
        for (a.layers, b.layers) |*p, *q| {
            if (p.gdn) |g| {
                try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(g.s), std.mem.sliceAsBytes(q.gdn.?.s));
                try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(g.hist), std.mem.sliceAsBytes(q.gdn.?.hist));
            }
            if (p.ple) |x| {
                try testing.expectEqualSlices(u32, x.hist, q.ple.?.hist);
                try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(x.ring), std.mem.sliceAsBytes(q.ple.?.ring));
            }
            if (p.attn) |*x| {
                try testing.expectEqual(x.k.len, q.attn.?.k.len);
                try testing.expectEqual(x.groups.len, q.attn.?.groups.len);
                try testing.expectEqual(x.tail_n, q.attn.?.tail_n);
            }
        }
        // and the written tokens after it
        var sa = try State.init(gpa, &model);
        defer sa.deinit();
        sa.prefill_chunk = per;
        _ = try model.prefill(&sa, &prompt, false, null);
        for ([_]u32{ 2, 4, 8, 16 }) |id| {
            const x = (try model.step(&sa, id, true)).?;
            const y = (try model.step(&b, id, true)).?;
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y));
        }
    }
}
