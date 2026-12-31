//! A drafted round's experts on the processor, for a few rows: each expert once, for all the rows that chose it, cut
//! into row ranges like a single token's (bpx.experts), and its down half starts when its gate/up half is done. One
//! expert a thread (moe.bpBatchOf's way, right for a prompt) left the fast cores waiting for the slow ones. The
//! numbers are bpx.expertTokens' to the bit.
const std = @import("std");
const Config = @import("../../models/qwen4/config.zig").Config;
const Batch = @import("moe.zig").Batch;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const bpx = @import("../loading/bpx.zig");
const siluX = @import("../../hardware/cpu/math.zig").siluX;

pub const max_rows = 16;
const max_list = 64; // Pool.runThen's groups

const Job = struct {
    c: *const Config,
    bp: bpx.Layer,
    b: *const Batch,
    list: []const u16,
    parts: usize,

    fn slots(j: *const Job, e: usize) []const u32 {
        return j.b.order[j.b.start[e]..j.b.start[e + 1]];
    }

    /// Part i's expert, its matrix' row tiles [t0, t1) and where they start.
    fn part(j: *const Job, i: usize, m: []const bpx.xmat.XMat) ?struct { e: usize, m: bpx.xmat.XMat, at: usize } {
        const e = j.list[i / j.parts];
        const p = i % j.parts;
        const nt = m[e].n_row_tiles;
        const t0 = p * nt / j.parts;
        const t1 = (p + 1) * nt / j.parts;
        return if (t0 == t1) null else .{ .e = e, .m = m[e].tiles(t0, t1), .at = t0 * 8 };
    }

    fn gateUp(p: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        const x = j.part(i, j.bp.gu) orelse return;
        const H = j.c.hidden_size;
        const g = bpx.actGroups(H);
        var a: Args = .{};
        for (j.slots(x.e)) |slot| {
            const t = slot / j.c.top_k;
            a.add(j.b.aqx[t * H ..].ptr, j.b.sumx[t * g ..].ptr, j.b.scx[t * g ..].ptr, j.b.sgu[slot * 2 * j.c.moe_inter + x.at ..].ptr);
        }
        a.mul(&x.m);
    }

    /// Each part makes the activation again (a few hundred values a row): nothing shared, no wait between parts.
    fn down(p: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        const x = j.part(i, j.bp.dn) orelse return;
        const I = j.c.moe_inter;
        const g = bpx.actGroups(I);
        var act: [max_rows * bpx.max_inter]f32 = undefined;
        var aq: [max_rows * bpx.max_inter]i8 align(64) = undefined;
        var sum: [max_rows * bpx.max_inter / bpx.ag]i32 = undefined;
        var scale: [max_rows * bpx.max_inter / bpx.ag]f32 = undefined;
        var a: Args = .{};
        for (j.slots(x.e), 0..) |slot, s| {
            const gu = j.b.sgu[slot * 2 * I ..][0 .. 2 * I];
            const v = act[s * I ..][0..I];
            for (v, gu[0..I], gu[I..]) |*o, q, u| o.* = siluX(q) * u;
            bpx.quantRot(bpx.dnSigns(j.bp), v, aq[s * I ..][0..I], sum[s * g ..][0..g], scale[s * g ..][0..g]);
            a.add(aq[s * I ..].ptr, sum[s * g ..].ptr, scale[s * g ..].ptr, j.b.slot_y[slot * j.c.hidden_size + x.at ..].ptr);
        }
        a.mul(&x.m);
    }
};

const Args = struct {
    n: usize = 0,
    aq: [max_rows][*]const i8 = undefined,
    sum: [max_rows][*]const i32 = undefined,
    scale: [max_rows][*]const f32 = undefined,
    y: [max_rows][*]f32 = undefined,

    fn add(a: *Args, aq: [*]const i8, sum: [*]const i32, scale: [*]const f32, y: [*]f32) void {
        a.aq[a.n] = aq;
        a.sum[a.n] = sum;
        a.scale[a.n] = scale;
        a.y[a.n] = y;
        a.n += 1;
    }

    fn mul(a: *const Args, m: *const bpx.xmat.XMat) void {
        const n = a.n;
        if (n >= bpx.gemm_min) bpx.xmat.gemm(m, a.aq[0..n], a.sum[0..n], a.scale[0..n], a.y[0..n]) else for (0..n) |s| bpx.xmat.gemv(m, a.aq[s], a.sum[s], a.scale[s], a.y[s]);
    }
};

/// Each slot's output into b.slot_y, for n rows grouped by expert (b.order, b.start; their int8 inputs in b.aqx).
/// False: not taken (a prompt's piece, too many experts).
pub fn run(c: *const Config, pool: *Pool, bp: bpx.Layer, b: *const Batch, n: usize) bool {
    if (n > max_rows or c.moe_inter > bpx.max_inter or b.sgu.len < n * c.top_k * 2 * c.moe_inter) return false;
    var list: [max_list]u16 = undefined;
    var na: usize = 0;
    for (0..c.num_experts) |e| {
        if (b.start[e + 1] == b.start[e]) continue;
        if (na == list.len or b.start[e + 1] - b.start[e] > max_rows) return false;
        list[na] = @intCast(e);
        na += 1;
    }
    if (na == 0) return true;
    const threads = pool.threads.len + 1;
    // about two tasks a thread at least, and never fewer than two a expert while there are few: the cores are not alike
    // ZINC_ROUND_PARTS=N: N for any count of experts; finer pieces leave less of a wait for the last
    const forced = @import("debug_env").roundParts();
    const parts = if (forced > 0) @min(forced, 16) else std.math.clamp((2 * threads + na - 1) / na, 1, 8);
    var j: Job = .{ .c = c, .bp = bp, .b = b, .list = list[0..na], .parts = parts };
    pool.runThen(na * parts, parts, &j, Job.gateUp, Job.down);
    return true;
}
