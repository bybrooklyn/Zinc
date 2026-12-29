//! Tests of bpx.zig.
const std = @import("std");
const bp3 = @import("../../../model_files/quantization/formats/bp3.zig");
const q4 = @import("../../../model_files/quantization/formats/q4.zig");
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const quantize = @import("../../../model_files/quantization/formats/quantize.zig");
const qmat = @import("../../../model_files/quantization/formats/qmat.zig");
const xfile = @import("file/xfile.zig");
const bpx = @import("bpx.zig");
const G = bpx.G;
const ag = bpx.ag;
const Header = bpx.Header;
const Layout = bpx.Layout;
const XMat = bpx.XMat;
const Layer = bpx.Layer;
const attach = bpx.attach;
const packBp3 = bpx.packBp3;
const packQ4 = bpx.packQ4;
const quantExpert = bpx.quantExpert;
const quantAct = bpx.quantAct;
const gemvGateUp = bpx.gemvGateUp;
const gemvDown = bpx.gemvDown;
const gemmGateUp = bpx.gemmGateUp;
const gemmDown = bpx.gemmDown;
const max_tokens = bpx.max_tokens;
const expertTokens = bpx.expertTokens;
const MemSink = bpx.MemSink;
const bp3Row = bpx.bp3Row;
const q4Row = bpx.q4Row;
const bp3Tiles = bpx.bp3Tiles;
const q4Tiles = bpx.q4Tiles;
const experts = bpx.experts;
const AsyncSink = bpx.AsyncSink;

test "bitplane packing: kernels equal a float dot of the same codes, scales and int8 x" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const rows = 16;
    const cols = 256;
    const w = try gpa.alloc(f32, rows * cols);
    defer gpa.free(w);
    for (w) |*v| v.* = rnd.floatNorm(f32);
    const m: @import("../../hardware/cpu/mat.zig").Mat = .{ .enc = .f32, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(w) };
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    var aq: [cols]i8 align(64) = undefined; // the kernels read it in 8-byte words
    for (0..4) |i| x[i * 61] = 30; // outliers: groups' scales differ
    var sum: [cols / ag]i32 = undefined;
    var scale: [cols / ag]f32 = undefined;
    quantAct(&x, &aq, &sum, &scale);
    inline for ([_]u8{ 3, 4 }) |bits| {
        const tb = if (bits == 3) bp3.tile_bytes else q4.tile_bytes;
        const data = try gpa.alloc(u8, rows / 8 * cols / G * tb);
        defer gpa.free(data);
        const scales = try gpa.alloc(u16, rows / 8 * cols / G * 8);
        defer gpa.free(scales);
        _ = quantExpert(null, m, 0, rows, bits, null, data, scales);
        var got: [rows]f32 = undefined;
        var oracle: [rows]f32 = undefined;
        if (bits == 3) {
            const bm: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = cols / G, .n_row_tiles = rows / 8, .planes = data.ptr, .scales_f16 = scales.ptr, .zeros_f16 = null };
            gemvGateUp(&bm, &aq, &sum, &scale, &got);
            bp3.quarry_gemv_bp3_oracle(&bm, &aq, &sum, &scale, &oracle);
        } else {
            const qm: q4.Q4Matrix = .{ .rows = rows, .cols = cols, .n_groups = cols / G, .n_row_tiles = rows / 8, .nibbles = data.ptr, .scales_f16 = scales.ptr, .zeros_f16 = null };
            gemvDown(&qm, &aq, &sum, &scale, &got);
            q4.zinc_gemv_q4_oracle(&qm, &aq, &sum, &scale, &oracle);
        }
        // reference from our own quantizer: same codes and scales, same int8 x
        const fmt: qmat.Format = .{ .bits = bits, .levels = @as(u8, 1) << bits, .group = G };
        const lm1: f32 = @floatFromInt(fmt.levels - 1);
        for (0..rows) |r| {
            var codes: [cols]u8 = undefined;
            var d: [cols / G]f16 = undefined;
            _ = quantize.rowCodes(fmt, .{}, w[r * cols ..][0..cols], &codes, &d);
            var ref: f64 = 0;
            for (0..cols) |c| ref += @as(f64, @as(f32, d[c / G]) * (2.0 * @as(f32, @floatFromInt(codes[c])) - lm1)) * @as(f64, @as(f32, @floatFromInt(aq[c])) * scale[c / ag]);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), oracle[r], 2e-3 * (1 + @abs(oracle[r])));
            try std.testing.expectApproxEqAbs(oracle[r], got[r], 1e-4 * (1 + @abs(oracle[r])));
        }
    }
}

test "bitplane rows unpack to the codes that were packed" {
    var codes: [8][G]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(8);
    for (&codes) |*row| for (row) |*c| {
        c.* = prng.random().int(u3);
    };
    var tile: [bp3.tile_bytes]u8 = undefined;
    packBp3(&codes, &tile);
    var sc: [8]u16 = @splat(0);
    const m: bp3.Bp3Matrix = .{ .rows = 8, .cols = G, .n_groups = 1, .n_row_tiles = 1, .planes = &tile, .scales_f16 = &sc, .zeros_f16 = null };
    var got: [G]u8 = undefined;
    for (0..8) |r| {
        bp3Row(&m, r, &got);
        try std.testing.expectEqualSlices(u8, &codes[r], &got);
    }
    for (&codes) |*row| for (row) |*c| {
        c.* = prng.random().int(u4);
    };
    var t4: [q4.tile_bytes]u8 = undefined;
    packQ4(&codes, &t4);
    const m4: q4.Q4Matrix = .{ .rows = 8, .cols = G, .n_groups = 1, .n_row_tiles = 1, .nibbles = &t4, .scales_f16 = &sc, .zeros_f16 = null };
    for (0..8) |r| {
        q4Row(&m4, r, &got);
        try std.testing.expectEqualSlices(u8, &codes[r], &got);
    }
}

test "experts split into row ranges give exactly the whole-matrix result" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const H = 256;
    const I = 128;
    const E = 3;
    const Mat = @import("../../hardware/cpu/mat.zig").Mat;
    var gus: [E]bp3.Bp3Matrix = undefined;
    var dns: [E]q4.Q4Matrix = undefined;
    for (0..E) |e| {
        const wg = try a.alloc(f32, 2 * I * H);
        for (wg) |*v| v.* = rnd.floatNorm(f32);
        const wd = try a.alloc(f32, H * I);
        for (wd) |*v| v.* = rnd.floatNorm(f32);
        const gd = try a.alloc(u8, 2 * I / 8 * (H / G) * bp3.tile_bytes);
        const gs = try a.alloc(u16, 2 * I * (H / G));
        _ = quantExpert(null, .{ .enc = .f32, .rows = 2 * I, .cols = H, .data = std.mem.sliceAsBytes(wg) }, 0, 2 * I, 3, null, gd, gs);
        const dd = try a.alloc(u8, H / 8 * (I / G) * q4.tile_bytes);
        const ds = try a.alloc(u16, H * (I / G));
        _ = quantExpert(null, Mat{ .enc = .f32, .rows = H, .cols = I, .data = std.mem.sliceAsBytes(wd) }, 0, H, 4, null, dd, ds);
        gus[e] = .{ .rows = 2 * I, .cols = H, .n_groups = H / G, .n_row_tiles = 2 * I / 8, .planes = gd.ptr, .scales_f16 = gs.ptr, .zeros_f16 = null };
        dns[e] = .{ .rows = H, .cols = I, .n_groups = I / G, .n_row_tiles = H / 8, .nibbles = dd.ptr, .scales_f16 = ds.ptr, .zeros_f16 = null };
    }
    var xg: [E]XMat = undefined;
    var xd: [E]XMat = undefined;
    for (0..E) |e| {
        xg[e] = .ofBp3(gus[e]);
        xd[e] = .ofQ4(dns[e]);
    }
    const l: Layer = .{ .gu = &xg, .dn = &xd };
    const x = try a.alloc(f32, H);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    var aq: [H]i8 align(64) = undefined;
    var sum: [H / ag]i32 = undefined;
    var scale: [H / ag]f32 = undefined;
    quantAct(x, &aq, &sum, &scale);
    const sel = [_]u32{ 2, 0 };
    // reference: whole matrices, as moe.expertBp does
    var want: [sel.len * H]f32 = undefined;
    for (sel, 0..) |e, i| {
        var gu: [2 * I]f32 = undefined;
        gemvGateUp(&gus[e], &aq, &sum, &scale, &gu);
        var act: [I]f32 = undefined;
        for (&act, gu[0..I], gu[I..]) |*o, g, u| o.* = @import("../../hardware/cpu/math.zig").siluX(g) * u;
        var aq2: [I]i8 align(64) = undefined;
        var sum2: [I / ag]i32 = undefined;
        var s2: [I / ag]f32 = undefined;
        quantAct(&act, &aq2, &sum2, &s2);
        gemvDown(&dns[e], &aq2, &sum2, &s2, want[i * H ..][0..H]);
    }
    const pool = try Pool.create(gpa, std.testing.io, 4);
    defer pool.destroy();
    for ([_]?*Pool{ null, pool }) |pl| {
        for ([_]usize{ 1, 2, 3, 4 }) |parts| {
            var gu: [sel.len * 2 * I]f32 = undefined;
            var got: [sel.len * H]f32 = undefined;
            experts(pl, l, &sel, &aq, &sum, &scale, I, H, parts, &gu, &got);
            try std.testing.expectEqualSlices(f32, &want, &got);
        }
    }
}

test "batched kernels give exactly the per-token gemv results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    const H = 512;
    const I = 256;
    const Mat = @import("../../hardware/cpu/mat.zig").Mat;
    const wg = try a.alloc(f32, 2 * I * H);
    for (wg) |*v| v.* = rnd.floatNorm(f32);
    const wd = try a.alloc(f32, H * I);
    for (wd) |*v| v.* = rnd.floatNorm(f32);
    const gd = try a.alloc(u8, 2 * I / 8 * (H / G) * bp3.tile_bytes + 4);
    const gs = try a.alloc(u16, 2 * I * (H / G));
    _ = quantExpert(null, Mat{ .enc = .f32, .rows = 2 * I, .cols = H, .data = std.mem.sliceAsBytes(wg) }, 0, 2 * I, 3, null, gd, gs);
    const dd = try a.alloc(u8, H / 8 * (I / G) * q4.tile_bytes);
    const ds = try a.alloc(u16, H * (I / G));
    _ = quantExpert(null, Mat{ .enc = .f32, .rows = H, .cols = I, .data = std.mem.sliceAsBytes(wd) }, 0, H, 4, null, dd, ds);
    var gu = [_]bp3.Bp3Matrix{.{ .rows = 2 * I, .cols = H, .n_groups = H / G, .n_row_tiles = 2 * I / 8, .planes = gd.ptr, .scales_f16 = gs.ptr, .zeros_f16 = null }};
    var dn = [_]q4.Q4Matrix{.{ .rows = H, .cols = I, .n_groups = I / G, .n_row_tiles = H / 8, .nibbles = dd.ptr, .scales_f16 = ds.ptr, .zeros_f16 = null }};
    const T = 33;
    const x = try a.alloc(f32, T * H);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const aq = try a.alignedAlloc(i8, .@"64", T * H);
    const na = H / ag;
    const sum = try a.alloc(i32, T * na);
    const sc = try a.alloc(f32, T * na);
    var ap: [T][*]const i8 = undefined;
    var sp: [T][*]const i32 = undefined;
    var cp: [T][*]const f32 = undefined;
    for (0..T) |t| {
        if (t % 3 == 0) x[t * H + 7 * t] = 25; // some outliers
        quantAct(x[t * H ..][0..H], aq[t * H ..][0..H], sum[t * na ..][0..na], sc[t * na ..][0..na]);
        ap[t] = aq[t * H ..].ptr;
        sp[t] = sum[t * na ..].ptr;
        cp[t] = sc[t * na ..].ptr;
    }
    // down reads the first I values (I / ag sums and scales) of each token's x
    const want = try a.alloc(f32, T * 2 * I);
    const got = try a.alloc(f32, T * 2 * I);
    const want2 = try a.alloc(f32, T * H);
    const got2 = try a.alloc(f32, T * H);
    var yp: [T][*]f32 = undefined;
    // also an odd number of row tiles, the last one partial
    var vg = bp3Tiles(&gu[0], 1, gu[0].n_row_tiles);
    vg.rows -= 3;
    var vd = q4Tiles(&dn[0], 1, dn[0].n_row_tiles);
    vd.rows -= 3;
    for ([_]bp3.Bp3Matrix{ gu[0], vg }, [_]q4.Q4Matrix{ dn[0], vd }) |mg, md| {
        for (0..T) |t| {
            gemvGateUp(&mg, aq[t * H ..][0..H], sum[t * na ..][0..na], sc[t * na ..][0..na], want[t * 2 * I ..][0..mg.rows]);
            gemvDown(&md, aq[t * H ..][0..I], sum[t * na ..][0 .. I / ag], sc[t * na ..][0 .. I / ag], want2[t * H ..][0..md.rows]);
        }
        for ([_]usize{ 1, 2, 5, 16, 33 }) |nt| {
            @memset(got, 0);
            @memset(got2, 0);
            for (0..nt) |t| yp[t] = got[t * 2 * I ..].ptr;
            gemmGateUp(&mg, ap[0..nt], sp[0..nt], cp[0..nt], yp[0..nt]);
            for (0..nt) |t| yp[t] = got2[t * H ..].ptr;
            gemmDown(&md, ap[0..nt], sp[0..nt], cp[0..nt], yp[0..nt]);
            for (0..nt) |t| {
                try std.testing.expectEqualSlices(u32, @ptrCast(want[t * 2 * I ..][0..mg.rows]), @ptrCast(got[t * 2 * I ..][0..mg.rows]));
                try std.testing.expectEqualSlices(u32, @ptrCast(want2[t * H ..][0..md.rows]), @ptrCast(got2[t * H ..][0..md.rows]));
            }
        }
    }
    // a whole expert: per-token below gemm_min, batched from it
    const l: Layer = .{ .gu = &.{XMat.ofBp3(gu[0])}, .dn = &.{XMat.ofQ4(dn[0])} };
    const saved = bpx.gemm_min;
    defer bpx.gemm_min = saved;
    for (0..T) |t| yp[t] = want2[t * H ..].ptr;
    bpx.gemm_min = max_tokens + 1;
    expertTokens(l, 0, &ap, &sp, &cp, I, &yp, .decode);
    for (0..T) |t| yp[t] = got2[t * H ..].ptr;
    bpx.gemm_min = 1;
    expertTokens(l, 0, &ap, &sp, &cp, I, &yp, .decode);
    try std.testing.expectEqualSlices(u32, @ptrCast(want2), @ptrCast(got2));
}

test "the async sink writes the same bytes as writing directly" {
    const gpa = std.testing.allocator;
    const want = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(want);
    const got = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(got);
    @memset(want, 0);
    @memset(got, 0);
    var direct: MemSink = .{ .bytes = want };
    var inner: MemSink = .{ .bytes = got };
    var s: AsyncSink(MemSink) = .{ .gpa = gpa, .inner = &inner };
    defer s.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    var data: [700]u8 = undefined;
    for (0..60) |round| {
        for (0..4) |_| { // an expert's four pieces
            const n = rnd.intRangeAtMost(usize, 1, data.len);
            const at = rnd.uintLessThan(usize, want.len - n);
            rnd.bytes(data[0..n]);
            try direct.put(at, data[0..n]);
            try s.put(at, data[0..n]);
        }
        if (round % 2 == 0) try s.commit();
    }
    try s.commit();
    try s.finish();
    try std.testing.expectEqualSlices(u8, want, got);
}

test "attach refuses a file whose layout the model cannot use" {
    const gpa = std.testing.allocator;
    const model_zig = @import("../../models/qwen4/model.zig");
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(model_zig.testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, model_zig.testdata.config);
    defer model.deinit();
    // the tiny model's hidden (48) is not whole 128-weight groups: the layout is empty
    const l = Layout.forModel(&model);
    try std.testing.expect(!l.ok());
    const buf = try gpa.alignedAlloc(u8, .@"64", l.fileBytes());
    defer gpa.free(buf);
    @memset(buf, 0);
    const h: Header = .{ .fingerprint = xfile.fingerprint(&model), .layers = @intCast(l.layers), .experts = @intCast(l.experts), .hidden = @intCast(l.hidden), .inter = @intCast(l.inter) };
    @memcpy(buf[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.BadExpertsFile, attach(&model, buf));
    for (model.layers) |layer| try std.testing.expect(layer.moe.bp == null);
}
