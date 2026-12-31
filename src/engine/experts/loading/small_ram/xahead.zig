//! Experts read ahead of their use where the tier is the file's own pages (xpaged.zig). The thread
//! that computes only leaves a number here: asking the kernel itself held it up for a quarter of the
//! time, and a page fault brings a few pages at a time (0.5 GB/s where the drive has 2.4). A few
//! threads see to it that each expert is in the file cache, where the mapping finds it. macOS reads
//! what is missing of a range at full speed and without a copy (F_RDADVISE), and says in a
//! microsecond that nothing is: so it is asked about every expert in use, also one the tier counts
//! on, for macOS takes such pages away when it likes. Reads only: no bit changes.
//! ZINC_XAHEAD=0: off, the kernel is asked at the use as before.
const std = @import("std");
const prefetch = @import("../prefetch.zig");
const filemap = @import("../../../hardware/filemap.zig");
const xtier = @import("xtier.zig");
const bpx = @import("../bpx.zig");
const os = @import("../../../../operating_systems/os.zig");

pub const n_threads = 4;
const piece = 448 << 10; // two pieces a matrix; more in one call reads no faster

pub const Ahead = struct {
    t: *const xtier.Tiers,
    io: std.Io,
    gpa: std.mem.Allocator,
    ring: []u32, // experts to read (layer * experts + e), one place more than there are experts
    mu: std.atomic.Mutex = .unlocked, // head and tail
    head: usize = 0,
    tail: usize = 0,
    seq: std.atomic.Value(u32) = .init(0),
    asleep: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    /// Read when nobody asks for anything: the tier's own at a start, the most used first.
    fill: []const u32 = &.{},
    filled: usize = 0,
    /// A layer outside the tier whose experts are asked for too (a drafting head's own file): numbered after the tier's.
    other: ?bpx.Layer = null,
    read: std.atomic.Value(u64) = .init(0), // bytes, since the start
    /// [expert] for what wires them (xgpu.zig): 0, 1 asked for, 2 every page was in memory a moment ago.
    mapped: []std.atomic.Value(u8) = &.{},
    mapping: std.atomic.Value(u32) = .init(0), // how many are asked for
    threads: [n_threads]std.Thread = undefined,
    n: usize = 0,

    /// Null: no memory or no thread for it, or the experts are in no mapped file.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, t: *const xtier.Tiers) ?*Ahead {
        if (comptime @import("builtin").os.tag == .windows) return null;
        if (filemap.lookup(@intFromPtr(t.layers[0].gu[0].data)) == null) return null;
        const a = gpa.create(Ahead) catch return null;
        const ring = gpa.alloc(u32, t.hot.len + 1) catch {
            gpa.destroy(a);
            return null;
        };
        const mapped = gpa.alloc(std.atomic.Value(u8), t.hot.len) catch {
            gpa.free(ring);
            gpa.destroy(a);
            return null;
        };
        @memset(mapped, .init(0));
        a.* = .{ .t = t, .io = io, .gpa = gpa, .ring = ring, .mapped = mapped };
        for (&a.threads) |*th| {
            th.* = std.Thread.spawn(.{}, worker, .{a}) catch break;
            a.n += 1;
        }
        if (a.n > 0) return a;
        a.stop();
        return null;
    }

    pub fn stop(a: *Ahead) void {
        a.stopping.store(true, .release);
        a.wake();
        for (a.threads[0..a.n]) |th| th.join();
        a.gpa.free(a.ring);
        a.gpa.free(a.fill);
        a.gpa.free(a.mapped);
        a.gpa.destroy(a);
    }

    /// `list` (a's from now on) is read whenever nothing else is asked for: once.
    pub fn fillFrom(a: *Ahead, list: []const u32) void {
        {
            while (!a.mu.tryLock()) std.atomic.spinLoopHint();
            defer a.mu.unlock();
            if (a.fill.len > 0) return a.gpa.free(list);
            a.fill = list;
        }
        a.wake();
    }

    /// Null before the layer's file or its matrices go.
    pub fn setOther(a: *Ahead, l: ?bpx.Layer) void {
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        a.other = l;
    }

    /// Experts `sel` of `l` are about to be used, if that is the other layer.
    pub fn askOther(a: *Ahead, l: bpx.Layer, sel: []const u32) void {
        const o = a.other orelse return;
        if (o.gu.ptr != l.gu.ptr) return;
        for (sel) |e| if (e < a.t.layers[0].gu.len) a.ask(a.t.hot.len + e, false);
        a.wake();
    }

    const missing: u32 = 1 << 31; // in the ring: not in memory for all we know
    const to_map: u32 = 1 << 30; // each page is touched, too

    /// Expert i's pages read and mapped, so that wiring them waits for nothing. wake() once all are in.
    pub fn map(a: *Ahead, i: usize) void {
        if (a.mapped[i].cmpxchgStrong(0, 1, .monotonic, .monotonic) != null) return;
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        const next = (a.tail + 1) % a.ring.len;
        if (next == a.head) return a.mapped[i].store(0, .monotonic);
        a.ring[a.tail] = @as(u32, @intCast(i)) | to_map;
        a.tail = next;
        _ = a.mapping.fetchAdd(1, .monotonic);
    }

    /// Expert i is about to be used (any thread); wake() once all are in. `first`: its pages have to
    /// come from the file. A full ring drops it: its use reads it then.
    pub fn ask(a: *Ahead, i: usize, first: bool) void {
        if (!first and !os.darwin) return; // (looking page by page would cost more than it finds)
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        const next = (a.tail + 1) % a.ring.len;
        if (next == a.head) return;
        a.ring[a.tail] = @as(u32, @intCast(i)) | if (first) missing else 0;
        a.tail = next;
    }

    pub fn wake(a: *Ahead) void {
        _ = a.seq.fetchAdd(1, .seq_cst);
        if (a.asleep.load(.seq_cst) > 0) a.io.futexWake(u32, &a.seq.raw, std.math.maxInt(u32));
    }

    /// An expert as it stands in the ring.
    fn take(a: *Ahead) ?u32 {
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        if (a.head != a.tail) {
            const i = a.ring[a.head];
            a.head = (a.head + 1) % a.ring.len;
            return i;
        }
        const p = a.t.paged orelse return null;
        while (a.filled < a.fill.len) {
            const i = a.fill[a.filled];
            a.filled += 1;
            if (@atomicLoad(bool, &a.t.hot[i], .monotonic) and p.first(i)) return i | missing;
        }
        return null;
    }

    // (the pool waits for these reads: they are no background work)
    fn worker(a: *Ahead) void {
        _ = @import("../../../hardware/cpu/prio.zig").set(.decode);
        const buf = a.gpa.alignedAlloc(u8, .fromByteUnits(16384), piece) catch return;
        defer a.gpa.free(buf);
        while (!a.stopping.load(.acquire)) {
            const s = a.seq.load(.seq_cst);
            if (a.take()) |i| {
                a.expert(i, buf);
                continue;
            }
            _ = a.asleep.fetchAdd(1, .seq_cst);
            if (a.seq.load(.seq_cst) == s) a.io.futexWaitUncancelable(u32, &a.seq.raw, s);
            _ = a.asleep.fetchSub(1, .seq_cst);
        }
    }

    fn expert(a: *Ahead, asked: u32, buf: []u8) void {
        const ne = a.t.layers[0].gu.len;
        const i = asked & ~(missing | to_map);
        var rs: [4][]const u8 = undefined;
        if (i / ne < a.t.layers.len) _ = prefetch.ranges(a.t.layers[i / ne], &.{@intCast(i % ne)}, &rs) else {
            while (!a.mu.tryLock()) std.atomic.spinLoopHint();
            defer a.mu.unlock();
            const l = a.other orelse return;
            if (i % ne >= l.gu.len) return;
            _ = prefetch.ranges(l, &.{@intCast(i % ne)}, &rs);
        }
        defer if (asked & to_map != 0) {
            for (rs) |r| {
                var p: usize = 0;
                while (p < r.len) : (p += std.heap.page_size_min) std.mem.doNotOptimizeAway(@as(*const volatile u8, &r[p]).*);
                std.mem.doNotOptimizeAway(@as(*const volatile u8, &r[r.len - 1]).*);
            }
            a.mapped[i].store(2, .release);
            _ = a.mapping.fetchSub(1, .monotonic);
        };
        if (comptime os.darwin) {
            for (rs) |r| {
                advise(r);
                if (asked & missing != 0) _ = a.read.fetchAdd(r.len, .monotonic);
            }
            return;
        }
        for (rs) |r| {
            var p = @intFromPtr(r.ptr);
            const end = p + r.len;
            while (p < end) {
                const f = filemap.piece(p) orelse return;
                const got = std.c.pread(f.fd, buf.ptr, @min(buf.len, @min(end, f.hi) - p), @intCast(f.off));
                if (got <= 0) return; // (its use reads it, and says what is wrong)
                p += @intCast(got);
                _ = a.read.fetchAdd(@intCast(got), .monotonic);
            }
        }
    }
};

/// `from`, bytes of a mapped file, read into `to`; false: not all of it.
pub fn readFile(from: []const u8, to: []u8) bool {
    var p = @intFromPtr(from.ptr);
    var at: usize = 0;
    while (at < to.len) {
        const f = filemap.piece(p) orelse return false;
        const got = std.c.pread(f.fd, to.ptr + at, @min(to.len - at, f.hi - p), @intCast(f.off));
        if (got <= 0) return false;
        p += @intCast(got);
        at += @intCast(got);
    }
    return true;
}

/// macOS: read what of r is not in the file cache; returns once that is under way.
pub fn advise(r: []const u8) void {
    var p = @intFromPtr(r.ptr);
    const end = p + r.len;
    while (p < end) {
        const f = filemap.piece(p) orelse return;
        const n = @min(end, f.hi) - p;
        const what: extern struct { off: i64, count: c_int } = .{ .off = @intCast(f.off), .count = @intCast(n) };
        const F_RDADVISE = 44;
        _ = std.c.fcntl(f.fd, F_RDADVISE, &what);
        p += n;
    }
}

pub fn onFromEnv() bool {
    const v = std.c.getenv("ZINC_XAHEAD") orelse return true;
    return v[0] != '0';
}
