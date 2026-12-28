//! tcqlo (quant_tcqlo.h): the encoder against the reference decoder, the CPU kernel and the card against the oracle.
const std = @import("std");
const t = std.testing;
const builtin = @import("builtin");
const q = @import("tcqlo.zig");
const hal = @import("../gpu/hal.zig");
const testkit = @import("../testkit.zig");

const G = 128;
const rates = [_]q.Rate{ .b2, .b15, .b25 };
/// The encoder and the kernel are in this build.
const avx512 = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512vbmi2);

test "tcqlo cpu: a packed row decodes to the levels of the format's definition" {
    var prng = std.Random.DefaultPrng.init(12);
    const rnd = prng.random();
    const taps = [3][3]u32{ .{ 0x1a4, 0x02e, 0x121 }, .{ 0x09c, 0x0ea, 0x1f1 }, .{ 0x07a, 0x0f4, 0x125 } };
    // the positive levels' magnitudes, even columns and odd
    const even = [3][]const i32{ &.{ 7, 12, 29, 36, 50, 68, 85, 126 }, &.{ 5, 19, 24, 38, 54, 71, 80, 126 }, &.{ 2, 8, 10, 18, 22, 29, 31, 39, 44, 53, 56, 68, 71, 88, 97, 126 } };
    const odd = [3][]const i32{ even[0], &.{ 11, 33, 54, 105 }, &.{ 3, 15, 21, 35, 44, 59, 78, 110 } };
    for (rates, 0..) |rate, ri| {
        var tile: [320]u8 = @splat(0);
        var codes: [8][G]u8 = undefined;
        var sc: [8]u16 = undefined;
        for (0..8) |r| {
            for (&codes[r], 0..) |*c, k| {
                const mags = (if (k % 2 == 0) even else odd)[ri];
                c.* = @intCast(rnd.uintLessThan(usize, mags.len / 4) << 1 | rnd.int(u1));
            }
            sc[r] = q.zinc_tcqlo_scale_bits(0x2C80, rnd.int(u8));
            q.zinc_tcqlo_pack_row(rate, &codes[r], r, &tile);
        }
        for (0..8) |r| {
            var got: [G]u8 = undefined;
            q.zinc_tcqlo_row_codes(rate, &tile, sc[r], r, &got);
            var hist: u32 = sc[r] >> 8; // bit j = P[k - 1 - j]
            for (0..G) |k| {
                const w: u32 = (hist << 1 | (codes[r][k] & 1)) & 0x1ff;
                var g: u32 = 0;
                for (taps[ri], 0..) |m, i| g |= (@popCount(w & m) & 1) << @intCast(i);
                const mags = (if (k % 2 == 0) even else odd)[ri];
                const i: usize = g + 8 * @as(usize, codes[r][k] >> 1);
                const two: i32 = if (i >= mags.len) 2 * mags[i - mags.len] + 1 else -(2 * mags[mags.len - 1 - i] + 1);
                try t.expectEqual(two, 2 * @as(i32, got[k]) - 255);
                hist = w;
            }
        }
    }
}

test "tcqlo cpu: decoded tiles are the encoder's values, its error is right, and feedback lowers it" {
    if (!avx512) return testkit.skip("the encoder needs AVX-512", .{});
    const d = 2 * G; // a stride other than the group
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const a = t.allocator;
    const w = try a.alloc(f32, 16 * d);
    defer a.free(w);
    for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
    const cm = try a.alloc(f32, G * d);
    defer a.free(cm);
    for (0..G) |i| for (0..d) |j| {
        cm[i * d + j] = if (j > i) 0.6 * @as(f32, @floatCast(@exp(-0.3 * @as(f64, @floatFromInt(j - i))))) * (rnd.float(f32) - 0.3) else 0;
    };
    var v: [G]f32 = undefined;
    for (&v) |*x| x.* = 0.5 + rnd.float(f32);
    var tg: [16 * G]f32 = undefined;
    for (0..16) |r| @memcpy(tg[r * G ..][0..G], w[r * d ..][0..G]);
    @memset(tg[3 * G ..][0..G], 0); // a zero row
    @memset(w[3 * d ..][0..G], 0);
    var codes: [16 * G]u8 = undefined;
    var sc: [16 * 2]u16 = undefined;
    const e = try a.alloc(f32, 16 * d);
    defer a.free(e);
    // the weighted error of the values in e under C's feedback: what GPTQ minimizes
    const cost = struct {
        fn f(er: []const f32, cc: []const f32, vv: []const f32) f64 {
            var s: f64 = 0;
            for (0..16) |r| for (0..G) |j| {
                var x: f64 = er[r * d + j];
                for (0..j) |i| x += @as(f64, er[r * d + i]) * cc[i * d + j];
                s += vv[j] * x * x;
            };
            return s;
        }
    }.f;
    var energy: f64 = 0;
    for (tg) |x| energy += @as(f64, x) * x;
    for (rates) |rate| {
        var last: [3]f64 = undefined;
        for ([_]c_int{ 0, 1, 5 }, &last) |tries, *out| { // 0: no feedback
            const ret = q.zinc_tcqlo_encode(rate, @max(tries, 1), &tg, w.ptr, if (tries > 0) cm.ptr else null, d, &v, &codes, &sc, 2, e.ptr);
            for (0..16) |r| {
                var tile: [320]u8 = @splat(0xAA);
                q.zinc_tcqlo_pack_row(rate, codes[r * G ..].ptr, r % 8, &tile);
                var got: [G]u8 = undefined;
                q.zinc_tcqlo_row_codes(rate, &tile, sc[r * 2], r % 8, &got);
                const s: f32 = @as(f16, @bitCast((sc[r * 2] & 0xFF) << 7));
                for (0..G) |k| try t.expectApproxEqAbs(w[r * d + k] - s * (@as(f32, @floatFromInt(got[k])) - 127.5), e[r * d + k], 2e-9);
            }
            out.* = cost(e, cm, &v);
            if (tries > 0) try t.expectApproxEqRel(out.*, @as(f64, ret), 1e-3);
        }
        try t.expect(last[0] < 0.2 * energy);
        try t.expect(last[1] < last[0]); // feedback pays
        try t.expect(last[2] <= last[1] * 1.0001); // more scales tried never cost
    }
}

test "tcqlo cpu: error on Gaussian data and the encoder's time" {
    if (!avx512) return testkit.skip("the encoder needs AVX-512", .{});
    var prng = std.Random.DefaultPrng.init(555);
    const rnd = prng.random();
    var v: [G]f32 = @splat(1);
    var codes: [16 * G]u8 = undefined;
    var sc: [16]u16 = undefined;
    var tg: [16 * G]f32 = undefined;
    var e: [16 * G]f32 = undefined;
    // the layout study measured 0.0674, 0.134 and 0.0357 (scale per 128 weights); the plain grids 0.116 and 0.187
    for (rates, [_]f64{ 0.070, 0.139, 0.037 }) |rate, limit| {
        var err: f64 = 0;
        var pow: f64 = 0;
        const calls = 24;
        const from = nanos();
        for (0..calls) |_| {
            for (&tg) |*x| x.* = rnd.floatNorm(f32);
            _ = q.zinc_tcqlo_encode(rate, 3, &tg, &tg, null, G, &v, &codes, &sc, 1, &e);
            for (tg, e) |x, d| {
                err += @as(f64, d) * d;
                pow += @as(f64, x) * x;
            }
        }
        const ms = @as(f64, @floatFromInt(nanos() - from)) / 1e6 / calls;
        std.debug.print("{s}: Gaussian error {d:.4}, encoder {d:.2} ms a call of 16 x 128 (3 scales, no feedback)\n", .{ @tagName(rate), err / pow, ms });
        try t.expect(err / pow < limit);
    }
}

/// Random tiles (every bit pattern is a path), scales of a sane size and one token's activations.
const Case = struct {
    tiles: []u8,
    scales: []u16,
    aq: []i8,
    sum: []i32,
    as: []f32,
    m: q.Matrix,

    fn init(a: std.mem.Allocator, rnd: std.Random, rate: q.Rate, rows: usize, cols: usize) !Case {
        const nrt = (rows + 7) / 8;
        const ng = cols / G;
        const c: Case = .{
            .tiles = try a.alloc(u8, nrt * ng * rate.tileBytes()),
            .scales = try a.alloc(u16, nrt * ng * 8),
            .aq = try a.alloc(i8, cols),
            .sum = try a.alloc(i32, cols / 64),
            .as = try a.alloc(f32, cols / 64),
            .m = undefined,
        };
        rnd.bytes(c.tiles);
        for (c.scales) |*s| s.* = q.zinc_tcqlo_scale_bits(0x1400 + rnd.uintLessThan(u16, 0x0800), rnd.int(u8));
        for (c.aq) |*x| x.* = rnd.intRangeAtMost(i8, -127, 127);
        for (c.sum, c.as, 0..) |*s, *f, i| {
            s.* = 0;
            for (c.aq[i * 64 ..][0..64]) |x| s.* += x;
            f.* = 0.001 + rnd.float(f32) * 0.02;
        }
        var out = c;
        out.m = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .tiles = c.tiles.ptr, .scales = c.scales.ptr, .rate = rate };
        return out;
    }

    fn deinit(c: Case, a: std.mem.Allocator) void {
        a.free(c.tiles);
        a.free(c.scales);
        a.free(c.aq);
        a.free(c.sum);
        a.free(c.as);
    }
};

const shapes = [_][2]usize{ .{ 1, 128 }, .{ 8, 128 }, .{ 13, 256 }, .{ 16, 384 }, .{ 24, 512 }, .{ 31, 640 }, .{ 40, 2048 }, .{ 1024, 2048 }, .{ 2048, 512 } };

test "tcqlo cpu: the AVX-512 kernel equals the oracle, tails and odd shapes" {
    if (!avx512) return testkit.skip("the kernel needs AVX-512", .{});
    var prng = std.Random.DefaultPrng.init(31);
    const a = t.allocator;
    for (rates) |rate| for (shapes) |s| {
        const c = try Case.init(a, prng.random(), rate, s[0], s[1]);
        defer c.deinit(a);
        const want = try a.alloc(f32, s[0]);
        defer a.free(want);
        const got = try a.alloc(f32, s[0] + 16);
        defer a.free(got);
        @memset(got, 123);
        q.zinc_gemv_tcqlo_oracle(&c.m, c.aq.ptr, c.sum.ptr, c.as.ptr, want.ptr);
        q.zinc_gemv_tcqlo_avx512(&c.m, c.aq.ptr, c.sum.ptr, c.as.ptr, got.ptr);
        try t.expectEqualSlices(u32, @ptrCast(want), @ptrCast(got[0..s[0]]));
        for (got[s[0]..]) |x| try t.expectEqual(@as(f32, 123), x);
    };
}

const B = hal.Backend;

const Card = struct {
    mod: hal.Module,
    f: hal.Func,
    s: hal.Stream,

    fn init() !Card {
        if (!B.init(0)) return testkit.noGpu("no CUDA device", .{});
        const mod = try B.loadPtx(@embedFile("../gpu/tcqlo.ptx"));
        return .{ .mod = mod, .f = try B.getFunc(mod, "k_tcqlo_mv"), .s = B.createStream() };
    }

    fn deinit(k: Card) void {
        B.destroyStream(k.s);
        B.unloadModule(k.mod);
    }

    /// n rows of activations (the case's one, repeated) into out [n x rows].
    const Dev = struct {
        tiles: hal.DevPtr,
        scales: hal.DevPtr,
        aq: hal.DevPtr,
        as: hal.DevPtr,
        out: hal.DevPtr,

        fn init(k: Card, c: Case) !Dev {
            const d: Dev = .{ .tiles = try B.alloc(c.tiles.len), .scales = try B.alloc(c.scales.len * 2), .aq = try B.alloc(c.aq.len), .as = try B.alloc(c.as.len * 4), .out = try B.alloc(c.m.rows * 4) };
            try B.upload(d.tiles, c.tiles, k.s);
            try B.upload(d.scales, std.mem.sliceAsBytes(c.scales), k.s);
            try B.upload(d.aq, std.mem.sliceAsBytes(c.aq), k.s);
            try B.upload(d.as, std.mem.sliceAsBytes(c.as), k.s);
            try B.syncStream(k.s);
            return d;
        }

        fn deinit(d: Dev) void {
            inline for (.{ d.tiles, d.scales, d.aq, d.as, d.out }) |p| B.free(p);
        }

        fn run(d: Dev, k: Card, c: Case) !void {
            var tiles = d.tiles;
            var scales = d.scales;
            var aq = d.aq;
            var as = d.as;
            var xstride: u64 = c.m.cols;
            var out = d.out;
            var rows: u32 = @intCast(c.m.rows);
            var cols: u32 = @intCast(c.m.cols);
            var rate: u32 = @intCast(@backingInt(c.m.rate));
            var p = [_]?*anyopaque{ &tiles, &scales, &aq, &as, &xstride, &out, &rows, &cols, &rate };
            try B.launch(k.f, .{ (rows + 31) / 32, 1, 1 }, .{ 128, 1, 1 }, 0, k.s, &p);
        }
    };
};

test "tcqlo card: equals the CPU bit for bit, tails and odd shapes" {
    const k = try Card.init();
    defer k.deinit();
    var prng = std.Random.DefaultPrng.init(77);
    const a = t.allocator;
    // the card takes whole 8-row tiles
    for (rates) |rate| for ([_][2]usize{ .{ 8, 128 }, .{ 16, 256 }, .{ 24, 384 }, .{ 40, 512 }, .{ 104, 640 }, .{ 40, 2048 }, .{ 1024, 2048 }, .{ 2048, 512 } }) |s| {
        const c = try Case.init(a, prng.random(), rate, s[0], s[1]);
        defer c.deinit(a);
        const d = try Card.Dev.init(k, c);
        defer d.deinit();
        const want = try a.alloc(f32, s[0]);
        defer a.free(want);
        const got = try a.alloc(f32, s[0]);
        defer a.free(got);
        q.zinc_gemv_tcqlo_oracle(&c.m, c.aq.ptr, c.sum.ptr, c.as.ptr, want.ptr);
        try d.run(k, c);
        try B.download(std.mem.sliceAsBytes(got), d.out, k.s);
        try B.syncStream(k.s);
        try t.expectEqualSlices(u32, @ptrCast(want), @ptrCast(got));
    };
}

test "tcqlo card: the encoder equals quant_tcqlo.c's, codes, scales and errors" {
    if (!avx512) return testkit.skip("the CPU encoder needs AVX-512", .{});
    if (!B.init(0)) return testkit.noGpu("no CUDA device", .{});
    const mod = try B.loadPtx(@embedFile("../gpu/tcqlo_q.ptx"));
    defer B.unloadModule(mod);
    const s = B.createStream();
    defer B.destroyStream(s);
    const rows = 48;
    const d = 2 * G; // a stride other than the group
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    const a = t.allocator;
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const al = ar.allocator();
    const w = try al.alloc(f32, rows * d);
    for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
    const tg = try al.alloc(f32, rows * G);
    for (0..rows) |r| for (0..G) |k| {
        tg[r * G + k] = w[r * d + k] + rnd.floatNorm(f32) * 0.002;
    };
    @memset(tg[3 * G ..][0..G], 0); // a zero row
    const cm = try al.alloc(f32, G * d);
    for (0..G) |i| for (0..d) |j| {
        cm[i * d + j] = if (j > i) 0.6 * @as(f32, @floatCast(@exp(-0.3 * @as(f64, @floatFromInt(j - i))))) * (rnd.float(f32) - 0.3) else 0;
    };
    var v: [G]f32 = undefined;
    for (&v) |*x| x.* = 0.5 + rnd.float(f32);
    const codes = try al.alloc(u8, rows * d);
    const sc = try al.alloc(u16, rows * 2);
    const e = try al.alloc(f32, rows * d);
    const gc = try al.alloc(u8, rows * d);
    const gs = try al.alloc(u16, rows * 2);
    const ge = try al.alloc(f32, rows * d);
    var bufs: [7]hal.DevPtr = undefined;
    for (&bufs, [_]usize{ tg.len * 4, w.len * 4, cm.len * 4, G * 4, e.len * 4, codes.len, sc.len * 2 }) |*p, n| p.* = try B.alloc(n);
    defer for (bufs) |p| B.free(p);
    try B.upload(bufs[0], std.mem.sliceAsBytes(tg), s);
    try B.upload(bufs[1], std.mem.sliceAsBytes(w), s);
    try B.upload(bufs[2], std.mem.sliceAsBytes(cm), s);
    try B.upload(bufs[3], std.mem.sliceAsBytes(&v), s);
    for (rates, [_][*:0]const u8{ "gq_tcqlo2", "gq_tcqlo15", "gq_tcqlo25" }) |rate, name| {
        const f = try B.getFunc(mod, name);
        for ([_]bool{ false, true }) |feedback| for ([_]u32{ 1, 5 }) |tries| {
            var r: usize = 0;
            while (r < rows) : (r += 16) _ = q.zinc_tcqlo_encode(rate, @intCast(tries), tg[r * G ..].ptr, w[r * d ..].ptr, if (feedback) cm.ptr else null, d, &v, codes[r * G ..].ptr, sc[r * 2 ..].ptr, 2, e[r * d ..].ptr);
            var pt = bufs[0];
            var pw = bufs[1];
            var pc: hal.DevPtr = if (feedback) bufs[2] else 0;
            var pv = bufs[3];
            var pe = bufs[4];
            var pk = bufs[5];
            var ps = bufs[6];
            var ud: u32 = d;
            var ng: u32 = 2;
            var n = tries;
            var ps_ = [_]?*anyopaque{ &pt, &pw, &pc, &pv, &pe, &pk, &ps, &ud, &ng, &n };
            try B.launch(f, .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, s, &ps_);
            try B.download(std.mem.sliceAsBytes(ge), pe, s);
            try B.download(gc, pk, s);
            try B.download(std.mem.sliceAsBytes(gs), ps, s);
            try B.syncStream(s);
            errdefer std.debug.print("{s}, feedback {}, {d} tries; scales {x} (CPU) {x} (card)\n", .{ name, feedback, tries, sc[0], gs[0] });
            // Without C the targets are the weights and the card equals the CPU bit for bit. With C the card sums a
            // target in the other order: a near tie may go the other way, so the codes and the errors are bounded.
            var other: usize = 0;
            var ec: f64 = 0;
            var eg: f64 = 0;
            for (0..rows) |i| {
                for (codes[i * G ..][0..G], gc[i * d ..][0..G], e[i * d ..][0..G], ge[i * d ..][0..G]) |x, y, ex, ey| { // (the CPU packs codes by 128)
                    other += @intFromBool(x != y);
                    ec += ex * ex;
                    eg += ey * ey;
                }
                if (feedback) continue;
                try t.expectEqualSlices(u8, codes[i * G ..][0..G], gc[i * d ..][0..G]);
                try t.expectEqual(sc[i * 2], gs[i * 2]);
                try t.expectEqualSlices(u32, @ptrCast(e[i * d ..][0..G]), @ptrCast(ge[i * d ..][0..G]));
            }
            std.debug.print("{s} feedback {} tries {d}: {d} of {d} codes differ, error card/CPU {d:.6}\n", .{ name, feedback, tries, other, rows * G, eg / ec });
            try t.expect(other * 50 < rows * G);
            try t.expectApproxEqRel(ec, eg, 0.005);
        };
    }
}

fn nanos() i96 {
    return std.Io.Clock.awake.now(t.io).nanoseconds;
}

test "tcqlo card: kernel time against bytes at 672 GB/s" {
    const k = try Card.init();
    defer k.deinit();
    try testkit.needVram(1024);
    var prng = std.Random.DefaultPrng.init(3);
    const a = t.allocator;
    // far more than the L2 holds, so the tiles come from the memory
    for (rates) |rate| {
        const c = try Case.init(a, prng.random(), rate, 1 << 18, 2048);
        defer c.deinit(a);
        const d = try Card.Dev.init(k, c);
        defer d.deinit();
        for (0..3) |_| try d.run(k, c);
        try B.syncStream(k.s);
        var ms: f64 = std.math.inf(f64);
        for (0..30) |_| { // the best of 30 batches: the card may have other work between them
            const from = nanos();
            for (0..10) |_| try d.run(k, c);
            try B.syncStream(k.s);
            ms = @min(ms, @as(f64, @floatFromInt(nanos() - from)) / 10e6);
        }
        const bytes: f64 = @floatFromInt(c.tiles.len + c.scales.len * 2);
        std.debug.print("card {s}: {d:.1} MB in {d:.3} ms = {d:.0} GB/s; bytes / 672 GB/s = {d:.3} ms\n", .{ @tagName(rate), bytes / 1e6, ms, bytes / ms / 1e6, bytes / 672e6 });
    }
}

const Tcq3r = extern struct { rows: usize, cols: usize, n_groups: usize, n_row_tiles: usize, tiles: [*]const u8, scales: [*]const u16 };
extern "c" fn zinc_gemv_tcq3r_avx512(m: *const Tcq3r, aq: [*]const i8, sum_a: [*]const i32, act_scale: [*]const f32, out: [*]f32) void;

test "tcqlo cpu: kernel time per byte beside tcq3r" {
    if (!avx512) return testkit.skip("the kernels need AVX-512", .{});
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    const a = t.allocator;
    var out: [2048]f32 = undefined;
    for ([_][2]usize{ .{ 1024, 2048 }, .{ 2048, 512 } }) |s| {
        const three = try a.alloc(u8, s[0] / 8 * (s[1] / G) * 384);
        defer a.free(three);
        rnd.bytes(three);
        for (0..4) |which| {
            const c = try Case.init(a, rnd, if (which == 2) .b15 else if (which == 3) .b25 else .b2, s[0], s[1]);
            defer c.deinit(a);
            const m3: Tcq3r = .{ .rows = s[0], .cols = s[1], .n_groups = c.m.n_groups, .n_row_tiles = c.m.n_row_tiles, .tiles = three.ptr, .scales = c.scales.ptr };
            var best: f64 = std.math.inf(f64);
            for (0..20) |_| {
                const from = nanos();
                for (0..50) |_| {
                    if (which == 0) zinc_gemv_tcq3r_avx512(&m3, c.aq.ptr, c.sum.ptr, c.as.ptr, &out) else q.zinc_gemv_tcqlo_avx512(&c.m, c.aq.ptr, c.sum.ptr, c.as.ptr, &out);
                    std.mem.doNotOptimizeAway(&out);
                }
                best = @min(best, @as(f64, @floatFromInt(nanos() - from)) / 50);
            }
            const bytes: f64 = @floatFromInt((if (which == 0) three.len else c.tiles.len) + c.scales.len * 2);
            std.debug.print("cpu {d}x{d} {s}: {d:.1} us, {d:.1} GB/s a core\n", .{ s[0], s[1], ([_][]const u8{ "tcq3r", "tcqlo 2", "tcqlo 1.5", "tcqlo 2.5" })[which], best / 1e3, bytes / best });
        }
    }
}

const xmat = @import("../engine/xmat.zig");

test "tcqlo cpu: the expert kinds decode and multiply as their format does" {
    var prng = std.Random.DefaultPrng.init(41);
    const a = t.allocator;
    for ([_]xmat.Kind{ .tcq15t, .tcq2t, .tcq25t }, [_]q.Rate{ .b15, .b2, .b25 }, [_]u8{ 0x91, 0x92, 0xA2 }) |kind, rate, code| {
        try t.expectEqual(code, kind.code());
        try t.expectEqual(rate.tileBytes(), kind.tileBytes());
        const c = try Case.init(a, prng.random(), rate, 40, 256);
        defer c.deinit(a);
        const m = xmat.XMat.init(kind, 40, 256, c.tiles.ptr, c.scales.ptr);
        var want: [40]f32 = undefined;
        var got: [40]f32 = undefined;
        q.zinc_gemv_tcqlo_oracle(&c.m, c.aq.ptr, c.sum.ptr, c.as.ptr, &want);
        xmat.gemv(&m, c.aq.ptr, c.sum.ptr, c.as.ptr, &got);
        try t.expectEqualSlices(u32, @ptrCast(&want), @ptrCast(&got));
        // the codes of a row give the same product with its scales
        var codes: [256]u8 = undefined;
        for (0..40) |r| {
            m.rowCodes(r, &codes);
            var acc = [2]f32{ 0, 0 };
            for (0..2) |g| {
                const ws: f32 = @as(f16, @bitCast((m.scaleAt(r, g) & 0xFF) << 7));
                for (0..2) |h| {
                    var dot: i32 = 0;
                    for (h * 64..h * 64 + 64) |k| dot += @as(i32, codes[g * G + k]) * @as(i32, c.aq[g * G + k]);
                    const si = 2 * g + h;
                    acc[h] = acc[h] + (c.as[si] * ws) * (@as(f32, @floatFromInt(dot)) - kind.zp() * @as(f32, @floatFromInt(c.sum[si])));
                }
            }
            try t.expectEqual(want[r], acc[0] + acc[1]);
        }
    }
}
