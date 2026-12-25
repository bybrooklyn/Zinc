//! The experts that stay, in memory of Zinc's own: slots of one size in chunks that the processor reads
//! and Metal can wrap as they are. Pages of the file (xpaged.zig) are the first thing macOS takes when
//! memory is short, also from under an expert that every second word uses.
//!
//! Between two tokens nothing reads an expert, and only there does the table change (`passed`): who came
//! and is read in goes in, who is used least goes out. So a copy of `slot_of` made after `passed` holds
//! until the next one. A slot left is written anew only `grace` tokens later (Metal's work in flight).
//! Same bytes at another address: no bit changes.
const std = @import("std");
const bpx = @import("bpx.zig");
const prefetch = @import("prefetch.zig");
const xtier = @import("xtier.zig");
const vmem = @import("../sys/vmem.zig");
const os = @import("../sys/os.zig");

pub const slots_per_chunk = 192;
pub const max_chunks = 256;
const none = std.math.maxInt(u32);
const spin = std.atomic.spinLoopHint;

/// Written tokens after which a use is worth half: each text has experts of its own.
const half_tokens = 64.0;
/// A prompt's token counts as this much of a written one, in weight and in time.
const prompt_weight = 0.1;
/// By how much of a use a newcomer must lead the one it replaces.
const lead = 0.5;

const Leaving = struct { v: f32, s: u32 }; // a slot in use, by its expert's score
const State = enum(u8) { free, filling, filled, in };

pub const Own = struct {
    t: *xtier.Tiers,
    gpa: std.mem.Allocator,
    /// The model's layers: an expert's matrices point into its slot while it has one, and into the
    /// file otherwise (t.layers keeps those addresses).
    live: []const bpx.Layer,
    stride: usize, // bytes a slot, whole pages
    off: [4]usize, // where its pieces begin: gate_up data and scales, down data and scales
    slot_of: []std.atomic.Value(i32), // [layers * experts + e], -1: not here
    slots_per_chunk: usize = slots_per_chunk,

    chunks: [max_chunks][]align(std.heap.page_size_min) u8 = undefined,
    n_chunks: usize = 0, // the step thread's, or any with nothing running
    ready: std.atomic.Value(usize) = .init(0), // chunks made (the driver's)
    want: std.atomic.Value(usize) = .init(0), // chunks the budget holds
    growing: std.atomic.Value(bool) = .init(false), // more are to be made: the driver does not sleep long

    owner: []u32, // [slot] its expert, or who is to come
    state: []std.atomic.Value(State), // [slot]
    since: []u64, // [slot] left at this token
    coming: []std.atomic.Value(u8), // [expert] 1: on its way into a slot

    score: []f32, // uses, each worth `unit` when it happened: older ones fade against it
    leaving: []Leaving, // send's own, as is `wanted`: nothing is allocated between tokens
    wanted: []u32,
    unit: f32 = 1,
    token: u64 = 0,
    uses: f32, // of one token
    grace: u64 = 0,
    /// Metal's: chunk i is about to go (it is given back when this returns).
    dropChunk: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, i: usize) void } = null,

    mu: std.atomic.Mutex = .unlocked, // a token's begin, and a change of the chunks without one
    busy: std.atomic.Value(u32) = .init(0), // steps running (a batch inside a step counts again)
    filled: std.atomic.Value(u64) = .init(0), // experts read in, since the start
    long_uses: f32 = 0, // since t.long last faded (xtier_keep.zig)
    arena: std.heap.ArenaAllocator = undefined,

    /// The tier `t` (of file pages, nothing in it) gets slots. `top_k` experts a layer and token.
    pub fn attach(t: *xtier.Tiers, gpa: std.mem.Allocator, top_k: usize) !*Own {
        const ne = t.layers[0].gu.len;
        const n = t.layers.len * ne;
        const page = std.heap.pageSize();
        // one size for all: the largest of each piece
        var len: [4]usize = @splat(0);
        for (t.layers) |l| for (0..ne) |e| {
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(l, &.{@intCast(e)}, &rs);
            for (&len, rs) |*a, r| a.* = @max(a.*, r.len);
        };
        var off: [4]usize = undefined;
        var at: usize = 0;
        for (&off, len) |*o, l| {
            o.* = at;
            at = std.mem.alignForward(usize, at + l, 64);
        }
        const o = try gpa.create(Own);
        errdefer gpa.destroy(o);
        const cap = @min(max_chunks, (n + slots_per_chunk - 1) / slots_per_chunk) * slots_per_chunk;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        // the file's addresses, kept: the model's own are about to move
        const file = try a.alloc(bpx.Layer, t.layers.len);
        for (file, t.layers) |*f, l| {
            f.* = l;
            f.gu = try a.dupe(bpx.XMat, l.gu);
            f.dn = try a.dupe(bpx.XMat, l.dn);
        }
        o.* = .{
            .t = t,
            .gpa = gpa,
            .live = t.layers,
            .stride = std.mem.alignForward(usize, at, page),
            .off = off,
            .slot_of = try a.alloc(std.atomic.Value(i32), n),
            .owner = try a.alloc(u32, cap),
            .state = try a.alloc(std.atomic.Value(State), cap),
            .since = try a.alloc(u64, cap),
            .coming = try a.alloc(std.atomic.Value(u8), n),
            .score = try a.alloc(f32, n),
            .leaving = try a.alloc(Leaving, cap),
            .wanted = try a.alloc(u32, n),
            .uses = @floatFromInt(t.layers.len * top_k),
        };
        @memset(o.slot_of, .init(-1));
        @memset(o.owner, none);
        @memset(o.state, .init(.free));
        @memset(o.since, 0);
        @memset(o.coming, .init(0));
        @memset(o.score, 0);
        o.arena = arena;
        t.live = t.layers;
        t.layers = file;
        t.own = o;
        return o;
    }

    /// The model's matrices point into the file again, and all memory goes (no step runs, no reader).
    pub fn destroy(o: *Own) void {
        o.want.store(0, .release);
        o.shrink(0);
        o.t.layers = o.live;
        o.t.own = null;
        const gpa = o.gpa;
        o.arena.deinit();
        gpa.destroy(o);
    }

    pub fn chunk(o: *const Own, i: usize) []align(std.heap.page_size_min) u8 {
        return o.chunks[i];
    }

    pub fn slot(o: *const Own, s: usize) []u8 {
        return o.chunks[s / slots_per_chunk][s % slots_per_chunk * o.stride ..][0..o.stride];
    }

    pub fn slots(o: *const Own) usize {
        return @min(o.owner.len, o.n_chunks * slots_per_chunk);
    }

    /// Bytes a chunk takes.
    pub fn chunkBytes(o: *const Own) u64 {
        return slots_per_chunk * @as(u64, o.stride);
    }

    /// Expert i's pieces in `s`, pointers as the kernels take them.
    fn point(o: *Own, i: usize, s: ?usize) void {
        const ne = o.live[0].gu.len;
        const g = @constCast(&o.live[i / ne].gu[i % ne]);
        const d = @constCast(&o.live[i / ne].dn[i % ne]);
        if (s) |x| {
            const b = o.slot(x).ptr;
            g.data = b + o.off[0];
            g.scales = @ptrCast(@alignCast(b + o.off[1]));
            d.data = b + o.off[2];
            d.scales = @ptrCast(@alignCast(b + o.off[3]));
        } else {
            const f = o.t.layers[i / ne];
            g.data = f.gu[i % ne].data;
            g.scales = f.gu[i % ne].scales;
            d.data = f.dn[i % ne].data;
            d.scales = f.dn[i % ne].scales;
        }
    }

    /// Before a written token, or a piece of a prompt: what the last one used is counted, whoever is
    /// read in goes to work, and who is wanted more than one in a slot is sent for. The step thread's;
    /// `done` when the token is through.
    pub fn passed(o: *Own) void {
        while (!o.mu.tryLock()) spin();
        defer o.mu.unlock();
        if (o.busy.fetchAdd(1, .acq_rel) > 0) return; // (inside another: its table holds)
        o.token += 1;
        const n_want = o.want.load(.acquire);
        if (n_want < o.n_chunks) o.shrink(n_want);
        while (o.n_chunks < @min(n_want, o.ready.load(.acquire))) o.n_chunks += 1; // (made by the driver)
        o.install();
        o.send(o.count());
    }

    /// Metal's: the experts `sel` of layer `li` that a written token used. Counted at the next
    /// `passed`; those without a slot are read into the file cache from now on.
    pub fn note(o: *Own, li: usize, sel: []const u32) void {
        o.t.noteAt(li, sel);
    }

    pub fn done(o: *Own) void {
        _ = o.busy.fetchSub(1, .acq_rel);
    }

    /// The uses since the last time into the scores; how many may be sent for now.
    fn count(o: *Own) usize {
        const t = o.t;
        var written: f32 = 0;
        var prompt: f32 = 0;
        for (t.counts, t.pfcounts, o.score, 0..) |*c, *p, *s, i| {
            var n: f32 = 0;
            if (c.load(.monotonic) != 0) {
                n = @floatFromInt(c.swap(0, .monotonic));
                written += n;
                if (t.long.len > 0) t.long[i] += n;
            }
            if (p.load(.monotonic) != 0) {
                const x: f32 = @floatFromInt(p.swap(0, .monotonic));
                prompt += x;
                n += prompt_weight * x;
            }
            if (n > 0) s.* += n * o.unit;
        }
        o.long_uses += written;
        o.unit *= std.math.exp2((written + prompt_weight * prompt) / o.uses / half_tokens);
        if (o.unit > 1e18) {
            for (o.score) |*s| s.* /= o.unit;
            o.unit = 1;
        }
        // (one read for its use goes in by a copy of 60 us; a prompt's piece takes seconds)
        return if (prompt > 0) 1024 else 32;
    }

    /// t.long as old as its uses: half after `half` of them (xtier_keep.zig, before it writes).
    pub fn fadeLong(o: *Own, half: f64) void {
        while (!o.mu.tryLock()) spin();
        defer o.mu.unlock();
        const f: f32 = @floatCast(std.math.exp2(-@as(f64, o.long_uses) / half));
        for (o.t.long) |*v| v.* *= f;
        o.long_uses = 0;
    }

    fn install(o: *Own) void {
        for (o.state[0..o.slots()], o.owner[0..o.slots()], 0..) |*st, i, s| {
            if (st.load(.acquire) != .filled) continue;
            o.coming[i].store(0, .release);
            st.store(.in, .release);
            o.point(i, s);
            o.slot_of[i].store(@intCast(s), .release);
            @atomicStore(bool, &o.t.hot[i], true, .release);
            _ = o.t.resident.fetchAdd(o.stride, .acq_rel);
            if (o.t.paged) |p| p.goes(o.t, i); // (its pages of the file are of no use any more)
        }
    }

    fn leave(o: *Own, s: usize) void {
        const i = o.owner[s];
        o.slot_of[i].store(-1, .release);
        @atomicStore(bool, &o.t.hot[i], false, .release);
        o.point(i, null);
        _ = o.t.resident.fetchSub(o.stride, .acq_rel);
        o.owner[s] = none;
        o.since[s] = o.token;
        o.state[s].store(.free, .release);
    }

    /// A slot sent for that nobody fills any more.
    pub fn cancelled(o: *Own, s: usize) void {
        o.coming[o.owner[s]].store(0, .release);
        o.owner[s] = none;
        o.state[s].store(.free, .release);
    }

    /// The most wanted without a slot are sent for, up to `most`: into empty slots, then into those of
    /// the least wanted. One whose slot has to wait for `grace` comes another time.
    fn send(o: *Own, most: usize) void {
        const a = o.t.ahead orelse return;
        const n = o.slots();
        if (n == 0) return;
        const Q = struct {
            fn more(s: []const f32, x: u32, y: u32) bool {
                return s[x] > s[y];
            }
            fn less(s: []const f32, x: Leaving, y: Leaving) bool {
                _ = s;
                return x.v < y.v;
            }
        };
        // the candidates
        var bar: f32 = 0;
        var free: usize = 0;
        for (o.state[0..n]) |*st| free += @intFromBool(st.load(.monotonic) == .free);
        const in = o.leaving[0..n];
        var k: usize = 0;
        for (o.state[0..n], o.owner[0..n], 0..) |*st, i, s| if (st.load(.monotonic) == .in) {
            in[k] = .{ .v = o.score[i], .s = @intCast(s) };
            k += 1;
        };
        if (free == 0) {
            if (k == 0) return;
            bar = std.math.inf(f32);
            for (in[0..k]) |x| bar = @min(bar, x.v);
            bar += lead * o.unit;
        }
        const c = o.wanted;
        var nc: usize = 0;
        for (o.score, o.slot_of, o.coming, 0..) |s, *at, *w, i| {
            if (s <= bar or at.load(.monotonic) >= 0 or w.load(.monotonic) != 0) continue;
            c[nc] = @intCast(i);
            nc += 1;
        }
        if (nc == 0) return;
        std.mem.sort(u32, c[0..nc], @as([]const f32, o.score), Q.more);
        std.mem.sort(Leaving, in[0..k], @as([]const f32, o.score), Q.less);
        var sent: usize = 0;
        var s: usize = 0; // the next empty slot to look at
        var v: usize = 0; // the next victim
        for (c[0..nc]) |i| {
            if (sent == most) break;
            while (s < n and !(o.state[s].load(.monotonic) == .free and (o.since[s] == 0 or o.token >= o.since[s] + o.grace))) s += 1;
            var to = s;
            if (s == n) {
                if (v == k or o.score[i] < in[v].v + lead * o.unit) break;
                to = in[v].s;
                v += 1;
                o.leave(to);
                if (o.grace > 0) continue; // (its slot is written later, by who is most wanted then)
            }
            o.owner[to] = i;
            o.coming[i].store(1, .release);
            o.state[to].store(.filling, .release);
            a.askSlot(to);
            sent += 1;
        }
        a.wake();
    }

    /// Into the slots before the next token what the scores, and `prior` with them, say it needs.
    pub fn start(o: *Own, prior: ?[]const f32) void {
        while (!o.mu.tryLock()) spin();
        defer o.mu.unlock();
        if (prior) |ps| for (o.score, ps) |*s, p| {
            s.* += p * o.unit;
        };
        if (o.busy.load(.acquire) > 0) return;
        while (o.n_chunks < @min(o.want.load(.acquire), o.ready.load(.acquire))) o.n_chunks += 1;
        o.send(std.math.maxInt(usize));
    }

    /// A reader's (xahead.zig): slot s is to be filled from the file; false: nothing was read.
    pub fn fill(o: *Own, s: usize, read: *const fn (from: []const u8, to: []u8) bool) void {
        const i = o.owner[s];
        const ne = o.live[0].gu.len;
        var rs: [4][]const u8 = undefined;
        _ = prefetch.ranges(o.t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
        const to = o.slot(s);
        for (rs, o.off) |r, at| if (!read(r, to[at..][0..r.len])) @memcpy(to[at..][0..r.len], r); // (by page faults)
        _ = o.filled.fetchAdd(1, .monotonic);
        o.state[s].store(.filled, .release);
    }

    /// `bytes` for the slots from now on. More memory comes here, a chunk a call (true: call again);
    /// less goes at the next token, or here when no step runs (none begins while mu is held).
    pub fn budget(o: *Own, bytes: u64) bool {
        const n: usize = @intCast(@min(std.math.divCeil(usize, o.owner.len, slots_per_chunk) catch 0, bytes / o.chunkBytes()));
        o.want.store(n, .release);
        const r = o.ready.load(.acquire);
        if (n <= r) {
            if (n == r) return false;
            while (!o.mu.tryLock()) spin();
            defer o.mu.unlock();
            if (o.busy.load(.acquire) == 0) o.shrink(n);
            return false;
        }
        const m = make(o.chunkBytes()) orelse return false;
        while (!o.mu.tryLock()) spin();
        defer o.mu.unlock();
        if (o.ready.load(.acquire) != r) { // (a step gave one back meanwhile)
            vmem.munmap(m);
            return false;
        }
        o.chunks[r] = m;
        o.ready.store(r + 1, .release);
        return r + 1 < n;
    }

    /// Down to `n` chunks: mu held, between two tokens.
    fn shrink(o: *Own, n: usize) void {
        while (o.ready.load(.acquire) > n) {
            const c = o.ready.load(.acquire) - 1;
            const lo = c * slots_per_chunk;
            const hi = @min(o.owner.len, lo + slots_per_chunk);
            if (o.t.ahead) |a| a.cancelSlots(o, lo); // those not begun; the others are waited for
            for (o.state[lo..hi], lo..) |*st, s| while (st.load(.acquire) == .filling) {
                if (o.t.ahead == null) o.cancelled(s);
                std.Thread.yield() catch {};
            };
            for (lo..hi) |s| switch (o.state[s].load(.acquire)) {
                .in => o.leave(s),
                .filled => o.cancelled(s),
                else => {},
            };
            for (lo..hi) |s| o.since[s] = 0;
            if (o.dropChunk) |h| h.f(h.ctx, c);
            vmem.munmap(o.chunks[c]);
            o.ready.store(c, .release);
            o.n_chunks = @min(o.n_chunks, c);
        }
    }
};

/// Memory that macOS may not swap: a chat that waits for its experts from the swap file is as slow as
/// one that has none. Null: there is none to have.
fn make(bytes: u64) ?[]align(std.heap.page_size_min) u8 {
    const m = vmem.mmap(null, @intCast(bytes), .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return null;
    if (comptime os.darwin) if (mlock(m.ptr, m.len) != 0) {
        vmem.munmap(m);
        return null;
    };
    return m;
}
extern "c" fn mlock(at: *const anyopaque, len: usize) c_int;

/// Around a step or a prompt's piece (nothing without slots).
pub fn passed() void {
    if (xtier.current) |t| if (t.own) |o| o.passed();
}
pub fn done() void {
    if (xtier.current) |t| if (t.own) |o| o.done();
}

test {
    _ = @import("xown_test.zig");
}
