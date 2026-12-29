//! `zn bench prompt`: a prompt read through the whole GPU path on `zn bench step`'s random model at
//! the real shapes, no model needed: ms a chunk with the hyper-connections whole and in slices
//! (prefill_dev.hc_slice), by turns. ZINC_BENCH_LAYERS (4), ZINC_BENCH_STEPS: turns (7),
//! ZINC_BENCH_CTX: tokens (2048), ZINC_XRES_LAYERS: layers whose experts are in VRAM (396 MB each).
//! With ZINC_VK_PROF=2 the kernels' times follow at the end.
const debug_env = @import("debug_env");
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const pd = @import("../../../engine/prompt_processing/prefill_dev.zig");
const sb = @import("../graphics_card/step_bench.zig");
const Gpu = engine.Gpu;

const slices = [_]usize{ 0, 256, 512 };

pub fn run(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer) !u8 {
    defer out.flush() catch {};
    const gpu = Gpu.init(gpa, 0) catch {
        try out.writeAll("zn bench prompt: no GPU\n");
        return 1;
    };
    defer gpu.deinit();
    const vocab = 32768;
    var model = try sb.build(gpa, debug_env.benchLayers(), vocab, null);
    defer model.deinit();
    const s = try engine.offload.upload(gpu, &model, .{ .reserve = 0, .q8 = true, .classes = false });
    if (s.skipped_bytes > 0) {
        try out.print("zn bench prompt: {d} MB did not fit in VRAM\n", .{s.skipped_bytes >> 20});
        return 1;
    }
    const d = try engine.devstep.Dev.init(gpa, gpu, &model);
    defer d.deinit();
    const pool = try engine.Pool.create(gpa, io, debug_env.benchThreads());
    defer pool.destroy();
    const n = std.fmt.parseInt(usize, debug_env.benchCtx() orelse "", 10) catch 2048;
    const toks = try gpa.alloc(u32, n);
    defer gpa.free(toks);
    for (toks, 0..) |*t, i| t.* = @intCast((i * 7919) % vocab);
    const reps = @min(debug_env.benchSteps() orelse 7, 32);
    var t: [slices.len][32]f64 = undefined;
    pd.pin = n;
    defer pd.pin = null;
    defer pd.hc_slice_pin = null;
    for (0..reps + 1) |r| for (slices, 0..) |sl, i| {
        pd.hc_slice_pin = sl;
        var st = try engine.State.init(gpa, &model);
        defer st.deinit();
        st.pool = pool;
        st.gpu = gpu;
        st.trunk = d;
        st.prefill_chunk = n;
        const w0 = Gpu.now();
        _ = try model.prefill(&st, toks, false, null);
        if (r > 0) t[i][r - 1] = @as(f64, @floatFromInt(Gpu.now() - w0)) / 1e6; // (the first makes buffers and pipelines)
    };
    try out.print("{d} layers, one chunk of {d} tokens, medians of {d}\n", .{ model.layers.len, n, reps });
    for (slices, &t) |sl, *x| {
        std.mem.sort(f64, x[0..reps], {}, std.sort.asc(f64));
        try out.print("hyper-connections {s} {d:>4}: {d:.1} ms ({d:.1} to {d:.1})\n", .{ if (sl == 0) "whole      " else "in slices of", sl, x[reps / 2], x[0], x[reps - 1] });
    }
    return 0;
}
