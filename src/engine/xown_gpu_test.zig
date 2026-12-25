//! Experts in slots on the GPU of a Mac (or -Dmetal-sim): the bits the CPU gives beside the GPU, with
//! all of them there, a third of them, and memory that comes and goes between the words.
const std = @import("std");
const testing = std.testing;
const mz = @import("model.zig");
const xtier = @import("xtier.zig");
const xown = @import("xown.zig");
const xwrap = @import("xwrap.zig");
const offload = @import("offload.zig");
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const Slotted = @import("xown_test.zig").Slotted;

const ntok = 20;
const Way = enum { cpu_beside, gpu, few_slots, comes_and_goes };
const Seen = struct { logits: [ntok][]f32, layers: u64 = 0, missed: u64 = 0 };

fn run(a: std.mem.Allocator, way: Way) !Seen {
    var s: Slotted = undefined;
    try s.init();
    defer s.deinit();
    const m = &s.f.model;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    xwrap.room_test = 0; // (not whole layers in place)
    defer xwrap.room_test = null;
    _ = try offload.upload(gpu, m, .{ .reserve = 0 });
    var st = try mz.State.init(testing.allocator, m);
    defer st.deinit();
    const d = try Dev.init(testing.allocator, gpu, m);
    defer d.deinit();
    st.gpu = gpu;
    try d.push(&st);
    st.dev = d;
    defer st.dev = null;
    xtier.current = s.f.t;
    defer xtier.current = null; // (before Dev.deinit: the slots are asked for by then)
    d.xs_off = way == .cpu_beside;
    _ = s.o.budget(s.o.chunkBytes());
    const full = s.o.owner;
    if (way == .few_slots) s.o.owner = full[0 .. s.f.t.hot.len / 3];
    defer s.o.owner = full;
    var r: Seen = .{ .logits = undefined };
    var id: u32 = 7;
    for (&r.logits, 0..) |*out, t| {
        if (way == .comes_and_goes) _ = s.o.budget(if (t % 6 == 4) 0 else s.o.chunkBytes());
        const lg = (try m.step(&st, id, true)).?;
        out.* = try a.dupe(f32, lg);
        id = @intCast(std.mem.indexOfMax(f32, lg));
        try s.settle(); // (what was sent for is in at the next word)
    }
    if (d.xs) |x| {
        r.layers = x.layers_run;
        r.missed = x.missed;
        try testing.expectEqual(x.sent, x.served);
        x.deinit();
        d.xs = null;
    }
    try testing.expectEqual(@as(u32, 0), s.o.busy.load(.monotonic));
    return r;
}

test "Metal: experts in slots on the GPU, the missing ones read meanwhile: the bits of the CPU beside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try run(a, .cpu_beside);
    try testing.expectEqual(@as(u64, 0), want.layers);
    var missed: [3]u64 = undefined;
    for ([_]Way{ .gpu, .few_slots, .comes_and_goes }, &missed) |way, *n| {
        const got = try run(a, way);
        for (want.logits, got.logits) |w, g| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(w), std.mem.sliceAsBytes(g));
        try testing.expect(got.layers > 0 and got.missed > 0);
        n.* = got.missed;
    }
    try testing.expect(missed[0] < missed[1]); // a third of the slots: more to read
}
