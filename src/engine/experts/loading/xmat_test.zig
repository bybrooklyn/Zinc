const std = @import("std");
const testing = std.testing;
const xmat = @import("xmat.zig");
const bpx = @import("bpx.zig");
const os = @import("../../../operating_systems/os.zig");
const Kind = xmat.Kind;
const XMat = xmat.XMat;
const G = xmat.G;
const bp2m = @import("../../../model_files/quantization/formats/bp2.zig");
const bp3m = @import("../../../model_files/quantization/formats/bp3.zig");
const q4m = @import("../../../model_files/quantization/formats/q4.zig");

fn randMat(a: std.mem.Allocator, rnd: std.Random, k: Kind, rows: usize, cols: usize, codes: []u8) !XMat {
    const nrt = (rows + 7) / 8;
    const ng = cols / G;
    const data = try a.alignedAlloc(u8, .@"64", nrt * ng * k.tileBytes() + 64); // bp3 gemm reads past
    const sc = try a.alloc(u16, nrt * ng * 8);
    for (codes) |*c| c.* = @intCast(rnd.uintLessThan(u16, k.levels()));
    for (sc) |*s| s.* = @bitCast(@as(f16, @floatCast(0.01 + rnd.float(f32) * 0.02)));
    for (0..nrt) |rt| for (0..ng) |g| {
        var tc: [8][G]u8 = undefined;
        for (0..8) |rr| {
            const r = @min(rt * 8 + rr, rows - 1);
            @memcpy(&tc[rr], codes[r * cols + g * G ..][0..G]);
        }
        xmat.pack(k, &tc, data[(rt * ng + g) * k.tileBytes() ..]);
    };
    return XMat.init(k, rows, cols, data.ptr, sc.ptr);
}

test "every format packs and unpacks the same codes" {
    var prng = std.Random.DefaultPrng.init(71);
    const rnd = prng.random();
    for (Kind.all) |k| {
        var codes: [8][G]u8 = undefined;
        for (&codes) |*row| for (row) |*c| {
            c.* = @intCast(rnd.uintLessThan(u16, k.levels()));
        };
        var tile: [1024]u8 = undefined;
        xmat.pack(k, &codes, &tile);
        var got: [G]u8 = undefined;
        for (0..8) |rr| {
            xmat.unpack(k, tile[0..k.tileBytes()], rr, &got);
            try testing.expectEqualSlices(u8, &codes[rr], &got);
        }
    }
}

test "gemv of every format equals a scalar dot of its codes; gemm equals gemv exactly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(72);
    const rnd = prng.random();
    const rows = 40;
    const cols = 256;
    const T = 9;
    const aq = try a.alignedAlloc(i8, .@"64", T * cols);
    const na = cols / bpx.ag;
    var sum: [T][na]i32 = undefined;
    var sc: [T][na]f32 = undefined;
    var ap: [T][*]const i8 = undefined;
    var sp: [T][*]const i32 = undefined;
    var cp: [T][*]const f32 = undefined;
    for (0..T) |t| {
        var x: [cols]f32 = undefined;
        for (&x) |*v| v.* = rnd.floatNorm(f32);
        bpx.quantAct(&x, aq[t * cols ..][0..cols], &sum[t], &sc[t]);
        ap[t] = aq[t * cols ..].ptr;
        sp[t] = &sum[t];
        cp[t] = &sc[t];
    }
    for (Kind.all) |k| {
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, k, rows, cols, codes);
        var want: [T][rows]f32 = undefined;
        for (0..T) |t| {
            xmat.gemv(&m, ap[t], sp[t], cp[t], &want[t]);
            // the C scalar oracle of each format
            var orc: [rows]f32 = undefined;
            switch (k) {
                .bp2 => xmat.zinc_gemv_bp2g_oracle(&m.asBp2(), ap[t], sp[t], cp[t], &orc),
                .bp3 => @import("../../../model_files/quantization/formats/bp3.zig").quarry_gemv_bp3_oracle(&m.asBp3(), ap[t], sp[t], cp[t], &orc),
                .q4 => @import("../../../model_files/quantization/formats/q4.zig").zinc_gemv_q4_oracle(&m.asQ4(), ap[t], sp[t], cp[t], &orc),
                .q8 => xmat.zinc_gemv_q8_oracle(&m.asQ8(), ap[t], sp[t], cp[t], &orc),
                .q6, .q8s, .tcq3, .tcq4, .tcq3r => @panic("not in Kind.all: its own test below"),
            }
            for (orc, want[t]) |o, g| try testing.expectApproxEqAbs(o, g, 1e-4 * (1 + @abs(o)));
            for (0..rows) |r| {
                var ref: f64 = 0;
                for (0..cols) |c| {
                    const sf: f32 = @as(f16, @bitCast(m.scaleAt(r, c / G)));
                    ref += @as(f64, sf) * (@as(f64, @floatFromInt(codes[r * cols + c])) - k.zp()) * @as(f64, @floatFromInt(aq[t * cols + c])) * sc[t][c / bpx.ag];
                }
                try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), want[t][r], 1e-3 * (1 + @abs(want[t][r])));
            }
        }
        // the rows a code row at a time match
        var got_codes: [cols]u8 = undefined;
        for (0..rows) |r| {
            m.rowCodes(r, &got_codes);
            try testing.expectEqualSlices(u8, codes[r * cols ..][0..cols], &got_codes);
        }
        // batched, whole and over a partial view of the row tiles
        var v = m.tiles(1, m.n_row_tiles);
        v.rows -= 3;
        for ([_]XMat{ m, v }) |mm| {
            var ref: [T][rows]f32 = undefined;
            for (0..T) |t| xmat.gemv(&mm, ap[t], sp[t], cp[t], &ref[t]);
            for ([_]usize{ 1, 2, 5, T }) |nt| {
                var got: [T][rows]f32 = @splat(@splat(0));
                var yp: [T][*]f32 = undefined;
                for (0..nt) |t| yp[t] = &got[t];
                xmat.gemm(&mm, ap[0..nt], sp[0..nt], cp[0..nt], yp[0..nt]);
                for (0..nt) |t| try testing.expectEqualSlices(u32, @ptrCast(ref[t][0..mm.rows]), @ptrCast(got[t][0..mm.rows]));
            }
        }
    }
}

test "tcq3: gemv equals a scalar dot of the weights its codebook gives, the states tail-bite" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(73);
    const rnd = prng.random();
    const tcq = @import("../../../model_files/quantization/formats/tcq.zig");
    const rows = 40;
    const cols = 256;
    const data = try a.alignedAlloc(u8, .@"64", rows / 8 * cols / G * 384);
    rnd.bytes(data); // any bits are a valid stream
    const sc = try a.alloc(u16, rows / 8 * cols / G * 8);
    for (sc) |*s| s.* = @bitCast(@as(f16, @floatCast(0.01 + rnd.float(f32) * 0.02)));
    var table: xmat.TcqTable = undefined;
    for (&table, tcq.cb7) |*t, c| t.* = @intCast(@as(i16, c) + 128);
    var m = XMat.init(.tcq3, rows, cols, data.ptr, sc.ptr);
    m.table = &table;
    // states: row r's weight (step s, j) reads the 7 bits ending 2 past its own 3
    var st: [G]u8 = undefined;
    xmat.unpack(.tcq3, data[0..384], 3, &st);
    for (0..16) |s| for (0..8) |j| {
        const p = 3 * 8 + j;
        try testing.expectEqual(tcq.stepState(7, data[s * 24 ..][0..24], p), st[s * 8 + j]);
    };
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    var aq: [cols]i8 align(64) = undefined;
    var sum: [cols / bpx.ag]i32 = undefined;
    var asc: [cols / bpx.ag]f32 = undefined;
    bpx.quantAct(&x, &aq, &sum, &asc);
    var y: [rows]f32 = undefined;
    xmat.gemv(&m, &aq, &sum, &asc, &y);
    var orc: [rows]f32 = undefined;
    xmat.zinc_gemv_tcq3_oracle(&m.asTcq(), &aq, &sum, &asc, &orc);
    try testing.expectEqualSlices(u32, @ptrCast(&orc), @ptrCast(&y));
    var codes: [cols]u8 = undefined;
    for (0..rows) |r| {
        m.rowCodes(r, &codes);
        var ref: f64 = 0;
        for (0..cols) |c| {
            const sf: f32 = @as(f16, @bitCast(m.scaleAt(r, c / G)));
            ref += @as(f64, sf) * (@as(f64, @floatFromInt(codes[c])) - Kind.tcq3.zp()) * @as(f64, @floatFromInt(aq[c])) * asc[c / bpx.ag];
        }
        try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-3 * (1 + @abs(y[r])));
    }
}

test "q6 and q8s: pack and unpack every code value through the split sub-tiles" {
    for ([_]Kind{ .q6, .q8s }) |k| {
        var codes: [8][G]u8 = undefined;
        for (0..8) |rr| for (0..G) |c| {
            codes[rr][c] = @intCast((rr * G + c) % k.levels()); // 1024 slots cover 0..63 and 0..255
        };
        var tile: [1024]u8 = undefined;
        xmat.pack(k, &codes, &tile);
        var got: [G]u8 = undefined;
        for (0..8) |rr| {
            xmat.unpack(k, tile[0..k.tileBytes()], rr, &got);
            try testing.expectEqualSlices(u8, &codes[rr], &got);
        }
    }
}

test "q6 and q8s: gemv equals an f64 dequantize-then-dot within 1e-4 relative (1e-4 absolute near 0)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(74);
    const rnd = prng.random();
    const rows = 16;
    const cols = 256;
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    var aq: [cols]i8 align(64) = undefined;
    var sum: [cols / bpx.ag]i32 = undefined;
    var asc: [cols / bpx.ag]f32 = undefined;
    bpx.quantAct(&x, &aq, &sum, &asc);
    for ([_]Kind{ .q6, .q8s }) |k| {
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, k, rows, cols, codes);
        var y: [rows]f32 = undefined;
        xmat.gemv(&m, &aq, &sum, &asc, &y);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| {
                const sf: f32 = @as(f16, @bitCast(m.scaleAt(r, c / G)));
                ref += @as(f64, sf) * (@as(f64, @floatFromInt(codes[r * cols + c])) - k.zp()) * @as(f64, @floatFromInt(aq[c])) * asc[c / bpx.ag];
            }
            const want: f32 = @floatCast(ref);
            try testing.expectApproxEqAbs(want, y[r], 1e-4 * (1 + @abs(want)));
        }
    }
}

test "q6 and q8s: tile bytes, zero points, and the header codes" {
    try testing.expectEqual(@as(usize, 768), Kind.q6.tileBytes());
    try testing.expectEqual(@as(usize, 1024), Kind.q8s.tileBytes());
    try testing.expectEqual(@as(u16, 64), Kind.q6.levels());
    try testing.expectEqual(@as(u16, 256), Kind.q8s.levels());
    try testing.expectEqual(@as(f32, 31.5), Kind.q6.zp());
    try testing.expectEqual(@as(f32, 127.5), Kind.q8s.zp());
    try testing.expectEqual(@as(u8, 6), Kind.q6.bits());
    try testing.expectEqual(@as(u8, 8), Kind.q8s.bits());
    try testing.expectEqual(@as(u8, 0x88), Kind.q8s.code());
    try testing.expectEqual(Kind.q6, Kind.ofBits(6).?);
    try testing.expectEqual(Kind.q8, Kind.ofBits(8).?);
    try testing.expectEqual(Kind.q8s, Kind.parse("q8s").?);
    try testing.expectEqual(Kind.q6, Kind.parse("q6").?);
    try testing.expectEqual(Kind.q8s, Kind.ofCode(0x88).?); // plans and files carry both
    try testing.expectEqual(Kind.q6, Kind.ofCode(6).?);
    try testing.expectEqual(@as(?Kind, null), Kind.ofCode(7));
    try testing.expectEqual(@as(u16, 256), Kind.q8s.format().levels);
    try testing.expectEqual(@as(u16, 255), Kind.q8.format().levels); // the legacy q8 is unchanged
    try testing.expect(std.mem.indexOfScalar(Kind, &Kind.all, .q6) == null and std.mem.indexOfScalar(Kind, &Kind.measured, .q8s) != null);
}

fn randSplitInputs(a: std.mem.Allocator, rnd: std.Random, cols: usize, n_tok: usize, ng: usize) !struct { aq: [][]i8, sum: [][]i32, sc: [][]f32 } {
    const aq = try a.alloc([]i8, n_tok);
    const sum = try a.alloc([]i32, n_tok);
    const sc = try a.alloc([]f32, n_tok);
    for (0..n_tok) |t| {
        aq[t] = try a.alignedAlloc(i8, .@"64", cols);
        for (aq[t]) |*v| v.* = @intCast(@as(i32, rnd.int(u8)) - 128);
        sum[t] = try a.alloc(i32, 2 * ng);
        for (sum[t]) |*v| v.* = rnd.intRangeAtMost(i32, -4000, 4000);
        sc[t] = try a.alloc(f32, 2 * ng);
        for (sc[t]) |*v| v.* = 0.001 + rnd.float(f32) * 0.01;
    }
    return .{ .aq = aq, .sum = sum, .sc = sc };
}

test "q6 and q8s: the split gemv and gemm equal gemvSplit within 1e-6 relative (exact int32 dots, same float order)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(91);
    const rnd = prng.random();
    const shapes = [_][2]usize{ .{ 8, 128 }, .{ 27, 256 }, .{ 64, 384 }, .{ 100, 512 } };
    for ([_]Kind{ .q6, .q8s }) |k| for (shapes) |sh| {
        const rows = sh[0];
        const cols = sh[1];
        const ng = cols / G;
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, k, rows, cols, codes);
        const n_tok = 5;
        const in = try randSplitInputs(a, rnd, cols, n_tok, ng);
        // gemv: one token
        var y1: [100]f32 = undefined;
        var ref1: [100]f32 = undefined;
        xmat.gemv(&m, in.aq[0].ptr, in.sum[0].ptr, in.sc[0].ptr, &y1);
        xmat.gemvSplit(&m, in.aq[0].ptr, in.sum[0].ptr, in.sc[0].ptr, &ref1);
        for (0..rows) |r| try testing.expectApproxEqRel(ref1[r], y1[r], 1e-6);
        // gemm: n tokens
        const ys = try a.alloc([]f32, n_tok);
        const refs = try a.alloc([]f32, n_tok);
        const aqp = try a.alloc([*]const i8, n_tok);
        const sump = try a.alloc([*]const i32, n_tok);
        const scp = try a.alloc([*]const f32, n_tok);
        const yp = try a.alloc([*]f32, n_tok);
        for (0..n_tok) |t| {
            ys[t] = try a.alloc(f32, rows);
            refs[t] = try a.alloc(f32, rows);
            aqp[t] = in.aq[t].ptr;
            sump[t] = in.sum[t].ptr;
            scp[t] = in.sc[t].ptr;
            yp[t] = ys[t].ptr;
            xmat.gemvSplit(&m, in.aq[t].ptr, in.sum[t].ptr, in.sc[t].ptr, refs[t].ptr);
        }
        xmat.gemm(&m, aqp, sump, scp, yp);
        for (0..n_tok) |t| for (0..rows) |r| try testing.expectApproxEqRel(refs[t][r], ys[t][r], 1e-6);
    };
}

test "q6: the split gemm equals gemvSplit bit for bit (every tile-row and token remainder)" {
    var prng = std.Random.DefaultPrng.init(92);
    const rnd = prng.random();
    for ([_]usize{ 8, 16, 24, 32, 40, 64, 27 }) |rows| for ([_]usize{ 128, 256, 384, 512, 2048 }) |cols| for ([_]usize{ 1, 2, 3, 4, 5, 6, 7, 33 }) |n| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const m = try randMat(a, rnd, .q6, rows, cols, try a.alloc(u8, rows * cols));
        const in = try randSplitInputs(a, rnd, cols, n, cols / G);
        const aqp = try a.alloc([*]const i8, n);
        const sump = try a.alloc([*]const i32, n);
        const scp = try a.alloc([*]const f32, n);
        const yp = try a.alloc([*]f32, n);
        const ys = try a.alloc([]f32, n);
        for (0..n) |t| {
            ys[t] = try a.alloc(f32, rows);
            aqp[t] = in.aq[t].ptr;
            sump[t] = in.sum[t].ptr;
            scp[t] = in.sc[t].ptr;
            yp[t] = ys[t].ptr;
        }
        xmat.gemm(&m, aqp, sump, scp, yp);
        const ref = try a.alloc(f32, rows);
        for (0..n) |t| {
            xmat.gemvSplit(&m, in.aq[t].ptr, in.sum[t].ptr, in.sc[t].ptr, ref.ptr);
            try testing.expectEqualSlices(u32, @ptrCast(ref), @ptrCast(ys[t]));
        }
    };
}

test "q8s: micro benchmark, gemvSplit reference vs the split kernel (printed, not asserted)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(92);
    const rnd = prng.random();
    for ([_][2]usize{ .{ 512, 2048 }, .{ 2048, 512 } }) |sh| {
        const rows = sh[0];
        const cols = sh[1];
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, .q8s, rows, cols, codes);
        const in = try randSplitInputs(a, rnd, cols, 1, cols / G);
        const y = try a.alloc(f32, rows);
        const iters = 20;
        const t0 = os.monoNs();
        for (0..iters) |_| xmat.gemvSplit(&m, in.aq[0].ptr, in.sum[0].ptr, in.sc[0].ptr, y.ptr);
        const t1 = os.monoNs();
        for (0..iters) |_| xmat.gemv(&m, in.aq[0].ptr, in.sum[0].ptr, in.sc[0].ptr, y.ptr);
        const t2 = os.monoNs();
        std.debug.print("q8s {d}x{d}: reference {d} ns/gemv, split {d} ns/gemv\n", .{ rows, cols, @divTrunc(t1 - t0, iters), @divTrunc(t2 - t1, iters) });
    }
}

fn bp2gemv(m: *const bp2m.Bp2Matrix, a2: []const i8, s2: []const i32, got: []f32) void {
    bp2m.quarry_gemv_bp2_oracle(m, a2.ptr, s2.ptr, 0.02, got.ptr);
}

fn toF16(v: f32) u16 {
    return @bitCast(@as(f16, @floatCast(v)));
}

/// Independent ground truth for an oracle: the f64 dot of unpacked codes, with the
/// zero-point the oracle's branch should use (`zp` pins it, per-row zp in `zeros`).
fn expectOracle(a: std.mem.Allocator, rnd: std.Random, kind: Kind, rows: usize, cols: usize, zp: f32, zeros: ?[]const u16) !void {
    const ng = cols / G;
    const codes = try a.alloc(u8, rows * cols);
    const m = try randMat(a, rnd, kind, rows, cols, codes);
    const aq = try a.alloc(i8, cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sc = try a.alloc(f32, 2 * ng);
    const sum = try a.alloc(i32, 2 * ng);
    for (0..2 * ng) |g| {
        sc[g] = 0.01 + 0.001 * @as(f32, @floatFromInt(g));
        sum[g] = 0;
        for (aq[g * 64 ..][0..64]) |v| sum[g] += v;
    }
    var got: [64]f32 = @splat(-999);
    switch (kind) {
        .bp2 => xmat.zinc_gemv_bp2g_oracle(&m.asBp2(), aq.ptr, sum.ptr, sc.ptr, &got),
        .bp3 => bp3m.quarry_gemv_bp3_oracle(&m.asBp3(), aq.ptr, sum.ptr, sc.ptr, &got),
        .q4 => q4m.zinc_gemv_q4_oracle(&m.asQ4(), aq.ptr, sum.ptr, sc.ptr, &got),
        .q8 => xmat.zinc_gemv_q8_oracle(&m.asQ8(), aq.ptr, sum.ptr, sc.ptr, &got),
        else => unreachable,
    }
    for (0..rows) |r| {
        var ref: f64 = 0;
        for (0..cols) |c| {
            const z: f64 = if (zeros) |z| @as(f64, @as(f16, @bitCast(z[(r / 8) * ng * 8 + (c / G) * 8 + r % 8]))) else zp;
            const sf: f32 = @as(f16, @bitCast(m.scaleAt(r, c / G)));
            ref += @as(f64, sf) * (@as(f64, @floatFromInt(codes[r * cols + c])) - z) * @as(f64, @floatFromInt(aq[c])) * sc[c / 64];
        }
        // the oracle sums in f32 per (group, half); the f64 dot differs by rounding only
        try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got[r], 1e-3 * (1 + @abs(got[r])));
    }
    for (got[rows..64]) |v| try testing.expectEqual(@as(f32, -999), v); // nothing past the rows
}

test "oracle: bp2g/q8/bp3/q4 equal an independent f64 dot at extreme scales and activations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(74);
    const rnd = prng.random();
    // shapes the other oracle comparisons never use: 1 row, an exact row tile, one group
    for ([_][2]usize{ .{ 1, 128 }, .{ 8, 128 }, .{ 9, 256 } }) |sh| {
        try expectOracle(a, rnd, .bp2, sh[0], sh[1], 1.5, null);
        try expectOracle(a, rnd, .q8, sh[0], sh[1], 127, null);
        try expectOracle(a, rnd, .bp3, sh[0], sh[1], 3.5, null);
        try expectOracle(a, rnd, .q4, sh[0], sh[1], 7.5, null);
    }
}

test "oracle: empty matrices write nothing (rows 0, and groups 0 gives zero rows)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(75);
    const rnd = prng.random();
    const aq = try a.alloc(i8, 256);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = [_]i32{ 1, -2, 3, -4 };
    const sc = [_]f32{ 0.02, 0.03, 0.04, 0.05 };
    const guard: f32 = -999;
    for (Kind.all) |kd| {
        const data = try a.alignedAlloc(u8, .@"64", 2 * 2 * kd.tileBytes());
        rnd.bytes(data);
        const scl = try a.alloc(u16, 2 * 2 * 8);
        for (scl) |*s| s.* = toF16(0.02);
        // rows = 0: no row loop runs, y untouched
        const m0 = XMat{ .kind = kd, .rows = 0, .cols = 256, .n_groups = 2, .n_row_tiles = 0, .data = data.ptr, .scales = scl.ptr };
        var y: [4]f32 = @splat(guard);
        switch (kd) {
            .bp2 => xmat.zinc_gemv_bp2g_oracle(&m0.asBp2(), aq.ptr, &sum, &sc, &y),
            .bp3 => bp3m.quarry_gemv_bp3_oracle(&m0.asBp3(), aq.ptr, &sum, &sc, &y),
            .q4 => q4m.zinc_gemv_q4_oracle(&m0.asQ4(), aq.ptr, &sum, &sc, &y),
            .q8 => xmat.zinc_gemv_q8_oracle(&m0.asQ8(), aq.ptr, &sum, &sc, &y),
            else => unreachable,
        }
        try testing.expectEqual([_]f32{ guard, guard, guard, guard }, y);
        // n_groups = 0 with rows > 0: empty dots, so every y is 0 (acc halves stay 0)
        const m1 = XMat{ .kind = kd, .rows = 3, .cols = 0, .n_groups = 0, .n_row_tiles = 1, .data = data.ptr, .scales = scl.ptr };
        y = @splat(guard);
        switch (kd) {
            .bp2 => xmat.zinc_gemv_bp2g_oracle(&m1.asBp2(), aq.ptr, &sum, &sc, &y),
            .bp3 => bp3m.quarry_gemv_bp3_oracle(&m1.asBp3(), aq.ptr, &sum, &sc, &y),
            .q4 => q4m.zinc_gemv_q4_oracle(&m1.asQ4(), aq.ptr, &sum, &sc, &y),
            .q8 => xmat.zinc_gemv_q8_oracle(&m1.asQ8(), aq.ptr, &sum, &sc, &y),
            else => unreachable,
        }
        try testing.expectEqual([_]f32{ 0, 0, 0, guard }, y);
    }
    // tcq3 empty shapes too
    var table: xmat.TcqTable = undefined;
    rnd.bytes(&table);
    const tdata = try a.alignedAlloc(u8, .@"64", 2 * 384);
    rnd.bytes(tdata);
    const tscl = try a.alloc(u16, 16);
    for (tscl) |*s| s.* = toF16(0.02);
    var tm = XMat{ .kind = .tcq3, .rows = 0, .cols = 128, .n_groups = 1, .n_row_tiles = 0, .data = tdata.ptr, .scales = tscl.ptr, .table = &table };
    var ty: [2]f32 = @splat(guard);
    xmat.zinc_gemv_tcq3_oracle(&tm.asTcq(), aq.ptr, &sum, &sc, &ty);
    try testing.expectEqual([_]f32{ guard, guard }, ty);
    tm.rows = 2;
    tm.cols = 0;
    tm.n_groups = 0;
    tm.n_row_tiles = 1;
    ty = @splat(guard);
    xmat.zinc_gemv_tcq3_oracle(&tm.asTcq(), aq.ptr, &sum, &sc, &ty);
    try testing.expectEqual([_]f32{ 0, 0 }, ty);
}

test "oracle: per-row zero points (bp3/q4) and the bp2 oracle's ternary zp" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(76);
    const rnd = prng.random();
    const rows, const cols = .{ 11, 256 };
    const ng = cols / G;
    const nrt = (rows + 7) / 8;
    const aq = try a.alloc(i8, cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = try a.alloc(i32, 2 * ng);
    const asc = try a.alloc(f32, 2 * ng);
    for (0..2 * ng) |g| {
        asc[g] = 0.02;
        sum[g] = 0;
        for (aq[g * 64 ..][0..64]) |v| sum[g] += v;
    }
    const zeros = try a.alloc(u16, nrt * ng * 8);
    for (zeros) |*z| z.* = toF16(@as(f32, @floatFromInt(rnd.uintLessThan(u8, 8))));
    // bp3: the zeros branch, against an independent dot (zp per row and group)
    {
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, .bp3, rows, cols, codes);
        var bm = m.asBp3();
        bm.zeros_f16 = zeros.ptr;
        var got: [rows]f32 = undefined;
        bp3m.quarry_gemv_bp3_oracle(&bm, aq.ptr, sum.ptr, asc.ptr, &got);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| {
                const z: f64 = @as(f64, @as(f16, @bitCast(zeros[((r / 8) * ng + c / G) * 8 + r % 8])));
                ref += @as(f64, @as(f16, @bitCast(m.scaleAt(r, c / G)))) * (@as(f64, @floatFromInt(codes[r * cols + c])) - z) * @as(f64, @floatFromInt(aq[c])) * asc[c / 64];
            }
            try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got[r], 1e-3 * (1 + @abs(got[r])));
        }
    }
    // q4: same branch
    {
        const codes = try a.alloc(u8, rows * cols);
        const m = try randMat(a, rnd, .q4, rows, cols, codes);
        var qm = m.asQ4();
        qm.zeros_f16 = zeros.ptr;
        var got: [rows]f32 = undefined;
        q4m.zinc_gemv_q4_oracle(&qm, aq.ptr, sum.ptr, asc.ptr, &got);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| {
                const z: f64 = @as(f64, @as(f16, @bitCast(zeros[((r / 8) * ng + c / G) * 8 + r % 8])));
                ref += @as(f64, @as(f16, @bitCast(m.scaleAt(r, c / G)))) * (@as(f64, @floatFromInt(codes[r * cols + c])) - z) * @as(f64, @floatFromInt(aq[c])) * asc[c / 64];
            }
            try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got[r], 1e-3 * (1 + @abs(got[r])));
        }
    }
    // bp2 oracle (src/tests/correct_answers/gemv_bp2_oracle.c): ternary picks zp 1.0, 4-level 1.5;
    // a non-null zeros pointer overrides both (its one branch the kernels do not pin)
    {
        const codes = try a.alloc(u8, rows * cols);
        const data = try a.alignedAlloc(u8, .@"64", nrt * ng * bp2m.tile_bytes + 64);
        const scl = try a.alloc(u16, nrt * ng * 8);
        for (codes) |*c| c.* = rnd.uintLessThan(u8, 4);
        for (scl) |*s| s.* = toF16(0.01 + rnd.float(f32) * 0.02);
        for (0..nrt) |rt| {
            for (0..ng) |g| {
                var tc: [8][G]u8 = undefined;
                for (0..8) |rr| {
                    const r: usize = @min(rt * 8 + rr, rows - 1);
                    @memcpy(&tc[rr], codes[r * cols + g * G ..][0..G]);
                }
                xmat.pack(.bp2, &tc, data[(rt * ng + g) * bp2m.tile_bytes ..]);
            }
        }
        const base: bp2m.Bp2Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .ternary = false, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = null };
        const run = bp2gemv;
        // the non-g bp2 oracle takes one sum per whole 128-group (the two g64 halves added)
        const sum128 = try a.alloc(i32, ng);
        for (0..ng) |g| sum128[g] = sum[2 * g] + sum[2 * g + 1];
        var got: [rows]f32 = undefined;
        var tern = base;
        tern.ternary = true;
        for ([_]struct { matrix: bp2m.Bp2Matrix, zp: f32 }{ .{ .matrix = base, .zp = 1.5 }, .{ .matrix = tern, .zp = 1.0 } }) |case| {
            run(&case.matrix, aq, sum128, &got);
            for (0..rows) |r| {
                var ref: f64 = 0;
                for (0..cols) |c| ref += @as(f64, @as(f16, @bitCast(scl[((r / 8) * ng + c / G) * 8 + r % 8]))) * (@as(f64, @floatFromInt(codes[r * cols + c])) - case.zp) * @as(f64, @floatFromInt(aq[c])) * 0.02;
                try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got[r], 1e-3 * (1 + @abs(got[r])));
            }
        }
        // zeros override: the ternary flag stops mattering once zeros are present
        var zm = base;
        zm.zeros_f16 = zeros.ptr;
        var got_z: [rows]f32 = undefined;
        var got_zt: [rows]f32 = undefined;
        run(&zm, aq, sum128, &got_z);
        zm.ternary = true;
        run(&zm, aq, sum128, &got_zt);
        try testing.expectEqualSlices(u32, @ptrCast(&got_z), @ptrCast(&got_zt));
        // ... and both equal the independent dot at the per-row zero points
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| {
                const z: f64 = @as(f64, @as(f16, @bitCast(zeros[((r / 8) * ng + c / G) * 8 + r % 8])));
                ref += @as(f64, @as(f16, @bitCast(scl[((r / 8) * ng + c / G) * 8 + r % 8]))) * (@as(f64, @floatFromInt(codes[r * cols + c])) - z) * @as(f64, @floatFromInt(aq[c])) * 0.02;
            }
            try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got_z[r], 1e-3 * (1 + @abs(got_z[r])));
        }
    }
}

test "oracle: bp2g ignores a zeros pointer (its header promises zp 1.5, no zeros)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(77);
    const rnd = prng.random();
    const rows, const cols = .{ 9, 256 };
    const codes = try a.alloc(u8, rows * cols);
    const m = try randMat(a, rnd, .bp2, rows, cols, codes);
    var bm = m.asBp2(); // zeros null
    const zeros = try a.alloc(u16, ((rows + 7) / 8) * (cols / G) * 8);
    for (zeros) |*z| z.* = toF16(3);
    const aq = try a.alloc(i8, cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = try a.alloc(i32, cols / 64);
    const asc = try a.alloc(f32, cols / 64);
    for (0..sum.len) |g| {
        asc[g] = 0.02;
        sum[g] = 0;
        for (aq[g * 64 ..][0..64]) |v| sum[g] += v;
    }
    var plain: [rows]f32 = undefined;
    var with_z: [rows]f32 = undefined;
    xmat.zinc_gemv_bp2g_oracle(&bm, aq.ptr, sum.ptr, asc.ptr, &plain);
    bm.zeros_f16 = zeros.ptr;
    xmat.zinc_gemv_bp2g_oracle(&bm, aq.ptr, sum.ptr, asc.ptr, &with_z);
    try testing.expectEqualSlices(u32, @ptrCast(&plain), @ptrCast(&with_z));
    // and plain equals the independent dot at zp 1.5 (the header's promise)
    for (0..rows) |r| {
        var ref: f64 = 0;
        for (0..cols) |c| ref += @as(f64, @as(f16, @bitCast(m.scaleAt(r, c / G)))) * (@as(f64, @floatFromInt(codes[r * cols + c])) - 1.5) * @as(f64, @floatFromInt(aq[c])) * asc[c / 64];
        try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), plain[r], 1e-3 * (1 + @abs(plain[r])));
    }
}

test "oracle: tcq3 equals an independent dot of its codebook weights; half scales bite apart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(78);
    const rnd = prng.random();
    const tcq = @import("../../../model_files/quantization/formats/tcq.zig");
    const rows, const cols = .{ 17, 256 };
    const ng = cols / G;
    const nrt = (rows + 7) / 8;
    const data = try a.alignedAlloc(u8, .@"64", nrt * ng * 384);
    rnd.bytes(data);
    const scl = try a.alloc(u16, nrt * ng * 8);
    for (scl) |*s| s.* = toF16(0.01 + rnd.float(f32) * 0.02);
    var table: xmat.TcqTable = undefined;
    for (&table, tcq.cb7) |*t, c| t.* = @intCast(@as(i16, c) + 128);
    var m = XMat.init(.tcq3, rows, cols, data.ptr, scl.ptr);
    m.table = &table;
    const aq = try a.alloc(i8, cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = try a.alloc(i32, 2 * ng);
    const asc = try a.alloc(f32, 2 * ng);
    for (0..2 * ng) |g| {
        asc[g] = 0.01 + 0.002 * @as(f32, @floatFromInt(g)); // lo and hi differ: a swapped half shows
        sum[g] = 0;
        for (aq[g * 64 ..][0..64]) |v| sum[g] += v;
    }
    var got: [rows]f32 = undefined;
    xmat.zinc_gemv_tcq3_oracle(&m.asTcq(), aq.ptr, sum.ptr, asc.ptr, &got);
    for (0..rows) |r| {
        var ref: f64 = 0;
        for (0..cols) |c| {
            const tile = data[(((r / 8) * ng + c / G) * 384) + (c % G / 8) * 24 ..][0..24];
            const w = table[tcq.stepState(7, tile, (r % 8) * 8 + c % 8)];
            ref += @as(f64, @as(f16, @bitCast(m.scaleAt(r, c / G)))) * (@as(f64, @floatFromInt(w)) - 128) * @as(f64, @floatFromInt(aq[c])) * asc[c / 64];
        }
        try testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), got[r], 1e-3 * (1 + @abs(got[r])));
    }
    // zero activations: y = ws * (-128 * sum) ... with aq 0 every sum is 0, so y is 0
    @memset(aq, 0);
    @memset(sum, 0);
    xmat.zinc_gemv_tcq3_oracle(&m.asTcq(), aq.ptr, sum.ptr, asc.ptr, &got);
    for (got) |v| try testing.expectEqual(@as(f32, 0), v);
}
