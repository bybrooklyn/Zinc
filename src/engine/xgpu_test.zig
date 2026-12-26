//! A part of the experts on the GPU of a Mac (or -Dmetal-sim): the bits the CPU gives beside the GPU, from slots
//! of our own (all of them there, a third, memory that comes and goes) and from the mapped file's pages.
const std = @import("std");
const testing = std.testing;
const mz = @import("model.zig");
const xtier = @import("xtier.zig");
const xpaged = @import("xpaged.zig");
const xwrap = @import("xwrap.zig");
const offload = @import("offload.zig");
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const xgpu = @import("xgpu.zig");
const Slotted = @import("xown_test.zig").Slotted;

const ntok = 20;
const Way = enum { cpu_beside, slots, few_slots, comes_and_goes, file };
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
    xgpu.on_test = way != .cpu_beside;
    defer xgpu.on_test = null;
    if (way == .file) s.o.destroy(); // (the tier of file pages is what stays)
    const own = way != .file;
    if (own) _ = s.o.budget(s.o.chunkBytes());
    const full = if (own) s.o.owner else undefined;
    if (way == .few_slots) s.o.owner = full[0 .. s.f.t.hot.len / 3];
    defer if (own) {
        s.o.owner = full;
    };
    var r: Seen = .{ .logits = undefined };
    var id: u32 = 7;
    for (&r.logits, 0..) |*out, t| {
        if (way == .comes_and_goes) _ = s.o.budget(if (t % 6 == 4) 0 else s.o.chunkBytes());
        const lg = (try m.step(&st, id, true)).?;
        out.* = try a.dupe(f32, lg);
        id = @intCast(std.mem.indexOfMax(f32, lg));
        if (own) try s.settle(); // (what was sent for is in at the next word)
        if (way == .file) for (0..s.f.t.hot.len) |i| { // experts come and go
            const hot = i % 5 != t % 5 and i % 2 == 0;
            if (s.f.t.hot[i] != hot) _ = xpaged.apply(s.f.t, s.f.t.paged.?, i, hot);
        };
        if (way == .file and t == 9) d.dropXpf(); // an idle time
    }
    if (d.xs) |x| {
        r.layers = x.layers_run;
        r.missed = x.missed;
        try testing.expectEqual(x.sent, x.served);
        x.deinit();
        d.xs = null;
    }
    if (own) try testing.expectEqual(@as(u32, 0), s.o.busy.load(.monotonic));
    return r;
}

test "Metal: part of the experts on the GPU, the missing ones read meanwhile: the bits of the CPU beside it" {
    if (comptime !hal.metal) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try run(a, .cpu_beside);
    try testing.expectEqual(@as(u64, 0), want.layers);
    var missed: [4]u64 = undefined;
    for ([_]Way{ .slots, .few_slots, .comes_and_goes, .file }, &missed) |way, *n| {
        const got = try run(a, way);
        for (want.logits, got.logits) |w, g| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(w), std.mem.sliceAsBytes(g));
        try testing.expect(got.layers > 0 and got.missed > 0);
        n.* = got.missed;
        try testing.expect(got.missed < got.layers * 3); // (some were there)
    }
    try testing.expect(missed[0] < missed[1]); // a third of the slots: more to read
}
