//! A short turn's routed experts without the ring (ZINC_PF_SHORT=1; a number: its most
//! tokens). At ~1K tokens the streamer moves most of every layer over PCIe (~12 GB a turn)
//! and takes the ring's VRAM from decode's cache. Here a layer is split once its routing is
//! known: experts the cache holds run where they lie, the busiest of the rest go up, the CPU
//! runs the others meanwhile. The cache keeps its VRAM. Same rounding as the streamer beside a
//! CPU share (xpf.finish: the GPU's slots, then the CPU's sum). Notes: docs/33.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const moe = @import("moe.zig");
const xpf = @import("xpf.zig");
const xcost = @import("xpf_cost.zig");
const xcache = @import("xcache.zig");
const ttft = @import("ttft.zig");
const B = hal.Backend;
const Ptr = hal.DevPtr;

/// VRAM a short turn leaves free (xpf.lean): the rest of the controller's headroom is its own.
pub const keep: u64 = 64 << 20;
pub const most_up = 96; // experts uploaded a layer (xpf_cost.uploads picks how many)
const least_up = 8;
const piece = 6; // experts a copy: a staging buffer's
const max_e = 1024;
/// A staged copy's GB/s: one memcpy thread, not the link (12-23: 14-19 in serve's logs).
const staged_gbs: f64 = 16;

/// Tests: a turn's most tokens, whatever ZINC_PF_SHORT says (0: off).
pub var override: ?usize = null;
/// Routed experts run from the cache, uploaded and on the CPU (tests, ZINC_TTFT_PROF).
pub var counts: [3]u64 = .{ 0, 0, 0 };

/// Tokens a turn at most; 0: off.
pub fn limit() usize {
    if (override) |o| return o;
    const v = std.mem.span(libc.getenv("ZINC_PF_SHORT") orelse return 0);
    const n = std.fmt.parseInt(usize, v, 10) catch return 0;
    return if (n == 1) 1536 else n;
}

/// Upload slots for a turn that has yet to take `need` bytes besides (null: too little VRAM
/// for the path without the cache's).
pub fn slots(free: u64, need: u64, expert_bytes: usize) ?usize {
    const n = (free -| keep -| need) / expert_bytes;
    return if (n < least_up) null else @min(n, most_up);
}

pub const Short = struct {
    x: *xpf.XPf, // its kernels, work buffers, copy stream and stager; no ring
    xc: ?*xcache.XCache, // null: none, or its slots are laid out another way
    up: Ptr, // n_up experts, back to back
    n_up: usize,
    per: usize, // experts a copy
    xb: usize,
    gbs: f64,
    was: [3]u64,

    /// x made without a ring (lean), its work buffers for chunks of n. Null: no kernels here.
    pub fn init(x: *xpf.XPf, xc: ?*xcache.XCache, n: usize, n_up: usize) !?Short {
        errdefer x.release();
        if (!try x.slotKernels()) return null;
        if (x.xq == 0 or x.cap != n) x.narrow(n);
        if (!try x.beginMode(n, false)) return null;
        var xb: usize = 0;
        for (x.per) |p| xb += p;
        const per = @min(x.pe, @max(piece, (n_up + x.want_r - 1) / @max(1, x.want_r)));
        const nu = if (x.copy == null) 0 else @min(n_up, per * x.want_r);
        return .{ .x = x, .xc = xc, .up = if (nu > 0) try B.allocFor(.prefill, nu * xb) else 0, .n_up = nu, .per = per, .xb = xb, .gbs = if (x.stager != null) @min(staged_gbs, x.cost.copy_gbs) else x.cost.copy_gbs, .was = counts };
    }

    pub fn deinit(s: *Short, layers: usize) void {
        s.x.release(); // (syncs the streams that read and write `up`)
        if (s.up != 0) B.free(s.up);
        if (ttft.on()) std.debug.print("prefill: short turn, experts a layer: {d} from the cache, {d} uploaded (of {d} slots), {d} on the CPU\n", .{ (counts[0] - s.was[0]) / layers, (counts[1] - s.was[1]) / layers, s.n_up, (counts[2] - s.was[2]) / layers });
    }

    pub fn has(s: *const Short, li: usize) bool {
        return s.x.has(li) or s.resident(li);
    }

    fn resident(s: *const Short, li: usize) bool {
        const c = s.xc orelse return false;
        return c.resident(li) and s.x.hasRes(li);
    }

    /// A chunk begins: the CPU's rate from the last one's shares.
    pub fn begin(s: *Short) !void {
        s.x.settle();
        try s.x.gpu.segEnd();
        if (s.n_up > 0) try B.recordEvent(s.x.ev_free[0], s.x.gpu.stream);
    }

    /// y (device) = layer li's routed experts for the n tokens of xd, routed in b. cpu.run(ids)
    /// gives the host's sum over the slots of those experts.
    pub fn run(s: *Short, li: usize, b: *const moe.Batch, n: usize, xd: Ptr, y: Ptr, cpu: anytype) !void {
        const x = s.x;
        const res = s.resident(li);
        var held: [max_e]u16 = undefined;
        var at: [max_e]u32 = undefined;
        var miss: [max_e]u16 = undefined;
        var nh: usize = 0;
        var nm: usize = 0;
        var hs: usize = 0; // the held ones' slots
        for (0..x.E) |e| {
            const cnt = b.start[e + 1] - b.start[e];
            if (cnt == 0) continue;
            if (if (res) @as(u32, @intCast(e)) else if (s.xc) |xc| xc.peek(li, e) else null) |sl| {
                held[nh] = @intCast(e);
                at[nh] = sl;
                nh += 1;
                hs += cnt;
            } else {
                miss[nm] = @intCast(e);
                nm += 1;
            }
        }
        std.mem.sort(u16, miss[0..nm], b.start, busier);
        const nu = xcost.uploads(x.rates(), x.shape(), b.start, miss[0..nm], hs, s.n_up, s.gbs, x.stager != null);
        const rest = miss[nu..nm]; // the CPU's
        // tables for every group at once: the cache's, then the copies
        var place: [most_up]u32 = undefined;
        var gs: [1 + most_up]xpf.XPf.Group = undefined;
        gs[0] = if (s.xc) |xc| .{ .base = if (res) xc.res[li] else xc.pool, .stride = if (res) xc.slot_bytes else xc.stride, .off = xc.off, .ids = held[0..nh], .at = at[0..nh] } else .{ .base = 0, .stride = 0, .off = @splat(0), .ids = &.{}, .at = &.{} };
        var ng: usize = 1;
        var i: usize = 0;
        while (i < nu) : (ng += 1) {
            const m = @min(s.per, nu - i);
            for (place[i..][0..m], 0..) |*p, j| p.* = @intCast(j);
            gs[ng] = .{ .base = s.up + i * s.xb, .stride = s.xb, .off = .{ 0, x.per[0], x.per[0] + x.per[1], x.per[0] + x.per[1] + x.per[2] }, .ids = miss[i..][0..m], .at = place[i..][0..m] };
            i += m;
        }
        if (nh > 0 and !res) try s.xc.?.waitFills();
        try x.openGroups(li, b, n, xd, gs[0..ng]);
        try x.runGroup(li, &gs[0]);
        var jobs: [1 + most_up]?u32 = undefined;
        for (gs[1..ng], jobs[1..ng], 0..) |*g, *j, k| j.* = try x.copyTo(li, g.ids, g.base, x.ev_free[0], x.ev_copied[k]);
        // copies in place queue their kernels now; a staged one's `done` is recorded late, and
        // waiting for it here would hold up the CPU's share
        const late = x.stager != null and rest.len > 0;
        if (!late) try s.kernels(li, gs[1..ng], jobs[1..ng]);
        var ys: []const f32 = &.{};
        if (rest.len > 0) {
            const t0 = Gpu.now();
            ys = cpu.run(rest);
            x.noteCpuOf(rest, b, @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e6);
        }
        if (late) try s.kernels(li, gs[1..ng], jobs[1..ng]);
        if (nu > 0) {
            try x.gpu.segEnd();
            try B.recordEvent(x.ev_free[0], x.gpu.stream);
        }
        if (rest.len > 0) try x.up(y, ys);
        try x.finish(n, y, rest.len > 0);
        for (&counts, [_]usize{ nh, nu, rest.len }) |*t, v| t.* += v;
        ttft.experts(nh + nu, nh + nm, nu * s.xb);
    }

    fn kernels(s: *Short, li: usize, gs: []const xpf.XPf.Group, jobs: []const ?u32) !void {
        for (gs, jobs, 0..) |*g, j, k| {
            try s.x.waitCopy(j, s.x.ev_copied[k]);
            try s.x.runGroup(li, g);
        }
    }
};

/// More slots first, then the lower id.
fn busier(start: []const u32, a: u16, b: u16) bool {
    const na = start[a + 1] - start[a];
    const nb = start[b + 1] - start[b];
    return if (na != nb) na > nb else a < b;
}

test "slots: none without room past the margin, at most a layer's" {
    const t = std.testing;
    try t.expectEqual(null, slots(keep + 100, 100, 10));
    try t.expectEqual(@as(?usize, 20), slots(keep + 300, 100, 10));
    try t.expectEqual(@as(?usize, most_up), slots(1 << 30, 100, 10));
}


test {
    _ = @import("pf_short_test.zig");
}
