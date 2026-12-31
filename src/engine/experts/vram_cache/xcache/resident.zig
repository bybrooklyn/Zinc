//! Experts that stay on the card for good.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const bpx = @import("../../loading/bpx.zig");
const xhost = @import("../../loading/file/xhost.zig");
pub const mem = @import("../../../memory_planner/mem.zig");
const xcache = @import("../xcache.zig");
const Ptr = xcache.Ptr;
const XCache = xcache.XCache;
const id_shift = XCache.id_shift;
const id_mask = XCache.id_mask;
const wide_align = XCache.wide_align;
pub const offsets = XCache.offsets;
pub const expertBytes = XCache.expertBytes;
const Piece = XCache.Piece;
pub const stageAt = XCache.stageAt;

/// Page-lock the RAM the layers' experts lie in, once, so fills copy from it as they are
/// (four uploads a slot) instead of through the pinned rowbuf. Any reason it cannot be
/// done keeps the staging path; ZINC_NO_XREG=1 keeps it too.
pub fn registerExperts(x: *XCache, bps: []const ?bpx.Layer) void {
    x.hreg_again = false;
    if (x.hreg != null or hal.metal or hal.vulkan() or hal.hip or debug_env.noXreg()) return;
    var spans: [2]std.ArrayList([]const u8) = @splat(.empty); // the cache's layers, others between them
    defer for (&spans) |*s| s.deinit(x.gpa);
    for (bps) |ob| {
        const bp = ob orelse continue;
        const to = &spans[@intFromBool(!bpx.cacheable(bp))];
        for ([_][]const bpx.XMat{ bp.gu, bp.dn }) |ms| for (ms) |*m| {
            const tb = m.n_row_tiles * m.n_groups * m.kind.tileBytes();
            const sb = m.rows * m.n_groups * 2;
            to.appendSlice(x.gpa, &.{ m.data[0..tb], std.mem.sliceAsBytes(m.scales[0 .. sb / 2]) }) catch return;
        };
    }
    if (spans[0].items.len == 0) return;
    x.hreg_again = @import("../../loading/warm.zig").pinUnsafe();
    const got = if (x.hreg_again) null else @import("../../loading/file/xrange.zig").block(x.gpa, spans[0].items, spans[1].items);
    const r = got orelse {
        std.debug.print("zn: experts not registered for fills ({s}); fills use the staging copy\n", .{if (x.hreg_again) "the experts are being moved in RAM" else "the experts do not lie in one block"});
        return;
    };
    const t0 = Gpu.now();
    if (xhost.acquire(r)) {
        x.hreg = r;
        if (!@import("builtin").is_test) std.debug.print("zn: experts registered for fills ({d:.2} GiB in {d:.2}s)\n", .{ @as(f64, @floatFromInt(r.len)) / (1 << 30), @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e9 });
    } else std.debug.print("zn: experts not registered for fills (the GPU driver refused the page-lock: a read-only file mapping, memlock or a RAM limit); fills use the staging copy\n", .{});
}

/// Before the experts move in RAM (Dev.dropXpf): the lock goes once its uploads are done,
/// and fills use the staging copy. Held, the old pages stay and the refill doubles them.
pub fn unregisterExperts(x: *XCache) void {
    const r = x.hreg orelse return;
    if (x.fstream != null) hal.Backend.syncStream(x.fstream) catch {};
    xhost.release(r);
    x.hreg = null;
    x.hreg_again = true;
    x.n_staged = 0; // (fills that needed no staging do now)
}

/// The expert's four pieces (gate_up tiles, scales, down tiles, scales) as they sit in the
/// registered RAM, when they fill their slot's spans exactly (a narrower format's zero
/// padding needs the staging copy; tcq3r in a 4-bit slot needs none, its kernels stop at its end); else null.
pub fn pieces(x: *const XCache, o: [5]usize, gu: *const bpx.XMat, dn: *const bpx.XMat) ?[4]Piece {
    const r = x.hreg orelse return null;
    const ends = o[1..5];
    var out: [4]Piece = undefined;
    for ([2]*const bpx.XMat{ gu, dn }, 0..) |m, k| {
        const tb = m.n_row_tiles * m.n_groups * m.kind.tileBytes();
        const sb = m.rows * m.n_groups * 2;
        const span = ends[2 * k] - o[2 * k];
        if ((tb != span and !(m.kind == .tcq3r and tb < span)) or sb != ends[2 * k + 1] - o[2 * k + 1]) return null;
        out[2 * k] = .{ .src = m.data[0..tb], .off = o[2 * k] };
        out[2 * k + 1] = .{ .src = std.mem.sliceAsBytes(m.scales[0 .. sb / 2]), .off = o[2 * k + 1] };
    }
    const a = @intFromPtr(r.ptr);
    for (out) |p| {
        const q = @intFromPtr(p.src.ptr);
        if (q < a or q + p.src.len > a + r.len) return null;
    }
    return out;
}

/// Every expert of layer li in VRAM, indexed by expert: no lookups, fills or CPU work.
/// acct: the ledger's account (the MTP head's experts are `mtp`, as the plan has them).
pub fn makeResident(x: *XCache, li: usize, bp: bpx.Layer, acct: mem.Vram) !void {
    if (x.res.len == 0) {
        x.res = try x.gpa.alloc(Ptr, x.layers);
        @memset(x.res, 0);
    }
    if (x.isWideLayer(li)) return x.makePacked(li, bp, acct);
    try x.residentReady(li);
    const p = try hal.Backend.allocFor(acct, x.experts * x.slot_bytes);
    errdefer hal.Backend.free(p);
    for (0..x.experts) |e| {
        try x.fillAt(p + e * x.slot_bytes, &bp.gu[e], &bp.dn[e], x.rowbuf[0..x.slot_bytes]);
        try hal.Backend.syncStream(x.gpu.stream); // before rowbuf is written again
    }
    x.res[li] = p;
}

/// makeResident for a wide layer: each expert at its own size, back to back, and its map.
pub fn makePacked(x: *XCache, li: usize, bp: bpx.Layer, acct: mem.Vram) !void {
    const p = try hal.Backend.allocFor(acct, try x.packMap(li, bp));
    errdefer hal.Backend.free(p);
    for (0..x.experts) |e| {
        try x.packExpert(li, e, bp, p, x.rowbuf, x.gpu.stream);
        try hal.Backend.syncStream(x.gpu.stream); // before rowbuf is written again
    }
    x.res[li] = p;
}

/// Wide layer li's places as a packed resident layer (rat, and rmap in VRAM): its bytes in all.
pub fn packMap(x: *XCache, li: usize, bp: bpx.Layer) !u64 {
    if (x.rmap.len == 0) {
        const rmap = try x.gpa.alloc(Ptr, x.layers);
        errdefer x.gpa.free(rmap);
        const rat = try x.gpa.alloc([]u32, x.layers);
        errdefer x.gpa.free(rat);
        x.rlen = try x.gpa.alloc(u64, x.layers);
        x.rmap = rmap;
        x.rat = rat;
        @memset(rmap, 0);
        @memset(rat, &.{});
        @memset(x.rlen, 0);
    }
    if (x.rat[li].len == 0) x.rat[li] = try x.gpa.alloc(u32, x.experts);
    const at = x.rat[li];
    var bytes: u64 = 0;
    for (at, bp.gu, bp.dn, 0..) |*v, g, d, e| {
        const at_ = bytes / wide_align;
        if (at_ > id_mask) return error.Unsupported;
        v.* = @intCast(at_ | @as(u64, bpx.wideCode(bp, e)) << id_shift);
        bytes += std.mem.alignForward(u64, expertBytes(x.hidden, x.inter, g.kind, d.kind), wide_align);
    }
    if (x.rmap[li] == 0) x.rmap[li] = try x.gpu.allocFor(.scratch, x.experts);
    try hal.Backend.upload(x.rmap[li], std.mem.sliceAsBytes(at), x.gpu.stream);
    try hal.Backend.syncStream(x.gpu.stream);
    x.rlen[li] = bytes;
    return bytes;
}

/// Expert e of wide layer li to its place in the packed layer at p (after packMap), through b on `stream`; b
/// stays in use until the stream has read it.
pub fn packExpert(x: *XCache, li: usize, e: usize, bp: bpx.Layer, p: Ptr, b: []u8, stream: hal.Stream) !void {
    const g = &bp.gu[e];
    const d = &bp.dn[e];
    const o = offsets(x.hidden, x.inter, .{ g.kind.bits(), d.kind.bits() });
    if (o[4] > b.len) return error.Unsupported;
    stageAt(o, g, d, b[0..o[4]]);
    try hal.Backend.upload(p + @as(u64, x.rat[li][e] & id_mask) * wide_align, b[0..o[4]], stream);
}
