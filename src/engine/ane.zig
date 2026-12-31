//! A prompt's large trunk matrices on the Neural Engine of a Mac (ZINC_ANE=1, off by default), through
//! Core ML. Nothing of the trunk is kept twice: each call's rows are dequantized from the package into
//! a half-float surface the engine reads. The engine computes in fp16, so the bits are not the
//! processor's: the same int8 weights, fp16 activations where the processor has int8 ones.
const std = @import("std");
const builtin = @import("builtin");
const mat = @import("hardware/cpu/mat.zig");
const Mat = mat.Mat;
const Pool = @import("hardware/cpu/pool.zig").Pool;
const State = @import("models/qwen4/state.zig").State;
const mil = @import("ane_mil.zig");

const Handle = opaque {};
extern fn zn_ane_open(model: [*]const u8, len: usize, n: c_int, rows: c_int, cols: c_int, share: ?*Handle) ?*Handle;
extern fn zn_ane_map(a: *Handle, which: c_int, stride: *usize) ?[*]u8;
extern fn zn_ane_unmap(a: *Handle, which: c_int) void;
extern fn zn_ane_run(a: *Handle, k: c_int) bool;

/// Token counts a model is made for: a shorter chunk is padded to the next one.
const sizes = [_]usize{ 256, 1024 };
/// Below this the processor is as fast (a padded call costs a full one).
pub const least_tokens = 128;
/// One weight surface a column count, with room for the most rows a layer multiplies at once.
const Shape = struct { cols: usize, rows: usize };
const shapes = [_]Shape{
    .{ .cols = 2048, .rows = 12352 }, // a GDN layer's qkv and z; attention's inputs and the PLE's fit
    .{ .cols = 4096, .rows = 2048 }, // both kinds' output matrix
};
/// Smaller products are not worth a call.
const least_weights = 1 << 22;
const half_max: f32 = 65504;

var models: [shapes.len][sizes.len]?*Handle = @splat(@splat(null));
/// What each shape's two weight surfaces hold (0: nothing). The package's rows do not change, so a
/// group is known by where its matrices lie.
var held: [shapes.len][2]u64 = @splat(@splat(0));
/// Which matrices followed which, learned as a prompt goes through the layers: their weights are
/// dequantized while the engine multiplies the ones before them.
var seen: [192]Group = undefined;
var seen_n: usize = 0;
var last: ?usize = null; // the group of the call before

const Group = struct {
    key: u64,
    shape: usize,
    ms: [4]Mat,
    n: usize,
    next: ?usize = null,
};
var asked: ?bool = null;
/// Calls that came back with an answer (for `zn kld`).
pub var calls: usize = 0;
/// `zn kld`'s third arm: the same matrices on the processor with float activations, in the engine's place.
pub var float_instead = false;
/// The engine adds in fp16: each weight row and each token's activations go in scaled by a power of two
/// (to [0.5, 1) and [1, 2), so no sum of 4,096 overflows), and the answer is scaled back. ZINC_ANE_SCALE=0: not.
var scaled: ?bool = null;
var w_back: [shapes.len][2][shapes[0].rows]f32 = undefined;
var x_back: [sizes[sizes.len - 1]]f32 = undefined;

fn scaling() bool {
    if (scaled == null) scaled = if (std.c.getenv("ZINC_ANE_SCALE")) |v| v[0] != '0' else true;
    return scaled.?;
}

/// The e with max * 2^e in [0.5, 1); 0 for a max that is nothing to scale.
fn lift(max: f32) i32 {
    if (!scaling() or !(max > 0) or !std.math.isFinite(max)) return 0;
    return std.math.clamp(-std.math.frexp(max).exponent, -60, 60);
}

/// ZINC_ANE_SKIP=2048x4096,...: matrices of these sizes stay on the processor.
fn skipped(ms: []const Mat) bool {
    const list = std.c.getenv("ZINC_ANE_SKIP") orelse return false;
    var it = std.mem.splitScalar(u8, std.mem.span(list), ',');
    while (it.next()) |kind| {
        var buf: [32]u8 = undefined;
        for (ms) |m| {
            const name = std.fmt.bufPrint(&buf, "{d}x{d}", .{ m.rows, m.cols }) catch return false;
            if (std.mem.eql(u8, name, kind)) return true;
        }
    }
    return false;
}

/// Turns it on or off in a running process: `zn kld` reads the same text both ways.
pub fn set(v: bool) void {
    asked = v;
}
pub fn on() bool {
    return enabled();
}

fn enabled() bool {
    if (asked == null) asked = if (std.c.getenv("ZINC_ANE")) |v| v[0] == '1' else false;
    return asked.?;
}

/// Which shape and size take these matrices for n tokens, or null.
pub fn fit(ms: []const Mat, n: usize) ?struct { shape: usize, size: usize } {
    if (n < least_tokens or n > sizes[sizes.len - 1] or ms.len == 0) return null;
    var rows: usize = 0;
    for (ms) |m| {
        if (m.cols != ms[0].cols) return null;
        rows += m.rows;
    }
    for (shapes, 0..) |s, i| {
        if (s.cols != ms[0].cols or rows > s.rows or rows * s.cols < least_weights) continue;
        return .{ .shape = i, .size = if (n <= sizes[0]) 0 else 1 };
    }
    return null;
}

fn model(a: std.mem.Allocator, shape: usize, size: usize) ?*Handle {
    if (models[shape][size]) |h| return h;
    const s = shapes[shape];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = mil.matmul(arena.allocator(), sizes[size], s.rows, s.cols) catch return null;
    var share: ?*Handle = null;
    for (models[shape]) |h| if (h) |have| {
        share = have;
    };
    models[shape][size] = zn_ane_open(bytes.ptr, bytes.len, @intCast(sizes[size]), @intCast(s.rows), @intCast(s.cols), share);
    if (models[shape][size] == null) {
        asked = false;
        std.debug.print("zn: Neural Engine: off for this run, the processor reads\n", .{});
    }
    return models[shape][size];
}

/// Makes every model and calls each once, so that the first prompt does not wait for it. Nothing
/// without ZINC_ANE=1.
pub fn warm(a: std.mem.Allocator, io: std.Io) void {
    if (comptime !builtin.os.tag.isDarwin()) return;
    if (!enabled()) return;
    const from = std.Io.Timestamp.now(io, .awake).nanoseconds;
    for (0..shapes.len) |s| for (0..sizes.len) |z| {
        const h = model(a, s, z) orelse return;
        if (!zn_ane_run(h, 0)) return;
    };
    const ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - from, std.time.ns_per_ms);
    std.debug.print("zn: Neural Engine ready in {d} ms\n", .{ms});
}

/// A model is being freed: what the surfaces hold and what followed what named its memory.
pub fn forget() void {
    held = @splat(@splat(0));
    seen_n = 0;
    last = null;
}

fn keyOf(ms: []const Mat) u64 {
    var h = std.hash.Wyhash.init(0);
    for (ms) |m| {
        h.update(std.mem.asBytes(&@intFromPtr(m.data.ptr)));
        h.update(std.mem.asBytes(&m.rows));
    }
    return h.final() | 1; // (0 is an empty surface)
}

/// The group's place in `seen`, noted as the one after the last call's; null: no room.
fn note(ms: []const Mat, shape: usize) ?usize {
    const key = keyOf(ms);
    const at = for (seen[0..seen_n], 0..) |g, i| {
        if (g.key == key) break i;
    } else blk: {
        if (seen_n == seen.len or ms.len > 4) return null;
        seen[seen_n] = .{ .key = key, .shape = shape, .ms = undefined, .n = ms.len };
        @memcpy(seen[seen_n].ms[0..ms.len], ms);
        seen_n += 1;
        break :blk seen_n - 1;
    };
    if (last) |l| seen[l].next = at;
    last = at;
    return at;
}

/// Row r of m as half floats, times 2^e (returned): what Mat.row gives, rounded once.
pub fn halfRow(m: Mat, r: usize, out: []align(2) f16) i32 {
    const raw = m.data[r * m.rowBytes() ..][0..m.rowBytes()];
    if (m.enc == .q8r64) {
        var top: f32 = 0;
        for (0..m.cols / 64) |g| top = @max(top, @abs(@as(f32, @as(f16, @bitCast(std.mem.readInt(u16, raw[m.cols + 2 * g ..][0..2], .little))))));
        const e = lift(127 * top);
        for (0..m.cols / 64) |g| {
            const q: @Vector(64, i8) = @bitCast(raw[g * 64 ..][0..64].*);
            const stored: f16 = @bitCast(std.mem.readInt(u16, raw[m.cols + 2 * g ..][0..2], .little));
            const scale: f16 = @floatCast(std.math.ldexp(@as(f32, stored), e));
            const v: @Vector(64, f16) = @floatFromInt(q); // (exact: int8)
            out[g * 64 ..][0..64].* = v * @as(@Vector(64, f16), @splat(scale));
        }
        return e;
    }
    var buf: [4096]f32 = undefined;
    m.row(r, buf[0..m.cols]);
    var top: f32 = 0;
    for (buf[0..m.cols]) |v| top = @max(top, @abs(v));
    const e = lift(top);
    for (buf[0..m.cols], out[0..m.cols]) |v, *o| o.* = @floatCast(std.math.ldexp(v, e));
    return e;
}

const Surface = struct {
    base: [*]u8,
    stride: usize,

    fn row(s: Surface, r: usize, len: usize) []align(2) f16 {
        const p: [*]align(2) f16 = @ptrCast(@alignCast(s.base + r * s.stride));
        return p[0..len];
    }
    fn map(h: *Handle, which: c_int) ?Surface {
        var stride: usize = 0;
        const base = zn_ane_map(h, which, &stride) orelse return null;
        return .{ .base = base, .stride = stride };
    }
};

const rows_a_task = 16;

/// The rows of a group's matrices into a weight surface.
const Load = struct {
    ms: []const Mat,
    s: Surface,
    rows: usize,
    back: []f32,

    fn work(p: *anyopaque, i: usize) void {
        const j: *@This() = @ptrCast(@alignCast(p));
        var at = i * rows_a_task;
        const end = @min(j.rows, at + rows_a_task);
        var first: usize = 0;
        for (j.ms) |m| {
            while (at < end and at < first + m.rows) : (at += 1) {
                j.back[at] = std.math.ldexp(@as(f32, 1), -halfRow(m, at - first, j.s.row(at, m.cols)));
            }
            first += m.rows;
        }
    }
};

/// Weight surface k of the shape gets ms's rows, unless it holds them.
fn fill(pool: ?*Pool, h: *Handle, shape: usize, k: usize, ms: []const Mat, key: u64) bool {
    if (held[shape][k] == key) return true;
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    held[shape][k] = 0;
    const s = Surface.map(h, @intCast(1 + k)) orelse return false;
    defer zn_ane_unmap(h, @intCast(1 + k));
    var job: Load = .{ .ms = ms, .s = s, .rows = rows, .back = &w_back[shape][k] };
    over(pool, std.math.divCeil(usize, rows, rows_a_task) catch unreachable, &job, Load.work);
    held[shape][k] = key;
    return true;
}

/// A token's activations each.
const In = struct {
    cols: usize,
    x: []const f32,
    s: Surface,

    fn work(p: *anyopaque, t: usize) void {
        const j: *@This() = @ptrCast(@alignCast(p));
        const from = j.x[t * j.cols ..][0..j.cols];
        const to = j.s.row(t, j.cols);
        var top: @Vector(64, f32) = @splat(0);
        var c: usize = 0;
        while (c < j.cols) : (c += 64) top = @max(top, @abs(@as(@Vector(64, f32), from[c..][0..64].*)));
        const max = @reduce(.Max, top);
        const by = std.math.ldexp(@as(f32, 1), if (scaling() and max > 0 and std.math.isFinite(max)) lift(max) + 1 else 0);
        x_back[t] = 1 / by;
        c = 0;
        while (c < j.cols) : (c += 64) { // (both shapes' columns are multiples of 64)
            to[c..][0..64].* = @as(@Vector(64, f16), @floatCast(@as(@Vector(64, f32), from[c..][0..64].*) * @as(@Vector(64, f32), @splat(by))));
        }
    }
};

/// One token's product with one matrix, float activations.
const Float = struct {
    ms: []const Mat,
    n: usize,
    x: []const f32,
    ys: []const []f32,

    fn work(p: *anyopaque, i: usize) void {
        const j: *@This() = @ptrCast(@alignCast(p));
        const m = j.ms[i % j.ms.len];
        const t = i / j.ms.len;
        mat.matvec(m, j.x[t * m.cols ..][0..m.cols], j.ys[i % j.ms.len][t * m.rows ..][0..m.rows]);
    }
};

/// The engine's call, on a thread of its own, while the next weights are made ready.
fn call(h: *Handle, k: usize, ok: *bool) void {
    ok.* = zn_ane_run(h, @intCast(k));
}

/// The weights of the two calls after `at`, into surfaces the running one does not read.
fn ahead(st: *const State, at: usize, running: struct { shape: usize, k: usize }, size: usize) void {
    var g = at;
    var taken: ?struct { shape: usize, k: usize } = null;
    for (0..2) |_| {
        g = seen[g].next orelse return;
        const s = seen[g].shape;
        const h = model(st.allocator, s, size) orelse return;
        if (held[s][0] == seen[g].key) {
            taken = .{ .shape = s, .k = 0 };
            continue;
        }
        if (held[s][1] == seen[g].key) {
            taken = .{ .shape = s, .k = 1 };
            continue;
        }
        var k: usize = 0;
        if (s == running.shape) k = 1 - running.k;
        if (taken) |t| if (t.shape == s) {
            if (s == running.shape) return; // (both of that shape's are spoken for)
            k = 1 - t.k;
        };
        if (!fill(st.pool, h, s, k, seen[g].ms[0..seen[g].n], seen[g].key)) return;
        taken = .{ .shape = s, .k = k };
    }
}

const Out = struct {
    ms: []const Mat,
    ys: []const []f32,
    s: Surface,
    back: []const f32, // a weight row's
    bad: std.atomic.Value(bool) = .init(false),

    fn work(p: *anyopaque, t: usize) void {
        const j: *@This() = @ptrCast(@alignCast(p));
        var at: usize = 0;
        for (j.ms, j.ys) |m, y| {
            const from = j.s.row(t, at + m.rows)[at..];
            const to = y[t * m.rows ..][0..m.rows];
            const lim: @Vector(32, f16) = @splat(half_max);
            var good: @Vector(32, bool) = @splat(true); // (an infinity or a NaN fails the comparison)
            var rest = true;
            var c: usize = 0;
            while (c + 32 <= m.rows) : (c += 32) {
                const v: @Vector(32, f16) = from[c..][0..32].*;
                good = @select(bool, @abs(v) <= lim, good, @as(@Vector(32, bool), @splat(false)));
                to[c..][0..32].* = @as(@Vector(32, f32), @floatCast(v)) * @as(@Vector(32, f32), j.back[at + c ..][0..32].*) * @as(@Vector(32, f32), @splat(x_back[t]));
            }
            for (from[c..], to[c..], j.back[at + c .. at + m.rows]) |v, *o, b| {
                o.* = @as(f32, v) * b * x_back[t];
                rest = rest and @abs(v) <= @as(f16, half_max);
            }
            if (!rest or !@reduce(.And, good)) j.bad.store(true, .monotonic);
            at += m.rows;
        }
    }
};

/// ZINC_ANE_CHECK=1: a few tokens of a call against the float product of the same int8 weights: the
/// engine's error, that of the same half-float surfaces added exactly, and the processor's own path's.
fn check(st: *const State, ms: []const Mat, n: usize, x: []const f32, ys: []const []f32) !void {
    const a = st.allocator;
    const cols = ms[0].cols;
    for (ms, ys, 0..) |m, y, k| {
        const cpu = try a.alloc(f32, n * m.rows);
        defer a.free(cpu);
        st.matmatCpu(m, n, x, cpu);
        const w = try a.alloc(f32, cols);
        defer a.free(w);
        const half = try a.alignedAlloc(f16, .@"2", cols);
        defer a.free(half);
        for ([_]usize{ 0, 1, n / 2, n - 1 }) |t| {
            const from = x[t * cols ..][0..cols];
            var top: f32 = 0;
            var low: f32 = std.math.inf(f32);
            for (from) |v| {
                top = @max(top, @abs(v));
                if (v != 0) low = @min(low, @abs(v));
            }
            var ee: f64 = 0;
            var er: f64 = 0;
            var ec: f64 = 0;
            var all: f64 = 0;
            for (0..m.rows) |r| {
                m.row(r, w);
                const e = halfRow(m, r, half);
                var sum: f64 = 0;
                var rounded: f64 = 0;
                for (w, from, half) |u, v, h| {
                    sum += @as(f64, u) * v;
                    rounded += @as(f64, h) * @as(f16, @floatCast(v / x_back[t]));
                }
                rounded = std.math.ldexp(rounded, -e) * x_back[t];
                all += sum * sum;
                const de = sum - y[t * m.rows + r];
                const dr = sum - rounded;
                const dc = sum - cpu[t * m.rows + r];
                ee += de * de;
                er += dr * dr;
                ec += dc * dc;
            }
            const q = @max(all, 1e-30);
            std.debug.print("ane-check: {d}x{d} m {d} t {d} |x| {e:.1}..{e:.1}: error of engine {d:.6} rounded {d:.6} processor {d:.6}\n", .{
                m.rows, cols, k, t, low, top, @sqrt(ee / q), @sqrt(er / q), @sqrt(ec / q),
            });
        }
    }
}

fn over(pool: ?*Pool, tasks: usize, ctx: *anyopaque, f: *const fn (*anyopaque, usize) void) void {
    if (pool) |p| p.run(tasks, ctx, f) else for (0..tasks) |i| f(ctx, i);
}

fn micros(st: *const State) i96 {
    return @divTrunc(std.Io.Timestamp.now(st.io(), .awake).nanoseconds, 1000);
}

/// ys[k][t] = ms[k] x[t] for n tokens on the Neural Engine; false: not taken (or a value left fp16's
/// range), and the caller computes it as ever.
pub fn run(st: *const State, ms: []const Mat, n: usize, x: []const f32, ys: []const []f32) bool {
    if (comptime !builtin.os.tag.isDarwin()) return false;
    // a prompt read by the processor, and nothing that watches or replays the products
    if (!enabled() or st.gpu != null or st.weight_probe != null or st.gdn_round != null) return false;
    const f = fit(ms, n) orelse return false;
    if (skipped(ms)) return false;
    if (float_instead) {
        var job: Float = .{ .ms = ms, .n = n, .x = x, .ys = ys };
        over(st.pool, n * ms.len, &job, Float.work);
        return true;
    }
    const h = model(st.allocator, f.shape, f.size) orelse return false;
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    const t0 = micros(st);
    const at = note(ms, f.shape);
    const key = keyOf(ms);
    const k: usize = if (held[f.shape][0] == key) 0 else if (held[f.shape][1] == key) 1 else 0;
    const had = held[f.shape][k] == key;
    if (!fill(st.pool, h, f.shape, k, ms, key)) return false;
    const t_w = micros(st);
    {
        const xs = Surface.map(h, 0) orelse return false;
        defer zn_ane_unmap(h, 0);
        var in: In = .{ .cols = ms[0].cols, .x = x, .s = xs };
        over(st.pool, n, &in, In.work);
    }
    const t1 = micros(st);
    var done = false;
    var t_ahead = t1;
    if (std.Thread.spawn(.{}, call, .{ h, k, &done })) |thread| {
        if (at) |g| ahead(st, g, .{ .shape = f.shape, .k = k }, f.size);
        t_ahead = micros(st);
        thread.join();
    } else |_| call(h, k, &done);
    if (!done) {
        asked = false;
        return false;
    }
    calls += 1;
    const t2 = micros(st);
    const ok = blk: {
        const s = Surface.map(h, 3) orelse return false;
        defer zn_ane_unmap(h, 3);
        var out: Out = .{ .ms = ms, .ys = ys, .s = s, .back = &w_back[f.shape][k] };
        over(st.pool, n, &out, Out.work);
        break :blk !out.bad.load(.monotonic);
    };
    // (in: what the call waits for before it starts; run: the engine and whatever ahead took past it)
    if (std.c.getenv("ZINC_ANE_PROF") != null) std.debug.print("ane: {d}x{d} n {d} of {d}: in {d} run {d} out {d} us (weights {d}{s}, ahead {d}, {d} threads){s}\n", .{
        rows,            ms[0].cols,                                n,
        sizes[f.size],   t1 - t0,                                   t2 - t1,
        micros(st) - t2, t_w - t0,                                  if (had) ", ready" else "",
        t_ahead - t1,    if (st.pool) |p| p.threads.len + 1 else 1, if (ok) "" else " (not finite)",
    });
    if (ok and std.c.getenv("ZINC_ANE_CHECK") != null) check(st, ms, n, x, ys) catch {};
    return ok;
}

test "the rows the engine gets are Mat.row's" {
    const cols = 128;
    const stride = mat.q8RowBytes(cols);
    var data: [2 * mat.q8RowBytes(cols)]u8 = @splat(0);
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..2) |r| {
        const row = data[r * stride ..][0..stride];
        for (row[0..cols]) |*v| v.* = rnd.int(u8);
        for (0..2) |g| std.mem.writeInt(u16, row[cols + 2 * g ..][0..2], @bitCast(@as(f16, @floatCast(rnd.float(f32) / 32))), .little);
    }
    const m: Mat = .{ .enc = .q8r64, .rows = 2, .cols = cols, .data = &data };
    var want: [cols]f32 = undefined;
    var got: [cols]f16 = undefined;
    for (0..2) |r| {
        m.row(r, &want);
        const e = halfRow(m, r, &got);
        for (want, got) |w, g| try std.testing.expectEqual(@as(f16, @floatCast(std.math.ldexp(w, e))), g);
    }
}

test "which matrices the engine takes" {
    const m = struct {
        fn m(rows: usize, cols: usize) Mat {
            return .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = &.{} };
        }
    }.m;
    const gdn = [_]Mat{ m(8192, 2048), m(4096, 2048) };
    try std.testing.expectEqual(@as(usize, 1), fit(&gdn, 1024).?.size);
    try std.testing.expectEqual(@as(usize, 0), fit(&gdn, 200).?.size);
    try std.testing.expectEqual(@as(usize, 1), fit(&.{m(2048, 4096)}, 1008).?.shape);
    try std.testing.expect(fit(&gdn, least_tokens - 1) == null);
    try std.testing.expect(fit(&gdn, 1025) == null);
    try std.testing.expect(fit(&.{m(256, 8192)}, 1024) == null);
    try std.testing.expect(fit(&.{m(248320, 2048)}, 1024) == null);
}
