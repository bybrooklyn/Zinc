//! The device step on Metal (a Mac, or -Dmetal-sim): routed experts in place on the GPU, and by the
//! CPU on the memory they share, give the same bits; both the CPU engine's tokens. And without a
//! kernel the step is the processor's.
const std = @import("std");
const testing = std.testing;
const hal = @import("../../../hardware/hal.zig");
const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const offload = @import("../offload.zig");
const model_zig = @import("../../../models/qwen4/model.zig");
const xwrap = @import("xwrap.zig");
const dt = @import("../../../text_generation/one_step/determinism_test.zig");

const ntok = 12;
const Way = enum { cpu, gpu_experts, shared, released };
const Run = struct { logits: [ntok][]f32, ids: [ntok]u32 };

fn argmax(l: []const f32) u32 {
    var b: u32 = 0;
    for (l, 0..) |v, i| if (v > l[b]) {
        b = @intCast(i);
    };
    return b;
}

fn run(a: std.mem.Allocator, way: Way) !Run {
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    var st = try model_zig.State.init(a, &w.model);
    defer st.deinit();
    const gpu: ?*Gpu = if (way == .cpu) null else Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer if (gpu) |g| g.deinit();
    xwrap.room_test = if (way == .shared) 0 else std.math.maxInt(u64);
    defer xwrap.room_test = null;
    var dev: ?*model_zig.devstep.Dev = null;
    defer if (dev) |d| d.deinit();
    if (gpu) |g| {
        _ = try offload.upload(g, &w.model, .{ .reserve = 0 });
        dev = try model_zig.devstep.Dev.init(a, g, &w.model);
        st.gpu = g;
        try dev.?.push(&st);
        st.dev = dev;
        try testing.expectEqual(way != .shared, dev.?.xw != null);
    }
    var r: Run = undefined;
    var id: u32 = dt.tokens()[0];
    for (0..ntok) |t| {
        if (way == .released and t % 4 == 2) dev.?.dropXpf(); // as after an idle hour
        const lg = (try w.model.step(&st, id, true)).?;
        r.logits[t] = try a.dupe(f32, lg);
        r.ids[t] = argmax(lg);
        id = if (t + 1 < dt.tokens().len and t < 4) dt.tokens()[t + 1] else r.ids[t];
    }
    if (dev) |d| {
        const all = ntok * w.model.layers.len;
        try testing.expectEqual(if (way == .shared) 0 else all, if (d.xw) |x| x.layers_run else 0);
        try testing.expectEqual(if (way == .shared) all else 0, d.xh.layers_run);
    }
    return r;
}

test "Metal: experts in place on the GPU and by the CPU beside it: the same bits, the CPU's tokens" {
    if (!hal.metal) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]?u64{ null, 7 }) |seed| { // plain and rotated experts
        const was = dt.rotate_seed;
        dt.rotate_seed = seed;
        defer dt.rotate_seed = was;
        const here = try run(a, .gpu_experts);
        for ([_]Way{ .shared, .released }) |way| {
            const other = try run(a, way);
            for (here.logits, other.logits) |x, y| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y));
        }
        const cpu = try run(a, .cpu);
        try testing.expectEqualSlices(u32, &cpu.ids, &here.ids);
        // (the trunk's int8 weights and sums differ from the CPU's float ones)
        for (cpu.logits, here.logits) |x, y| for (x, y) |p, q| try testing.expectApproxEqAbs(p, q, 0.15);
    }
}

test "Metal: a missing kernel leaves the step to the processor, whole or in part" {
    if (!hal.metal) return error.SkipZigTest;
    const metal = @import("../../../hardware/apple/metal.zig");
    const a = testing.allocator;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    const gpu = Gpu.init(a, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    defer metal.missing = null;
    metal.missing = "k_moe_out"; // the step needs it: no device step
    try testing.expect(@import("../../../../app/commands/checks/gpu_opt.zig").devstep(a, gpu, &w.model, &out.writer) == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "GPU-resident decode unavailable") != null);
    metal.missing = "k_mx_sel"; // only the experts do: they go to the CPU
    xwrap.room_test = std.math.maxInt(u64);
    defer xwrap.room_test = null;
    const d = @import("../../../../app/commands/checks/gpu_opt.zig").devstep(a, gpu, &w.model, &out.writer).?;
    defer d.deinit();
    try testing.expect(d.xw == null);
}
