//! `zn metal-check`'s last lines: whole decode steps of a small random model (metal_model.zig) on
//! the GPU against the CPU engine, with the experts in place on the GPU and by the CPU beside it;
//! with --bench, four layers at Qwen4's widths timed each way.
const std = @import("std");
const mc = @import("metal_check.zig");
const engine = @import("../../models/qwen4/model.zig");
const xwrap = @import("../../experts/loading/mac/xwrap.zig");
const offload = engine.offload;
const mm = @import("../../../tests/speed/graphics_card/metal_model.zig");
const os = @import("../../../operating_systems/os.zig");
const tape = @import("metal_tape.zig");

pub const Way = enum {
    cpu,
    beside, // the trunk on the GPU, the experts on the CPU in shared memory
    in_place, // everything on the GPU, the experts read from the mapped file

    fn words(w: Way) []const u8 {
        return switch (w) {
            .cpu => "CPU",
            .beside => "GPU, experts by the CPU",
            .in_place => "GPU, experts in place",
        };
    }
};

const Out = struct { logits: []f32, ms: f64 };

/// Steps fed `ids`: every step's logits, and the time a step took after the first `skip`. q8: the
/// GPU's trunk in int8, else the checkpoint's weights; plain: the experts' too, on the CPU.
fn steps(io: std.Io, a: std.mem.Allocator, m: *const engine.Model, way: Way, q8: bool, plain: bool, ids: []const u32, skip: usize) !Out {
    const V = m.cfg.vocab_size;
    var st = try engine.State.init(a, m);
    defer st.deinit();
    const pool = try engine.Pool.create(a, io, os.defaultThreads());
    defer pool.destroy();
    st.pool = pool;
    st.bf16_experts = plain;
    _ = @import("../../../operating_systems/pc.zig").setenv("ZINC_METAL", "1", 1); // this command is the asking
    const gpu: ?*engine.Gpu = if (way == .cpu) null else try engine.Gpu.init(a, 0);
    defer if (gpu) |g| g.deinit();
    const was = xwrap.room_test;
    xwrap.room_test = if (way == .in_place) std.math.maxInt(u64) else 0;
    defer xwrap.room_test = was;
    var dev: ?*engine.devstep.Dev = null;
    defer if (dev) |d| d.deinit();
    if (gpu) |g| {
        _ = try offload.upload(g, m, .{ .q8 = q8, .classes = false, .reserve = 0 });
        dev = try engine.devstep.Dev.init(a, g, m);
        if (way == .in_place and dev.?.xw == null) return error.ExpertsNotInPlace;
        st.gpu = g;
        try dev.?.push(&st);
        st.dev = dev;
    }
    const all = try a.alloc(f32, ids.len * V);
    var t0 = os.monoNs();
    for (ids, 0..) |id, t| {
        if (t == skip) t0 = os.monoNs();
        if (way != .cpu) tape.mark("step {d}", .{t}, false);
        @memcpy(all[t * V ..][0..V], (try m.step(&st, id, true)).?[0..V]);
    }
    return .{ .logits = all, .ms = @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e6 / @as(f64, @floatFromInt(ids.len - skip)) };
}

/// With the checkpoint's own weights only the order of sums and the last bits of exp differ from
/// the CPU: the strict line. The experts take int8 activations, where a last bit can tip a code
/// over a rounding edge (one of 128 moves an expert's output by about 2e-3), so theirs is loose;
/// an int8 trunk, which every GPU of ours runs, looser. Which side runs the experts changes nothing.
pub fn check(io: std.Io, c: *mc.Ctx) !void {
    for ([_]?u64{ null, 7 }) |rotate| {
        var made: mm.Made = undefined;
        try made.init(c.a, null, .{}, rotate);
        defer made.deinit();
        const m = &made.model;
        var ids: [16]u32 = undefined;
        for (&ids) |*x| x.* = c.rnd.uintLessThan(u32, @intCast(m.cfg.vocab_size));
        if (rotate == null) {
            const w = try steps(io, c.a, m, .cpu, false, true, &ids, 0);
            const g = try steps(io, c.a, m, .beside, false, true, &ids, 0);
            try c.report("16 steps, no int8", w.logits, g.logits, 1e-4);
        }
        const want = try steps(io, c.a, m, .cpu, false, false, &ids, 0);
        for ([_]bool{ false, true }) |q8| {
            const beside = try steps(io, c.a, m, .beside, q8, false, &ids, 0);
            const in_place = try steps(io, c.a, m, .in_place, q8, false, &ids, 0);
            var name: [64]u8 = undefined;
            const what = if (rotate != null) "rotated " else "";
            try c.report(try std.fmt.bufPrint(&name, "16 {s}steps {s}", .{ what, if (q8) "int8" else "bf16" }), want.logits, in_place.logits, if (q8) 0.2 else 0.02);
            try c.report("  experts by the CPU", in_place.logits, beside.logits, 0);
        }
    }
}

/// The steps that `--record` writes down on the simulator and `--play` compares on a Mac, launch
/// by launch (engine/hardware/apple/metal_tape.zig). In play each step's logits are held against the CPU's as well.
pub fn tapeRun(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer) !void {
    var prng = std.Random.DefaultPrng.init(5);
    for ([_]?u64{ null, 7 }) |rotate| {
        var made: mm.Made = undefined;
        try made.init(a, null, .{}, rotate);
        defer made.deinit();
        const m = &made.model;
        var ids: [16]u32 = undefined;
        for (&ids) |*x| x.* = prng.random().uintLessThan(u32, @intCast(m.cfg.vocab_size));
        for ([_]struct { way: Way, q8: bool, plain: bool, n: usize }{
            .{ .way = .beside, .q8 = false, .plain = true, .n = 2 },
            .{ .way = .in_place, .q8 = false, .plain = false, .n = 1 },
            .{ .way = .in_place, .q8 = true, .plain = false, .n = 1 },
        }) |x| {
            if (rotate != null and x.plain) continue;
            tape.mark("{s}{s}, {s}", .{ if (rotate != null) "rotated, " else "", x.way.words(), if (x.q8) "int8" else "bf16" }, true);
            const mode = tape.mode;
            tape.mode = .off;
            const want = try steps(io, a, m, .cpu, false, x.plain, ids[0..x.n], 0);
            tape.mode = mode;
            const got = try steps(io, a, m, x.way, x.q8, x.plain, ids[0..x.n], 0);
            const V = m.cfg.vocab_size;
            try out.print("{s}{s}, {s}: logits off by", .{ if (rotate != null) "rotated, " else "", x.way.words(), if (x.q8) "int8" else "bf16" });
            for (0..x.n) |t| try out.print(" {e:.1}", .{mc.worstError(want.logits[t * V ..][0..V], got.logits[t * V ..][0..V])});
            try out.writeAll("\n");
            try out.flush();
        }
    }
}

/// Four layers of Qwen4's forty, each way (int8 trunk). `experts` a layer keeps it under 1.5 GB.
pub fn bench(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer) !void {
    const pool = try engine.Pool.create(a, io, std.Thread.getCpuCount() catch 4);
    var made: mm.Made = undefined;
    try out.writeAll("four layers at Qwen4's widths, 12 random experts a layer (making them takes a while)\n");
    try out.flush();
    const r = made.init(std.heap.page_allocator, pool, .real(12), null);
    pool.destroy();
    try r;
    defer made.deinit();
    var ids: [120]u32 = undefined;
    for (&ids, 0..) |*x, i| x.* = @intCast((i * 37 + 11) % made.model.cfg.vocab_size);
    var said: [3][]const f32 = undefined;
    for ([_]Way{ .cpu, .beside, .in_place }, &said) |way, *l| {
        const o = try steps(io, a, &made.model, way, true, false, &ids, 20);
        try out.print("  {s: <24}: {d:>6.2} ms a step (x10, forty layers: {d:.1} ms and the lm_head's 0.5 GB)\n", .{ way.words(), o.ms, o.ms * 10 });
        try out.flush();
        l.* = o.logits;
    }
    // the check's model is small: at these widths the numbers have to agree too
    try out.print("  logits: both GPU ways {s}; against the CPU's float trunk at most {e:.1} apart\n", .{ if (std.mem.eql(u8, std.mem.sliceAsBytes(said[1]), std.mem.sliceAsBytes(said[2]))) "the same bits" else "DIFFER", mc.worstError(said[0], said[2]) });
    try out.flush();
}
