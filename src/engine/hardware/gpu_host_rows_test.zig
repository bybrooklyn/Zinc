//! The processor's side of int8 and 4-bit rows: sizes, rounding, refusals.
const std = @import("std");
const mat = @import("cpu/mat.zig");
pub const Gpu = @import("gpu.zig").Gpu;
const gpu_zig = @import("gpu.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
pub const Mat = gpu_test.Mat;
const gpuOrSkip = gpu_test.gpuOrSkip;

fn hostQ8Scale(row: []const u8, cols: usize, g: usize) f32 {
    const sc: f16 = @bitCast(std.mem.readInt(u16, row[cols + 2 * g ..][0..2], .little));
    return sc;
}

test "host: q8Ok and row bytes - whole 64-groups only, gl 6 is the q8r64 layout" {
    const M = struct {
        fn m(cols: usize) Mat {
            return .{ .enc = .bf16, .rows = 1, .cols = cols, .data = &.{} };
        }
    };
    try testing.expect(Gpu.q8Ok(M.m(0))); // zero groups is vacuously whole
    try testing.expect(!Gpu.q8Ok(M.m(1)) and !Gpu.q8Ok(M.m(63)) and !Gpu.q8Ok(M.m(65)) and !Gpu.q8Ok(M.m(127)));
    try testing.expect(Gpu.q8Ok(M.m(64)) and Gpu.q8Ok(M.m(128)) and Gpu.q8Ok(M.m(2048)));
    for ([_]usize{ 64, 128, 192, 2048, 4096 }) |cols| {
        // q8gRowBytes(cols, 6) counts cols/64 f16 scales: the q8r64 layout exactly
        try testing.expectEqual(mat.q8RowBytes(cols), Gpu.q8gRowBytes(cols, 6));
        try testing.expectEqual(@as(usize, 0), Gpu.q8gRowBytes(cols, 6) % 16);
    }
    // finer groups cost more scale bytes; all layouts stay 16-byte aligned
    try testing.expect(Gpu.q8gRowBytes(4096, 4) > Gpu.q8gRowBytes(4096, 5));
    try testing.expect(Gpu.q8gRowBytes(4096, 5) > Gpu.q8gRowBytes(4096, 6));
    try testing.expectEqual(@as(usize, 4608), Gpu.q8gRowBytes(4096, 4));
    try testing.expectEqual(@as(usize, 2176), gpu_zig.q4gRowBytes(4096, 64));
    try testing.expect(gpu_zig.q4gRowBytes(4096, 64) < gpu_zig.q6gRowBytes(4096, 64));
    try testing.expect(gpu_zig.q6gRowBytes(4096, 64) < Gpu.q8gRowBytes(4096, 6));
    try testing.expectEqual(@as(usize, 0), gpu_zig.q4gRowBytes(0, 64));
}

test "host: quantRowQ8G round trip - f16 scales, half-scale bound, zero and negative-only groups" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9048);
    const rnd = prng.random();
    // an empty row quantizes to nothing (no group loop runs)
    gpu_zig.quantRowQ8G(&.{}, &.{}, 64);
    gpu_zig.quantRowQ8(&.{}, &.{});
    const cols = 256;
    for ([_]usize{ 16, 32, 64 }) |gs| {
        const rb = Gpu.q8gRowBytes(cols, @intCast(std.math.log2_int(usize, gs)));
        for (0..4) |variant| { // 0 random, 1 all zero, 2 first group zero, 3 negative-only first group
            const w = try a.alloc(f32, cols);
            defer a.free(w);
            for (w) |*v| v.* = rnd.floatNorm(f32) * 3;
            if (variant == 1) @memset(w, 0);
            if (variant == 2) @memset(w[0..gs], 0);
            if (variant == 3) {
                for (0..gs) |i| w[i] = -@abs(w[i]) - 0.5;
            }
            const row = try a.alloc(u8, rb);
            defer a.free(row);
            @memset(row, 0); // callers hand quantRowQ8G a zeroed row (trunk_cache.convert)
            gpu_zig.quantRowQ8G(w, row, gs);
            for (0..cols / gs) |g| {
                const grp = w[g * gs ..][0..gs];
                var amax: f32 = 0;
                var imax: usize = 0;
                for (grp, 0..) |v, i| if (@abs(v) > amax) {
                    amax = @abs(v);
                    imax = i;
                };
                const sc16: f16 = @floatCast(amax / 127.0);
                const got_bits = std.mem.readInt(u16, row[cols + 2 * g ..][0..2], .little);
                try testing.expectEqual(@as(u16, @bitCast(sc16)), got_bits);
                const sc: f64 = @floatCast(@as(f32, sc16));
                if (amax == 0) {
                    for (row[g * gs ..][0..gs]) |b| try testing.expectEqual(@as(u8, 0), b);
                    continue;
                }
                for (grp, row[g * gs ..][0..gs]) |v, b| {
                    const code = @as(i8, @bitCast(b));
                    try testing.expect(code >= -127); // never -128: clamp(-127..127)
                    const deq = @as(f64, @floatFromInt(code)) * sc;
                    try testing.expect(@abs(deq - @as(f64, v)) <= sc / 2 + 1e-6 * (1 + @abs(@as(f64, v))));
                }
                // the largest weight lands within rounding of +-127, with its sign
                const cmax = @as(i8, @bitCast(row[g * gs + imax]));
                try testing.expect(@abs(@as(i32, cmax)) >= 126);
                try testing.expect((cmax < 0) == (grp[imax] < 0));
            }
            // padding past the scales is the caller's zeroes, left as they were
            for (row[cols + 2 * (cols / gs) ..]) |b| try testing.expectEqual(@as(u8, 0), b);
        }
    }
}

test "host: quantRowQ8 is quantRowQ8G at 64, and Mat.decode of q8r64 is that dequant" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9049);
    const rnd = prng.random();
    const cols = 192;
    const rows = 5;
    const rb = mat.q8RowBytes(cols);
    const w = try a.alloc(f32, rows * cols);
    defer a.free(w);
    for (w) |*v| v.* = rnd.floatNorm(f32) * 2;
    @memset(w[cols .. 2 * cols], 0); // a whole zero row
    w[2 * cols + 7] = 1000; // an outlier in row 2's first group
    const data = try a.alloc(u8, rows * rb);
    defer a.free(data);
    @memset(data, 0);
    const other = try a.alloc(u8, rb);
    defer a.free(other);
    @memset(other, 0);
    for (0..rows) |r| {
        gpu_zig.quantRowQ8(w[r * cols ..][0..cols], data[r * rb ..][0..rb]);
        @memset(other, 0);
        gpu_zig.quantRowQ8G(w[r * cols ..][0..cols], other, 64);
        try testing.expectEqualSlices(u8, other, data[r * rb ..][0..rb]);
    }
    const m: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = data };
    const out = try a.alloc(f32, cols);
    defer a.free(out);
    for (0..rows) |r| {
        m.row(r, out);
        if (r == 1) for (out) |v| try testing.expectEqual(@as(f32, 0), v);
        for (out, w[r * cols ..][0..cols], 0..) |v, orig, i| {
            const sc = hostQ8Scale(data[r * rb ..][0..rb], cols, i / 64);
            try testing.expect(@abs(@as(f64, v) - @as(f64, orig)) <= @as(f64, sc) / 2 + 1e-5 * (1 + @abs(@as(f64, orig))));
        }
        if (r == 2) try testing.expect(@abs(out[7]) > 900); // the outlier survives dequant
    }
}

fn hostQ4Code(row: []const u8, i: usize) i32 {
    const j = i & ~@as(usize, 7);
    const k = i % 8;
    const b = row[j / 2 + (k % 4)];
    const nib: i32 = if (k < 4) b & 15 else b >> 4;
    return nib - 8;
}

test "host: grouped uploads refuse bad groups, a miss is clean, uploadQ8 falls back raw" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const a = testing.allocator;
    const raw64 = try a.alloc(u8, 4 * 64 * 2);
    defer a.free(raw64);
    @memset(raw64, 0);
    const raw128 = try a.alloc(u8, 4 * 128 * 2);
    defer a.free(raw128);
    @memset(raw128, 0);
    const raw63 = try a.alloc(u8, 4 * 63 * 2);
    defer a.free(raw63);
    @memset(std.mem.bytesAsSlice(u16, raw63), 0x3c00); // 1.0 in bf16
    const m64: Mat = .{ .enc = .bf16, .rows = 4, .cols = 64, .data = raw64 };
    const m128: Mat = .{ .enc = .bf16, .rows = 4, .cols = 128, .data = raw128 };
    const m63: Mat = .{ .enc = .bf16, .rows = 4, .cols = 63, .data = raw63 };
    const f32of64: Mat = .{ .enc = .f32, .rows = 4, .cols = 64, .data = raw64 };
    // mismatched widths, a non-multiple of 64, or a mixed encoding: CannotGroup, nothing resident
    try testing.expectError(error.CannotGroup, gpu.uploadQ8Many(&.{ m64, m128 }));
    try testing.expectError(error.CannotGroup, gpu.uploadQ6Many(&.{ m64, m128 }));
    try testing.expectError(error.CannotGroup, gpu.uploadQ4Many(&.{ m64, m63 }));
    try testing.expectError(error.CannotGroup, gpu.uploadMany(&.{ m64, f32of64 }));
    try testing.expect(gpu.find(m64) == null and gpu.find(m128) == null and gpu.find(m63) == null);
    try testing.expectEqual(@as(usize, 0), gpu.regions.items.len);
    // a resident matrix cannot be grouped again (\"none resident yet\" in uploadQ8Many)
    try gpu.uploadQ8(m64);
    defer gpu.drop(m64);
    try testing.expectError(error.CannotGroup, gpu.uploadQ8Many(&.{m64}));
    // uploadQ8 on a non-64 width takes the raw path, and computes what the CPU does
    try gpu.uploadQ8(m63);
    defer gpu.drop(m63);
    try testing.expect(gpu.find(m63) != null);
    var x: [63]f32 = @splat(2);
    var want: [4]f32 = undefined;
    var got: [4]f32 = @splat(-1);
    mat.matvec(m63, &x, &want);
    try testing.expect(gpu.matvec(m63, &x, &got));
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
    // a matrix never uploaded: false, one miss counted, the output untouched
    const misses0 = gpu.misses;
    var y: [4]f32 = @splat(9);
    var x128: [128]f32 = @splat(1);
    try testing.expect(!gpu.matvec(m128, &x128, &y));
    try testing.expectEqual(misses0 + 1, gpu.misses);
    for (y) |v| try testing.expectEqual(@as(f32, 9), v);
    try testing.expect(!gpu.failed);
}
