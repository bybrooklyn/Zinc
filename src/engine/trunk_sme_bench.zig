//! `zn bench sme`: the trunk's int8 matrices of a prompt as today (i8mm) and with one and two threads on
//! Apple's matrix unit, by piece size, packing included, bit for bit compared. No model, under 300 MB.
const std = @import("std");
const kern = @import("hardware/cpu/kern.zig");
const mat = @import("hardware/cpu/mat.zig");
const trunk8 = @import("hardware/cpu/trunk8.zig");
const sme = @import("trunk_sme.zig");
const os = @import("../operating_systems/os.zig");
const Pool = @import("hardware/cpu/pool.zig").Pool;

const shapes = [_][2]usize{ .{ 8192, 2048 }, .{ 4096, 2048 }, .{ 2048, 4096 }, .{ 256, 8192 }, .{ 8192, 256 } };
const sizes = [_]usize{ 64, 256, 512, 1024 };

/// Seconds of one product, the best of at least 3 and of 60 ms of them.
fn time(pool: *Pool, m: mat.Mat, n: usize, x: []const f32, y: []f32) f64 {
    var least: u64 = std.math.maxInt(u64);
    var all: u64 = 0;
    var i: usize = 0;
    while (i < 3 or (all < 60 * std.time.ns_per_ms and i < 100)) : (i += 1) {
        const t0 = os.monoNs();
        if (!trunk8.matmat(pool, m, n, x, y)) @panic("bench sme: the int8 kernels did not take the matrix");
        const d = os.monoNs() - t0;
        least = @min(least, d);
        all += d;
    }
    return @as(f64, @floatFromInt(least)) / 1e9;
}

fn giga(macs: usize, s: f64) f64 {
    return @as(f64, @floatFromInt(macs)) / @max(s, 1e-9) / 1e9;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer) !void {
    if (!sme.built) return;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (!kern.smeOk() or kern.active().trunk == null or kern.active().trunk.?.mm == null) {
        try out.writeAll("bench sme: needs SME2 with 64-byte streaming vectors, and i8mm to compare with\n");
        return;
    }
    defer sme.forced = null;
    const cpus = std.Thread.getCpuCount() catch 4;
    const pool = try Pool.create(gpa, io, cpus);
    defer pool.destroy();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    try out.print("trunk int8, G multiply-adds a second, packing included; {d} threads\n  rows x cols  tokens   today  sme x1  sme x2  x2/today\n", .{cpus});
    var wrong: usize = 0;
    for (shapes) |s| {
        const rows, const cols = s;
        const rb = mat.q8RowBytes(cols);
        const data = try a.alignedAlloc(u8, .@"64", rows * rb);
        rnd.bytes(data);
        for (0..rows) |r| for (0..cols / 64) |g| std.mem.writeInt(u16, data[r * rb + cols + 2 * g ..][0..2], @bitCast(@as(f16, 0.001)), .little);
        const m: mat.Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = data };
        const x = try a.alloc(f32, 1024 * cols);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        const want = try a.alloc(f32, 1024 * rows);
        const y = try a.alloc(f32, 1024 * rows);
        for (sizes) |n| {
            var g: [3]f64 = undefined;
            for (0..3) |u| {
                sme.forced = @intCast(u);
                const to = if (u == 0) want else y;
                @memset(to[0 .. n * rows], 0);
                g[u] = giga(rows * cols * n, time(pool, m, n, x, to));
                if (u > 0 and !std.mem.eql(u8, std.mem.sliceAsBytes(want[0 .. n * rows]), std.mem.sliceAsBytes(y[0 .. n * rows]))) wrong += 1;
            }
            try out.print("  {d:>5} x {d:<5} {d:>5}  {d:>6.0}  {d:>6.0}  {d:>6.0}  {d:>8.2}\n", .{ rows, cols, n, g[0], g[1], g[2], g[2] / g[0] });
            try out.flush();
        }
    }
    try out.print("bits: {s} ({d} products differed)\n", .{ if (wrong == 0) "identical" else "DIFFERENT", wrong });
}
