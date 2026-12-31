//! The trunk's int8 matrices for a prompt on Apple's matrix unit (cpu/sme_dots.S), on by default on macOS where the
//! chip has SME2 (ZINC_SME=0: off; elsewhere ZINC_SME=1). Two threads drive the unit, one a cluster, for
//! the shapes where that beat the i8mm kernel on an M4 (docs/32). The unit gives the int32 dots of 64 columns
//! only; the float arithmetic on them is NEON's, as trunk_neon.c's, so the bits are the same. That is
//! about as much work as the unit's thread can feed, so it goes to the other threads, which also take
//! rows of their own from the far end with the i8mm kernel.
const std = @import("std");
const builtin = @import("builtin");
const debug_env = @import("debug_env");
const kern = @import("hardware/cpu/kern.zig");
const Pool = @import("hardware/cpu/pool.zig").Pool;

/// Where cpu/sme_dots.S is built. Callers gate on it at compile time: elsewhere the symbols are not there.
pub const built = builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows;

pub extern "c" fn zinc_sme_dots(w: [*]const i8, x: [*]const i8, ng: usize, npairs: usize, out: [*]i32) void;
pub extern "c" fn zinc_sme_pack4(a: [*]const i8, b: [*]const i8, c: [*]const i8, d: [*]const i8, cols: usize, dst: [*]i8, quad: usize) void;
pub extern "c" fn zinc_sme_pack_q8(w: [*]const u8, stride: usize, rows: usize, cols: usize, wp: [*]i8, ws: [*]f32) void;
pub extern "c" fn zinc_sme_trunk_combine(dots: [*]const i32, ws: [*]const f32, xs: [*]const f32, ng: usize, npairs: usize, rows: usize, ntok: usize, y: [*]f32, ystride: usize) void;

pub const group_bytes = 2048; // a group's operand: 32 rows or tokens x 64 columns
pub const group_dots = 1024; // and the int32 it gives against another's
const max_ng = 16384 / 64;
const max_slots = 8;
const pairs = 2; // blocks of 32 tokens a call of the unit

/// Benches and tests: threads on the unit, whatever the environment and the shape say.
pub var forced: ?u8 = null;
var asked: std.atomic.Value(u8) = .init(255);

/// Narrow matrices stay with NEON (8192 x 256: 0.74x to 0.90x at every size); so do pieces under 64
/// tokens (not measured, and the unit works in blocks of 32).
const min_cols = 2048;
const min_tokens = 64;

/// The shapes the unit takes: n tokens through a matrix of this width.
pub fn suits(cols: usize, n: usize) bool {
    return cols >= min_cols and n >= min_tokens;
}

/// Threads that drive the unit for a prompt of n tokens through a matrix of this width; 0: not taken.
pub fn units(cols: usize, n: usize) u8 {
    if (!built) return 0;
    if (forced) |f| return if (kern.smeOk()) f else 0;
    if (!suits(cols, n)) return 0;
    var a = asked.load(.monotonic);
    if (a == 255) {
        const set = debug_env.sme();
        a = if ((set orelse (builtin.os.tag == .macos)) and kern.smeOk()) 2 else 0;
        asked.store(a, .monotonic);
        if (a > 0 and set != null) std.debug.print("zn: prompts use Apple's matrix unit for the trunk (ZINC_SME)\n", .{});
    }
    return a;
}

/// The i8mm side of a matrix: trunk8's work on rows [r0, r1) for every token.
pub const Rest = struct { ctx: *anyopaque, rows: *const fn (*anyopaque, usize, usize) void };

const Slot = struct {
    state: std.atomic.Value(u32) = .init(0), // free, filling, ready, being combined
    dots: [*]i32,
    ws: [*]f32,
    row0: usize = 0,
    rows: usize = 0,
    pair0: usize = 0,
    np: usize = 0,
};

pub const Job = struct {
    w: [*]const u8,
    stride: usize,
    rows: usize,
    cols: usize,
    n: usize,
    y: [*]f32,
    xp: [*]const i8, // [blocks][ng][group_bytes]
    xs: [*]const f32, // [blocks][ng][32]
    rest: Rest,
    wp: [*]i8 = undefined, // [units][ng][group_bytes]
    units: u8 = 1,
    nslots: usize = 0,
    slots: [max_slots]Slot = undefined,
    left: std.atomic.Value(u64), // rows nobody has: the first (low half) and the end
    done: std.atomic.Value(u32) = .init(0),

    fn ng(j: *const Job) usize {
        return j.cols / 64;
    }

    /// Rows from the front (the unit's, 32) or the back (NEON's, 8); null: none left.
    fn take(j: *Job, comptime front: bool) ?[2]usize {
        var v = j.left.load(.monotonic);
        while (true) {
            const lo: u64 = v & 0xffffffff;
            const hi: u64 = v >> 32;
            if (lo >= hi) return null;
            const k: u64 = @min(hi - lo, @as(u64, if (front) 32 else 8));
            const new = if (front) v + k else v - (k << 32);
            v = j.left.cmpxchgWeak(v, new, .monotonic, .monotonic) orelse
                return if (front) .{ lo, lo + k } else .{ hi - k, hi };
        }
    }

    fn combineOne(j: *Job) bool {
        for (j.slots[0..j.nslots]) |*s| {
            if (s.state.load(.monotonic) != 2) continue;
            if (s.state.cmpxchgStrong(2, 3, .acquire, .monotonic) != null) continue;
            const t0 = s.pair0 * 32;
            zinc_sme_trunk_combine(s.dots, s.ws, j.xs + s.pair0 * j.ng() * 32, j.ng(), s.np, s.rows, @min(j.n - t0, s.np * 32), j.y + t0 * j.rows + s.row0, j.rows);
            s.state.store(0, .release);
            return true;
        }
        return false;
    }

    fn slot(j: *Job) *Slot {
        var spins: usize = 0;
        while (true) {
            for (j.slots[0..j.nslots]) |*s| {
                if (s.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return s;
            }
            if (!j.combineOne()) pause(&spins);
        }
    }

    fn produce(j: *Job, u: usize) void {
        const g = j.ng();
        const wp = j.wp + u * g * group_bytes;
        var ws: [max_ng * 32]f32 = undefined;
        const blocks = (j.n + 31) / 32;
        while (j.take(true)) |r| {
            zinc_sme_pack_q8(j.w + r[0] * j.stride, j.stride, r[1] - r[0], j.cols, wp, &ws);
            var p: usize = 0;
            while (p < blocks) : (p += pairs) {
                const np = @min(pairs, blocks - p);
                const s = j.slot();
                zinc_sme_dots(wp, j.xp + p * g * group_bytes, g, np, s.dots);
                @memcpy(s.ws[0 .. g * 32], ws[0 .. g * 32]);
                s.row0 = r[0];
                s.rows = r[1] - r[0];
                s.pair0 = p;
                s.np = np;
                s.state.store(2, .release);
            }
        }
        _ = j.done.fetchAdd(1, .release);
    }

    fn work(ptr: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(ptr));
        if (i < j.units) j.produce(i);
        var spins: usize = 0;
        while (true) {
            if (j.combineOne()) continue;
            if (j.take(false)) |r| {
                j.rest.rows(j.rest.ctx, r[0], r[1]);
                continue;
            }
            if (j.done.load(.acquire) == j.units) {
                if (!j.combineOne()) return; // (what is left is another's)
                continue;
            }
            pause(&spins);
        }
    }

    fn pause(spins: *usize) void {
        spins.* += 1;
        if (spins.* % 1024 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }

    fn slotCount(cols: usize) usize {
        return if (cols <= 2048) max_slots else 4; // (a slot is 4 KB a group and block)
    }

    /// The bytes `run` wants after the operands.
    pub fn space(cols: usize, n_units: u8) usize {
        const g = cols / 64;
        return slotCount(cols) * g * (pairs * group_dots * @sizeOf(i32) + 32 * @sizeOf(f32)) + @as(usize, n_units) * g * group_bytes;
    }

    /// `mem`: space()'s, 64-byte aligned.
    pub fn run(j: *Job, pool: *Pool, mem: []align(64) u8) void {
        const g = j.ng();
        j.nslots = slotCount(j.cols);
        var at: usize = 0;
        for (j.slots[0..j.nslots]) |*s| {
            s.* = .{ .dots = @ptrCast(@alignCast(mem.ptr + at)), .ws = undefined };
            at += g * pairs * group_dots * @sizeOf(i32);
            s.ws = @ptrCast(@alignCast(mem.ptr + at));
            at += g * 32 * @sizeOf(f32);
        }
        j.wp = @ptrCast(mem.ptr + at);
        j.units = @intCast(@min(j.units, pool.threads.len + 1)); // (a producer's task must exist)
        pool.run(pool.threads.len + 1, j, work);
    }
};
