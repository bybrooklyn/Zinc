const std = @import("std");
const gptq = @import("gptq.zig");
const gq = @import("gptq_gpu.zig");
const qmat = @import("qmat.zig");
const la = @import("linalg.zig");
const testkit = @import("../testkit.zig");
const hal = @import("../gpu/hal.zig");

/// Grid sizes: 3, 4, 8, 16, 32, 64, 256 and 4096 levels (1.58, 2, 3, 4, 5, 6, 8 and 12 bits). The CPU solver stores
/// codes as bytes, so it runs the sizes up to 256.
const sizes = [_]u32{ 3, 4, 8, 16, 32, 64, 256, 4096 };

/// H = X^T X of correlated inputs (as gptq_tcq3r_test): the lower triangle in `hraw`, GPTQ's C and vjj2 from it.
fn factor(a: std.mem.Allocator, rnd: std.Random, d: usize, n: usize, hraw: []f32, c: []f32, v: []f32) !void {
    const x = try a.alloc(f32, n * d);
    defer a.free(x);
    const xt = try a.alloc(f32, n * d);
    defer a.free(xt);
    const basis = try a.alloc(f32, 32 * d);
    defer a.free(basis);
    for (basis) |*m| m.* = rnd.floatNorm(f32);
    for (0..n) |k| {
        var z: [32]f32 = undefined;
        for (&z) |*u| u.* = rnd.floatNorm(f32);
        for (x[k * d ..][0..d], 0..) |*o, j| {
            var sum: f32 = rnd.floatNorm(f32);
            for (z, 0..) |u, i| sum += u * basis[i * d + j] / 4;
            o.* = sum * (0.2 + 3 * @as(f32, @floatFromInt(j % 7)) / 7);
        }
    }
    gptq.gram(x, n, d, xt, hraw);
    @memcpy(c[0 .. d * d], hraw[0 .. d * d]);
    const scratch = try a.alloc(f32, 128 * d);
    defer a.free(scratch);
    try gptq.prepare(c, d, 0.01, scratch, v);
}

/// The CPU solver on one matrix (gptq.solveOn with no bits: the grid), or round to nearest (gptq.rtn). Returns the
/// relative squared output error on hraw; e gets w - q.
fn cpuRel(a: std.mem.Allocator, levels: u32, plain: bool, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, hraw: []const f32, e: []f32) !f64 {
    const fmt = qmat.Format{ .bits = 8, .levels = @intCast(levels), .group = 128 };
    const pc = fmt.paddedCols(d);
    const ng = pc / 128;
    const codes = try a.alloc(u8, rows * pc);
    defer a.free(codes);
    const scales = try a.alloc(f16, rows * ng);
    defer a.free(scales);
    const t = try a.alloc(f32, rows * 128);
    defer a.free(t);
    const ybuf = try a.alloc(f32, 64 * d);
    defer a.free(ybuf);
    const hsym = try a.alloc(f32, d * d);
    defer a.free(hsym);
    if (plain) gptq.rtn(fmt, rows, d, w, v, e, codes, scales) else _ = try gptq.solveOn(null, null, fmt, rows, d, w, c, v, e, t, codes, scales);
    const r = gptq.outErrH(rows, d, w, e, hraw, hsym, ybuf);
    return r[1] / r[0];
}

fn expectSameErr(name: []const u8, levels: u32, cpu: f64, gpu: f64) !void {
    std.debug.print("{s} {d} levels: CPU rel {d:.6}, card rel {d:.6}\n", .{ name, levels, cpu, gpu });
    try std.testing.expect(@abs(cpu - gpu) <= 2e-3 * cpu);
}

test "gptq grid: the card's rounding matches the CPU solver and plain rounding" {
    const a = std.testing.allocator;
    if (!hal.Backend.init(0)) return testkit.noGpu("no CUDA device", .{});
    const dev = gq.Dev.init(a) orelse return testkit.noGpu("no CUDA device", .{});
    defer dev.deinit();
    const s = try dev.acquire();
    defer dev.release(s);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var prng = std.Random.DefaultPrng.init(2612);
    const rnd = prng.random();

    const rows = 64;
    const d = 512;
    const hraw = try al.alloc(f32, d * d);
    const c = try al.alloc(f32, d * d);
    const v = try al.alloc(f32, d);
    try factor(a, rnd, d, 2048, hraw, c, v);
    const hsym = try al.alloc(f32, d * d);
    @memcpy(hsym, hraw);
    la.symmetrize(hsym, d);
    const w = try al.alloc(f32, rows * d);
    for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
    const e_cpu = try al.alloc(f32, rows * d);
    const e_gpu = try al.alloc(f32, rows * d);
    const dots = try al.alloc(f64, rows);
    for ([_]u32{ 3, 4, 32, 64, 256 }) |L| {
        // GPTQ without the scale search (solveGrid's search false) against the CPU solver
        const cpu = try cpuRel(a, L, false, rows, d, w, c, v, hraw, e_cpu);
        try s.solveGrid(L, 0, false, rows, d, w, c, v);
        try s.readErr(e_gpu);
        const gpu = try s.outErr(rows, d, w, &.{}, hsym, true, dots);
        try expectSameErr("gptq", L, cpu, gpu[1] / gpu[0]);
        for (e_cpu, e_gpu) |x, y| try std.testing.expect(@abs(x - y) <= 2e-3 * 0.02 * 4);
        // plain rounding
        const pcpu = try cpuRel(a, L, true, rows, d, w, c, v, hraw, e_cpu);
        try s.solveGrid(L, 0, true, rows, d, w, c, v);
        const pgpu = try s.outErr(rows, d, w, &.{}, hsym, true, dots);
        try expectSameErr("plain", L, pcpu, pgpu[1] / pgpu[0]);
    }
}

test "gptq grid: the error falls with the size and stays below plain rounding" {
    const a = std.testing.allocator;
    if (!hal.Backend.init(0)) return testkit.noGpu("no CUDA device", .{});
    const dev = gq.Dev.init(a) orelse return testkit.noGpu("no CUDA device", .{});
    defer dev.deinit();
    const s = try dev.acquire();
    defer dev.release(s);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var prng = std.Random.DefaultPrng.init(1225);
    const rnd = prng.random();

    const rows = 128;
    const d = 512;
    const hraw = try al.alloc(f32, d * d);
    const c = try al.alloc(f32, d * d);
    const v = try al.alloc(f32, d);
    try factor(a, rnd, d, 2048, hraw, c, v);
    const hsym = try al.alloc(f32, d * d);
    @memcpy(hsym, hraw);
    la.symmetrize(hsym, d);
    const w = try al.alloc(f32, rows * d);
    for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
    const dots = try al.alloc(f64, rows);
    var prev: f64 = std.math.inf(f64);
    std.debug.print("levels | fit only rel | gridErr rel | plain rel\n", .{});
    for (sizes) |L| {
        const g = try s.gridErr(L, rows, d, w, c, v, hsym, dots);
        const p = try s.plainErr(L, rows, d, w, c, v, hsym, dots);
        try s.solveGrid(L, 0, false, rows, d, w, c, v);
        const fo = try s.outErr(rows, d, w, &.{}, hsym, true, dots);
        std.debug.print("{d} | {d:.6} | {d:.6} | {d:.6}\n", .{ L, fo[1] / fo[0], g, p });
        try std.testing.expect(g < prev);
        try std.testing.expect(g <= p);
        prev = g;
    }
}

test "gptq grid: time per expert at the real shapes" {
    const a = std.testing.allocator;
    if (!hal.Backend.init(0)) return testkit.noGpu("no CUDA device", .{});
    const dev = gq.Dev.init(a) orelse return testkit.noGpu("no CUDA device", .{});
    defer dev.deinit();
    const s = try dev.acquire();
    defer dev.release(s);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var prng = std.Random.DefaultPrng.init(4096);
    const rnd = prng.random();

    for (sizes) |L| {
        var secs: [2]f64 = undefined;
        for ([_][2]usize{ .{ 1024, 2048 }, .{ 2048, 512 } }, &secs) |size, *sec| {
            const rows = size[0];
            const d = size[1];
            const w = try al.alloc(f32, rows * d);
            for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
            const c = try al.alloc(f32, d * d);
            @memset(c, 0);
            for (0..d) |i| for (i + 1..d) |j| {
                c[i * d + j] = rnd.floatNorm(f32) * 0.01;
            };
            const v = try al.alloc(f32, d);
            for (v) |*x| x.* = 0.01 + rnd.float(f32);
            const hsym = try al.alloc(f32, d * d);
            @memset(hsym, 0);
            for (0..d) |i| hsym[i * d + i] = 1;
            const dots = try al.alloc(f64, rows);
            _ = try s.gridErr(L, rows, d, w, c, v, hsym, dots);
            const from = std.Io.Clock.awake.now(std.testing.io);
            for (0..3) |_| _ = try s.gridErr(L, rows, d, w, c, v, hsym, dots);
            sec.* = @as(f64, @floatFromInt(from.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds)) / 3e9;
        }
        const one = secs[0] + secs[1];
        std.debug.print("grid {d} levels: gate_up {d:.2} ms, down {d:.2} ms, per expert {d:.2} ms, 10240 experts {d:.1} min\n", .{ L, secs[0] * 1e3, secs[1] * 1e3, one * 1e3, 10240 * one / 60 });
    }
}
