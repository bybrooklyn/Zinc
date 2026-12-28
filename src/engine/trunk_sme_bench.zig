//! `zn bench sme`: the experts' 4-bit product for a prompt as today (i8mm) and with Apple's matrix
//! unit, then the trunk's int8 one (for a Mac without the Neural Engine). Packing included, bit for
//! bit compared. No model, under 300 MB, about half a minute.
const std = @import("std");
const kern = @import("../cpu/kern.zig");
const mat = @import("mat.zig");
const xmat = @import("xmat.zig");
const trunk8 = @import("trunk8.zig");
const sme = @import("trunk_sme.zig");
const os = @import("../sys/os.zig");
const Pool = @import("pool.zig").Pool;

const shapes = [_][2]usize{ .{ 8192, 2048 }, .{ 4096, 2048 }, .{ 2048, 4096 }, .{ 256, 8192 }, .{ 8192, 256 } };

/// Seconds of one call of f, the best of at least 3 and of 150 ms of them.
fn best(ctx: anytype, comptime f: fn (@TypeOf(ctx)) void) f64 {
    var least: u64 = std.math.maxInt(u64);
    var all: u64 = 0;
    var i: usize = 0;
    while (i < 3 or (all < 150 * std.time.ns_per_ms and i < 50)) : (i += 1) {
        const t0 = os.monoNs();
        f(ctx);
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
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (!kern.smeOk()) {
        try out.writeAll("bench sme: no SME2 with 64-byte streaming vectors on this processor\n");
        return;
    }
    const cpus = std.Thread.getCpuCount() catch 4;
    try out.print("G multiply-adds a second, packing included; {d} threads\n", .{cpus});
    try peak(a, out);
    try experts(io, gpa, a, out, cpus);
    try trunk(io, gpa, a, out, cpus);
}

/// The unit alone on operands in cache, the int32 written out: its ceiling in this code.
fn peak(a: std.mem.Allocator, out: *std.Io.Writer) !void {
    const ng = 4;
    const T = struct {
        fn work(w: []align(64) i8, x: []align(64) i8, d: []align(64) i32, calls: *u64, stop: u64) void {
            var n: u64 = 0;
            while (os.monoNs() < stop) : (n += 64) for (0..64) |_| sme.zinc_sme_dots(w.ptr, x.ptr, ng, 1, d.ptr);
            calls.* = n;
        }
    };
    for ([_]usize{ 1, 2 }) |nt| {
        var calls: [2]u64 = undefined;
        var th: [2]std.Thread = undefined;
        var w: [2][]align(64) i8 = undefined;
        var x: [2][]align(64) i8 = undefined;
        var d: [2][]align(64) i32 = undefined;
        for (0..nt) |i| {
            w[i] = try a.alignedAlloc(i8, .@"64", ng * sme.group_bytes);
            x[i] = try a.alignedAlloc(i8, .@"64", ng * sme.group_bytes);
            d[i] = try a.alignedAlloc(i32, .@"64", ng * sme.group_dots);
            @memset(w[i], 3);
            @memset(x[i], 5);
        }
        const t0 = os.monoNs();
        for (0..nt) |i| th[i] = try std.Thread.spawn(.{}, T.work, .{ w[i], x[i], d[i], &calls[i], t0 + 300 * std.time.ns_per_ms });
        var sum: u64 = 0;
        for (0..nt) |i| {
            th[i].join();
            sum += calls[i];
        }
        const s = @as(f64, @floatFromInt(os.monoNs() - t0)) / 1e9;
        try out.print("the unit alone, in cache, {d} thread(s): {d:.0} G\n", .{ nt, giga(sum * 32 * 32 * 64 * ng, s) });
        try out.flush();
    }
}

extern "c" fn zinc_sme_pack_q4(nibbles: [*]const u8, ng4: usize, rt0: usize, nrt: usize, wp: [*]i8) void;
extern "c" fn zinc_sme_q4_combine(dots: [*]const i32, scales: [*]const u16, zeros: ?[*]const u16, ng4: usize, row0: usize, rows: usize, xs: [*]const f32, xm: [*]const f32, npairs: usize, ntok: usize, y: [*]const [*]f32) void;

const n_exp = 32; // expert matrices a product, as many experts of a prompt
const max_tok = 64;
const Q4 = @TypeOf(xmat.XMat.init(.q4, 32, 128, undefined, undefined).asQ4());

/// Buffers of one thread on the unit.
const Unit = struct {
    wp: []align(64) i8,
    xp: []align(64) i8,
    xs: []f32,
    xm: []f32,
    dots: []align(64) i32,
};

const Experts = struct {
    gemm: *const fn (*const Q4, usize, [*]const [*]const i8, [*]const [*]const i32, [*]const [*]const f32, [*]const [*]f32) callconv(.c) void,
    m: [n_exp]Q4,
    ap: [max_tok][*]const i8,
    sp: [max_tok][*]const i32,
    cp: [max_tok][*]const f32,
    y: []f32, // [n_exp][max_tok][rows]
    rows: usize,
    n: usize = 0,
    units: u8 = 0, // threads on the unit
    caller: std.Thread.Id = undefined,
    second: std.atomic.Value(u64) = .init(0),
    unit: [2]Unit,
    pool: *Pool,

    fn outs(j: *Experts, e: usize, yp: *[max_tok][*]f32) void {
        for (yp, 0..) |*p, t| p.* = j.y.ptr + (e * max_tok + t) * j.rows;
    }

    fn i8mm(j: *Experts, e: usize) void {
        var yp: [max_tok][*]f32 = undefined;
        j.outs(e, &yp);
        j.gemm(&j.m[e], j.n, &j.ap, &j.sp, &j.cp, &yp);
    }

    fn onUnit(j: *Experts, e: usize, u: *Unit) void {
        const m = &j.m[e];
        const ng4 = m.n_groups;
        const ng = 2 * ng4;
        const cols = ng4 * 128;
        var yp: [max_tok][*]f32 = undefined;
        j.outs(e, &yp);
        const blocks = (j.n + 31) / 32;
        for (0..blocks) |b| {
            for (0..8) |q| {
                var r: [4][*]const i8 = undefined;
                for (&r, 0..) |*p, i| p.* = j.ap[@min(b * 32 + 4 * q + i, j.n - 1)];
                sme.zinc_sme_pack4(r[0], r[1], r[2], r[3], cols, u.xp[b * ng * sme.group_bytes ..].ptr, q);
            }
            for (0..ng) |g| for (0..32) |t| {
                const tok = @min(b * 32 + t, j.n - 1);
                u.xs[(b * ng + g) * 32 + t] = j.cp[tok][g];
                u.xm[(b * ng + g) * 32 + t] = @floatFromInt(j.sp[tok][g]);
            };
        }
        var row0: usize = 0;
        while (row0 < j.rows) : (row0 += 32) {
            zinc_sme_pack_q4(m.nibbles, ng4, row0 / 8, 4, u.wp.ptr);
            var b: usize = 0;
            while (b < blocks) : (b += 2) {
                const np = @min(2, blocks - b);
                sme.zinc_sme_dots(u.wp.ptr, u.xp[b * ng * sme.group_bytes ..].ptr, ng, np, u.dots.ptr);
                zinc_sme_q4_combine(u.dots.ptr, m.scales_f16, null, ng4, row0, 32, u.xs[b * ng * 32 ..].ptr, u.xm[b * ng * 32 ..].ptr, np, j.n - b * 32, &yp);
            }
        }
    }

    fn work(p: *anyopaque, e: usize) void {
        const j: *Experts = @ptrCast(@alignCast(p));
        const me = std.Thread.getCurrentId();
        if (j.units > 0 and me == j.caller) return j.onUnit(e, &j.unit[0]);
        if (j.units > 1) {
            const id: u64 = @intCast(me);
            const had = j.second.cmpxchgStrong(0, id, .monotonic, .monotonic) orelse id;
            if (had == id) return j.onUnit(e, &j.unit[1]);
        }
        j.i8mm(e);
    }

    fn all(j: *Experts) void {
        j.second.store(0, .monotonic);
        j.pool.run(n_exp, j, work);
    }

    fn one(j: *Experts) void {
        for (0..n_exp / 8) |e| j.i8mm(e);
    }

    fn oneUnit(j: *Experts) void {
        for (0..n_exp / 8) |e| j.onUnit(e, &j.unit[0]);
    }
};

/// An expert's 4-bit matrix for n rows of a prompt. One thread: i8mm, the unit. All threads: i8mm on
/// every expert, then with one or two of the threads putting theirs on the unit.
fn experts(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, out: *std.Io.Writer, cpus: usize) !void {
    const k = kern.active();
    const gemm = k.mm_q4 orelse {
        try out.writeAll("no i8mm 4-bit kernel to compare with\n");
        return;
    };
    const pool = try Pool.create(gpa, io, cpus);
    defer pool.destroy();
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    var wrong: usize = 0;
    var verdict: [2]f64 = undefined;
    for ([_][2]usize{ .{ 1024, 2048 }, .{ 2048, 1024 } }, 0..) |shape, si| {
        const rows, const cols = shape;
        const ng4 = cols / 128;
        const ng = cols / 64;
        var j: Experts = .{ .gemm = gemm, .m = undefined, .ap = undefined, .sp = undefined, .cp = undefined, .y = try a.alloc(f32, n_exp * max_tok * rows), .rows = rows, .unit = undefined, .pool = pool, .caller = std.Thread.getCurrentId() };
        const want = try a.alloc(f32, j.y.len);
        for (&j.m) |*m| {
            const data = try a.alignedAlloc(u8, .@"64", rows / 8 * ng4 * xmat.Kind.q4.tileBytes() + 64);
            rnd.bytes(data);
            const scales = try a.alloc(u16, rows * ng4);
            @memset(scales, @bitCast(@as(f16, 0.01)));
            m.* = xmat.XMat.init(.q4, rows, cols, data.ptr, scales.ptr).asQ4();
        }
        const x = try a.alloc(f32, cols);
        for (0..max_tok) |i| {
            const aq = try a.alignedAlloc(i8, .@"64", cols);
            const sum = try a.alloc(i32, ng);
            const sc = try a.alloc(f32, ng);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            k.act(x.ptr, cols, aq.ptr, sum.ptr, sc.ptr);
            j.ap[i] = aq.ptr;
            j.sp[i] = sum.ptr;
            j.cp[i] = sc.ptr;
        }
        for (&j.unit) |*u| u.* = .{
            .wp = try a.alignedAlloc(i8, .@"64", ng * sme.group_bytes),
            .xp = try a.alignedAlloc(i8, .@"64", max_tok / 32 * ng * sme.group_bytes),
            .xs = try a.alloc(f32, max_tok / 32 * ng * 32),
            .xm = try a.alloc(f32, max_tok / 32 * ng * 32),
            .dots = try a.alignedAlloc(i32, .@"64", 2 * ng * sme.group_dots),
        };
        try out.print("\nexperts 4-bit {d} x {d}\n  rows | one thread: i8mm   sme | {d} threads: today  sme x1  sme x2\n", .{ rows, cols, cpus });
        for ([_]usize{ 8, 32, 64 }) |n| {
            j.n = n;
            const macs = rows * cols * n;
            var g: [5]f64 = undefined;
            g[0] = giga(macs * (n_exp / 8), best(&j, Experts.one));
            @memcpy(want, j.y);
            @memset(j.y, 0);
            g[1] = giga(macs * (n_exp / 8), best(&j, Experts.oneUnit));
            wrong += differ(want, j.y, n_exp / 8, n, rows);
            for (0..3) |u| {
                j.units = @intCast(u);
                @memset(j.y, 0);
                g[2 + u] = giga(macs * n_exp, best(&j, Experts.all));
                if (u == 0) @memcpy(want, j.y) else wrong += differ(want, j.y, n_exp, n, rows);
            }
            j.units = 0;
            try out.print("  {d:>4} | {d:>17.0} {d:>5.0} | {d:>17.0} {d:>7.0} {d:>7.0}\n", .{ n, g[0], g[1], g[2], g[3], g[4] });
            try out.flush();
            if (n == 32) verdict[si] = @max(g[3], g[4]) / g[2];
        }
    }
    try out.print("\nexperts bits: {s} ({d} rows differed)\n", .{ if (wrong == 0) "identical" else "DIFFERENT", wrong });
    try out.print("EXPERTS at 32 rows, all threads: sme {d:.2}x and {d:.2}x of today; bar 1.5x: {s}\n", .{ verdict[0], verdict[1], if (wrong == 0 and @min(verdict[0], verdict[1]) >= 1.5) "YES" else "NO" });
    try out.flush();
}

fn differ(want: []const f32, got: []const f32, ne: usize, n: usize, rows: usize) usize {
    var wrong: usize = 0;
    for (0..ne) |e| for (0..n) |t| {
        const at = (e * max_tok + t) * rows;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(want[at..][0..rows]), std.mem.sliceAsBytes(got[at..][0..rows]))) wrong += 1;
    };
    return wrong;
}

const Trunk = struct {
    pool: *Pool,
    m: mat.Mat,
    x: []f32,
    y: []f32,
    fn go(t: *Trunk) void {
        if (!trunk8.matmat(t.pool, t.m, 1024, t.x, t.y)) @panic("bench sme: the int8 kernels did not take the matrix");
    }
};

/// The trunk's five matrices for 1,024 tokens, all threads (the fallback without a free Neural Engine).
fn trunk(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, out: *std.Io.Writer, cpus: usize) !void {
    if (kern.active().trunk == null or kern.active().trunk.?.mm == null) return;
    defer sme.forced = null;
    const pool = try Pool.create(gpa, io, cpus);
    defer pool.destroy();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    try out.print("\ntrunk int8, 1,024 tokens, {d} threads\n  rows x cols     today  sme x1  sme x2\n", .{cpus});
    var secs: [3]f64 = @splat(0);
    var macs: usize = 0;
    var wrong: usize = 0;
    for (shapes) |s| {
        const rows, const cols = s;
        const rb = mat.q8RowBytes(cols);
        const data = try a.alignedAlloc(u8, .@"64", rows * rb);
        rnd.bytes(data);
        for (0..rows) |r| for (0..cols / 64) |g| std.mem.writeInt(u16, data[r * rb + cols + 2 * g ..][0..2], @bitCast(@as(f16, 0.001)), .little);
        const x = try a.alloc(f32, 1024 * cols);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        const want = try a.alloc(f32, 1024 * rows);
        var t: Trunk = .{ .pool = pool, .m = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = data }, .x = x, .y = try a.alloc(f32, 1024 * rows) };
        const mc = rows * cols * 1024;
        macs += mc;
        var g: [3]f64 = undefined;
        for (0..3) |u| {
            sme.forced = @intCast(u);
            @memset(t.y, 0);
            const sec = best(&t, Trunk.go);
            secs[u] += sec;
            g[u] = giga(mc, sec);
            if (u == 0) @memcpy(want, t.y) else if (!std.mem.eql(u8, std.mem.sliceAsBytes(want), std.mem.sliceAsBytes(t.y))) {
                wrong += 1;
            }
        }
        try out.print("  {d:>5} x {d:<5}  {d:>6.0}  {d:>6.0}  {d:>6.0}\n", .{ rows, cols, g[0], g[1], g[2] });
        try out.flush();
    }
    try out.print("  the five: today {d:.0}, sme x1 {d:.0}, sme x2 {d:.0}; bits {s}\n", .{ giga(macs, secs[0]), giga(macs, secs[1]), giga(macs, secs[2]), if (wrong == 0) "identical" else "DIFFERENT" });
    try out.flush();
}
