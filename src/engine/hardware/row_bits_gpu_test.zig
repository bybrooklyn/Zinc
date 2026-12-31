//! One token at a time and many at once on a Mac's GPU (or -Dmetal-sim): the same bits, as on the processor.
//! Otherwise how a text was cut into pieces when it was read would decide how it goes on.
const std = @import("std");
const testing = std.testing;
const hal = @import("hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Mat = @import("cpu/mat.zig").Mat;
const mz = @import("../models/qwen4/model.zig");
const dt = @import("../text_generation/one_step/determinism_test.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");

fn differ(a: []const f32, b: []const f32) usize {
    var n: usize = 0;
    for (a, b) |x, y| n += @intFromBool(@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)));
    return n;
}

test "Metal row bits: a matrix times one row or several on the GPU" {
    if (!hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    gpu.act8 = true;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    var bad: usize = 0;
    // the router, a gate of the hyper-connections, a GDN gate, a big one, and one with no int8 inputs
    for ([_][2]usize{ .{ 256, 2048 }, .{ 4, 8192 }, .{ 33, 2048 }, .{ 1100, 512 }, .{ 40, 48 } }) |s| for ([_]bool{ false, true }) |q8| {
        const raw = try a.alloc(u16, s[0] * s[1]);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.02);
        const m: Mat = .{ .enc = .bf16, .rows = s[0], .cols = s[1], .data = std.mem.sliceAsBytes(raw) };
        if (q8) try gpu.uploadQ8(m) else try gpu.upload(m);
        for ([_]usize{ 2, 3, 4, 5, 20 }) |n| {
            const x = try a.alloc(f32, n * s[1]);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const dx = try gpu.allocF32(x.len);
            defer gpu.freeDev(dx);
            const d1 = try gpu.allocF32(s[1]);
            defer gpu.freeDev(d1);
            defer gpu.dropSlots(); // (found by address)
            const dy = try gpu.allocF32(n * s[0]);
            defer gpu.freeDev(dy);
            const one = try a.alloc(f32, n * s[0]);
            const all = try a.alloc(f32, n * s[0]);
            for (0..n) |t| {
                try gpu.put(d1, x[t * s[1] ..][0..s[1]]);
                if (q8) try gpu.quantX(d1, s[1]);
                try gpu.mvDev(m, d1, dy);
                try gpu.get(one[t * s[0] ..][0..s[0]], dy);
            }
            try gpu.put(dx, x);
            try gpu.mmDev(m, n, dx, dy);
            try gpu.get(all, dy);
            const k = differ(one, all);
            if (k > 0) std.debug.print("{s} {d}x{d}, {d} rows: {d} of {d} numbers differ\n", .{ if (q8) "int8" else "bf16", s[0], s[1], n, k, one.len });
            bad += k;
        }
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "Metal row bits: a prompt read in pieces on the GPU, and in single steps" {
    if (!hal.metal) return error.SkipZigTest;
    var bad: usize = 0;
    defer dt.Wide.real_heads = false;
    for ([_]bool{ false, true }) |real| for ([_]bool{ false, true }) |q8| {
        dt.Wide.real_heads = real; // (Qwen4's head sizes have kernels of their own)
        bad += try pieces(q8);
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

fn pieces(q8: bool) !usize {
    const gpa = testing.allocator;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try mz.offload.upload(gpu, m, .{ .q8 = q8, .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, m);
    defer dev.deinit();
    const V = m.cfg.vocab_size;
    var toks: [40]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 11) % V);
    const one = try gpa.alloc(f32, toks.len * V);
    defer gpa.free(one);
    var steps = try mz.State.init(gpa, m);
    defer steps.deinit();
    steps.gpu = gpu;
    try dev.push(&steps);
    steps.dev = dev;
    for (toks, 0..) |t, i| @memcpy(one[i * V ..][0..V], (try m.step(&steps, t, true)).?);
    try dev.pull(&steps);
    var bad: usize = 0;
    for ([_]usize{ 2, 3, 5, 20 }) |k| {
        var st = try mz.State.init(gpa, m);
        defer st.deinit();
        st.gpu = gpu;
        st.trunk = dev;
        st.prefill_chunk = k;
        var at: usize = 0;
        var d: usize = 0;
        while (at < toks.len) : (at += k) {
            const n = @min(k, toks.len - at);
            const got = (try m.prefill(&st, toks[at..][0..n], true, null)).?;
            d += differ(one[(at + n - 1) * V ..][0..V], got);
        }
        if (d > 0) std.debug.print("{s}{s}, pieces of {d}: {d} logits differ\n", .{ if (dt.Wide.real_heads) "real heads, " else "", if (q8) "int8" else "bf16", k, d });
        for (steps.layers, st.layers, 0..) |*a, *b, li| if (a.gdn) |*g| {
            const e = differ(g.s, b.gdn.?.s);
            if (e > 0) std.debug.print("  layer {d}: {d} of {d} numbers of the state differ\n", .{ li, e, g.s.len });
            d += e;
        };
        bad += d;
    }
    try testing.expect(!gpu.failed);
    return bad;
}
