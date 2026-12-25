//! The int8 trunk on the processor: every kernel this CPU has gives the plain loop's bits, a prompt
//! gives a reply's, and both are close to the float product.
const std = @import("std");
const t = std.testing;
const kern = @import("../cpu/kern.zig");
const mat = @import("mat.zig");
const matmat = @import("matmat.zig");
const trunk8 = @import("trunk8.zig");
const Pool = @import("pool.zig").Pool;

const T = struct {
    m: mat.Mat,
    x: []f32,
    n: usize,

    fn init(a: std.mem.Allocator, rows: usize, cols: usize, n: usize) !T {
        var prng = std.Random.DefaultPrng.init(rows * 31 + cols + n);
        const rnd = prng.random();
        const rb = mat.q8RowBytes(cols);
        const data = try a.alignedAlloc(u8, .@"64", rows * rb);
        rnd.bytes(data);
        for (0..rows) |r| for (0..cols / 64) |g| {
            for (data[r * rb + g * 64 ..][0..64]) |*b| if (b.* == 0x80) {
                b.* = 0x81; // (the packer writes -127 to 127)
            };
            std.mem.writeInt(u16, data[r * rb + cols + 2 * g ..][0..2], @bitCast(@as(f16, @floatCast(0.0005 + 0.002 * rnd.float(f32)))), .little);
        };
        const x = try a.alloc(f32, n * cols);
        for (x, 0..) |*v, i| v.* = rnd.floatNorm(f32) * @as(f32, if (i % 97 == 0) 8 else 1);
        @memset(x[0..64], 0); // a group of zeros: its scale is 0
        return .{ .m = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = data }, .x = x, .n = n };
    }
};

fn expectBits(want: []const f32, got: []const f32) !void {
    try t.expectEqualSlices(u32, @ptrCast(want), @ptrCast(got));
}

test "trunk8: each kernel of this CPU equals the plain loop bit for bit, a prompt equals a reply" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pool = try Pool.create(t.allocator, t.io, 3);
    defer pool.destroy();
    defer trunk8.forced = null;
    const saved = kern.active();
    defer kern.use(saved);
    // odd rows and tokens, columns past a multiple of 256, more tokens than a block
    for ([_][3]usize{ .{ 1025, 1024, 1 }, .{ 601, 2112, 5 }, .{ 513, 2048, 35 }, .{ 129, 8192, 34 } }) |s| {
        const c = try T.init(a, s[0], s[1], s[2]);
        const R = c.m.rows;
        const want = try a.alloc(f32, c.n * R);
        const got = try a.alloc(f32, c.n * R);
        const oracle: trunk8.Kernels = .{ .dot = trunk8.plain };
        kern.use(&kern.scalar);
        trunk8.forced = @as(?*const trunk8.Kernels, &oracle);
        for (0..c.n) |i| try t.expect(trunk8.matvec(pool, c.m, c.x[i * c.m.cols ..][0..c.m.cols], null, want[i * R ..][0..R]));
        try t.expect(trunk8.matmat(pool, c.m, c.n, c.x, got));
        try expectBits(want, got);
        var buf: [5]*const kern.Table = undefined;
        for (kern.available(&buf)) |tab| {
            const k = &(tab.trunk orelse continue);
            kern.use(tab); // (its activations too)
            trunk8.forced = @as(?*const trunk8.Kernels, k);
            @memset(got, 0);
            for (0..c.n) |i| try t.expect(trunk8.matvec(pool, c.m, c.x[i * c.m.cols ..][0..c.m.cols], null, got[i * R ..][0..R]));
            try expectBits(want, got);
            @memset(got, 0);
            try t.expect(trunk8.matmat(pool, c.m, c.n, c.x, got));
            try expectBits(want, got);
        }
        // chosen rows are those rows
        const ids = [_]u32{ 7, 0, @intCast(R - 1) };
        var some: [3]f32 = undefined;
        try t.expect(trunk8.matvec(pool, c.m, c.x[0..c.m.cols], &ids, &some));
        for (ids, some) |r, v| try t.expectEqual(@as(u32, @bitCast(want[r])), @as(u32, @bitCast(v)));
        // the float product is close: 8-bit activations are off by half a step in 127 of a group's largest
        trunk8.forced = @as(?*const trunk8.Kernels, null);
        matmat.run(pool, .{ .m = c.m }, c.n, c.x, got);
        var err: f64 = 0;
        var all: f64 = 0;
        for (want, got) |u, v| {
            err += @as(f64, u - v) * (u - v);
            all += @as(f64, v) * v;
        }
        try t.expect(@sqrt(err / all) < 0.02);
    }
}

test "trunk8: the pool and the prompt path use it for large int8 matrices, not for others" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pool = try Pool.create(t.allocator, t.io, 2);
    defer pool.destroy();
    defer trunk8.forced = null;
    const Seen = struct {
        var n: std.atomic.Value(usize) = .init(0);
        fn dot(w: [*]const u8, stride: usize, rows: usize, cols: usize, xq: [*]const i8, xs: [*]const f32, y: [*]f32) callconv(.c) void {
            _ = n.fetchAdd(1, .monotonic);
            trunk8.plain(w, stride, rows, cols, xq, xs, y);
        }
    };
    const k: trunk8.Kernels = .{ .dot = Seen.dot };
    trunk8.forced = @as(?*const trunk8.Kernels, &k);
    const c = try T.init(a, 1024, 1024, 3);
    const y = try a.alloc(f32, 3 * 1024);
    pool.matvec(c.m, c.x[0..1024], y[0..1024]);
    try t.expect(Seen.n.swap(0, .monotonic) > 0);
    matmat.run(pool, .{ .m = c.m }, 3, c.x, y);
    try t.expect(Seen.n.swap(0, .monotonic) > 0);
    const small = try T.init(a, 64, 1024, 3); // under min_size: float in a prompt as in a reply
    matmat.run(pool, .{ .m = small.m }, 3, small.x, y[0 .. 3 * 64]);
    const f: mat.Mat = .{ .enc = .f32, .rows = 1024, .cols = 1024, .data = std.mem.sliceAsBytes(try a.alloc(f32, 1 << 20)) };
    @memset(@constCast(f.data), 0);
    pool.matvec(f, c.x[0..1024], y[0..1024]);
    try t.expectEqual(@as(usize, 0), Seen.n.load(.monotonic));
}
