//! Decode's PLE read-ahead: helper threads read the next token's rows into the row cache
//! while the layers before the PLE layer run. Replaces madvise(WILLNEED), which reads
//! synchronously on a compressed btrfs file (320-800 ms for 8192 rows).
const std = @import("std");
const prio = @import("../hardware/cpu/prio.zig");
const ple = @import("ple.zig");
const Config = @import("../models/qwen4/config.zig").Config;

const n_threads = 32; // reads block: threads are the queue depth (64 rows from a TLC drive: 16 0.9 ms, 32 0.7)
pub const max_rows = 256; // a verify round's tokens (16 rows each) fit

pub const Ahead = struct {
    io: std.Io,
    cfg: Config, // a copy: the Model is moved after load
    p: *const ple.Ple,
    // the rows posted, a ring of the last 2 max_rows: read in order, counted when read
    rows: [2 * max_rows]std.atomic.Value(u64) = @splat(.init(0)),
    posted: std.atomic.Value(u64) = .init(0),
    claimed: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(u64) = .init(0),
    fresh: u64 = 0, // the first row posted since the last wait: none is posted twice
    wake: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    threads: [n_threads]std.Thread = undefined,
    n_threads: usize = 0,

    /// Threads for `p` (its cache set); null if the rows do not fit or no thread starts.
    pub fn create(io: std.Io, cfg: *const Config, p: *const ple.Ple) !?*Ahead {
        if (p.n_heads > max_rows or p.cache == null) return null;
        const a = try std.heap.page_allocator.create(Ahead);
        a.* = .{ .io = io, .cfg = cfg.*, .p = p }; // post 0 has no rows
        for (&a.threads) |*t| {
            t.* = std.Thread.spawn(.{}, worker, .{a}) catch break;
            a.n_threads += 1;
        }
        if (a.n_threads == 0) {
            std.heap.page_allocator.destroy(a);
            return null;
        }
        return a;
    }

    pub fn destroy(a: *Ahead) void {
        a.stopping.store(true, .release);
        _ = a.wake.fetchAdd(1, .release);
        a.io.futexWake(u32, &a.wake.raw, std.math.maxInt(u32));
        for (a.threads[0..a.n_threads]) |t| t.join();
        std.heap.page_allocator.destroy(a);
    }

    /// Read `token`'s rows (hist: its history, most recent first) on the helpers.
    pub fn post(a: *Ahead, hist: []const u32, token: u32) void {
        var it = ple.RowIds.init(&a.cfg, a.p, hist, token);
        var rows: [max_rows]u64 = undefined;
        var n: usize = 0;
        while (it.next()) |r| : (n += 1) rows[n] = r;
        a.postRows(rows[0..n]);
    }

    /// Read these rows on the helpers, after those posted before. Rows with no room in the ring are
    /// left to whoever needs them. One thread posts and waits.
    pub fn postRows(a: *Ahead, rows: []const u64) void {
        const from = a.posted.load(.monotonic);
        const room = a.rows.len - (from - a.done.load(.acquire));
        var to = from;
        for (rows) |r| {
            if (to - from == room) break;
            const again = for (@max(a.fresh, to -| max_rows)..to) |i| {
                if (a.rows[i % a.rows.len].load(.monotonic) == r) break true;
            } else false;
            if (again) continue;
            a.rows[to % a.rows.len].store(r, .monotonic);
            to += 1;
        }
        if (to == from) return;
        a.posted.store(to, .release);
        _ = a.wake.fetchAdd(1, .release);
        a.io.futexWake(u32, &a.wake.raw, @intCast(@min(to - from, a.n_threads)));
    }

    /// Whether every row posted is in the cache.
    pub fn ready(a: *const Ahead) bool {
        return a.done.load(.acquire) == a.posted.load(.monotonic);
    }

    /// Returns when every row posted is in the cache; reads those no helper has begun.
    pub fn wait(a: *Ahead) void {
        while (a.readOne()) {}
        while (!a.ready()) std.atomic.spinLoopHint();
        a.fresh = a.posted.load(.monotonic);
    }

    /// The next posted row into the cache; false if every one is taken.
    fn readOne(a: *Ahead) bool {
        const i = while (true) {
            const i = a.claimed.load(.monotonic);
            if (i >= a.posted.load(.acquire)) return false;
            if (a.claimed.cmpxchgWeak(i, i + 1, .acq_rel, .monotonic) == null) break i;
        };
        defer _ = a.done.fetchAdd(1, .release);
        const cache = a.p.cache.?;
        const r = a.rows[i % a.rows.len].load(.monotonic);
        if (cache.has(r)) return true;
        var buf: [ple.max_row_bytes]u8 align(16) = undefined;
        const raw = buf[0..cache.row_bytes];
        ple.fetchRaw(a.p, r, raw); // the slow part: the row read in
        cache.put(r, raw);
        if (a.p.tables.len != 0) if (a.p.tables[0].hotRow(raw)) |h| std.mem.doNotOptimizeAway(h[0] +% h[h.len - 1]); // its side row read in
        return true;
    }

    fn worker(a: *Ahead) void {
        _ = prio.set(.helper); // docs/26 §5.3 says normal (critical path); one line to flip
        while (true) {
            const seen = a.wake.load(.acquire); // before stopping: destroy's wake after it is not missed
            if (a.stopping.load(.acquire)) return;
            if (!a.readOne()) a.io.futexWaitUncancelable(u32, &a.wake.raw, seen);
        }
    }
};
