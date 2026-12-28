//! What a layer of xgpu.zig misses: a few threads read its experts into the places the GPU takes them from.
//! To compare, each alone or together: ZINC_DEV_READ_KB=N, in pieces of about N KB, so that one expert keeps
//! several reads going (0: two an expert); ZINC_DEV_READ_THREADS=N; ZINC_DEV_READ_HERE=1, an expert whose pages
//! are in memory is not copied, the processor computes it where it lies (the same bits). With ZINC_HOST_ROUNDS=1
//! the round log says what the time went to.
const std = @import("std");
const Ptr = @import("../gpu/hal.zig").DevPtr;
const os = @import("../sys/os.zig");
const filemap = @import("filemap.zig");
const prefetch = @import("prefetch.zig");
const round_log = @import("round_log.zig");
const xwrap = @import("xwrap.zig");
const bpx = @import("bpx.zig");
const readFile = @import("xahead.zig").readFile;
const xgpu = @import("xgpu.zig");
const XGpu = xgpu.XGpu;

pub const most = xgpu.most_rows * xwrap.max_k;
/// The CPU and the GPU share one power budget (xgpu.calm).
const few = 4;
const most_threads = 16;
const page = 16 << 10; // a Mac's: two pieces never need the same one

pub const Way = struct { piece: usize = 0, threads: usize = few, here: bool = false };
pub var way_test: ?Way = null;
/// Tests: experts with an odd number count as not in memory.
pub var odd_gone: bool = false;
var way_env: ?Way = null;

fn number(name: [*:0]const u8, or_else: usize) usize {
    const v = std.c.getenv(name) orelse return or_else;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch or_else;
}

fn way() Way {
    if (way_test) |w| return w;
    if (way_env == null) way_env = .{
        .piece = std.mem.alignForward(usize, @min(number("ZINC_DEV_READ_KB", 0), 1 << 16) << 10, page),
        .threads = std.math.clamp(number("ZINC_DEV_READ_THREADS", few), 1, most_threads),
        .here = number("ZINC_DEV_READ_HERE", 0) != 0,
    };
    return way_env.?;
}

/// Piece j of r, cut where a page of the file begins; null: r has no more.
pub fn cut(r: []const u8, size: usize, j: usize) ?[]const u8 {
    const p = @intFromPtr(r.ptr);
    const base = std.mem.alignBackward(usize, p, page);
    const lo = @max(p, base + j * size);
    const hi = @min(p + r.len, base + (j + 1) * size);
    return if (lo < hi) r[lo - p .. hi - p] else null;
}

/// Place i of a row takes the expert that is `r`-th in the list of missing ones.
pub const Gap = struct { row: usize, i: usize, r: usize };

const Task = struct {
    r: u16,
    what: enum(u8) { half, piece, compute, peek }, // at: which half; which of the four parts; which gap
    at: u16,
    j: u16 = 0,
};

pub const Job = struct {
    x: *XGpu,
    li: usize,
    n: usize = 0, // experts
    e: [most]u32 = undefined,
    here: [most]bool = @splat(false),
    gaps: []const Gap = &.{},
    tasks: [2048]Task = undefined,
    n_tasks: usize = 0,
    size: usize = 0,
    next: std.atomic.Value(usize) = .init(0),
    in: Inputs = undefined,
    seen: Seen = .{},

    fn put(j: *Job, t: Task) bool {
        if (j.n_tasks == j.tasks.len) return false;
        j.tasks[j.n_tasks] = t;
        j.n_tasks += 1;
        return true;
    }

    /// All experts of e are in their places, or their outputs in the GPU's (here).
    pub fn run(j: *Job, input: Ptr) void {
        const peek = if (j.x.peek) |*p| if (p.n > 0) p else null else null;
        if (j.n == 0) return if (peek) |p| p.post(j.x.t.ahead.?, j.x.experts);
        var w = way();
        if (@import("xgpu_check.zig").left > 0) w.here = false; // (it compares the GPU's own stages)
        const log = round_log.wanted();
        const t0 = os.monoNs();
        if (w.here) j.look(input);
        if (log and w.here) round_log.since(.looking, t0);
        if (!j.plan(w.piece, peek != null)) if (peek) |p| p.post(j.x.t.ahead.?, j.x.experts);
        const start = os.monoNs();
        const n = if (xgpu.calm) @min(j.n_tasks, w.threads) else @min(j.n_tasks, most_threads);
        if (j.x.pool) |p| p.run(n, j, some) else some(j, 0);
        if (log) j.seen.tell(start, os.monoNs(), n, j.here[0..j.n]);
    }

    /// What the threads take, in order: every read and sum this layer needs, then (false: no room for it)
    /// the word about the next layer's, so that the drive has these before it hears of those.
    fn plan(j: *Job, size: usize, peek: bool) bool {
        for (0..j.n) |r| if (!j.here[r]) j.split(@intCast(r), size);
        for (j.gaps, 0..) |g, i| if (j.here[g.r]) {
            _ = j.put(.{ .r = @intCast(g.r), .what = .compute, .at = @intCast(i) }); // (there is room: split leaves it)
        };
        return !peek or j.put(.{ .r = 0, .what = .peek, .at = 0 });
    }

    fn split(j: *Job, r: u16, size: usize) void {
        j.size = size;
        const had = j.n_tasks;
        if (size > 0 and had + 64 < j.tasks.len - 3 * most) {
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(j.x.t.layers[j.li], &.{j.e[r]}, &rs);
            const all = for (rs, 0..) |b, k| {
                var i: u16 = 0;
                while (cut(b, size, i) != null) : (i += 1)
                    if (j.n_tasks - had == 64 or !j.put(.{ .r = r, .what = .piece, .at = @intCast(k), .j = i })) break;
                if (cut(b, size, i) != null) break false;
            } else true;
            if (all) return;
            j.n_tasks = had; // (too many pieces)
        }
        for (0..2) |h| _ = j.put(.{ .r = r, .what = .half, .at = @intCast(h) });
    }

    /// Which of them are in memory, and the rows' inputs for the processor.
    fn look(j: *Job, input: Ptr) void {
        const x = j.x;
        var buf: [4096]u8 = undefined;
        for (j.e[0..j.n], j.here[0..j.n]) |e, *h| {
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(x.t.layers[j.li], &.{e}, &rs);
            h.* = !(odd_gone and e % 2 == 1) and for (rs) |r| {
                var fba: std.heap.FixedBufferAllocator = .init(&buf);
                const lo = std.mem.alignBackward(usize, @intFromPtr(r.ptr), std.heap.pageSize());
                const hi = std.mem.alignForward(usize, @intFromPtr(r.ptr) + r.len, std.heap.pageSize());
                const n = filemap.inMemory(fba.allocator(), r) orelse break false;
                if (n * std.heap.pageSize() < hi - lo) break false;
            } else true;
        }
        var made: [xgpu.most_rows]bool = @splat(false);
        for (j.gaps) |g| if (j.here[g.r] and !made[g.row]) {
            made[g.row] = true;
            j.in.make(x, j.li, g.row, input);
        };
    }

    /// One of a few threads: until nothing is left.
    fn some(ctx: *anyopaque, slot: usize) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        const log = round_log.wanted();
        if (log) j.seen.began[slot] = os.monoNs();
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.n_tasks) return;
            const t = j.tasks[i];
            const t0 = if (log) os.monoNs() else 0;
            const bytes = j.do(t);
            if (log) j.seen.did(slot, t, bytes, t0, os.monoNs());
        }
    }

    fn do(j: *Job, t: Task) usize {
        const x = j.x;
        if (t.what == .peek) {
            x.peek.?.post(x.t.ahead.?, x.experts);
            return 0;
        }
        if (t.what == .compute) {
            j.in.compute(x, j.li, j.e[t.r], j.gaps[t.at]);
            return 0;
        }
        var rs: [4][]const u8 = undefined;
        _ = prefetch.ranges(x.t.layers[j.li], &.{j.e[t.r]}, &rs);
        const to = x.miss[t.r * x.stride ..][0..x.stride];
        if (t.what == .piece) {
            const b = cut(rs[t.at], j.size, t.j).?;
            copy(b, to[x.off[t.at] + (@intFromPtr(b.ptr) - @intFromPtr(rs[t.at].ptr)) ..][0..b.len]);
            return b.len;
        }
        const h = 2 * @as(usize, t.at);
        for (rs[h..][0..2], x.off[h..][0..2]) |from, at| copy(from, to[at..][0..from.len]);
        return rs[h].len + rs[h + 1].len;
    }
};

fn copy(from: []const u8, to: []u8) void {
    if (!readFile(from, to)) @memcpy(to, from); // (by page faults)
}

/// The rows' x as int8, as moe.zig's bpStep makes it.
const Inputs = struct {
    aq: [xgpu.most_rows][8192]i8 align(64),
    sum: [xgpu.most_rows][8192 / bpx.ag]i32,
    scale: [xgpu.most_rows][8192 / bpx.ag]f32,

    fn make(in: *Inputs, x: *XGpu, li: usize, row: usize, input: Ptr) void {
        const H = x.hidden;
        const n = H / bpx.ag;
        var v: [8192]f32 align(64) = undefined;
        @memcpy(v[0..H], @as([*]const f32, @ptrFromInt(input))[row * H ..][0..H]);
        bpx.quantRot(bpx.guSigns(x.t.layers[li]), v[0..H], in.aq[row][0..H], in.sum[row][0..n], in.scale[row][0..n]);
    }

    /// The expert's output into the GPU's row of it. Its addresses stay empty, so no kernel writes there.
    fn compute(in: *const Inputs, x: *XGpu, li: usize, e: u32, g: Gap) void {
        var gu: [8192]f32 = undefined;
        const H = x.hidden;
        const n = H / bpx.ag;
        const y = @as([*]f32, @ptrFromInt(x.owned[5]))[(g.row * x.k + g.i) * H ..][0..H];
        @import("moe.zig").expertOf(x.inter, x.t.layers[li], e, in.aq[g.row][0..H], in.sum[g.row][0..n], in.scale[g.row][0..n], gu[0 .. 2 * x.inter], y);
    }
};

/// Where a layer's time went, for the round log.
const Seen = struct {
    began: [most_threads]u64 = @splat(0), // each thread's first task
    ended: [most_threads]u64 = @splat(0), // its last
    ns: [3]std.atomic.Value(u64) = @splat(.init(0)), // of all threads: from memory, from the drive, computing
    from_drive: [most]std.atomic.Value(bool) = @splat(.init(false)),

    /// Four threads copy about 9 GB/s each from memory; the drive gives all of them together 2.4.
    fn slow(bytes: usize, ns: u64) bool {
        return ns > 20_000 and bytes < 3 * ns;
    }

    fn did(s: *Seen, slot: usize, t: Task, bytes: usize, t0: u64, t1: u64) void {
        s.ended[slot] = t1;
        if (t.what == .peek) return;
        const drive = t.what != .compute and slow(bytes, t1 - t0);
        if (drive) s.from_drive[t.r].store(true, .monotonic);
        _ = s.ns[if (t.what == .compute) 2 else @intFromBool(drive)].fetchAdd(t1 - t0, .monotonic);
    }

    fn tell(s: *Seen, start: u64, end: u64, slots: usize, here: []const bool) void {
        var drive: f64 = 0;
        var computed: f64 = 0;
        for (s.from_drive[0..here.len], here) |*d, h| {
            drive += @floatFromInt(@intFromBool(d.load(.monotonic)));
            computed += @floatFromInt(@intFromBool(h));
        }
        const copied = @as(f64, @floatFromInt(here.len)) - drive - computed;
        both(if (drive > 0) .driving else .copying, ms(end -| start));
        both(.driven, drive);
        both(.copied, copied);
        both(.here, computed);
        for ([_]round_log.Part{ .copy_work, .drive_work, .here_work }, &s.ns) |p, *n| both(p, ms(n.load(.monotonic)));
        // until a second thread was there, and from the last task's end until the caller was awake
        if (slots > 1) {
            std.mem.sort(u64, s.began[0..slots], {}, std.sort.asc(u64));
            both(.waking, ms(s.began[1] -| start));
        }
        both(.ending, ms(end -| std.mem.max(u64, s.ended[0..slots])));
    }

    fn both(p: round_log.Part, v: f64) void {
        round_log.spent(p, v, v);
    }
    fn ms(ns: u64) f64 {
        return @as(f64, @floatFromInt(ns)) / 1e6;
    }
};

test "the pieces of a range are all of it, once, and no two need the same page" {
    const all = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(page), 40 * page);
    defer std.testing.allocator.free(all);
    for ([_][2]usize{ .{ 0, 40 * page }, .{ 100, 3 * page }, .{ page - 1, 2 }, .{ 5, 9 }, .{ 7 * page + 64, 20 * page + 3 } }) |c| {
        const r = all[c[0]..][0..c[1]];
        for ([_]usize{ page, 7 * page, 64 * page }) |size| {
            var at: usize = 0;
            var j: usize = 0;
            while (cut(r, size, j)) |p| : (j += 1) {
                try std.testing.expectEqual(@intFromPtr(r.ptr) + at, @intFromPtr(p.ptr));
                if (j > 0) try std.testing.expect(@intFromPtr(p.ptr) % page == 0);
                at += p.len;
            }
            try std.testing.expectEqual(r.len, at);
        }
    }
}

test "the next layer's guess goes out after every read this one needs" {
    var j: Job = .{ .x = undefined, .li = 0, .n = 3 };
    j.here[1] = true;
    j.gaps = &.{.{ .row = 0, .i = 0, .r = 1 }};
    try std.testing.expect(j.plan(0, true));
    try std.testing.expectEqual(@as(usize, 6), j.n_tasks); // two halves of two experts, one sum, the guess
    for (j.tasks[0 .. j.n_tasks - 1]) |t| try std.testing.expect(t.what != .peek);
    try std.testing.expect(j.tasks[j.n_tasks - 1].what == .peek);
    var none: Job = .{ .x = undefined, .li = 0 };
    try std.testing.expect(none.plan(0, false) and none.n_tasks == 0);
}

test "a slow piece came from the drive, a short one never counts as slow" {
    try std.testing.expect(Seen.slow(864 << 10, 600_000));
    try std.testing.expect(!Seen.slow(864 << 10, 90_000));
    try std.testing.expect(!Seen.slow(10 << 10, 8_000));
}
