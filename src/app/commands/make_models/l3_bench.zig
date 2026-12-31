//! `zn bench l3 [threads]`: is an expert faster out of the L3 cache than out of RAM, and would
//! reading ahead pay? Random experts in the real shapes, no model, about a minute. Cold: an expert
//! comes back after 255 others. Warm: its bytes were just read by the pool, in another order, so
//! mostly by other cores. Medians; every case takes its turn in each round.
const std = @import("std");
const bpx = @import("../../../engine/experts/loading/bpx.zig");
const Pool = @import("../../../engine/hardware/cpu/pool.zig").Pool;
const Gpu = @import("../../../engine/hardware/gpu.zig").Gpu;
const eb = @import("../../../tests/speed/experts/expert_bench.zig");
const decode = @import("../../../tests/speed/experts/expert_decode.zig");
const H = eb.H;
const I = eb.I;

const most = 32; // experts a layer
const turns = 7;

const Case = struct {
    n: usize, // experts that run
    rows: usize = 1, // tokens each
    named: usize = 0, // experts read ahead, the n first (0: cold)
    one: bool = false, // on one thread
    parts: usize = 0, // 0: an expert is one task, as rounds with five misses or more do
    sum: bool = false, // only read the bytes
    helpers: usize = 0, // threads that read other experts meanwhile
};

const Bench = struct {
    ls: [decode.L]bpx.Layer,
    aq: [2][*]const i8,
    s: [2][*]const i32,
    sc: [2][*]const f32,
    y: []f32,
    gu: []f32,
    // of the layer that runs
    l: bpx.Layer = undefined,
    sel: [most]u32 = undefined,
    c: Case = undefined,
    sink: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(false),
    read_by: std.atomic.Value(u64) = .init(0), // bytes the helpers read while it was timed

    fn whole(p: *anyopaque, i: usize) void {
        const b: *Bench = @ptrCast(@alignCast(p));
        if (b.c.sum) return readExpert(b, b.l, b.sel[i]);
        var yp: [2][*]f32 = undefined;
        for (&yp, 0..) |*q, t| q.* = b.y[(i * 2 + t) * H ..].ptr;
        const r = b.c.rows;
        bpx.expertTokens(b.l, b.sel[i], b.aq[0..r], b.s[0..r], b.sc[0..r], I, yp[0..r], .noted);
    }

    fn ahead(p: *anyopaque, i: usize) void { // (turned by three tasks, so another core has it)
        const b: *Bench = @ptrCast(@alignCast(p));
        readExpert(b, b.l, b.sel[(i + 3) % b.c.named]);
    }

    fn helper(b: *Bench, id: usize) void {
        var e: usize = id * 17;
        while (!b.stop.load(.monotonic)) {
            if (!b.go.load(.monotonic)) {
                std.atomic.spinLoopHint();
                continue;
            }
            const l = b.ls[e % decode.L];
            readExpert(b, l, @intCast(e * 7 % l.gu.len));
            if (b.go.load(.monotonic)) _ = b.read_by.fetchAdd(expertBytes(l), .monotonic);
            e += 1;
        }
    }
};

fn expertBytes(l: bpx.Layer) usize {
    var n: usize = 0;
    for ([_]bpx.XMat{ l.gu[0], l.dn[0] }) |m| n += m.n_row_tiles * m.n_groups * (m.kind.tileBytes() + 16);
    return n;
}

fn readExpert(b: *Bench, l: bpx.Layer, e: u32) void {
    var acc: @Vector(8, u64) = @splat(0);
    for ([_]bpx.XMat{ l.gu[e], l.dn[e] }) |m| {
        const t = m.n_row_tiles * m.n_groups;
        for ([_][]const u8{ m.data[0 .. t * m.kind.tileBytes()], @as([*]const u8, @ptrCast(m.scales))[0 .. t * 16] }) |s| {
            var i: usize = 0;
            while (i + 64 <= s.len) : (i += 64) acc +%= @as(*align(1) const @Vector(8, u64), @ptrCast(s[i..].ptr)).*;
        }
    }
    _ = b.sink.fetchAdd(@reduce(.Add, acc), .monotonic);
}

/// Median us of one layer in each case.
fn time(b: *Bench, gpa: std.mem.Allocator, io: std.Io, rnd: std.Random, threads: usize, cases: []const Case, layers: usize, out: []f64, helped: []f64) !void {
    const pool = try Pool.create(gpa, io, threads);
    defer pool.destroy();
    const us = try gpa.alloc([turns]f64, cases.len);
    defer gpa.free(us);
    @memset(helped, 0);
    for (0..turns) |r| for (cases, us, helped) |c, *u, *hb| {
        var th: [16]std.Thread = undefined;
        b.stop.store(false, .monotonic);
        b.go.store(false, .monotonic);
        b.read_by.store(0, .monotonic);
        for (th[0..c.helpers], 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Bench.helper, .{ b, i });
        var w: decode.Walk = .init(rnd, b.ls[0].gu.len);
        b.c = c;
        var ns: u64 = 0;
        const take = @max(c.n, c.named);
        for (0..layers) |_| {
            b.l = b.ls[w.next(rnd, b.sel[0..take])];
            if (c.named > 0) if (c.one) {
                for (0..c.named) |i| Bench.ahead(b, i);
            } else pool.run(c.named, b, Bench.ahead);
            b.go.store(true, .monotonic);
            const t0 = Gpu.now();
            if (c.one) {
                for (0..c.n) |i| Bench.whole(b, i);
            } else if (c.parts > 0) {
                bpx.experts(pool, b.l, b.sel[0..c.n], b.aq[0][0..H], b.s[0][0 .. H / bpx.ag], b.sc[0][0 .. H / bpx.ag], I, H, c.parts, b.gu, b.y);
            } else pool.run(c.n, b, Bench.whole);
            ns += Gpu.now() - t0;
            b.go.store(false, .monotonic);
        }
        b.stop.store(true, .monotonic);
        for (th[0..c.helpers]) |t| t.join();
        u[r] = @as(f64, @floatFromInt(ns)) / 1e3 / @as(f64, @floatFromInt(layers));
        hb.* += @as(f64, @floatFromInt(b.read_by.load(.monotonic))) / @as(f64, @floatFromInt(@max(1, ns))) / turns;
    };
    for (us, out) |*u, *o| {
        std.mem.sort(f64, u, {}, std.sort.asc(f64));
        o.* = u[turns / 2];
    }
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const threads = if (args.len > 0) try std.fmt.parseInt(usize, args[0], 10) else decode.threadCounts(0)[0];
    const layers = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 60;
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    var bytes: usize = 0;
    var b: Bench = .{ .ls = try eb.randomLayers(gpa, rnd, &bytes), .aq = undefined, .s = undefined, .sc = undefined, .y = try gpa.alloc(f32, 2 * most * H), .gu = try gpa.alloc(f32, most * 2 * I) };
    const x = try gpa.alloc(f32, H);
    for (0..2) |t| {
        for (x) |*v| v.* = rnd.floatNorm(f32);
        const aq = try gpa.alignedAlloc(i8, .@"64", H);
        const s = try gpa.alloc(i32, H / bpx.ag);
        const sc = try gpa.alloc(f32, H / bpx.ag);
        bpx.quantAct(x, aq, s, sc);
        b.aq[t], b.s[t], b.sc[t] = .{ aq.ptr, s.ptr, sc.ptr };
    }
    const mb = @as(f64, @floatFromInt(bytes)) / 1e6;
    try out.print("an expert: {d:.3} MB; {d} threads; {d} layers a case, medians of {d}, us a layer\n", .{ mb, threads, layers, turns });

    var cs: std.ArrayList(Case) = .empty;
    defer cs.deinit(gpa);
    for ([_]bool{ true, false }) |one| for ([_]usize{ 1, 5, 9 }) |n| for ([_]usize{ 1, 2 }) |rows| {
        for ([_]usize{ 0, n }) |named| try cs.append(gpa, .{ .n = n, .rows = rows, .named = named, .one = one });
    };
    const n_read = cs.items.len;
    for ([_]bool{ true, false }) |one| for ([_]usize{ 0, 9 }) |named| try cs.append(gpa, .{ .n = 9, .one = one, .sum = true, .named = named });
    const n_fit = cs.items.len;
    const fit = [_]usize{ 0, 5, 9, 14, 20, 26, 32 };
    for (fit) |t| try cs.append(gpa, .{ .n = 5, .named = t });
    const n_help = cs.items.len;
    const helpers = [_]usize{ 0, 1, 3, 8 };
    for ([_]usize{ 0, 9 }) |named| for (helpers) |h| try cs.append(gpa, .{ .n = 9, .named = named, .helpers = h });
    const n_stairs = cs.items.len;
    const stairs = [_]usize{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 16 };
    for (stairs) |n| for ([_]usize{ 0, 2, 4 }) |p| try cs.append(gpa, .{ .n = n, .parts = p });
    const us = try gpa.alloc(f64, cs.items.len);
    defer gpa.free(us);
    const hb = try gpa.alloc(f64, cs.items.len);
    defer gpa.free(hb);
    try time(&b, gpa, io, rnd, threads, cs.items, layers, us, hb);

    try out.writeAll("threads experts tokens   from RAM    from L3   times as fast\n");
    var i: usize = 0;
    while (i < n_read) : (i += 2) {
        const c = cs.items[i];
        try out.print("{d:>7} {d:>7} {d:>6} {d:>10.1} {d:>10.1} {d:>15.2}\n", .{ if (c.one) 1 else threads, c.n, c.rows, us[i], us[i + 1], us[i] / us[i + 1] });
    }
    while (i < n_fit) : (i += 2) try out.print("only reading 9, {d} thread(s): {d:.1} GB/s from RAM, {d:.1} from L3\n", .{ if (cs.items[i].one) 1 else threads, 9e3 * mb / us[i], 9e3 * mb / us[i + 1] });
    try out.writeAll("5 experts run, so many read ahead (the 5 first):");
    for (fit, us[n_fit..n_help]) |t, u| try out.print("  {d}: {d:.1}", .{ t, u });
    try out.writeAll("\n9 experts run while other threads read others (us, what those read):");
    for (cs.items[n_help..n_stairs], us[n_help..n_stairs], hb[n_help..n_stairs]) |c, u, g| try out.print("{s}{d}: {d:.1} ({d:.0} GB/s)", .{ if (c.helpers == 0) (if (c.named == 0) "\n  from RAM  " else "\n  from L3   ") else "  ", c.helpers, u, g });
    try out.writeAll("\nexperts a layer, from RAM: whole experts as tasks / halves / quarters\n");
    for (stairs, 0..) |n, k| {
        const u = us[n_stairs + 3 * k ..][0..3];
        try out.print("  {d:>2}: {d:>6.1} {d:>6.1} {d:>6.1}   ({d:.1} us an expert whole)\n", .{ n, u[0], u[1], u[2], u[0] / @as(f64, @floatFromInt(n)) });
    }
    try out.flush();
    return 0;
}
