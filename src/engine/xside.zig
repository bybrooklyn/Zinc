//! UNFINISHED, never compiled, used by nothing: to be built on xown.zig (slots of captain/macfast-1225) instead of single file ranges.
//! A Mac without room for every expert (16 GB): the busy ones, which stay in memory anyway
//! (xpaged.zig's tier), run on the GPU where the file is mapped, the others at the same time on the
//! CPU, and one kernel adds up both in the routing's order: the CPU's bits. Metal has to know what
//! memory a kernel reads before it runs, and wires whole buffers, so each busy expert is a few
//! buffers of its own in a residency set, and the kernel gets their addresses. The CPU routes, which
//! is one wait a layer. ZINC_XHOT=0: off, the CPU runs them all (xshared.zig).
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const M = @import("../gpu/metal.zig").Backend;
const B = hal.Backend;
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const State = @import("state.zig").State;
const bpx = @import("bpx.zig");
const moe = @import("moe.zig");
const prefetch = @import("prefetch.zig");
const xtier = @import("xtier.zig");
const xwrap = @import("xwrap.zig");
const XRot = @import("xrot.zig").XRot;
const Ptr = hal.DevPtr;

/// Experts that may come in before one step: their pages are in memory, but Metal maps them on the
/// step's time.
const in_a_step = 12;
const pieces = 4; // prefetch.ranges: gate_up's tiles and scales, down's tiles and scales

const Slot = struct {
    buf: [pieces]?*anyopaque = @splat(null),
    at: [pieces]u64 = @splat(0), // the GPU's addresses; [0] = 0: not here
};

pub const Hot = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    layers: []const bpx.Layer,
    slots: []Slot, // [layer * experts + e]
    formats: [2]u32, // gate_up's and down's bits, the same in every layer
    experts: usize,
    hidden: usize,
    inter: usize,
    k: usize,
    most: u64, // bytes the GPU may hold of them
    bytes: u64 = 0, // it holds
    n: usize = 0,
    on: bool = false, // the set is with the stream (false between requests: macOS may take the pages)
    mem: [mem_n]Ptr = @splat(0),
    f: struct { quant: hal.Func, mx: hal.Func, act: hal.Func, sum: hal.Func },
    rot: ?*XRot = null,
    ev: [3]hal.Event = @splat(null),
    hits: u64 = 0, // experts run here, and by the CPU
    misses: u64 = 0,

    // the step's own memory: what the CPU writes, then the kernels' scratch
    const mem_n = 11;
    const Mem = enum { at_gu, at_dn, count, order, weights, rows, xq, xs, gu, aq, as };
    // (yk, the GPU's rows, after them)

    fn p(h: *const Hot, m: Mem) Ptr {
        return h.mem[@backingInt(m)];
    }

    /// Null: not here (no residency sets, other formats, too many experts a token), so the CPU runs them.
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, layers: []const bpx.Layer, hidden: usize, inter: usize, top_k: usize, most: u64) !?*Hot {
        if (layers.len == 0 or layers[0].gu.len == 0 or top_k > xwrap.max_k or most == 0) return null;
        const fg = xwrap.format(&layers[0].gu[0]) orelse return null;
        const fd = xwrap.format(&layers[0].dn[0]) orelse return null;
        const rotated = layers[0].rot != null;
        for (layers) |l| {
            if ((l.rot != null) != rotated or l.gu.len != layers[0].gu.len) return null;
            for (l.gu, l.dn) |*g, *d| {
                if (g.kind != layers[0].gu[0].kind or d.kind != layers[0].dn[0].kind) return null;
                if (g.rows != 2 * inter or g.cols != hidden or d.rows != hidden or d.cols != inter) return null;
                if (@intFromPtr(g.data) % 16 != 0 or @intFromPtr(d.data) % 16 != 0 or @intFromPtr(g.scales) % 8 != 0 or @intFromPtr(d.scales) % 8 != 0) return null;
            }
        }
        const rot = if (rotated) try XRot.init(gpa, gpu, hidden, inter) orelse return null else null;
        errdefer if (rot) |r| r.deinit(gpa);
        const h = try gpa.create(Hot);
        errdefer gpa.destroy(h);
        const slots = try gpa.alloc(Slot, layers.len * layers[0].gu.len);
        errdefer gpa.free(slots);
        @memset(slots, .{});
        h.* = .{ .gpa = gpa, .gpu = gpu, .layers = layers, .slots = slots, .formats = .{ fg, fd }, .experts = layers[0].gu.len, .hidden = hidden, .inter = inter, .k = top_k, .most = most, .rot = rot, .f = .{
            .quant = try gpu.func("k_xe_quant"),
            .mx = try gpu.func("k_mx_at"),
            .act = try gpu.func("k_xe_act"),
            .sum = try gpu.func("k_xe_sum"),
        } };
        errdefer h.dropMem();
        // (floats or words; the rows hold the GPU's and the CPU's, k each)
        const sizes = [mem_n]usize{ 4 * top_k, 4 * top_k, 1, 1 + top_k, top_k, 2 * top_k * hidden, hidden / 4, hidden / 64, top_k * 2 * inter, top_k * inter / 4, top_k * inter / 64 };
        for (&h.mem, sizes) |*m, n| m.* = try gpu.allocFor(.scratch, n);
        for (&h.ev) |*e| e.* = B.createEvent() orelse return error.NoEvent;
        if (!M.hotStart(gpu.stream)) {
            h.dropMem();
            if (rot) |r| r.deinit(gpa);
            gpa.free(slots);
            gpa.destroy(h);
            return null;
        }
        h.on = true;
        return h;
    }

    fn dropMem(h: *Hot) void {
        for (&h.mem) |*m| {
            if (m.* != 0) h.gpu.freeDev(m.*);
            m.* = 0;
        }
        for (&h.ev) |*e| {
            if (e.* != null) B.destroyEvent(e.*);
            e.* = null;
        }
    }

    pub fn deinit(h: *Hot) void {
        h.release();
        h.dropMem();
        if (h.rot) |r| r.deinit(h.gpa);
        h.gpa.free(h.slots);
        h.gpa.destroy(h);
    }

    /// Between requests, on a pause, or when memory is short (Dev.dropXpf): macOS has the pages again.
    pub fn release(h: *Hot) void {
        if (!h.on) return;
        B.syncStream(h.gpu.stream) catch {}; // nothing reads them when they go
        for (h.slots, 0..) |*s, i| if (s.at[0] != 0) h.drop(i);
        M.hotStop();
        h.on = false;
    }

    /// Before a step, the stream idle: what the tier let go leaves, what it took in comes.
    pub fn settle(h: *Hot, t: *xtier.Tiers) void {
        if (!h.on) {
            if (!M.hotStart(h.gpu.stream)) return;
            h.on = true;
        }
        const most = @min(h.most, t.budget.load(.acquire));
        var changed = false;
        for (h.slots, 0..) |*s, i| if (s.at[0] != 0 and (!@atomicLoad(bool, &t.hot[i], .monotonic) or h.bytes > most)) {
            h.drop(i);
            changed = true;
        };
        var left: usize = in_a_step;
        for (h.slots, 0..) |*s, i| {
            if (left == 0) break;
            if (s.at[0] != 0 or !@atomicLoad(bool, &t.hot[i], .monotonic)) continue;
            // (its pages are not in memory before its first use: that one is the CPU's)
            if (t.paged) |pg| if (pg.unread[i].load(.monotonic)) continue;
            if (h.bytes + t.expert_bytes[i] > most) break;
            if (!h.add(i)) break;
            left -= 1;
            changed = true;
        }
        if (changed) M.hotCommit();
    }

    fn add(h: *Hot, i: usize) bool {
        const s = &h.slots[i];
        var rs: [pieces][]const u8 = undefined;
        _ = prefetch.ranges(h.layers[i / h.experts], &.{@intCast(i % h.experts)}, &rs);
        for (rs, &s.buf, &s.at) |r, *b, *at| {
            const x = M.hotAdd(r) orelse {
                for (&s.buf) |*o| if (o.*) |x| M.hotDrop(x);
                s.* = .{};
                return false;
            };
            b.* = x.buf;
            at.* = x.at;
        }
        for (rs) |r| h.bytes += r.len;
        h.n += 1;
        return true;
    }

    fn drop(h: *Hot, i: usize) void {
        const s = &h.slots[i];
        for (s.buf) |b| M.hotDrop(b.?);
        s.* = .{};
        var rs: [pieces][]const u8 = undefined;
        _ = prefetch.ranges(h.layers[i / h.experts], &.{@intCast(i % h.experts)}, &rs);
        for (rs) |r| h.bytes -= r.len;
        h.n -= 1;
    }

    /// d.y = layer li's routed experts of d.xl, and the shared expert queued (xshared.Host.run's
    /// contract).
    pub fn run(h: *Hot, d: *Dev, c: anytype, st: *State, li: usize, m: *const moe.Moe, scale_done: bool, ahead: anytype) !void {
        const gpu = d.gpu;
        const H = h.hidden;
        const bp = m.bp.?;
        const t0 = Gpu.now();
        try B.recordEvent(h.ev[0], gpu.stream);
        // sent before the wait: the shared expert, and the experts' input in 8 bits
        var xq = h.p(.xq);
        var xs = h.p(.xs);
        var px = d.xl;
        var nh: u32 = @intCast(H);
        if (h.rot) |r| {
            try r.x(px, bp.rot.?.gu_seed);
            xq, xs = .{ r.xq, r.xs };
        } else {
            var a = [_]?*anyopaque{ &px, &xq, &xs, &nh };
            try gpu.launch(h.f.quant, .{ @intCast((H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &a);
        }
        try d.shared(c, m, scale_done);
        try B.recordEvent(h.ev[1], gpu.stream);
        try B.syncEvent(h.ev[0]);
        gpu.trips += 1;
        const t1 = Gpu.now();
        st.step_prof.wait += t1 - t0;
        const x = words(f32, px, H + h.experts);
        const n = moe.routeSel(c, st, li, x[H..]);
        const sel = st.moe_sel[0..n];
        if (ahead) |a| a.handoff(li, x[0..H], null, sel);
        // whose each is, in the routing's order
        var mine: usize = 0;
        var ours: [xwrap.max_k]u32 = undefined;
        var theirs: [xwrap.max_k]u32 = undefined;
        var nt: usize = 0;
        const order = words(u32, h.p(.order), 1 + n);
        const gu_at = words(u64, h.p(.at_gu), 2 * h.k);
        const dn_at = words(u64, h.p(.at_dn), 2 * h.k);
        order[0] = @intCast(n);
        for (sel, order[1..]) |e, *o| {
            const s = &h.slots[li * h.experts + e];
            if (s.at[0] != 0) {
                gu_at[2 * mine ..][0..2].* = s.at[0..2].*;
                dn_at[2 * mine ..][0..2].* = s.at[2..4].*;
                o.* = @intCast(mine);
                ours[mine] = e;
                mine += 1;
            } else {
                theirs[nt] = e;
                o.* = 0x80000000 | @as(u32, @intCast(nt));
                nt += 1;
            }
        }
        words(u32, h.p(.count), 1)[0] = @intCast(mine);
        @memcpy(words(f32, h.p(.weights), n), st.moe_w[0..n]);
        if (mine > 0) {
            xtier.note(bp, ours[0..mine]); // (the CPU counts its own)
            try h.matrices(h.p(.at_gu), h.formats[0], xq, xs, 0, h.p(.gu), 2 * h.inter, H, mine);
            if (h.rot) |r| try r.act(h.p(.gu), h.p(.count), h.p(.aq), h.p(.as), h.inter, mine, bp.rot.?.dn_seed) else {
                var gu, var cnt, var aq, var as = .{ h.p(.gu), h.p(.count), h.p(.aq), h.p(.as) };
                var I: u32 = @intCast(h.inter);
                var a = [_]?*anyopaque{ &gu, &cnt, &aq, &as, &I };
                try gpu.launch(h.f.act, .{ @intCast((h.inter / 64 + 7) / 8), @intCast(mine), 1 }, .{ 256, 1, 1 }, 0, &a);
            }
            try h.matrices(h.p(.at_dn), h.formats[1], h.p(.aq), h.p(.as), h.inter, h.p(.rows), H, h.inter, mine);
            if (nt > 0) try B.recordEvent(h.ev[2], gpu.stream); // sent: the CPU's share takes as long
        }
        const cpu_rows = h.p(.rows) + h.k * H * 4;
        if (nt > 0) @memcpy(words(f32, cpu_rows, nt * H), moe.expertRows(c, st, m, x[0..H], theirs[0..nt]));
        if (ahead) |a| a.release();
        var yk = h.p(.rows);
        var yc = cpu_rows;
        var ord = h.p(.order);
        var w = h.p(.weights);
        var cnt = h.p(.count);
        var y = d.y;
        var a = [_]?*anyopaque{ &yk, &yc, &ord, &w, &cnt, &y, &nh };
        try gpu.launch(h.f.sum, .{ (nh + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &a);
        h.hits += mine;
        h.misses += nt;
        st.step_prof.moe += Gpu.now() - t1;
    }

    fn matrices(h: *Hot, table: Ptr, bits: u32, xq: Ptr, xs: Ptr, stride: usize, out: Ptr, rows: usize, cols: usize, n: usize) !void {
        var t, var c, var q, var s, var o = .{ table, h.p(.count), xq, xs, out };
        var st: u64 = stride;
        var r: u32 = @intCast(rows);
        var k: u32 = @intCast(cols);
        var f = bits;
        var a = [_]?*anyopaque{ &t, &c, &q, &s, &st, &o, &r, &k, &f };
        try h.gpu.launch(h.f.mx, .{ xwrap.groups(rows, cols), @intCast(n), 1 }, .{ 256, 1, 1 }, 0, &a);
    }
};

/// A buffer's contents: a device pointer is the CPU's address of it (metal_hal.c).
fn words(comptime T: type, at: Ptr, n: usize) []T {
    return @as([*]T, @ptrFromInt(at))[0..n];
}
