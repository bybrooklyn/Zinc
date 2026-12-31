const std = @import("std");
const gptq = @import("gptq.zig");
const gq = @import("gptq_gpu.zig");
const testkit = @import("../../../tests/testkit.zig");

extern "c" fn zinc_tcq3r_encode(tries: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, codes: [*]u8, scales: [*]u16, ss: usize, e: [*]f32) f32;
extern "c" fn zinc_tcq3r_pack_row(codes: [*]const u8, r: usize, tile: [*]u8) void;
extern "c" fn zinc_tcq3r_row_codes(tile: [*]const u8, scale: u16, rr: usize, out: [*]u8) void;

/// The CPU's solve: gptq.solveOn's walk over the groups with zinc_tcq3r_encode. Returns the weighted error.
fn cpuSolve(rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, e: []f32, t: []f32, codes: []u8, scales: []u16) f64 {
    const la = @import("../../../engine/hardware/cpu/linalg.zig");
    const ng = d / 128;
    var err: f64 = 0;
    for (0..ng) |g| {
        const b0 = g * 128;
        for (0..rows) |r| @memcpy(t[r * 128 ..][0..128], w[r * d + b0 ..][0..128]);
        if (b0 > 0) la.gemm(rows, 128, b0, 1, e.ptr, d, c.ptr + b0, d, t.ptr, 128);
        var r0: usize = 0;
        while (r0 < rows) : (r0 += 16) {
            var cd: [16 * 128]u8 = undefined;
            err += zinc_tcq3r_encode(5, t.ptr + r0 * 128, w.ptr + r0 * d + b0, c.ptr + b0 * d + b0, d, v.ptr + b0, &cd, scales.ptr + r0 * ng + g, ng, e.ptr + r0 * d + b0);
            for (0..16) |i| @memcpy(codes[(r0 + i) * d + b0 ..][0..128], cd[i * 128 ..][0..128]);
        }
    }
    return err;
}

/// The values the file holds: each row packed into its tile and read back by the reference decoder.
fn decode(rows: usize, d: usize, codes: []const u8, scales: []const u16, out: []f32) void {
    const ng = d / 128;
    for (0..rows) |r| for (0..ng) |g| {
        var tile: [384]u8 = @splat(0);
        var q: [128]u8 = undefined;
        const sc = scales[r * ng + g];
        zinc_tcq3r_pack_row(codes[r * d + g * 128 ..].ptr, r % 8, &tile);
        zinc_tcq3r_row_codes(&tile, sc, r % 8, &q);
        const s: f32 = @as(f16, @bitCast(sc & 0x7FE0));
        for (q, out[r * d + g * 128 ..][0..128]) |code, *x| x.* = s * (@as(f32, @floatFromInt(code)) - 127.5);
    };
}

fn check(a: std.mem.Allocator, s: *gq.Slot, name: []const u8, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const ng = d / 128;
    const e = try al.alloc(f32, rows * d);
    const t = try al.alloc(f32, rows * 128);
    var codes: [2][]u8 = undefined;
    var scales: [2][]u16 = undefined;
    var q: [2][]f32 = undefined;
    for (0..2) |i| {
        codes[i] = try al.alloc(u8, rows * d);
        scales[i] = try al.alloc(u16, rows * ng);
        q[i] = try al.alloc(f32, rows * d);
    }
    const cpu_err = cpuSolve(rows, d, w, c, v, e, t, codes[0], scales[0]);
    try s.solveTrellis3r(5, rows, d, w, c, v, codes[1], @ptrCast(scales[1]));
    for (0..2) |i| decode(rows, d, codes[i], scales[i], q[i]);
    // the card's own e, as outErr reads it
    const ce = try al.alloc(f32, rows * d);
    try s.readErr(ce);
    var codes_off: usize = 0;
    var scales_off: usize = 0;
    var values_off: usize = 0;
    for (codes[0], codes[1]) |x, y| codes_off += @intFromBool(x != y);
    for (scales[0], scales[1]) |x, y| scales_off += @intFromBool(x != y);
    for (q[0], q[1]) |x, y| values_off += @intFromBool(x != y);
    std.debug.print("tcq3r {s} {d}x{d}: codes off {d}, scales off {d}, decoded values off {d}; CPU error {d}\n", .{ name, rows, d, codes_off, scales_off, values_off, cpu_err });
    for (w, q[1], ce) |x, y, z| try std.testing.expectEqual(x - y, z);
    try std.testing.expectEqualSlices(u8, codes[0], codes[1]);
    try std.testing.expectEqualSlices(u16, scales[0], scales[1]);
    try std.testing.expectEqualSlices(f32, q[0], q[1]);
}

/// H = X^T X of correlated inputs (x = z A, columns of very different scale), then GPTQ's C and weights.
fn factor(a: std.mem.Allocator, rnd: std.Random, d: usize, n: usize, h: []f32, v: []f32) !void {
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
    gptq.gram(x, n, d, xt, h);
    const scratch = try a.alloc(f32, 128 * d);
    defer a.free(scratch);
    try gptq.prepare(h, d, 0.01, scratch, v);
}

test "gptq tcq3r: rounding on the GPU matches zinc_tcq3r_encode" {
    if (!gptq.trellis_ok) return testkit.skip("the encoder needs AVX-512", .{});
    const a = std.testing.allocator;
    const dev = gq.Dev.init(a) orelse return testkit.noGpu("no CUDA device", .{});
    defer dev.deinit();
    const s = try dev.acquire();
    defer dev.release(s);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var prng = std.Random.DefaultPrng.init(2612);
    const rnd = prng.random();

    // random blocks: C small and dense, weights of rows and columns over decades; one row zero
    {
        const rows = 16;
        const d = 128;
        for (0..4) |k| {
            const w = try al.alloc(f32, rows * d);
            for (w, 0..) |*x, i| x.* = rnd.floatNorm(f32) * std.math.pow(f32, 10, @floatFromInt(@as(i32, @intCast((i / d + k) % 5)) - 2));
            if (k == 1) @memset(w[0..d], 0);
            const c = try al.alloc(f32, d * d);
            @memset(c, 0);
            for (0..d) |i| for (i + 1..d) |j| {
                c[i * d + j] = rnd.floatNorm(f32) * 0.08;
            };
            var v: [d]f32 = undefined;
            for (&v) |*x| x.* = 0.01 + rnd.float(f32);
            try check(a, s, "random", rows, d, w, c, &v);
        }
    }
    // a whole matrix: several groups, the feedback across them
    {
        const rows = 64;
        const d = 512;
        const h = try al.alloc(f32, d * d);
        const v = try al.alloc(f32, d);
        try factor(a, rnd, d, 2048, h, v);
        const w = try al.alloc(f32, rows * d);
        for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
        try check(a, s, "matrix", rows, d, w, h, v);
    }
    // experts a second at the real sizes, after the check: gate_up 1024 x 2048, down 2048 x 512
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
        const codes = try al.alloc(u8, rows * d);
        const scales = try al.alloc(f16, rows * d / 128);
        try s.solveTrellis3r(5, rows, d, w, c, v, codes, scales);
        const from = std.Io.Clock.awake.now(std.testing.io);
        for (0..3) |_| try s.solveTrellis3r(5, rows, d, w, c, v, codes, scales);
        sec.* = @as(f64, @floatFromInt(from.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds)) / 3e9;
    }
    const one = secs[0] + secs[1];
    std.debug.print("tcq3r on the card: gate_up {d:.3} s, down {d:.3} s, {d:.2} experts/s, 10240 experts {d:.0} min (solve only)\n", .{ secs[0], secs[1], 1 / one, 10240 * one / 60 });
}
