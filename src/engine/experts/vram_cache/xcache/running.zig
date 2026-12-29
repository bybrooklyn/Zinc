//! The experts of a step, computed on the card.
const std = @import("std");
const xcache = @import("../xcache.zig");
const Ptr = xcache.Ptr;
const max_hits = xcache.max_hits;
const XCache = xcache.XCache;
const mix_head = XCache.mix_head;

/// Run the hits (slots and weights, at most max_hits) on x, whose int8 copy is xq/xs;
/// the weighted sum lands in yg. The launches are the same whatever the hits.
pub fn run(x: *XCache, slots: []const u32, weights: []const f32, xq: Ptr, xs: Ptr) !void {
    try x.putHits(slots, weights);
    return x.runOn(x.pool, x.poolStride(), xq, xs, x.yg);
}

/// x [hidden] in VRAM as int8 per 64, rounded as the CPU's experts round it (the GPU's
/// own int8 copies round ties to even): the input of runHits for unrotated experts.
pub fn quantIn(x: *XCache, xf: Ptr) ![2]Ptr {
    var px = xf;
    var pq = x.xq;
    var ps = x.xs;
    var c: u32 = @intCast(x.hidden);
    var p = [_]?*anyopaque{ &px, &pq, &ps, &c };
    try x.gpu.launch(x.k[4], .{ @intCast((x.hidden / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    return .{ x.xq, x.xs };
}

/// run on the hits already in table/wts (xroute.zig's lookup put them there).
pub fn runHits(x: *XCache, xq: Ptr, xs: Ptr) !void {
    return x.runOn(x.pool, x.poolStride(), xq, xs, x.yg);
}

/// The hits' outputs into yk, unsummed: sumMixed adds them with the CPU's.
pub fn runEach(x: *XCache, slots: []const u32, xq: Ptr, xs: Ptr) !void {
    const pb = x.putbuf;
    const tbl = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(pb[0 .. 1 + max_hits]));
    tbl[0] = @intCast(slots.len);
    @memset(tbl[1..], 0);
    @memcpy(tbl[1..][0..slots.len], slots);
    try x.gpu.put(x.table, pb[0 .. 1 + max_hits]);
    return x.hitKernels(x.pool, x.poolStride(), x.table, xq, xs, x.yk);
}

/// y = sum over the routed experts in routing order of w[o] * expert o's output, as the
/// CPU sums them (moe.runExperts): codes[o] is hit i (runHits' order) or miss_bit | i, the
/// CPU's row i of cpu. Placement changes no bit of y.
pub fn sumMixed(x: *XCache, codes: []const u32, w: []const f32, cpu: []const f32, y: Ptr) !void {
    const H = x.hidden;
    const mb = x.mixbuf;
    const head = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(mb[0 .. 1 + max_hits]));
    head[0] = @intCast(codes.len);
    @memcpy(head[1..][0..codes.len], codes);
    @memcpy(mb[1 + max_hits ..][0..w.len], w);
    @memcpy(mb[mix_head..][0..cpu.len], cpu);
    // head and rows in two puts (the rows alone reach handoff.max_n on the real model),
    // both at fixed sizes: k_fetch's length is a launch parameter, so rows sized by this
    // token's misses changed the segment's graph signature (a re-record whenever the
    // miss count moved; no misses even cut the segment). Rows past cpu.len go unread.
    try x.gpu.put(x.mix, mb[0..mix_head]);
    try x.gpu.put(x.mix + mix_head * 4, mb[mix_head..][0 .. max_hits * H]);
    var yk = x.yk;
    var yc = x.mix + mix_head * 4;
    var ord = x.mix;
    var wp = x.mix + (1 + max_hits) * 4;
    var cnt = x.table;
    var yp = y;
    var Hu: u32 = @intCast(H);
    var p = [_]?*anyopaque{ &yk, &yc, &ord, &wp, &cnt, &yp, &Hu };
    try x.gpu.launch(x.k[2], .{ @intCast((H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// run on resident layer li: `experts` are expert numbers; the sum into y.
pub fn runLayer(x: *XCache, li: usize, experts: []const u32, weights: []const f32, xq: Ptr, xs: Ptr, y: Ptr) !void {
    try x.putHits(experts, weights);
    return x.runOn(x.res[li], x.slot_bytes, xq, xs, y);
}

/// Run resident layer li on what route chose, the sum written to y: nothing comes back.
pub fn runRouted(x: *XCache, li: usize, xq: Ptr, xs: Ptr, y: Ptr) !void {
    return x.runOn(x.res[li], x.slot_bytes, xq, xs, y);
}

/// runRouted for row r of a routeRows launch.
pub fn runRoutedRow(x: *XCache, li: usize, r: usize, k: usize, xq: Ptr, xs: Ptr, y: Ptr) !void {
    return x.runRowStride(x.res[li], x.slot_bytes, x.table + r * (1 + k) * 4, x.wts + r * k * 4, xq, xs, y);
}

/// moe.route on the GPU: the choice into table, the weights into wts.
pub fn route(x: *XCache, logits: Ptr, experts: usize, k: usize, norm: bool) !void {
    return x.routeAt(logits, experts, k, norm, x.table, x.wts);
}

pub fn routeAt(x: *XCache, logits: Ptr, experts: usize, k: usize, norm: bool, table: Ptr, wts: Ptr) !void {
    var lp = logits;
    var e: u32 = @intCast(experts);
    var kk: u32 = @intCast(k);
    var nm: u32 = @intFromBool(norm);
    var tb = table;
    var wp = wts;
    var p = [_]?*anyopaque{ &lp, &e, &kk, &nm, &tb, &wp };
    try x.gpu.launch(x.k[3], .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
}

/// n rows of moe.route in one launch: row r's choice into table [r (1 + k)], its
/// weights at wts + r k. Without k_route_rows (Vulkan, HIP, Metal) or for one row, n
/// k_route launches, each at its row's place: the same bytes.
pub fn routeRows(x: *XCache, logits: Ptr, experts: usize, k: usize, norm: bool, n: usize) !void {
    if (n == 0) return;
    std.debug.assert(k <= max_hits);
    // table/wts hold the round's rows: reserveRows(n) at its start (a capture can't allocate)
    if (n > x.route_rows) return error.RouteRowsUnreserved;
    if (n == 1 or x.k[6] == null) {
        for (0..n) |r| try x.routeAt(logits + r * experts * 4, experts, k, norm, x.table + r * (1 + k) * 4, x.wts + r * k * 4);
        return;
    }
    var lp = logits;
    var e: u32 = @intCast(experts);
    var kk: u32 = @intCast(k);
    var nm: u32 = @intFromBool(norm);
    var tb = x.table;
    var wp = x.wts;
    var p = [_]?*anyopaque{ &lp, &e, &kk, &nm, &tb, &wp };
    try x.gpu.launch(x.k[6], .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
}

/// Before a round of n rows: table/wts hold n rows. They are sized once at init
/// (max_route_rows), so this only checks: reallocating would move the pointers
/// the plain step's recorded graphs hashed in, forcing their re-recording.
pub fn reserveRows(x: *XCache, n: usize) !void {
    if (n <= x.route_rows) return;
    return error.RouteRowsUnreserved;
}

pub fn putHits(x: *XCache, slots: []const u32, weights: []const f32) !void {
    var tbl: [1 + max_hits]u32 = @splat(0);
    tbl[0] = @intCast(slots.len);
    @memcpy(tbl[1..][0..slots.len], slots);
    var w: [max_hits]f32 = @splat(0);
    @memcpy(w[0..weights.len], weights);
    try x.gpu.put(x.table, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&tbl)));
    try x.gpu.put(x.wts, &w);
}

/// The hits in table/wts on pool, the weighted sum into y.
pub fn runOn(x: *XCache, pool_: Ptr, stride: usize, xq: Ptr, xs: Ptr, y: Ptr) !void {
    return x.runRowStride(pool_, stride, x.table, x.wts, xq, xs, y);
}

pub fn runRowStride(x: *XCache, pool_: Ptr, stride: usize, table: Ptr, wts: Ptr, xq: Ptr, xs: Ptr, y: Ptr) !void {
    try x.hitKernels(pool_, stride, table, xq, xs, x.yk);
    var yk = x.yk;
    var yc: Ptr = 0;
    var ord: Ptr = 0;
    var wp = wts;
    var cnt = table;
    var yp = y;
    var Hu: u32 = @intCast(x.hidden);
    var p = [_]?*anyopaque{ &yk, &yc, &ord, &wp, &cnt, &yp, &Hu };
    try x.gpu.launch(x.k[2], .{ @intCast((x.hidden + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
}
