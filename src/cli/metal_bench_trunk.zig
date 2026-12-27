//! `zn metal-check --trunk`: a prompt piece's trunk matrices, int8 with int8 tokens, on the processor,
//! on mm_q8q8 (what a prompt uses) and on mm_q8q8m (ZINC_METAL_PFMM=1). Five shapes of Qwen4's trunk,
//! 256, 512 and 1,024 tokens, the GPU's clock kept up; then the GPU and the processor at once.
//! Under 200 MB, about half a minute on a base M4.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const mat = @import("../engine/mat.zig");
const Mat = mat.Mat;
const trunk8 = @import("../engine/trunk8.zig");
const Pool = @import("../engine/pool.zig").Pool;
const os = @import("../sys/os.zig");
const mc = @import("metal_check.zig");

/// rows x cols, and how many of them the 40 layers of Qwen4 multiply a prompt's piece by (87 % of the
/// trunk's 1.83 M multiply-adds a token; the rest is the router, the shared expert and small ones).
const shapes = [_]struct { rows: usize, cols: usize, count: f64 }{
    .{ .rows = 8192, .cols = 2048, .count = 40 }, // a GDN's qkv, attention's q
    .{ .rows = 4096, .cols = 2048, .count = 30 }, // a GDN's z
    .{ .rows = 2048, .cols = 4096, .count = 40 }, // the outputs of both
    .{ .rows = 256, .cols = 8192, .count = 80 }, // hyper connections down
    .{ .rows = 8192, .cols = 256, .count = 80 }, // and up
};
const sizes = [_]usize{ 256, 512, 1024 };
const ways = [_][]const u8{ "processor", "mm_q8q8", "mm_q8q8m" };

const Cell = struct {
    m: Mat,
    n: usize,
    x: []f32,
    want: []f32,
    pool: *Pool,
    f: [2]hal.Func,
    w: hal.DevPtr,
    q: hal.DevPtr,
    s: hal.DevPtr,
    y: hal.DevPtr,

    fn cpu(c: *const Cell) void {
        _ = trunk8.matmat(c.pool, c.m, c.n, c.x, c.want);
    }
    /// Way 1 (mm_q8q8) or 2 (mm_q8q8m), sent; nothing waits.
    fn send(c: *const Cell, way: usize) !void {
        var v = [_]u64{ c.w, c.q, c.s, c.y, c.m.rows, c.m.cols, c.n, c.m.rows };
        var p: [v.len]?*anyopaque = undefined;
        for (&v, &p) |*a, *b| b.* = a;
        const g: [3]u32 = if (way == 1) .{ @intCast((c.m.rows * 32 + 255) / 256), @intCast((c.n + 7) / 8), 1 } else .{ @intCast((c.n + 63) / 64), @intCast((c.m.rows + 63) / 64), 1 };
        try B.launch(c.f[way - 1], g, .{ if (way == 1) 256 else 128, 1, 1 }, 0, null, &p);
    }
    /// Seconds: the best of at least three, or a tenth of a second of them.
    fn time(c: *const Cell, way: usize) !f64 {
        var best: u64 = std.math.maxInt(u64);
        var all: u64 = 0;
        var i: usize = 0;
        while (i < 3 or (all < 100_000_000 and i < 50)) : (i += 1) {
            const t0 = os.monoNs();
            if (way == 0) c.cpu() else {
                try c.send(way);
                try B.syncStream(null);
            }
            const t = os.monoNs() - t0;
            best = @min(best, t);
            all += t;
        }
        return @as(f64, @floatFromInt(best)) / 1e9;
    }
};

/// The furthest mm_q8q8m's numbers are from mm_q8q8's on the same int8 tokens, against the largest of them.
fn apart(a: std.mem.Allocator, c: *const Cell) !f32 {
    var got: [2][]f32 = undefined;
    for (&got, 1..) |*g, way| {
        g.* = try a.alloc(f32, c.want.len);
        try c.send(way);
        try B.syncStream(null);
        try B.download(std.mem.sliceAsBytes(g.*), c.y, null);
    }
    defer for (got) |g| a.free(g);
    var big: f32 = 0;
    var off: f32 = 0;
    for (got[0], got[1]) |w, g| {
        big = @max(big, @abs(w));
        off = @max(off, if (std.math.isNan(g)) std.math.inf(f32) else @abs(w - g));
    }
    return off / big;
}

pub fn run(io: std.Io, a: std.mem.Allocator, mod: hal.Module, out: *std.Io.Writer) !void {
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const threads = std.Thread.getCpuCount() catch 4;
    const pool = try Pool.create(a, io, threads);
    defer pool.destroy();
    const oracle: trunk8.Kernels = .{ .dot = trunk8.plain };
    const was = trunk8.forced;
    defer trunk8.forced = was;
    const probe: Mat = .{ .enc = .q8r64, .rows = 8192, .cols = 2048, .data = &.{} };
    if (trunk8.takes(probe) == null) { // (x86, the simulator: no int8 kernels of its own)
        trunk8.forced = @as(?*const trunk8.Kernels, &oracle);
        try out.writeAll("(no int8 kernels on this processor: its column is a plain loop, not a speed)\n");
    }
    const quant = try B.getFunc(mod, "k_quant_x");
    const f = [2]hal.Func{ try B.getFunc(mod, "mm_q8q8"), try B.getFunc(mod, "mm_q8q8m") };
    // the simulator runs a kernel on one core: a sixteenth of the rows and tokens, to see that it all runs
    const less: usize = if (B.eager()) 16 else 1;
    const least = trunk8.min_size;
    defer trunk8.min_size = least;
    if (less > 1) trunk8.min_size = 0;
    B.atWork(true);
    defer B.atWork(false);
    try out.print("trunk matrices of a prompt, int8 by int8, G multiply-adds a second (processor: {d} threads)\n", .{threads});
    try out.print("  {s: <12}{s: >6}{s: >11}{s: >10}{s: >11}{s: >14}\n", .{ "rows x cols", "tokens", ways[0], ways[1], ways[2], "new vs old" });
    var piece: [sizes.len][ways.len]f64 = @splat(@splat(0)); // seconds for 1,024 tokens' five shapes
    var worst: f32 = 0;
    var together: [3]f64 = @splat(0); // processor alone, GPU alone, both at once (8192x2048 by 1,024)
    for (shapes) |full| {
        var sh = full;
        sh.rows /= less;
        const rb = mat.q8RowBytes(sh.cols);
        const raw = try a.alloc(u8, sh.rows * rb);
        defer a.free(raw);
        @memset(raw, 0);
        for (0..sh.rows) |r| {
            for (raw[r * rb ..][0..sh.cols]) |*v| v.* = @bitCast(rnd.intRangeAtMost(i8, -127, 127));
            for (0..sh.cols / 64) |g| std.mem.writeInt(u16, raw[r * rb + sh.cols + 2 * g ..][0..2], @bitCast(@as(f16, 0.01)), .little);
        }
        const w = try mc.up(u8, raw);
        defer B.free(w);
        for (sizes, 0..) |full_n, si| {
            const n = full_n / less;
            const x = try a.alloc(f32, n * sh.cols);
            defer a.free(x);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const want = try a.alloc(f32, n * sh.rows);
            defer a.free(want);
            const dx = try mc.up(f32, x);
            defer B.free(dx);
            const c: Cell = .{ .m = .{ .enc = .q8r64, .rows = sh.rows, .cols = sh.cols, .data = raw }, .n = n, .x = x, .want = want, .pool = pool, .f = f, .w = w, .q = try B.alloc(n * sh.cols), .s = try B.alloc(n * sh.cols / 64 * 4), .y = try B.alloc(n * sh.rows * 4) };
            defer for ([_]hal.DevPtr{ c.q, c.s, c.y }) |d| B.free(d);
            {
                var v = [_]u64{ dx, c.q, c.s, n * sh.cols };
                var p: [v.len]?*anyopaque = undefined;
                for (&v, &p) |*av, *b| b.* = av;
                try B.launch(quant, .{ @intCast((n * sh.cols / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, null, &p);
                try B.syncStream(null);
            }
            var t: [ways.len]f64 = @splat(std.math.inf(f64));
            for ([_]usize{ 0, 1, 2, 2, 1, 0 }) |way| { // (there and back: heat and clock)
                t[way] = @min(t[way], try c.time(way));
            }
            const far = try apart(a, &c);
            worst = @max(worst, far);
            const macs: f64 = @floatFromInt(sh.rows * sh.cols * n);
            try out.print("  {d: >4} x {d: <5}{d: >6}{d: >11.0}{d: >10.0}{d: >11.0}{e: >14.1}\n", .{ sh.rows, sh.cols, n, macs / t[0] / 1e9, macs / t[1] / 1e9, macs / t[2] / 1e9, far });
            try out.flush();
            for (&piece[si], t) |*p, s| p.* += sh.count * s * @as(f64, @floatFromInt(1024 / n));
            if (full.rows == 8192 and full.cols == 2048 and full_n == 1024) {
                var alone: [2]u64 = @splat(std.math.maxInt(u64));
                var both: u64 = std.math.maxInt(u64);
                for (0..5) |_| {
                    var t0 = os.monoNs();
                    c.cpu();
                    alone[0] = @min(alone[0], os.monoNs() - t0);
                    t0 = os.monoNs();
                    try c.send(2);
                    try B.syncStream(null);
                    alone[1] = @min(alone[1], os.monoNs() - t0);
                    t0 = os.monoNs();
                    try c.send(2);
                    B.flushStream(null);
                    c.cpu();
                    try B.syncStream(null);
                    both = @min(both, os.monoNs() - t0);
                }
                together = .{ @as(f64, @floatFromInt(alone[0])) / 1e6, @as(f64, @floatFromInt(alone[1])) / 1e6, @as(f64, @floatFromInt(both)) / 1e6 };
            }
        }
    }
    const gmac = 1595.0; // the five shapes' counts, for 1,024 tokens
    for (sizes, piece) |n, p| {
        try out.print("a 1,024-token piece's five, in steps of {d: >4} tokens:", .{n});
        for (ways, p) |name, s| try out.print("  {s} {d:.2} s ({d:.0})", .{ name, s, gmac / s });
        try out.writeAll("\n");
    }
    try out.print("8192 x 2048 by 1,024 tokens: processor {d:.0} ms, GPU {d:.0} ms, both at once {d:.0} ms\n", .{ together[0], together[1], together[2] });
    const rate = gmac / piece[2][2];
    try out.print("VERDICT: mm_q8q8m {d:.0} G a second at 1,024 tokens: {s}\n", .{ rate, if (worst > 1e-4) "NO, its numbers are not mm_q8q8's" else if (rate >= 450) "YES, the GPU reading the trunk can be 20 % faster" else if (rate >= 300) "ONLY beside the experts (both sides at work at once)" else "NO, the processor reads the trunk" });
    try out.flush();
}
