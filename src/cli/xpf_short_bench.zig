//! `ZINC_XPF_BENCH_SHORT=1 zn bench experts --prefill-gpu`: a short agent turn's layers as
//! serve runs them, at N/4, N/2 and N tokens (ZINC_XPF_BENCH_N=1024). Unlike the other parts:
//! the trunk is GPU kernels, x and the routing come down, the CPU's sum goes up from pageable
//! memory, the ring has 9 slots and 1/8 of the experts are the CPU's. Then the same without
//! the ring (engine/pf_short.zig), beside a cache of ZINC_XPF_BENCH_CACHE slots a layer.
//! ZINC_XPF_BENCH_UP: its upload slots, at most (96).
//! ZINC_XPF_BENCH_TRUNK: ms a layer at 512 tokens (3); ZINC_XPF_BENCH_SKEW: exp(-rank/D) (30).
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const moe = @import("../engine/moe.zig");
const xpf = @import("../engine/xpf.zig");
const pf_short = @import("../engine/pf_short.zig");
const xcache = @import("../engine/xcache.zig");
const Gpu = @import("../engine/gpu.zig").Gpu;
const Pool = @import("../engine/pool.zig").Pool;
const bench = @import("xpf_bench.zig");
const B = @import("../gpu/hal.zig").Backend;
const ms = bench.ms;
const H = bench.H;
const E = bench.E;
const K = bench.K;
const L = bench.L;

/// Host ms of a layer by part, summed over the measured chunks.
const Parts = struct { x: f64 = 0, route: f64 = 0, experts: f64 = 0, cpu: f64 = 0, up: f64 = 0, all: f64 = 0 };

const Bench = struct {
    r: *bench.Rig,
    xh: []f32,
    ys: []f32,
    rsel: u64, // [N][K]
    trunk: u64, // the trunk kernel's outputs
    trunk_us: f64 = 0, // one launch
    p: Parts = .{},

    /// About t ms of kernels on the main stream.
    fn gpuTrunk(t: *Bench, t_ms: f64) !void {
        for (0..@intFromFloat(@round(t_ms * 1e3 / t.trunk_us))) |_| try t.kernel();
    }

    /// ms of n of the trunk's kernels alone.
    fn timed(t: *Bench, n: usize) !f64 {
        try B.syncStream(t.r.gpu.stream);
        const t0 = Gpu.now();
        for (0..n) |_| try t.kernel();
        try B.syncStream(t.r.gpu.stream);
        return ms(t0);
    }

    fn kernel(t: *Bench) !void {
        const g = t.r.gpu;
        var px = t.r.xd;
        var pq = t.trunk;
        var ps = t.trunk + bench.N * H;
        var flat: u32 = @intCast(bench.N * H);
        var a = [_]?*anyopaque{ &px, &pq, &ps, &flat };
        try g.launch(try g.func("k_quant_x"), .{ @intCast((bench.N * H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &a);
    }

    /// ms a chunk of n; s: without the ring.
    fn chunk(t: *Bench, x: *xpf.XPf, s: ?*pf_short.Short, b: *moe.Batch, n: usize, t_ms: f64) !f64 {
        const g = t.r.gpu;
        const t0 = Gpu.now();
        if (s) |v| try v.begin() else if (!try x.begin(n)) return error.GpuOom;
        for (0..L) |li| {
            try t.gpuTrunk(t_ms);
            var t1 = Gpu.now();
            try g.get(t.xh[0 .. n * H], t.r.xd);
            t.p.x += lap(&t1);
            try g.get(@ptrCast(b.sel[0 .. n * K]), t.rsel); // (its own picks: uploaded by turn)
            try g.get(b.wts[0 .. n * K], t.rsel + 4 * bench.N * K);
            moe.sortSlots(b, n * K, E);
            t.p.route += lap(&t1);
            const cpu: CpuIds = .{ .t = t, .li = li, .b = b, .n = n, .ys = x.sumRoom(n) orelse t.ys[0 .. n * H] };
            const c0 = t.p.cpu;
            if (s) |v| {
                try v.run(li, b, n, t.r.xd, t.r.yd, cpu);
                t.p.experts += lap(&t1) - (t.p.cpu - c0);
                continue;
            }
            try x.launch(li, b, n, t.r.xd);
            t.p.experts += lap(&t1);
            if (x.eg < E) {
                const ys = cpu.run(x.cpuIds(li));
                _ = lap(&t1);
                try x.up(t.r.yd, ys);
                t.p.up += lap(&t1);
            }
            try x.finish(n, t.r.yd, x.eg < E);
        }
        try B.syncStream(g.stream);
        const all = ms(t0);
        t.p.all += all;
        return all;
    }

    fn lap(t1: *u64) f64 {
        const v = ms(t1.*);
        t1.* = Gpu.now();
        return v;
    }

    fn line(t: *Bench, out: *std.Io.Writer, name: []const u8, x: *xpf.XPf, s: ?*pf_short.Short, b: *moe.Batch, n: usize, t_ms: f64) !void {
        try t.r.gpu.put(t.rsel, @ptrCast(b.sel[0 .. n * K]));
        try t.r.gpu.put(t.rsel + 4 * bench.N * K, b.wts[0 .. n * K]);
        for (0..2) |_| _ = try t.chunk(x, s, b, n, t_ms); // (the CPU's rate settles)
        t.p = .{};
        const c0 = x.copied;
        const k0 = pf_short.counts;
        var best: f64 = 1e9;
        const runs = 5;
        for (0..runs) |_| best = @min(best, try t.chunk(x, s, b, n, t_ms));
        const d: f64 = runs * L;
        const mb = @as(f64, @floatFromInt(x.copied - c0)) / 1e6 / d;
        try out.print("    {d:>5}  {s:<33} {d:>6.0} {d:>6.0}  {d:>5.2} | {d:>5.2} {d:>5.2} {d:>5.2} {d:>5.2} {d:>5.2} | {d:>4.0} ", .{ n, name, best, t.p.all / runs, best / L, t.p.x / d, t.p.route / d, t.p.experts / d, t.p.cpu / d, t.p.up / d, mb });
        if (s != null) {
            const k = pf_short.counts;
            const w: u64 = runs * L;
            try out.print("{d} held, {d} up, {d} CPU\n", .{ (k[0] - k0[0]) / w, (k[1] - k0[1]) / w, (k[2] - k0[2]) / w });
        } else try out.print("eg {d}, {d} slots\n", .{ x.eg, x.R });
        try out.flush();
    }
};

/// The host's share: the experts' kernels, then each token's sum (moe.bpBatchIds').
const CpuIds = struct {
    t: *Bench,
    li: usize,
    b: *const moe.Batch,
    n: usize,
    ys: []f32,
    mine: [E]bool = @splat(false),

    pub fn run(j0: CpuIds, ids: []const u16) []const f32 {
        var j = j0;
        const t0 = Gpu.now();
        const r = j.t.r;
        r.cpu.runIds(r.pool, r.layers[j.li].?, j.b, ids);
        for (ids) |e| j.mine[e] = true;
        r.pool.run((j.n + 15) / 16, &j, sum);
        j.t.p.cpu += ms(t0);
        return j.ys;
    }

    fn sum(p: *anyopaque, i: usize) void {
        const j: *CpuIds = @ptrCast(@alignCast(p));
        for (i * 16..@min(j.n, (i + 1) * 16)) |tk| {
            const y = j.ys[tk * H ..][0..H];
            @memset(y, 0);
            for (tk * K..(tk + 1) * K) |sl| if (j.mine[j.b.sel[sl]]) {
                const w = j.b.wts[sl];
                for (y, j.t.r.cpu.slot_y[sl * H ..][0..H]) |*o, v| o.* += w * v;
            };
        }
    }
};

fn num(name: [*:0]const u8, d: f64) f64 {
    const v = libc.getenv(name) orelse return d;
    return std.fmt.parseFloat(f64, std.mem.span(v)) catch d;
}

pub fn run(r: *bench.Rig, rnd: std.Random, xh: []f32, out: *std.Io.Writer) !u8 {
    const N = bench.N;
    const g = r.gpu;
    const gpa = r.gpa;
    const t512 = num("ZINC_XPF_BENCH_TRUNK", 3);
    const skew: f32 = @floatCast(num("ZINC_XPF_BENCH_SKEW", 30));
    const q: usize = @intFromFloat(num("ZINC_XPF_BENCH_CACHE", 30));
    const up: usize = @min(pf_short.most_up, @as(usize, @intFromFloat(num("ZINC_XPF_BENCH_UP", pf_short.most_up))));
    var t: Bench = .{ .r = r, .xh = xh, .ys = try gpa.alloc(f32, N * H), .rsel = try g.allocF32(2 * N * K), .trunk = try g.allocF32(N * H) };
    const w0 = Gpu.now(); // (the clocks come up over the first second)
    while (ms(w0) < 1500) t.trunk_us = try t.timed(200) * 1e3 / 200;
    // one popularity for every layer: exp(-rank/skew) over a random order
    var p: [E]f32 = undefined;
    var perm: [E]u16 = undefined;
    for (&perm, 0..) |*v, i| v.* = @intCast(i);
    rnd.shuffle(u16, &perm);
    for (perm, 1..) |e, rk| p[e] = @exp(-@as(f32, @floatFromInt(rk)) / skew);
    try out.print("a short turn's {d} layers: a trunk of {d:.1} ms of kernels at 512 tokens, choices by exp(-rank/{d:.0}), a cache of {d} experts a layer; host ms a layer by part (x: the trunk's end and x down; cpu: the CPU's experts; up: the CPU's sum)\n", .{ L, t512, skew, q });
    try out.writeAll("   tokens                                   best   mean  layer |     x route  gpu+w   cpu    up |   MB\n");
    const xb: usize = 1359872;
    for ([_]usize{ N / 4, N / 2, N }) |n| {
        var b = try bench.skewed(gpa, rnd, n, &p);
        const t_ms = t512 * @as(f64, @floatFromInt(n)) / 512;
        const k: usize = @intFromFloat(@round(t_ms * 1e3 / t.trunk_us));
        try out.print("    {d:>5}  the trunk alone: {d:.2} ms a layer\n", .{ n, try t.timed(20 * k) / 20 });
        for ([_]bool{ false, false, true, true }, [_]bool{ false, true, false, true }) |pin, map| {
            var o = xpf.Opts.fromEnv() orelse xpf.Opts{};
            o.pin = pin;
            o.map = map;
            o.cpu = 0.125;
            o.mb = (9 * 32 * xb >> 20) + 80; // 9 slots and the work buffers
            const x = try xpf.XPf.init(gpa, g, r.io, &r.layers, E, H, bench.I, K, n, o) orelse {
                try out.writeAll("  refused: not enough VRAM for the ring\n");
                return 1;
            };
            defer x.deinit();
            const src = if (x.reg != null) (if (map) "in place, mapped" else "in place") else if (map) "staged, mapped" else "staged";
            var nm: [40]u8 = undefined;
            try t.line(out, try std.fmt.bufPrint(&nm, "ring, {s}", .{src}), x, null, &b, n, t_ms);
            x.release();
            xpf.lean = pf_short.keep;
            defer xpf.lean = null;
            // the cache holds the busiest experts, or nothing
            for ([_][]const u8{ "held", "no cache" }, [_]usize{ 1, 0 }) |held, step| {
                const xc = if (step > 0) try cache(r, q, step, &perm) orelse {
                    try out.writeAll("  (no VRAM for the cache)\n");
                    continue;
                } else null;
                defer if (xc) |c| c.deinit();
                var s = try pf_short.Short.init(x, xc, n, up) orelse return error.GpuOom;
                defer s.deinit(L);
                try t.line(out, try std.fmt.bufPrint(&nm, "split, {s}, {s}", .{ src, held }), x, &s, &b, n, t_ms);
            }
        }
    }
    return 0;
}

/// q slots a layer said to hold every step-th expert of rank (their bytes are whatever VRAM
/// held: only the time is read).
fn cache(r: *bench.Rig, q: usize, step: usize, rank: *const [E]u16) !?*xcache.XCache {
    const sb = xcache.XCache.slotBytesBits(H, bench.I, .{ 3, 4 });
    const xc = (try xcache.XCache.init(r.gpa, r.gpu, L, E, H, bench.I, q * L * sb, K, .{ .bits = .{ 3, 4 } })) orelse return null;
    for (0..L) |li| for (0..@min(xc.quota, E / step)) |i| {
        const sl = xc.s.base[li] + i;
        const e = rank[i * step];
        xc.s.slot_of[li * E + e] = @intCast(sl);
        xc.s.owner[sl] = @intCast(li * E + e);
    };
    return xc;
}
