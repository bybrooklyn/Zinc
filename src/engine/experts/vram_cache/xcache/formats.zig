//! Where each expert's parts lie in a slot, by number format.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const bpx = @import("../../loading/bpx.zig");
const xsizes = @import("../xsizes.zig");
const gpu_mix = @import("../../../hardware/nvidia/gpu_mix.zig");
const xcache = @import("../xcache.zig");
const NC = xcache.NC;
const Ptr = xcache.Ptr;
const XCache = xcache.XCache;
const id_shift = XCache.id_shift;
const wide_align = XCache.wide_align;
const Trellis = XCache.Trellis;

/// VRAM bytes of one cached expert, at most Q4 (the widest format the cache takes).
pub fn slotBytes(hidden: usize, inter: usize) usize {
    return slotBytesBits(hidden, inter, .{ 4, 4 });
}

/// slotBytes for gate_up and down formats of at most bits[0], bits[1].
pub fn slotBytesBits(hidden: usize, inter: usize, bits: [2]u8) usize {
    return offsets(hidden, inter, bits)[4];
}

/// Byte offsets in a slot: gate_up tiles, scales, down tiles, scales, end (16-aligned).
pub fn offsets(hidden: usize, inter: usize, bits: [2]u8) [5]usize {
    const a = std.mem.alignForward;
    const ng = hidden / bpx.xmat.G;
    const ni = inter / bpx.xmat.G;
    var o: [5]usize = undefined;
    o[0] = 0;
    o[1] = a(usize, 2 * inter / 8 * ng * @as(usize, bits[0]) * bpx.xmat.G, 16);
    o[2] = o[1] + a(usize, 2 * inter * ng * 2, 16);
    o[3] = o[2] + a(usize, hidden / 8 * ni * @as(usize, bits[1]) * bpx.xmat.G, 16);
    o[4] = o[3] + a(usize, hidden * ni * 2, 16);
    return o;
}

/// Whether a wide layer's halves are in the trellis formats of k_xz_tp_grp.
pub fn trellisOf(halves: anytype) Trellis {
    var seen = [2]bool{ false, false };
    for (halves) |m| {
        seen[@intFromBool(m.kind == .tcq3r or m.kind == .tcq4)] = true;
        if (seen[0] and seen[1]) return .some;
    }
    return if (seen[1]) .all else .none;
}

/// Layer bp's formats for the kernels that follow (before running any of its experts).
pub fn setLayer(x: *XCache, bp: bpx.Layer) void {
    x.layer_zp = bpx.zeroPoints(bp);
    x.kinds = .{ bp.gu[0].kind, bp.dn[0].kind };
    x.on_mix = bpx.onMix(bp);
    x.on_wide = bpx.isWide(bp);
    if (!x.on_mix) return;
    if (x.on_wide) x.zt = .{ trellisOf(bp.gu), trellisOf(bp.dn) };
    x.fm = @splat(x.kinds[0].gpuFmt());
    x.fd = @splat(x.kinds[1].gpuFmt());
    for (bp.gu) |g| if (g.kind != x.kinds[0]) { // two formats: class 0 tcq3r, 1 tcq4, both halves alike
        x.fm = .{ bpx.Kind.tcq3r.gpuFmt(), bpx.Kind.tcq4.gpuFmt() };
        x.fd = x.fm;
        break;
    };
}

/// The layers' formats, before the first slot is filled: a layer with tcq3r experts or a wide one needs this (and the
/// kernels it fetches: error.Unsupported without them). Nothing for the other files.
pub fn takeFormats(x: *XCache, layers: []const ?bpx.Layer) !void {
    var pair = false;
    var wide = false;
    for (layers) |ol| if (ol) |l| if (bpx.onMix(l) and bpx.cacheable(l)) {
        if (bpx.isWide(l)) wide = true else pair = true;
    };
    if (!pair and !wide) return;
    if (pair) try x.mixKernels();
    if (wide) {
        for (&x.kz, [_][*:0]const u8{ "k_xz_mv", "k_xz_mv_grp", "k_xz_tp_grp" }) |*k, name| k.* = try gpu_mix.wide(x.gpu, name) orelse return error.Unsupported;
        if (x.wide.len == 0) x.wide = try x.gpa.alloc(bool, x.layers);
        for (x.wide, 0..) |*v, li| v.* = if (layers[li]) |l| bpx.isWide(l) else false;
    }
    if (x.cls.len == 0) x.cls = try x.gpa.alloc(u8, x.layers * x.experts);
    for (0..x.layers) |li| for (0..x.experts) |e| {
        x.cls[li * x.experts + e] = if (layers[li]) |l| (if (bpx.isWide(l)) bpx.wideCode(l, e) else @as(u8, bpx.slotClass(l, e)) << 30 - id_shift) else 0;
    };
    // (a slot takes the largest expert: devstep sizes it so, by bpx.widest)
    if (wide and x.quota > 0) for (layers) |ol| if (ol) |l| if (bpx.cacheable(l)) for (l.gu, l.dn) |g, d| {
        if (expertBytes(x.hidden, x.inter, g.kind, d.kind) > x.slot_bytes) return error.Unsupported;
    };
    try x.multiSizes(layers);
}

pub fn mixKernels(x: *XCache) !void {
    for (&x.km, [_][*:0]const u8{ "k_xm_mv", "k_xm_mv_grp" }) |*k, name| k.* = try gpu_mix.func(x.gpu, name) orelse return error.Unsupported;
}

/// takeFormats for a model's layers (anything with moe.bp).
pub fn takeModel(x: *XCache, layers: anytype) !void {
    const bps = try x.gpa.alloc(?bpx.Layer, layers.len);
    defer x.gpa.free(bps);
    for (bps, layers) |*b, *l| b.* = l.moe.bp;
    return x.takeFormats(bps);
}

/// Slots of several sizes where the cached layers are row trellises of both, or some layer is wide; else one size
/// stays (also beside 8-bit experts).
pub fn multiSizes(x: *XCache, layers: []const ?bpx.Layer) !void {
    if (x.two != null or xcache.one_size or x.region.fixed or x.s.o.policy != .lfu) return;
    var by_bits = false;
    for (layers) |ol| if (ol) |l| if (bpx.cacheable(l) and bpx.isWide(l)) {
        by_bits = true;
    };
    var sizes: [NC]usize = undefined; // the experts' bytes, ascending
    var n: usize = 0;
    for (layers) |ol| if (ol) |l| if (bpx.cacheable(l)) for (l.gu, l.dn) |g, d| {
        if (!by_bits and (!g.kind.rowTrellis() or !d.kind.rowTrellis())) return;
        const b = expertBytes(x.hidden, x.inter, g.kind, d.kind);
        var at: usize = 0;
        while (at < n and sizes[at] < b) at += 1;
        if (at < n and sizes[at] == b) continue;
        if (n == NC) return;
        std.mem.copyBackwards(usize, sizes[at + 1 .. n + 1], sizes[at..n]);
        sizes[at] = b;
        n += 1;
    };
    if (by_bits and x.region.maxSlabs() < n) return; // (a size without a slab would have no slot at all)
    const sh = xsizes.Shape.of(sizes[0..n], x.region.slab) orelse return;
    const q = try x.gpa.alloc(usize, x.layers);
    defer x.gpa.free(q);
    x.two = two: {
        const cls = try x.gpa.alloc(u8, x.layers * x.experts);
        errdefer x.gpa.free(cls);
        @memset(cls, 0);
        const slabs = try x.gpa.alloc(u8, x.region.maxSlabs());
        errdefer x.gpa.free(slabs);
        @memset(slabs, 0);
        const room = try x.gpa.alloc(usize, x.layers);
        for (room, 0..) |*r, l| r.* = x.s.base[l + 1] - x.s.base[l];
        for (layers, 0..) |ol, li| if (ol) |l| if (bpx.cacheable(l)) for (l.gu, l.dn, 0..) |g, d, e| {
            const b = expertBytes(x.hidden, x.inter, g.kind, d.kind);
            cls[li * x.experts + e] = @intCast(std.mem.indexOfScalar(usize, sh.bytes[0..sh.n], b).?);
        };
        break :two .{ .sh = sh, .by_bits = by_bits, .cls = cls, .slabs = slabs, .room = room };
    };
    x.s.cls = x.two.?.cls;
    @memcpy(q, x.two.?.room);
    try x.setQuotas(q, x.quota);
}

/// Where slot sl of the pool starts, and the bytes from one slot number to the next.
pub fn slotAddr(x: *const XCache, sl: usize) Ptr {
    return x.pool + @as(usize, x.phys[sl]) * x.poolStride();
}

pub fn poolStride(x: *const XCache) usize {
    return if (x.two) |w| w.sh.unit else x.stride;
}

/// The layout (gate_up tiles, scales, down tiles, scales, end) of (li, e)'s slot: its own widths where slots are
/// sized or the layer is wide, else the widest's.
pub fn slotOff(x: *const XCache, li: usize, e: usize, bp: bpx.Layer) [5]usize {
    if (x.two == null and !x.isWideLayer(li)) return .{ x.off[0], x.off[1], x.off[2], x.off[3], x.slot_bytes };
    return offsets(x.hidden, x.inter, .{ bp.gu[e].kind.bits(), bp.dn[e].kind.bits() });
}

/// slotOff for the layer set last, uniform, in the pool or (one size) resident.
pub fn layerOff(x: *const XCache, pool_: Ptr) [4]usize {
    if (x.two == null or pool_ != x.pool) return x.off;
    return offsets(x.hidden, x.inter, .{ x.kinds[0].bits(), x.kinds[1].bits() })[0..4].*;
}

/// The number the kernels' tables name (li, e)'s slot sl by: its place in the pool, with its class.
pub fn slotId(x: *const XCache, li: usize, e: usize, sl: u32) u32 {
    return x.idAt(li * x.experts + e, sl);
}

/// slotId for expert i = li * experts + e (the routing maps).
pub fn idAt(x: *const XCache, i: usize, sl: u32) u32 {
    return x.phys[sl] | if (x.cls.len > 0) @as(u32, x.cls[i]) << id_shift else 0;
}

/// The slots an average layer has: more than quota with two sizes.
pub fn slotsALayer(x: *const XCache) usize {
    var on: usize = 0;
    for (0..x.layers) |l| on += @intFromBool(x.s.base[l + 1] > x.s.base[l]);
    return if (on == 0) 0 else x.s.total() / on;
}

/// The classes of the experts of the resident layer at pool_, for tables that name experts; 0 for the slots' pool
/// (their numbers carry the class) and for uniform layers.
pub fn residentClasses(x: *const XCache, pool_: Ptr) Ptr {
    if (pool_ == x.pool or x.rcls.len == 0) return 0;
    for (x.res, x.rcls) |p, c| if (p == pool_) return c;
    return 0;
}

/// Resident layer li's classes in VRAM, made once: a layer of two formats only.
pub fn residentReady(x: *XCache, li: usize) !void {
    if (x.cls.len == 0 or x.isWideLayer(li)) return;
    const c = x.cls[li * x.experts ..][0..x.experts];
    if (std.mem.allEqual(u8, c, 0)) return;
    if (x.rcls.len == 0) {
        x.rcls = try x.gpa.alloc(Ptr, x.layers);
        @memset(x.rcls, 0);
    }
    if (x.rcls[li] != 0) return;
    const p = try x.gpu.allocFor(.scratch, (x.experts + 3) / 4);
    errdefer x.gpu.freeDev(p);
    const one = try x.gpa.alloc(u8, c.len);
    defer x.gpa.free(one);
    for (one, c) |*d, v| d.* = @intFromBool(v != 0); // (matvec_mix.cu's: 0 or 1)
    try hal.Backend.upload(p, one, x.gpu.stream);
    try hal.Backend.syncStream(x.gpu.stream);
    x.rcls[li] = p;
}

pub fn isWideLayer(x: *const XCache, li: usize) bool {
    return li < x.wide.len and x.wide[li];
}

/// VRAM layer li takes resident, as this cache makes it.
pub fn residentSize(x: *const XCache, li: usize, bp: bpx.Layer) u64 {
    return if (x.isWideLayer(li)) residentBytes(x.hidden, x.inter, x.bits, bp) else x.experts * x.slot_bytes;
}

/// The map of the packed resident layer at pool_ (tables name experts), 0: pool_ is no such layer.
pub fn residentMap(x: *const XCache, pool_: Ptr) Ptr {
    if (pool_ == x.pool or x.rmap.len == 0) return 0;
    for (x.res, x.rmap) |p, m| if (p == pool_) return m;
    return 0;
}

/// Bytes of one expert with both halves at its own width: what a packed resident layer takes for it.
pub fn expertBytes(hidden: usize, inter: usize, g: bpx.Kind, d: bpx.Kind) usize {
    return offsets(hidden, inter, .{ g.bits(), d.bits() })[4];
}

/// VRAM a resident layer of bp takes: a wide one packed, another every expert at the slot of `bits`.
pub fn residentBytes(hidden: usize, inter: usize, bits: [2]u8, bp: bpx.Layer) u64 {
    if (!bpx.isWide(bp)) return slotBytesBits(hidden, inter, bits) * bp.gu.len;
    var n: u64 = 0;
    for (bp.gu, bp.dn) |g, d| n += std.mem.alignForward(usize, expertBytes(hidden, inter, g.kind, d.kind), wide_align);
    return n;
}

/// The bytes an expert costs on average, for VRAM plans: the slot's, or less in a model with wide layers.
pub fn planBytes(hidden: usize, inter: usize, model: anytype) usize {
    const slot = slotBytesBits(hidden, inter, bpx.widest(model));
    var wide = false;
    var sum: u64 = 0;
    var n: u64 = 0;
    for (model.layers) |*l| if (l.moe.bp) |bp| if (bpx.cacheable(bp)) {
        wide = wide or bpx.isWide(bp);
        for (bp.gu, bp.dn) |g, d| sum += expertBytes(hidden, inter, g.kind, d.kind);
        n += bp.gu.len;
    };
    return if (!wide or n == 0) slot else @intCast((sum + n - 1) / n);
}
