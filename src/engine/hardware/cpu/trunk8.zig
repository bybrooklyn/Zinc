//! The trunk's int8 matrices with int8 activations on the processor, the arithmetic the GPU uses for
//! them by default (a scale per 64 values on both sides, exact dots per 64): there float
//! activations changed no KL that could be seen (docs/reports/22). On ARM with SDOT it is several times
//! the float path's speed. x86 keeps the float path; ZINC_TRUNK_ACT8=1 runs this arithmetic there with
//! the plain loop below (slow, for a KL), =0 turns it off everywhere.
const std = @import("std");
const kern = @import("kern.zig");
const mat = @import("mat.zig");
const Mat = mat.Mat;
const sme = @import("../../trunk_sme.zig");
const Pool = @import("pool.zig").Pool;

pub const max_cols = 16384; // trunk_neon.c's stack buffers
/// Smaller matrices stay float, in a prompt as in a reply (state.zig sends them to no pool).
pub var min_size: usize = 1 << 20; // (tests lower it)
const block = 32; // tokens a pass over the rows: 64 KB of 2,048 columns, which stay in L1

/// kern.Table's pointers.
pub const Kernels = struct {
    dot: *const fn (w: [*]const u8, stride: usize, rows: usize, cols: usize, xq: [*]const i8, xs: [*]const f32, y: [*]f32) callconv(.c) void,
    /// Two rows by two tokens at a time (null: dot, a token at a time).
    mm: ?struct {
        pair: *const fn (a: [*]const i8, b: [*]const i8, as: [*]const f32, bs: [*]const f32, cols: usize, xp: [*]i8, xs: [*]f32) callconv(.c) void,
        run: *const fn (w: [*]const u8, stride: usize, rows: usize, cols: usize, n: usize, xp: [*]const i8, xs: [*]const f32, y: [*]f32, ystride: usize) callconv(.c) void,
    } = null,
};

/// The definition: what every kernel's bits are held to.
pub fn plain(w: [*]const u8, stride: usize, rows: usize, cols: usize, xq: [*]const i8, xs: [*]const f32, y: [*]f32) callconv(.c) void {
    for (0..rows) |r| {
        const row = w + r * stride;
        var l: [4]f32 = @splat(0);
        for (0..cols / 64) |g| {
            const a: @Vector(64, i8) = @bitCast(row[g * 64 ..][0..64].*);
            const b: @Vector(64, i8) = xq[g * 64 ..][0..64].*;
            const d = @reduce(.Add, @as(@Vector(64, i32), a) * @as(@Vector(64, i32), b));
            const ws: f32 = @as(f16, @bitCast(std.mem.readInt(u16, row[cols + 2 * g ..][0..2], .little)));
            l[g & 3] += (ws * xs[g]) * @as(f32, @floatFromInt(d));
        }
        y[r] = (l[0] + l[1]) + (l[2] + l[3]);
    }
}

const plain_kernels: Kernels = .{ .dot = plain };

/// Tests: a table's kernels, or none (null inside), whatever this CPU and the environment say.
pub var forced: ?(?*const Kernels) = null;
var asked: std.atomic.Value(u8) = .init(0); // ZINC_TRUNK_ACT8 read: 1 unset, 2 off, 3 on

fn kernels() ?*const Kernels {
    if (forced) |f| return f;
    var a = asked.load(.monotonic);
    if (a == 0) {
        a = if (std.c.getenv("ZINC_TRUNK_ACT8")) |v| (if (v[0] == '0') 2 else 3) else 1;
        asked.store(a, .monotonic);
    }
    if (a == 2) return null;
    if (kern.active().trunk) |*k| return k;
    return if (a == 3) &plain_kernels else null;
}

/// The kernels for `m`, or null: the float path takes it.
pub fn takes(m: Mat) ?*const Kernels {
    if (m.enc != .q8r64 or m.cols % 64 != 0 or m.cols > max_cols or m.rows * m.cols < min_size) return null;
    return kernels();
}

/// A token's activations as int8.
const Act = struct {
    q: [max_cols + 64]i8 align(64) = undefined, // (act fills whole 128s)
    sum: [max_cols / 64 + 1]i32 = undefined,
    scale: [max_cols / 64 + 1]f32 = undefined,

    fn of(a: *Act, x: []const f32) void {
        kern.active().act(x.ptr, x.len, &a.q, &a.sum, &a.scale);
    }
};

/// y = m x on the pool, or the rows `ids` of it; false: not taken, nothing done.
pub fn matvec(pool: *Pool, m: Mat, x: []const f32, ids: ?[]const u32, y: []f32) bool {
    const k = takes(m) orelse return false;
    var a: Act = .{};
    a.of(x);
    const Job = struct {
        k: *const Kernels,
        m: Mat,
        a: *const Act,
        ids: ?[]const u32,
        y: []f32,
        chunk: usize,
        fn work(p: *anyopaque, i: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            const r0 = i * j.chunk;
            const r1 = @min(j.y.len, r0 + j.chunk);
            const s = j.m.rowBytes();
            if (j.ids) |ids_| {
                for (ids_[r0..r1], j.y[r0..r1]) |r, *o| {
                    if (r >= j.m.rows) @panic("matvecGather: row index out of bounds");
                    j.k.dot(j.m.data.ptr + @as(usize, r) * s, s, 1, j.m.cols, &j.a.q, &j.a.scale, @ptrCast(o));
                }
            } else j.k.dot(j.m.data.ptr + r0 * s, s, r1 - r0, j.m.cols, &j.a.q, &j.a.scale, j.y.ptr + r0);
        }
    };
    if (y.len == 0) return true;
    const want = @min(y.len, (pool.threads.len + 1) * 8); // small tasks: the slow cores take fewer
    var job: Job = .{ .k = k, .m = m, .a = &a, .ids = ids, .y = y, .chunk = (y.len + want - 1) / want };
    pool.run((y.len + job.chunk - 1) / job.chunk, &job, Job.work);
    return true;
}

/// Y[t] = m X[t] for n tokens, X [n][cols], Y [n][rows]; bit for bit matvec's. False: not taken.
pub fn matmat(pool: *Pool, m: Mat, n: usize, x: []const f32, y: []f32) bool {
    const k = takes(m) orelse return false;
    if (n == 0) return true;
    const ng = m.cols / 64;
    // the matrix unit takes whole blocks of 32 tokens (zeros past n)
    const units: u8 = if (sme.built and k.mm != null) sme.units(m.cols, n) else 0;
    const blocks = if (units > 0) (n + 31) / 32 else 0;
    const pairs = if (units > 0) blocks * 16 else (n + 1) / 2;
    // every token's int8 values (in pairs for mm) and scales, once for all rows
    const qb = std.mem.alignForward(usize, 2 * m.cols, 128);
    const nq = std.mem.alignForward(usize, pairs * (qb + 4 * ng * @sizeOf(f32)), 64);
    const nx = blocks * ng * (sme.group_bytes + 32 * @sizeOf(f32));
    const buf = pool.room(nq + nx + if (units > 0) sme.Job.space(m.cols, units) else 0) orelse return false;
    const Job = struct {
        k: *const Kernels,
        m: Mat,
        n: usize,
        x: []const f32,
        y: []f32,
        q: []i8,
        s: []f32,
        xp: ?[*]i8,
        xs: [*]f32,
        pairs: usize,
        qb: usize,
        ng: usize,
        chunk: usize,

        fn quant(p: *anyopaque, i: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            const C = j.m.cols;
            var a: [4]Act = undefined;
            for (i * 8..@min(j.pairs, i * 8 + 8)) |pr| {
                const two = a[2 * (pr % 2) ..][0..2];
                for (two, 0..) |*act, b| if (2 * pr + b < j.n) act.of(j.x[(2 * pr + b) * C ..][0..C]) else {
                    @memset(act.q[0..C], 0);
                    @memset(act.scale[0..j.ng], 0);
                };
                const q = j.q[pr * j.qb ..][0..j.qb];
                const s = j.s[pr * 4 * j.ng ..][0 .. 4 * j.ng];
                if (j.k.mm) |mm| mm.pair(&two[0].q, &two[1].q, &two[0].scale, &two[1].scale, C, q.ptr, s.ptr) else for (0..2) |b| {
                    @memcpy(q[b * C ..][0..C], two[b].q[0..C]);
                    @memcpy(s[b * j.ng ..][0..j.ng], two[b].scale[0..j.ng]);
                }
                if (!sme.built) continue;
                const xp = j.xp orelse continue;
                if (pr % 2 == 0) continue;
                const t = 2 * pr - 2; // the four tokens in a
                const block0 = t / 32 * j.ng;
                sme.zinc_sme_pack4(&a[0].q, &a[1].q, &a[2].q, &a[3].q, C, xp + block0 * sme.group_bytes, t % 32 / 4);
                for (&a, 0..) |*act, b| for (0..j.ng) |g| {
                    j.xs[(block0 + g) * 32 + t % 32 + b] = act.scale[g];
                };
            }
        }

        fn rows(p: *anyopaque, r0: usize, r1: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            const n_rows = r1 - r0;
            const st = j.m.rowBytes();
            const w = j.m.data.ptr + r0 * st;
            var t: usize = 0;
            while (t < j.n) : (t += block) {
                const nb = @min(block, j.n - t);
                const q = j.q[t / 2 * j.qb ..].ptr;
                const s = j.s[t / 2 * 4 * j.ng ..].ptr;
                const o = j.y[t * j.m.rows + r0 ..].ptr;
                if (j.k.mm) |mm| mm.run(w, st, n_rows, j.m.cols, nb, q, s, o, j.m.rows) else for (0..nb) |b| {
                    j.k.dot(w, st, n_rows, j.m.cols, q + b / 2 * j.qb + b % 2 * j.m.cols, s + b / 2 * 4 * j.ng + b % 2 * j.ng, o + b * j.m.rows);
                }
            }
        }

        fn work(p: *anyopaque, i: usize) void {
            const j: *@This() = @ptrCast(@alignCast(p));
            const r0 = i * j.chunk;
            rows(p, r0, @min(j.m.rows, r0 + j.chunk));
        }
    };
    const want = @max(1, @min(m.rows / 8, (pool.threads.len + 1) * 8));
    const xp: ?[*]i8 = if (units > 0) @ptrCast(buf.ptr + nq) else null;
    const xs: [*]f32 = @ptrCast(@alignCast(buf.ptr + nq + blocks * ng * sme.group_bytes));
    var job: Job = .{ .k = k, .m = m, .n = n, .x = x, .y = y, .q = @ptrCast(buf[0 .. pairs * qb]), .s = @alignCast(std.mem.bytesAsSlice(f32, buf[pairs * qb ..][0 .. pairs * 4 * ng * @sizeOf(f32)])), .xp = xp, .xs = xs, .pairs = pairs, .qb = qb, .ng = ng, .chunk = std.mem.alignForward(usize, (m.rows + want - 1) / want, 2) };
    pool.run((pairs + 7) / 8, &job, Job.quant);
    if (units > 0) {
        var u: sme.Job = .{ .w = m.data.ptr, .stride = m.rowBytes(), .rows = m.rows, .cols = m.cols, .n = n, .y = y.ptr, .xp = xp.?, .xs = xs, .rest = .{ .ctx = &job, .rows = Job.rows }, .units = units, .left = .init(@as(u64, m.rows) << 32) };
        u.run(pool, @alignCast(buf[nq + nx ..]));
    } else pool.run((m.rows + job.chunk - 1) / job.chunk, &job, Job.work);
    return true;
}

test {
    _ = @import("trunk8_test.zig");
    _ = @import("../../trunk_sme_test.zig");
}
