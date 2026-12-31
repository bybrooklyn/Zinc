//! The experts of several rows at once, for speculative rounds.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const libc = @import("../../../../operating_systems/pc.zig").c;
const xcache = @import("../xcache.zig");
const Ptr = xcache.Ptr;
const max_hits = xcache.max_hits;
const groupedOn = xcache.groupedOn;
const GroupWs = xcache.GroupWs;
const rowsBatched = xcache.rowsBatched;
const XCache = xcache.XCache;
pub const offsets = XCache.offsets;
pub const lanes = XCache.lanes;
pub const blocks = XCache.blocks;

pub fn batchOn() bool {
    if (XCache.batch_cached == null) XCache.batch_cached = if (libc.getenv("ZINC_ROUND_BATCH")) |v| !std.mem.eql(u8, std.mem.span(v), "0") else true;
    return XCache.batch_cached.?;
}

pub fn canBatchRows(x: *const XCache, rotated: bool) bool {
    if (x.on_mix and (if (x.on_wide) x.kz[2] else x.km[1]) == null) return false;
    if (!batchOn() or x.kb[0] == null or x.kb[1] == null or x.kb[2] == null or x.kb[3] == null or x.hidden > 2048 or x.inter > 2048) return false;
    return !rotated or (x.kb[4] != null and x.kb[5] != null);
}

/// Quantize (and FWHT-rotate when rot_seed is set) n contiguous rows from x_in into xq/xs.
pub fn quantRows(x: *XCache, x_in: Ptr, xq: Ptr, xs: Ptr, n: usize, rot_seed: ?u32) !void {
    if (rot_seed) |s| {
        var px = x_in;
        var pq = xq;
        var ps = xs;
        var Hu: u32 = @intCast(x.hidden);
        var su: u32 = s;
        var p = [_]?*anyopaque{ &px, &pq, &ps, &Hu, &su };
        try x.gpu.launch(x.kb[4].?, .{ @intCast(n), 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
        return;
    }
    var px = x_in;
    var pq = xq;
    var ps = xs;
    var cols: u32 = @intCast(n * x.hidden);
    var p = [_]?*anyopaque{ &px, &pq, &ps, &cols };
    try x.gpu.launch(x.k[4], .{ @intCast((n * x.hidden / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// Whether n rows (table capacity cap) take the grouped path: xe_group, the batched
/// path's own guards (canBatchRows), and the k_xe_g_* kernels present
/// (probed once; a missing one means the batched path).
pub fn groupedFor(x: *XCache, n: usize, cap: usize, rotated: bool) bool {
    if (!groupedOn() or x.on_mix or x.two != null or n < 2 or n > cap or !rowsBatched() or !x.canBatchRows(rotated) or x.kg_bad) return false;
    x.ensureGrouped() catch {
        x.kg_bad = true;
        return false;
    };
    return true;
}

pub fn ensureGrouped(x: *XCache) !void {
    if (x.kg[0] != null) return;
    x.kg = .{ try x.gpu.func("k_xe_g_mv"), try x.gpu.func("k_xe_g_act"), try x.gpu.func("k_xe_g_act_rot"), try x.gpu.func("k_xe_g_route"), try x.gpu.func("k_xe_g_rot_x") };
}

/// moe.route for n rows in one launch (grid.x = n): row r's [k | ids..] into
/// tables + r (1 + max_hits), its weights into wts + r max_hits, and the hit indices
/// in routing order into ord + r (1 + max_hits) for sumRows. CUDA only (groupedOn).
pub fn routeN(x: *XCache, logits: Ptr, n: usize, experts: usize, k: usize, norm: bool, tables: Ptr, ord: Ptr, wts: Ptr) !void {
    try x.ensureGrouped();
    var lp = logits;
    var e: u32 = @intCast(experts);
    var kk: u32 = @intCast(k);
    var nm: u32 = @intFromBool(norm);
    var tb = tables;
    var od = ord;
    var wp = wts;
    var mh: u32 = max_hits;
    var p = [_]?*anyopaque{ &lp, &e, &kk, &nm, &tb, &od, &wp, &mh };
    try x.gpu.launch(x.kg[3], .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
}

/// R x for n rows at once (grid.y = n): each row's int8 into its own slice of xq/xs,
/// the grouped counterpart of xrot.XRot.x (which writes one shared buffer).
pub fn rotXGrouped(x: *XCache, xp: Ptr, n: usize, xq: Ptr, xs: Ptr, seed: u32) !void {
    try x.ensureGrouped();
    var px = xp;
    var pq = xq;
    var ps = xs;
    var cols: u32 = @intCast(x.hidden);
    var sd = seed;
    var nr: u32 = @intCast(n);
    var p = [_]?*anyopaque{ &px, &pq, &ps, &cols, &sd, &nr };
    try x.gpu.launch(x.kg[4], .{ 1, @intCast(n), 1 }, .{ 1024, 1, 1 }, 0, &p);
}

/// n rows' hits (tables [n][1 + max_hits], as hitsRow's, at most kb <= max_hits a row):
/// gate_up, act and down once per layer for all rows (k_xe_g_mv/act), each distinct
/// expert read once for the rows that chose it. Row r's x is at xq + r hidden; each
/// (row, hit) lands in yk at (r max_hits + hit) hidden, where hitsRow puts it, for the
/// caller's sumRows to sum each row in routing order. grid.y is the n kb (row, hit)
/// pairs, not the data-dependent count of hits or experts: recorded launches replay.
pub fn hitsGrouped(x: *XCache, pool_: Ptr, stride: usize, tables: Ptr, n: usize, kb: usize, xq: Ptr, xs: Ptr, yk_: Ptr, ws: GroupWs) !void {
    std.debug.assert(kb <= max_hits and n < 1 << 16);
    if (pool_ == x.pool) try x.fillsReady();
    try x.ensureGrouped();
    if (n == 0 or kb == 0) return;
    const I = x.inter;
    const H = x.hidden;
    const gy: u32 = @intCast(n * kb);
    const tz: u32 = @intCast((n + 7) / 8); // an expert's rows, 8 a block
    var pool = pool_;
    var tb = tables;
    var nu: u32 = @intCast(n);
    var kbu: u32 = @intCast(kb);
    var mhu: u32 = max_hits;
    var sb: u64 = stride;
    var pxq = xq;
    var pxs = xs;
    // gate_up: token rows in, (row, hit) rows out
    var moff: u64 = x.off[0];
    var soff: u64 = x.off[1];
    var istride: u32 = @intCast(H);
    var mode: u32 = 0;
    var gu = ws.gu;
    var nrow: u32 = @intCast(2 * I);
    var cols: u32 = @intCast(H);
    var zp: f32 = x.layer_zp[0];
    var L1 = lanes(H);
    var f1: u32 = x.kinds[0].gpuFmt();
    var p1 = [_]?*anyopaque{ &pool, &tb, &nu, &kbu, &mhu, &sb, &moff, &soff, &pxq, &pxs, &istride, &mode, &gu, &nrow, &cols, &zp, &L1, &f1 };
    try x.gpu.launch(x.kg[0], .{ blocks(2 * I), gy, tz }, .{ 256, 1, 1 }, 0, &p1);
    // act, per (row, hit)
    var aq = ws.aq;
    var as_ = ws.as_;
    var Iu: u32 = @intCast(I);
    if (x.rot != null) {
        var sd = x.rot_seed;
        var p2 = [_]?*anyopaque{ &gu, &tb, &kbu, &mhu, &aq, &as_, &Iu, &sd };
        try x.gpu.launch(x.kg[2], .{ gy, 1, 1 }, .{ @intCast(@min(1024, I / 2)), 1, 1 }, 0, &p2);
    } else {
        var p2 = [_]?*anyopaque{ &gu, &tb, &kbu, &mhu, &aq, &as_, &Iu };
        try x.gpu.launch(x.kg[1], .{ @intCast((I / 64 + 7) / 8), gy, 1 }, .{ 256, 1, 1 }, 0, &p2);
    }
    // down: (row, hit) rows in and out
    var moff2: u64 = x.off[2];
    var soff2: u64 = x.off[3];
    var istride2: u32 = @intCast(I);
    var mode2: u32 = 1;
    var yk = yk_;
    var rows2: u32 = @intCast(H);
    var cols2: u32 = @intCast(I);
    var zp2: f32 = x.layer_zp[1];
    var L2 = lanes(I);
    var f2: u32 = x.kinds[1].gpuFmt();
    var p3 = [_]?*anyopaque{ &pool, &tb, &nu, &kbu, &mhu, &sb, &moff2, &soff2, &aq, &as_, &istride2, &mode2, &yk, &rows2, &cols2, &zp2, &L2, &f2 };
    try x.gpu.launch(x.kg[0], .{ blocks(H), gy, tz }, .{ 256, 1, 1 }, 0, &p3);
}

/// Batched gate_up, act, down across n <= 16 rows: groups distinct experts so each expert's weights load once.
pub fn hitsRowsBatch(x: *XCache, pool_: Ptr, table: Ptr, tstride: usize, n: usize, xq: Ptr, xs: Ptr, b_gu: Ptr, b_aq: Ptr, b_as: Ptr, b_grp: Ptr, yk: Ptr, dn_rot_seed: ?u32) !void {
    std.debug.assert(n >= 1 and n <= 16);
    if (pool_ == x.pool) try x.fillsReady();
    const stride = if (pool_ == x.pool) x.poolStride() else x.slot_bytes;
    const I = x.inter;
    const H = x.hidden;
    {
        var pt = table;
        var nu: u32 = @intCast(n);
        var ts: u32 = @intCast(tstride);
        var pg = b_grp;
        var p0 = [_]?*anyopaque{ &pt, &nu, &ts, &pg };
        try x.gpu.launch(x.kb[0].?, .{ 1, 1, 1 }, .{ if (hal.vulkan()) 32 else 128, 1, 1 }, 0, &p0);
        if (xcache.side) |sc| try sc.after(x.gpu);
    }
    const max_g: u32 = @intCast(n * max_hits);
    var pool = pool_;
    var pg = b_grp;
    var sb: u64 = stride;
    const off = x.layerOff(pool_);
    var moff: u64 = off[0];
    var soff: u64 = off[1];
    var pxq = xq;
    var pxs = xs;
    var xr1: u64 = H;
    var xh1: u64 = 0;
    var gu = b_gu;
    var ors1: u32 = @intCast(max_hits * 2 * I);
    var nrow: u32 = @intCast(2 * I);
    var cols: u32 = @intCast(H);
    var zp: f32 = x.layer_zp[0];
    var L1 = lanes(H);
    var f1: u32 = x.kinds[0].gpuFmt();
    var p1 = [_]?*anyopaque{ &pool, &pg, &sb, &moff, &soff, &pxq, &pxs, &xr1, &xh1, &gu, &ors1, &nrow, &cols, &zp, &L1, &f1 };
    const cls = x.residentClasses(pool_);
    if (x.on_mix) try x.mixGroups(pool_, stride, b_grp, xq, xs, .{ H, 0 }, b_gu, ors1, 0, cls, max_g) else if (x.tpFor(f1, 2 * I, H)) |ktp| {
        var p1t = [_]?*anyopaque{ &pool, &pg, &sb, &moff, &soff, &pxq, &pxs, &xr1, &xh1, &gu, &ors1, &nrow, &cols, &zp };
        try x.gpu.launch(ktp, .{ blocks(2 * I), max_g, 1 }, .{ 128, 1, 1 }, 0, &p1t);
    } else try x.gpu.launch(x.kb[1].?, .{ blocks(2 * I), max_g, 1 }, .{ 256, 1, 1 }, 0, &p1);
    if (xcache.side) |sc| try sc.after(x.gpu);
    if (dn_rot_seed) |s| {
        var pt = table;
        var ts: u32 = @intCast(tstride);
        var mhu: u32 = max_hits;
        var aq = b_aq;
        var as = b_as;
        var Iu: u32 = @intCast(I);
        var su: u32 = s;
        var p2 = [_]?*anyopaque{ &gu, &pt, &ts, &mhu, &aq, &as, &Iu, &su };
        try x.gpu.launch(x.kb[5].?, .{ max_hits, @intCast(n), 1 }, .{ @intCast(@min(1024, I / 2)), 1, 1 }, 0, &p2);
        if (xcache.side) |sc| try sc.after(x.gpu);
    } else {
        var pt = table;
        var ts: u32 = @intCast(tstride);
        var mhu: u32 = max_hits;
        var aq = b_aq;
        var as = b_as;
        var Iu: u32 = @intCast(I);
        var p2 = [_]?*anyopaque{ &gu, &pt, &ts, &mhu, &aq, &as, &Iu };
        try x.gpu.launch(x.kb[2].?, .{ @intCast((I / 64 + 7) / 8), max_hits, @intCast(n) }, .{ 256, 1, 1 }, 0, &p2);
        if (xcache.side) |sc| try sc.after(x.gpu);
    }
    var moff2: u64 = off[2];
    var soff2: u64 = off[3];
    var aq = b_aq;
    var as = b_as;
    var xr2: u64 = max_hits * I;
    var xh2: u64 = I;
    var pyk = yk;
    var ors2: u32 = @intCast(max_hits * H);
    var rows2: u32 = @intCast(H);
    var cols2: u32 = @intCast(I);
    var zp2: f32 = x.layer_zp[1];
    var L2 = lanes(I);
    var f2: u32 = x.kinds[1].gpuFmt();
    var p3 = [_]?*anyopaque{ &pool, &pg, &sb, &moff2, &soff2, &aq, &as, &xr2, &xh2, &pyk, &ors2, &rows2, &cols2, &zp2, &L2, &f2 };
    if (x.on_mix) try x.mixGroups(pool_, stride, b_grp, b_aq, b_as, .{ max_hits * I, I }, yk, ors2, 1, cls, max_g) else if (x.tpFor(f2, H, I)) |ktp| {
        var p3t = [_]?*anyopaque{ &pool, &pg, &sb, &moff2, &soff2, &aq, &as, &xr2, &xh2, &pyk, &ors2, &rows2, &cols2, &zp2 };
        try x.gpu.launch(ktp, .{ blocks(H), max_g, 1 }, .{ 128, 1, 1 }, 0, &p3t);
    } else try x.gpu.launch(x.kb[1].?, .{ blocks(H), max_g, 1 }, .{ 256, 1, 1 }, 0, &p3);
    if (xcache.side) |sc| try sc.after(x.gpu);
}

/// Batched resident GPU-routed experts across n <= 16 rows (after routeRows).
pub fn runRoutedRowsBatch(x: *XCache, li: usize, n: usize, k: usize, xq: Ptr, xs: Ptr, b_gu: Ptr, b_aq: Ptr, b_as: Ptr, b_grp: Ptr, yk: Ptr, y: Ptr, dn_rot_seed: ?u32) !void {
    try x.hitsRowsBatch(x.res[li], x.table, 1 + k, n, xq, xs, b_gu, b_aq, b_as, b_grp, yk, dn_rot_seed);
    var pyk = yk;
    var pt = x.table;
    var ts: u32 = @intCast(1 + k);
    var pw = x.wts;
    var ws: u32 = @intCast(k);
    var py = y;
    var Hu: u32 = @intCast(x.hidden);
    var mhu: u32 = max_hits;
    var p4 = [_]?*anyopaque{ &pyk, &pt, &ts, &pw, &ws, &py, &Hu, &mhu };
    try x.gpu.launch(x.kb[3].?, .{ @intCast((x.hidden + 255) / 256), @intCast(n), 1 }, .{ 256, 1, 1 }, 0, &p4);
    if (xcache.side) |sc| try sc.after(x.gpu);
}

/// A row's hits (its own table, [count | slots]) unsummed into yk ([max_hits][H]) for
/// sumRows: pool is `pool` (its slab stride) or a resident layer's res[li] (slot_bytes).
pub fn hitsRow(x: *XCache, pool_: Ptr, table: Ptr, xq: Ptr, xs: Ptr, yk: Ptr) !void {
    return x.hitKernels(pool_, if (pool_ == x.pool) x.poolStride() else x.slot_bytes, table, xq, xs, yk);
}

/// sumMixed for n rows (round_x.mixed): ord [n][1 + max_hits] codes, w [n][max_hits],
/// row r's hits at yk + r max_hits H, the CPU's rows at yc; row r's sum to y + r H.
pub fn sumRows(x: *XCache, n: usize, ord: Ptr, w: Ptr, yk: Ptr, yc: Ptr, y: Ptr) !void {
    var pk = yk;
    var pc = yc;
    var po = ord;
    var pw = w;
    var py = y;
    var Hu: u32 = @intCast(x.hidden);
    var m: u32 = max_hits;
    var p = [_]?*anyopaque{ &pk, &pc, &po, &pw, &py, &Hu, &m };
    try x.gpu.launch(x.k[5], .{ @intCast((x.hidden + 255) / 256), @intCast(n), 1 }, .{ 256, 1, 1 }, 0, &p);
}

/// A layer's k experts from k_xloop_route's entries (ent [8][4] addresses, a hit's slot or
/// a miss's mapped file bytes; cnt[0] = k, w the weights, all in route order): gate_up,
/// act, down into yk, summed into y in route order as runRouted's.
pub fn runEntries(x: *XCache, ent: Ptr, cnt: Ptr, w: Ptr, xq: Ptr, xs: Ptr, y: Ptr) !void {
    try x.fillsReady(); // ent may name pool slots a fill is writing (D3)
    if (x.kl == null) x.kl = try x.gpu.func("k_xloop_mv");
    const I = x.inter;
    const H = x.hidden;
    var pe = ent;
    var which: u32 = 0;
    var c = cnt;
    var pxq = xq;
    var pxs = xs;
    var xstride: u64 = 0;
    var gu = x.gu;
    var nrow: u32 = @intCast(2 * I);
    var cols: u32 = @intCast(H);
    var zp: f32 = x.layer_zp[0];
    var L1 = lanes(H);
    var f1: u32 = x.kinds[0].gpuFmt();
    var p1 = [_]?*anyopaque{ &pe, &which, &c, &pxq, &pxs, &xstride, &gu, &nrow, &cols, &zp, &L1, &f1 };
    try x.gpu.launch(x.kl, .{ blocks(2 * I), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p1);
    var aq = x.aq;
    var as = x.as;
    var Iu: u32 = @intCast(I);
    var p2 = [_]?*anyopaque{ &gu, &c, &aq, &as, &Iu };
    if (x.rot) |r| try r.act(gu, cnt, aq, as, I, max_hits, x.rot_seed) else try x.gpu.launch(x.k[1], .{ @intCast((I / 64 + 7) / 8), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p2);
    var which2: u32 = 2;
    var xstride2: u64 = I;
    var yk = x.yk;
    var rows2: u32 = @intCast(H);
    var cols2: u32 = @intCast(I);
    var zp2: f32 = x.layer_zp[1];
    var L2 = lanes(I);
    var f2: u32 = x.kinds[1].gpuFmt();
    var p3 = [_]?*anyopaque{ &pe, &which2, &c, &aq, &as, &xstride2, &yk, &rows2, &cols2, &zp2, &L2, &f2 };
    try x.gpu.launch(x.kl, .{ blocks(H), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p3);
    var yc: Ptr = 0;
    var ord: Ptr = 0;
    var wp = w;
    var yp = y;
    var Hu: u32 = @intCast(H);
    var p4 = [_]?*anyopaque{ &yk, &yc, &ord, &wp, &c, &yp, &Hu };
    try x.gpu.launch(x.k[2], .{ @intCast((H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p4);
}

/// gate_up, act, down of the hits in table into yk_.
pub fn hitKernels(x: *XCache, pool_: Ptr, stride: usize, table: Ptr, xq: Ptr, xs: Ptr, yk_: Ptr) !void {
    if (pool_ == x.pool) try x.fillsReady(); // the pool is what the fills write (D3)
    if (x.on_mix) return x.mixHits(pool_, stride, table, xq, xs, yk_);
    const I = x.inter;
    const H = x.hidden;
    var pool = pool_;
    var sl = table + 4;
    var cnt = table;
    var sb: u64 = stride;
    const off = x.layerOff(pool_);
    var moff: u64 = off[0];
    var soff: u64 = off[1];
    var pxq = xq;
    var pxs = xs;
    var xstride: u64 = 0; // gate_up: every hit reads the same x
    var gu = x.gu;
    var nrow: u32 = @intCast(2 * I);
    var cols: u32 = @intCast(H);
    var zp: f32 = x.layer_zp[0];
    var L1 = lanes(H);
    var f1: u32 = x.kinds[0].gpuFmt();
    var p1 = [_]?*anyopaque{ &pool, &sl, &cnt, &sb, &moff, &soff, &pxq, &pxs, &xstride, &gu, &nrow, &cols, &zp, &L1, &f1 };
    try x.gpu.launch(x.k[0], .{ blocks(2 * I), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p1);
    var aq = x.aq;
    var as = x.as;
    var Iu: u32 = @intCast(I);
    var p2 = [_]?*anyopaque{ &gu, &cnt, &aq, &as, &Iu };
    if (x.rot) |r| try r.act(gu, cnt, aq, as, I, max_hits, x.rot_seed) else try x.gpu.launch(x.k[1], .{ @intCast((I / 64 + 7) / 8), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p2);
    var moff2: u64 = off[2];
    var soff2: u64 = off[3];
    var xstride2: u64 = I;
    var yk = yk_;
    var rows2: u32 = @intCast(H);
    var cols2: u32 = @intCast(I);
    var zp2: f32 = x.layer_zp[1];
    var L2 = lanes(I);
    var f2: u32 = x.kinds[1].gpuFmt();
    var p3 = [_]?*anyopaque{ &pool, &sl, &cnt, &sb, &moff2, &soff2, &aq, &as, &xstride2, &yk, &rows2, &cols2, &zp2, &L2, &f2 };
    try x.gpu.launch(x.k[0], .{ blocks(H), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p3);
}

/// hitKernels for a layer with tcq3r experts: k_xm_mv, the same act between.
pub fn mixHits(x: *XCache, pool_: Ptr, stride: usize, table: Ptr, xq: Ptr, xs: Ptr, yk_: Ptr) !void {
    const I = x.inter;
    const cls = x.residentClasses(pool_);
    try x.mixMv(pool_, stride, table, xq, xs, 0, x.gu, 0, cls);
    var gu = x.gu;
    var cnt = table;
    var aq = x.aq;
    var as = x.as;
    var Iu: u32 = @intCast(I);
    var p2 = [_]?*anyopaque{ &gu, &cnt, &aq, &as, &Iu };
    if (x.rot) |r| try r.act(gu, cnt, aq, as, I, max_hits, x.rot_seed) else try x.gpu.launch(x.k[1], .{ @intCast((I / 64 + 7) / 8), max_hits, 1 }, .{ 256, 1, 1 }, 0, &p2);
    try x.mixMv(pool_, stride, table, aq, as, I, yk_, 1, cls);
}

/// Where a half's tiles and scales lie in a slot of class 0 and in one of class 1.
pub fn mixAt(x: *const XCache, pool_: Ptr, half: usize) [4]u64 {
    const o: [2][4]usize = if (x.two != null and pool_ == x.pool and x.fm[0] != x.fm[1]) blk: {
        break :blk .{ offsets(x.hidden, x.inter, .{ 3, 3 })[0..4].*, offsets(x.hidden, x.inter, .{ 4, 4 })[0..4].* };
    } else @splat(x.layerOff(pool_));
    return .{ o[0][2 * half], o[0][2 * half + 1], o[1][2 * half], o[1][2 * half + 1] };
}

/// One half (0 gate_up, 1 down) of table's hits: hit i on the int8 x at i xstride, into out + i rows.
pub fn mixMv(x: *XCache, pool_: Ptr, stride: usize, table: Ptr, xq: Ptr, xs: Ptr, xstride_: usize, out_: Ptr, half: usize, cls_: Ptr) !void {
    if (x.on_wide) return x.wideMv(pool_, stride, table, xq, xs, xstride_, out_, half);
    var pool = pool_;
    var sl = table + 4;
    var cnt = table;
    var sb: u64 = stride;
    var at = x.mixAt(pool_, half);
    var pq = xq;
    var ps = xs;
    var xstride: u64 = xstride_;
    var out = out_;
    var rows: u32 = @intCast(if (half == 0) 2 * x.inter else x.hidden);
    var cols: u32 = @intCast(if (half == 0) x.hidden else x.inter);
    var f = if (half == 0) x.fm else x.fd;
    var cls = cls_;
    var p = [_]?*anyopaque{ &pool, &sl, &cnt, &sb, &at[0], &at[1], &at[2], &at[3], &pq, &ps, &xstride, &out, &rows, &cols, &f[0], &f[1], &cls };
    try x.gpu.launch(x.km[0] orelse return error.Unsupported, .{ blocks(rows), max_hits, 1 }, .{ 128, 1, 1 }, 0, &p);
}

/// One half of the grouped experts (k_xe_group_rows' table): xst the input's stride a row and a hit.
pub fn mixGroups(x: *XCache, pool_: Ptr, stride: usize, grp: Ptr, xq: Ptr, xs: Ptr, xst: [2]usize, out_: Ptr, out_row: u32, half: usize, cls_: Ptr, max_g: u32) !void {
    if (x.on_wide) return x.wideGroups(pool_, stride, grp, xq, xs, xst, out_, out_row, half, max_g);
    var pool = pool_;
    var pg = grp;
    var sb: u64 = stride;
    var at = x.mixAt(pool_, half);
    var pq = xq;
    var ps = xs;
    var xr: u64 = xst[0];
    var xh: u64 = xst[1];
    var out = out_;
    var ors = out_row;
    var rows: u32 = @intCast(if (half == 0) 2 * x.inter else x.hidden);
    var cols: u32 = @intCast(if (half == 0) x.hidden else x.inter);
    var f = if (half == 0) x.fm else x.fd;
    var cls = cls_;
    var p = [_]?*anyopaque{ &pool, &pg, &sb, &at[0], &at[1], &at[2], &at[3], &pq, &ps, &xr, &xh, &out, &ors, &rows, &cols, &f[0], &f[1], &cls };
    try x.gpu.launch(x.km[1] orelse return error.Unsupported, .{ blocks(rows), max_g, 1 }, .{ 128, 1, 1 }, 0, &p);
}
