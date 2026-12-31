//! The matrix unit's path gives the plain loop's bits. Skipped without SME2 (run under
//! qemu-aarch64 -cpu max,sme-default-vector-length=64).
const std = @import("std");
const t = std.testing;
const kern = @import("hardware/cpu/kern.zig");
const mat = @import("hardware/cpu/mat.zig");
const trunk8 = @import("hardware/cpu/trunk8.zig");
const sme = @import("trunk_sme.zig");
const Pool = @import("hardware/cpu/pool.zig").Pool;

test "trunk_sme: a prompt on the matrix unit equals the plain loop bit for bit" {
    if (!kern.smeOk()) return error.SkipZigTest;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    defer trunk8.forced = null;
    defer sme.forced = null;
    const least = trunk8.min_size;
    trunk8.min_size = 0;
    defer trunk8.min_size = least;
    var buf: [5]*const kern.Table = undefined;
    const best = &(kern.available(&buf)[0].trunk.?);
    const oracle: trunk8.Kernels = .{ .dot = trunk8.plain };
    // rows and tokens off the 32s, one group and many, a shape with 4 slots
    for ([_][3]usize{ .{ 1, 64, 32 }, .{ 33, 128, 33 }, .{ 71, 2112, 70 }, .{ 300, 512, 161 }, .{ 40, 4096, 96 } }) |sh| {
        const rows, const cols, const n = sh;
        const rb = mat.q8RowBytes(cols);
        const data = try a.alignedAlloc(u8, .@"64", rows * rb);
        rnd.bytes(data);
        for (0..rows) |r| for (0..cols / 64) |g| {
            for (data[r * rb + g * 64 ..][0..64]) |*b| if (b.* == 0x80) {
                b.* = 0x81;
            };
            std.mem.writeInt(u16, data[r * rb + cols + 2 * g ..][0..2], @bitCast(@as(f16, @floatCast(0.0005 + 0.002 * rnd.float(f32)))), .little);
        };
        const m: mat.Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = data };
        const x = try a.alloc(f32, n * cols);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        @memset(x[0..64], 0);
        const want = try a.alloc(f32, n * rows);
        const got = try a.alloc(f32, n * rows);
        for ([_]usize{ 1, 4 }) |threads| {
            const pool = try Pool.create(t.allocator, t.io, threads);
            defer pool.destroy();
            trunk8.forced = @as(?*const trunk8.Kernels, &oracle);
            sme.forced = 0;
            try t.expect(trunk8.matmat(pool, m, n, x, want));
            trunk8.forced = @as(?*const trunk8.Kernels, best);
            for ([_]u8{ 1, 2 }) |units| {
                sme.forced = units;
                @memset(got, std.math.nan(f32));
                try t.expect(trunk8.matmat(pool, m, n, x, got));
                try t.expectEqualSlices(u32, @ptrCast(want), @ptrCast(got));
            }
        }
    }
}

test "trunk_sme: the unit takes wide matrices from 64 tokens on, never narrow ones or short pieces" {
    for ([_]usize{ 2048, 4096, 8192 }) |cols| {
        try t.expect(sme.suits(cols, 64));
        try t.expect(sme.suits(cols, 1024));
        try t.expect(!sme.suits(cols, 63));
        try t.expect(!sme.suits(cols, 1));
    }
    try t.expect(!sme.suits(256, 1024)); // 8192 x 256
}
