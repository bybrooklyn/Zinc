const std = @import("std");
const testing = std.testing;
const gg = @import("gptq_grid.zig");
const gptq = @import("gptq.zig");
const tcq = @import("../formats/tcq.zig");
const gq = @import("gptq_gpu.zig");
const qmat = @import("../formats/qmat.zig");
const la = @import("../../../engine/hardware/cpu/linalg.zig");
const testkit = @import("../../../tests/testkit.zig");
const hal = @import("../../../engine/hardware/hal.zig");

/// w [rows x d] and correlated inputs x [n x d], then GPTQ's C and vjj2 for x.
fn setup(gpa: std.mem.Allocator, rows: usize, d: usize, n: usize, w: []f32, c: []f32, vjj2: []f32) !void {
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    for (w[0 .. rows * d]) |*v| v.* = r.floatNorm(f32);
    const x = try gpa.alloc(f32, n * d);
    defer gpa.free(x);
    for (0..n) |t| {
        const m = r.floatNorm(f32);
        for (0..d) |j| x[t * d + j] = r.floatNorm(f32) + 0.5 * m;
    }
    const xt = try gpa.alloc(f32, n * d);
    defer gpa.free(xt);
    gptq.gram(x, n, d, xt, c);
    const sc = try gpa.alloc(f32, 128 * d);
    defer gpa.free(sc);
    try gptq.prepare(c, d, 0.01, sc, vjj2);
}

test "grid GPTQ on uniform levels equals gptq.solve; LUT and trellis stay close" {
    const gpa = testing.allocator;
    const rows = 16;
    const d = 256;
    const w = try gpa.alloc(f32, rows * d);
    defer gpa.free(w);
    const c = try gpa.alloc(f32, d * d);
    defer gpa.free(c);
    const v = try gpa.alloc(f32, d);
    defer gpa.free(v);
    try setup(gpa, rows, d, 512, w, c, v);
    const e = try gpa.alloc(f32, rows * d);
    defer gpa.free(e);
    const t = try gpa.alloc(f32, rows * 128);
    defer gpa.free(t);
    const codes = try gpa.alloc(u8, rows * d);
    defer gpa.free(codes);
    const scales = try gpa.alloc(f16, rows * d / 128);
    defer gpa.free(scales);
    const base = gptq.solve(.{ .bits = 3, .levels = 8, .group = 128 }, rows, d, w, c, v, e, t, codes, scales);
    const uni = [_]f32{ -7, -5, -3, -1, 1, 3, 5, 7 };
    const g = gg.grid(.{ .levels = &uni }, rows, d, w, c, v, e, t);
    try testing.expectApproxEqRel(base, g, 1e-3);
    const lut = gg.grid(.{ .levels = &gg.lm8 }, rows, d, w, c, v, e, t);
    try testing.expect(lut < 1.05 * base);
    const cb = tcq.Codebook.train(7, 64, 3);
    const tr = gg.trellisSteps(&cb, 1.0, rows, d, w, c, v, e, t, scales, null);
    try testing.expect(std.math.isFinite(tr) and tr < 1.5 * base);
}

test "quantAlt runs both prototypes at 3 and 4 bits, and with no tokens" {
    const gpa = testing.allocator;
    const rows = 16;
    const d = 256;
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    const w = try gpa.alloc(f32, rows * d);
    defer gpa.free(w);
    for (w) |*v| v.* = r.floatNorm(f32);
    const x = try gpa.alloc(f32, 64 * d);
    defer gpa.free(x);
    for (x) |*v| v.* = r.floatNorm(f32);
    const avg = try @import("gptq_layer.zig").avgRows(gpa, null, x, d);
    defer gpa.free(avg);
    const e = try gpa.alloc(f32, rows * d);
    defer gpa.free(e);
    const cb = tcq.Codebook.train(7, 64, 2);
    for ([_]usize{ 64, 0 }) |n| for ([_]u8{ 3, 4 }) |bits| for ([_]gg.Alt{ .lut, .tcq }) |alt| {
        try gg.quantAlt(gpa, alt, &cb, bits, rows, d, w, x[0 .. n * d], n, avg, .{}, e);
        var en: f64 = 0;
        var er: f64 = 0;
        for (w, e) |a, b| {
            en += a * a;
            er += b * b;
        }
        try testing.expect(er > 0 and er < 0.2 * en);
    };
}

test "quantTcq3: the tiles and scales decode to w - e exactly, with tokens and without" {
    const gpa = testing.allocator;
    const xmat = @import("../../../engine/experts/loading/xmat.zig");
    const rows = 16;
    const d = 256;
    var prng = std.Random.DefaultPrng.init(12);
    const r = prng.random();
    const w = try gpa.alloc(f32, rows * d);
    defer gpa.free(w);
    for (w) |*v| v.* = r.floatNorm(f32);
    const x = try gpa.alloc(f32, 64 * d);
    defer gpa.free(x);
    for (x) |*v| v.* = r.floatNorm(f32);
    const avg = try @import("gptq_layer.zig").avgRows(gpa, null, x, d);
    defer gpa.free(avg);
    const e = try gpa.alloc(f32, rows * d);
    defer gpa.free(e);
    const tiles = try gpa.alloc(u8, rows / 8 * d / 128 * 384);
    defer gpa.free(tiles);
    const sc = try gpa.alloc(u16, rows / 8 * d / 128 * 8);
    defer gpa.free(sc);
    var table: xmat.TcqTable = undefined;
    for (&table, tcq.cb7) |*t, c| t.* = @intCast(@as(i16, c) + 128);
    for ([_]usize{ 64, 0 }) |n| {
        const s = try gg.quantTcq3(gpa, rows, d, w, x[0 .. n * d], n, avg, .{}, e, tiles, sc);
        if (n > 0) try testing.expect(s[1] < 0.1 * s[0]);
        var m = xmat.XMat.init(.tcq3, rows, d, tiles.ptr, sc.ptr);
        m.table = &table;
        var codes: [d]u8 = undefined;
        for (0..rows) |row| {
            m.rowCodes(row, &codes);
            for (0..d) |j| {
                const ws: f32 = @floatCast(@as(f16, @bitCast(m.scaleAt(row, j / 128))));
                const q = ws * @as(f32, @floatFromInt(@as(i32, codes[j]) - 128));
                try testing.expectEqual(@as(u32, @bitCast(w[row * d + j] - q)), @as(u32, @bitCast(e[row * d + j])));
            }
        }
    }
}

/// Grid sizes: 3, 4, 8, 16, 32, 64, 256 and 4096 levels (1.58, 2, 3, 4, 5, 6, 8 and 12 bits). The CPU solver stores
/// codes as bytes, so it runs the sizes up to 256.
const card_sizes = [_]u32{ 3, 4, 8, 16, 32, 64, 256, 4096 };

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
    for (card_sizes) |L| {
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

    for (card_sizes) |L| {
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
