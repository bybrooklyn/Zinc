//! Experts read ahead of their use where the tier is the file's own pages (xpaged.zig). The thread
//! that computes only leaves a number here: asking the kernel itself held it up for a quarter of the
//! time, and a page fault brings a few pages at a time. A few threads read each expert in large
//! pieces, which puts it in the file cache, where the mapping finds it. Reads only: no bit changes.
//! ZINC_XAHEAD=0: off, the kernel is asked at the use as before.
const std = @import("std");
const prefetch = @import("prefetch.zig");
const filemap = @import("filemap.zig");
const xtier = @import("xtier.zig");
const os = @import("../sys/os.zig");

pub const n_threads = 4;
const piece = 448 << 10; // two pieces a matrix; more in one call reads no faster

pub const Ahead = struct {
    t: *const xtier.Tiers,
    io: std.Io,
    gpa: std.mem.Allocator,
    ring: []u32, // experts to read (layer * experts + e), one place more than there are experts
    guesses: [32]u32 = undefined, // read when nothing in the ring waits; the next layer's replace the rest
    n_guess: usize = 0,
    mu: std.atomic.Mutex = .unlocked, // head and tail, the guesses
    head: usize = 0,
    tail: usize = 0,
    seq: std.atomic.Value(u32) = .init(0),
    asleep: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    read: std.atomic.Value(u64) = .init(0), // bytes, since the start
    guessed: std.atomic.Value(u64) = .init(0), // experts read for a guess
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
        a.* = .{ .t = t, .io = io, .gpa = gpa, .ring = ring };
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
        a.gpa.destroy(a);
    }

    /// Expert i is to be read (any thread); wake() once all are in. A full ring drops it: its use
    /// reads it then.
    pub fn ask(a: *Ahead, i: usize) void {
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        const next = (a.tail + 1) % a.ring.len;
        if (next == a.head) return;
        a.ring[a.tail] = @intCast(i);
        a.tail = next;
    }

    /// These may be next (xguess.zig); the guesses before them that nobody has begun are off.
    pub fn guess(a: *Ahead, ix: []const u32) void {
        {
            while (!a.mu.tryLock()) std.atomic.spinLoopHint();
            defer a.mu.unlock();
            a.n_guess = 0;
            for (ix) |i| if (!@atomicLoad(bool, &a.t.hot[i], .monotonic)) {
                a.guesses[a.n_guess] = i;
                a.n_guess += 1;
            };
        }
        a.wake();
    }

    pub fn wake(a: *Ahead) void {
        _ = a.seq.fetchAdd(1, .seq_cst);
        if (a.asleep.load(.seq_cst) > 0) a.io.futexWake(u32, &a.seq.raw, std.math.maxInt(u32));
    }

    fn take(a: *Ahead) ?usize {
        while (!a.mu.tryLock()) std.atomic.spinLoopHint();
        defer a.mu.unlock();
        if (a.head != a.tail) {
            const i = a.ring[a.head];
            a.head = (a.head + 1) % a.ring.len;
            return i;
        }
        // (counted as in the window only now: until it is begun, its use asks for it itself)
        const p = a.t.paged orelse return null;
        while (a.n_guess > 0) {
            a.n_guess -= 1;
            const i = a.guesses[a.n_guess];
            if (!p.touch(i, a.t.expert_bytes[i])) continue;
            _ = a.guessed.fetchAdd(1, .monotonic);
            return i;
        }
        return null;
    }

    // (the pool waits for these reads: they are no background work)
    fn worker(a: *Ahead) void {
        _ = @import("../gov/prio.zig").set(.decode);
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

    fn expert(a: *Ahead, i: usize, buf: []u8) void {
        const ne = a.t.layers[0].gu.len;
        var rs: [4][]const u8 = undefined;
        _ = prefetch.ranges(a.t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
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

pub fn onFromEnv() bool {
    const v = std.c.getenv("ZINC_XAHEAD") orelse return true;
    return v[0] != '0';
}
