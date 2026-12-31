//! How many slots each layer gets.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const xshares = @import("../xshares.zig");
const xsizes = @import("../xsizes.zig");
const xcache = @import("../xcache.zig");
const NC = xcache.NC;
const Ptr = xcache.Ptr;
const XCache = xcache.XCache;

/// Whether held() points into a slot of the expert's own size (else the larger one's layout).
pub fn tight(x: *const XCache, li: usize) bool {
    return x.isWideLayer(li) or (!x.resident(li) and x.two != null);
}

/// Sizes by bits (wide layers): a slot may be wider than its expert's matrices, so it is not copied from.
pub fn mixedSlots(x: *const XCache) bool {
    return if (x.two) |w| w.by_bits else false;
}

/// Share of a layer's experts resident in the cache (resident: 1; else landed
/// slots / experts): what the streamer can reuse, not the slot quota. The
/// prefill cost model (xpf.zig heldShare) credits exactly this.
pub fn heldShare(x: *const XCache, li: usize) f32 {
    if (x.resident(li)) return 1;
    if (x.mixedSlots()) return 0;
    return @floatCast(@as(f64, @floatFromInt(x.s.heldCount(li))) / @as(f64, @floatFromInt(x.experts)));
}

/// The main stream waits for fills still uploading on the fill stream (D3), as the
/// decode step's first pool reader does: for a reader outside it (prefill's streamer).
pub fn waitFills(x: *XCache) !void {
    return x.fillsReady();
}

/// VRAM the slots and resident layers hold.
pub fn heldBytes(x: *const XCache) u64 {
    var n: u64 = x.region.bytes();
    for (x.res, 0..) |p, li| if (p != 0) {
        n += if (x.isWideLayer(li)) x.rlen[li] else x.experts * x.slot_bytes;
    };
    return n;
}

/// Between steps (no fill pending): the first `nres` layers hold no slots, the others
/// `quota` each on average, shared out as `rebalance` left them. Slabs are mapped before and unmapped after; an entry kept from a slab
/// that goes moves down first (a copy in VRAM). A refused map changes nothing.
pub fn setQuota(x: *XCache, nres: usize, quota: usize) !void {
    const q = try x.gpa.alloc(usize, x.layers);
    defer x.gpa.free(q);
    if (x.share.len > 0) {
        xshares.scaled(x.share, nres, @min(quota, x.experts), x.experts, q);
    } else for (q, 0..) |*v, l| v.* = if (l < nres) 0 else @min(quota, x.experts);
    try x.setQuotas(q, quota);
}

/// A region that cannot shrink (Vulkan), made anew at `bytes` with `quota` slots a layer past
/// `nres`: every slot's expert is given up, and the rest of the memory goes back. Refused: none.
pub fn rebuild(x: *XCache, nres: usize, bytes: usize, quota: usize) !void {
    try x.setQuota(nres, 0); // fills done, every entry out
    try hal.Backend.syncStream(x.gpu.stream);
    if (x.fstream != null) try hal.Backend.syncStream(x.fstream);
    x.gpu.dropGraphs(); // (they hold the old address)
    x.pool = 0;
    try x.region.rebuild(bytes);
    x.pool = x.region.base;
    try x.setQuota(nres, quota);
}

/// setQuota with each layer's own quota (xshares); `quota` is the nominal one a layer.
pub fn setQuotas(x: *XCache, q: []const usize, quota: usize) !void {
    if (x.two != null) return x.setTwo(q, quota);
    hal.Backend.settle(); // (a round's pending layer counts against the slots it was routed with)
    x.moves +%= 1;
    try x.finishFills();
    try x.fillsReady(); // the copy loop reads and writes pool slots fills may still hold (D3)
    var total: usize = 0;
    for (q) |v| total += @min(v, x.experts);
    const r = &x.region;
    const slabs = if (r.fixed) r.mapped else std.math.divCeil(usize, total * x.stride, r.slab) catch unreachable;
    if (r.fixed and total * x.stride > r.bytes()) return error.Fixed;
    if (slabs > r.mapped) try r.resize(slabs);
    const cap = if (r.fixed) r.bytes() / x.stride else slabs * r.slab / x.stride;
    const phys = try x.gpa.alloc(u32, total);
    var phys_owned = true; // until installed below (errdefer frees the rest)
    errdefer if (phys_owned) x.gpa.free(phys);
    var taken = try std.DynamicBitSetUnmanaged.initEmpty(x.gpa, @max(cap, 1));
    defer taken.deinit(x.gpa);
    x.n_staged = 0;
    const from = try x.s.resize(x.gpa, q);
    defer x.gpa.free(from);
    const none = std.math.maxInt(u32);
    for (from, phys) |f, *p| {
        p.* = none;
        if (f >= 0 and x.phys[@intCast(f)] < cap) {
            p.* = x.phys[@intCast(f)];
            taken.set(p.*);
        }
    }
    // s has the new layout now: phys is installed before any return below, so the
    // two never disagree. A failed copy evicts its entry (and later moved ones,
    // their copies skipped); the slabs stay mapped for the caller to retry.
    var next: u32 = 0;
    var moved: usize = 0;
    var failed: ?anyerror = null;
    for (from, phys, 0..) |f, *p, sl| if (p.* == none) {
        while (taken.isSet(next)) next += 1;
        taken.set(next);
        if (f >= 0) {
            if (failed != null) {
                x.s.evict(sl);
            } else if (xcache.fail_copy != null and xcache.fail_copy.? == moved) {
                failed = error.GpuTransferFailed;
                x.s.evict(sl);
            } else {
                hal.Backend.copy(x.pool + next * x.stride, x.pool + x.phys[@intCast(f)] * x.stride, x.slot_bytes, x.gpu.stream) catch |e| {
                    failed = e;
                    x.s.evict(sl);
                };
            }
            moved += 1;
        }
        p.* = next;
    };
    x.gpa.free(x.phys);
    x.phys = phys;
    phys_owned = false;
    x.quota = quota;
    if (failed) |e| return e;
    if (slabs < r.mapped) {
        hal.Backend.syncStream(x.gpu.stream) catch |e| return e; // slots and phys agree; slabs stay mapped
        try r.resize(slabs);
    }
}

/// setQuotas with slots of several sizes: the slabs that q's slots of the largest size would take, split by use.
pub fn setTwo(x: *XCache, q: []const usize, quota: usize) !void {
    const w = &x.two.?;
    hal.Backend.settle();
    x.moves +%= 1;
    try x.finishFills();
    try x.fillsReady();
    var arena = std.heap.ArenaAllocator.init(x.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const r = &x.region;
    var total: usize = 0;
    const on = try a.alloc(bool, x.layers);
    for (q, on) |v, *o| {
        total += @min(v, x.experts);
        o.* = v > 0;
    }
    const slabs = @min(r.maxSlabs(), std.math.divCeil(usize, total * x.stride, r.slab) catch unreachable);
    const sp = try xsizes.split(a, &x.s, w.sh, slabs, on, xshares.floor);
    if (slabs > r.mapped) try r.resize(slabs);
    var n: usize = 0;
    for (0..w.sh.n) |c| for (sp.q[c]) |v| {
        n += v;
    };
    const class_of = try a.alloc(u8, n);
    const num = try a.alloc(?u32, n);
    const phys = try x.gpa.alloc(u32, n);
    var phys_owned = true; // until installed below, as in setQuotas
    errdefer if (phys_owned) x.gpa.free(phys);
    var quotas: [NC][]const usize = undefined;
    for (&quotas, sp.q) |*d, v| d.* = v;
    const from = try x.s.resizeN(x.gpa, quotas[0..w.sh.n]);
    defer x.gpa.free(from);
    // from here on s has the new layout: nothing returns before phys agrees with it
    for (0..x.layers) |l| for (0..w.sh.n) |c| {
        const g = x.s.range(l, @intCast(c));
        @memset(class_of[g[0]..g[1]], @intCast(c));
    };
    for (from, num) |f, *v| v.* = if (f >= 0) x.phys[@intCast(f)] else null;
    x.n_staged = 0;
    var failed: ?anyerror = null;
    if (xsizes.place(a, w.sh, r.slab, w.slabs[0..slabs], sp.slabs, class_of, num, phys)) |pl| {
        for (pl.lost) |sl| x.s.evict(sl);
        for (pl.moves, 0..) |m, i| {
            if (failed == null and xcache.fail_copy != null and xcache.fail_copy.? == i) failed = error.GpuTransferFailed;
            if (failed == null) hal.Backend.copy(x.pool + @as(usize, m.to) * w.sh.unit, x.pool + @as(usize, m.from) * w.sh.unit, w.sh.bytes[class_of[m.slot]], x.gpu.stream) catch |e| {
                failed = e;
            };
            if (failed != null) x.s.evict(m.slot); // (as setQuotas: this entry and the later ones)
        }
    } else |e| { // no memory for the plan: every entry given up, the slots in slab order
        failed = e;
        for (0..n) |sl| x.s.evict(sl);
        var s_at: usize = 0;
        for (sp.slabs, 0..) |k, c| {
            @memset(w.slabs[s_at..][0..k], @intCast(c));
            s_at += k;
        }
        var at: [NC][2]usize = @splat(.{ 0, 0 });
        for (phys, class_of) |*p, c| {
            const f = &at[c];
            while (w.slabs[f[0]] != c or f[1] == w.sh.per[c]) f.* = .{ f[0] + 1, 0 };
            p.* = w.sh.number(r.slab, f[0], f[1], c);
            f[1] += 1;
        }
    }
    x.gpa.free(x.phys);
    x.phys = phys;
    phys_owned = false;
    x.quota = quota;
    @memcpy(w.room, q);
    if (failed) |e| return e;
    if (slabs < r.mapped) {
        try hal.Backend.syncStream(x.gpu.stream);
        try r.resize(slabs);
    }
}

/// Every o.rebal tokens (and once the last session's counts are read): with several sizes, the slabs and slots by the
/// counts now, if that holds 2 % more of the uses.
pub fn rebalanceTwo(x: *XCache) !void {
    const w = if (x.two) |*w| w else return;
    var arena = std.heap.ArenaAllocator.init(x.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const on = try a.alloc(bool, x.layers);
    const q = try a.dupe(usize, w.room);
    var now: [NC][]usize = undefined;
    for (&now) |*v| v.* = try a.alloc(usize, x.layers);
    for (q, on, 0..) |v, *o, l| {
        o.* = v > 0;
        for (0..NC) |c| {
            const g = x.s.range(l, @intCast(c));
            now[c][l] = g[1] - g[0];
        }
    }
    const sp = try xsizes.split(a, &x.s, w.sh, x.region.mapped, on, xshares.floor);
    if (try xsizes.worth(a, &x.s, sp.q) > 1.02 * try xsizes.worth(a, &x.s, now)) try x.setQuotas(q, x.quota);
}

/// Publish a filled layer (every expert at p + e * slot_bytes), or take one back (p = 0;
/// the caller frees it once the GPU is done with it).
pub fn setResident(x: *XCache, li: usize, p: Ptr) !void {
    hal.Backend.settle();
    x.moves +%= 1;
    if (x.res.len == 0) {
        x.res = try x.gpa.alloc(Ptr, x.layers);
        @memset(x.res, 0);
    }
    if (p != 0) try x.residentReady(li);
    x.res[li] = p;
}

/// Every o.rebal tokens: shift slots toward hotter layers with hysteresis (xshares), same total.
pub fn rebalance(x: *XCache) void {
    const rb = x.s.o.rebal;
    if (rb == 0 or x.s.token < rb or x.s.token % rb != 0 or x.s.n_pending != 0) return; // (setQuotas waits for flying fills)
    if (x.two != null) return x.rebalanceTwo() catch {};
    const q = x.gpa.alloc(usize, x.layers) catch return;
    const moved = xshares.sharesHyst(x.gpa, &x.s, xshares.floor, xshares.margin, 0, q) catch 0;
    if (moved < xshares.min_moves) return x.gpa.free(q);
    x.setQuotas(q, x.quota) catch {};
    x.gpa.free(x.share);
    x.share = q; // (setQuota goes on from here)
}
