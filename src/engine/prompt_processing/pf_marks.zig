//! Restart points saved from inside a prefill chunk. A chunk streams the experts once however
//! long it is, so a prompt cut at every point (1024 tokens apart early on) pays for that four
//! times where one 4096-token chunk pays once. The chunk runs whole instead: each layer's
//! recurrent state and PLE ring are copied as the layer passes the point, the K/V forked
//! once the chunk is done.
const std = @import("std");
const hal = @import("../hardware/hal.zig");
const Gpu = @import("../hardware/gpu.zig").Gpu;
const Dev = @import("../text_generation/one_step/devstep.zig").Dev;
const State = @import("../models/qwen4/state.zig").State;
const Snapshot = @import("../chats/snapshot.zig").Snapshot;
const ple = @import("../engram/ple.zig");

/// Who wants the points (session.zig: the prefix cache). Each must end an index group.
pub const Want = struct {
    ctx: *anyopaque,
    /// The next point past `from` (0: none).
    next: *const fn (*anyopaque, usize) usize,
    /// Takes the finished snapshot.
    put: *const fn (*anyopaque, Snapshot) void,
};

/// Rows of floats in VRAM or on the host.
pub const Src = union(enum) {
    dev: struct { gpu: *Gpu, p: hal.DevPtr },
    host: []const f32,

    fn get(s: Src, out: []f32, at: usize) !void {
        switch (s) {
            .dev => |d| try d.gpu.get(out, d.p + at * 4),
            .host => |h| @memcpy(out, h[at..][0..out.len]),
        }
    }
};

const Point = struct { k: usize, snap: Snapshot }; // k: tokens into the chunk (1..n)

/// One chunk's points.
pub const Chunk = struct {
    gpa: std.mem.Allocator,
    points: std.ArrayList(Point) = .empty,

    /// The points of tokens p0..p0+n, short of `end` (the caller saves that one itself). One
    /// there is no memory for is left out: the prompt is still read.
    pub fn begin(gpa: std.mem.Allocator, st: *const State, p0: usize, n: usize, end: usize) Chunk {
        var x: Chunk = .{ .gpa = gpa };
        const w = st.pf_want orelse return x;
        var at = w.next(w.ctx, p0);
        while (at > p0 and at <= p0 + n and at < end) : (at = w.next(w.ctx, at)) {
            x.points.ensureUnusedCapacity(gpa, 1) catch break;
            x.points.appendAssumeCapacity(.{ .k = at - p0, .snap = Snapshot.init(gpa, st) catch break });
        }
        return x;
    }

    pub fn deinit(x: *Chunk) void {
        for (x.points.items) |*p| p.snap.deinit();
        x.points.deinit(x.gpa);
    }

    /// Dev.gdnRun over the chunk, the state copied out at each point.
    pub fn gdnRun(x: *Chunk, d: *Dev, c: anytype, li: usize, gs: anytype, n: usize, raw: hal.DevPtr, z: hal.DevPtr, a: hal.DevPtr, b: hal.DevPtr, o: hal.DevPtr, qkv: hal.DevPtr) !void {
        const vd = c.num_v_heads * c.v_head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        const nv = c.num_v_heads;
        var at: usize = 0;
        for (0..x.points.items.len + 1) |i| {
            const p: ?*Point = if (i < x.points.items.len) &x.points.items[i] else null;
            const to = if (p) |q| q.k else n;
            if (to > at) try d.gdnRun(c, li, gs, to - at, raw + at * cd * 4, z + at * vd * 4, a + at * nv * 4, b + at * nv * 4, o + at * vd * 4, qkv);
            at = to;
            if (p) |q| {
                const l = &q.snap.layers[li];
                try d.gpu.get(l.gdn_s, d.gdn[li].?.s);
                try d.gpu.get(l.gdn_hist, d.gdn[li].?.hist);
            }
        }
    }

    /// Layer li's PLE ring as the chunk found it, for points nearer than the ring is long.
    pub fn pleBefore(x: *Chunk, li: usize, ring: Src, frames: usize) !void {
        for (x.points.items) |*p| if (p.k < frames) try ring.get(p.snap.layers[li].ple_ring, 0);
    }

    /// Its ring and token history at each point: `rows` are the chunk's ring rows [n][w],
    /// `before` and `next0` the history and the ring's next slot before it.
    pub fn pleAfter(x: *Chunk, li: usize, before: []const u32, tokens: []const u32, next0: usize, rows: Src, frames: usize, w: usize) !void {
        for (x.points.items) |*p| {
            const l = &p.snap.layers[li];
            var h: [ple.max_hist]u32 = undefined;
            @memcpy(l.ple_hist, ple.histAt(before, tokens, p.k, &h));
            l.ple_next = (next0 + p.k) % frames;
            var t = p.k -| frames;
            while (t < p.k) {
                const slot = (next0 + t) % frames;
                const m = @min(p.k - t, frames - slot);
                try rows.get(l.ple_ring[slot * w ..][0 .. m * w], t * w);
                t += m;
            }
        }
    }

    /// The chunk is done and st holds its rows: each point's K/V, then to who wanted it.
    pub fn finish(x: *Chunk, st: *State, p0: usize, group: usize) void {
        for (x.points.items) |*p| {
            p.snap.closeAt(st, p0 + p.k, group) catch {
                p.snap.deinit();
                continue;
            };
            st.pf_want.?.put(st.pf_want.?.ctx, p.snap);
        }
        x.points.clearRetainingCapacity();
    }
};
