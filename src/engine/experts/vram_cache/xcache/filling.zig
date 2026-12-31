//! Experts on their way into the cache.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const bpx = @import("../../loading/bpx.zig");
const xcache = @import("../xcache.zig");
const Ptr = xcache.Ptr;
const XCache = xcache.XCache;

/// At the start of a token: refill the budget of fills.
pub fn beginToken(x: *XCache) void {
    x.landDone();
    x.s.beginToken();
    x.n_staged = 0;
    x.fills_waited = false; // every token waits once, filled or not: its graph segments stay put
}

/// Background fills whose uploads are done: lookups find them now.
pub fn landDone(x: *XCache) void {
    if (x.s.n_flying > 0 and hal.Backend.eventDone(x.fdone)) x.s.landFlying();
}

/// Wait for the background fills and land them: before slots move or their VRAM goes.
pub fn finishFills(x: *XCache) !void {
    if (x.s.n_flying == 0) return;
    try hal.Backend.syncEvent(x.fdone);
    x.s.landFlying();
}

/// After a miss: the expert may be admitted (xslots), filled after the step.
pub fn missed(x: *XCache, li: usize, e: usize, bp: bpx.Layer) !void {
    x.lbp[li] = bp;
    _ = x.s.missed(li, e);
}

/// Decide the token's fills (xslots.endToken); how many.
pub fn decide(x: *XCache) usize {
    if (x.s.n_flying > 0) return 0; // (flushFills asks again whether they are done)
    x.s.endToken();
    return x.s.n_pending;
}

/// Decide the token's fills and stage them now (while the GPU runs the lm_head);
/// flushFills uploads.
pub fn prepFills(x: *XCache) !void {
    return x.prepFillsPool(x.fill_pool);
}

/// Stage queued expert fills across the CPU thread pool when multiple fills are pending.
pub fn prepFillsPool(x: *XCache, pool: ?*@import("../../../hardware/cpu/pool.zig").Pool) !void {
    x.s.endToken();
    const s = &x.s;
    if (x.n_staged >= s.n_pending) return;
    const start = x.n_staged;
    const count = s.n_pending - start;
    // fills that upload from the registered RAM need no staging
    var need: usize = 0;
    for (s.pending[start..s.n_pending]) |p| {
        const bp = x.lbp[p.li];
        if (x.pieces(x.slotOff(p.li, p.e, bp), &bp.gu[p.e], &bp.dn[p.e]) == null) need += 1;
    }
    if (need == 0) {
        x.n_staged = s.n_pending;
        return;
    }
    // Wait on the host for the fill stream to finish reading the staging buffer.
    if (x.sent != null) try hal.Backend.syncEvent(x.sent);
    if (pool != null and need >= 2) {
        const Job = struct {
            x: *const XCache,
            start: usize,
            fn work(ptr: *anyopaque, ti: usize) void {
                const j: *@This() = @ptrCast(@alignCast(ptr));
                const i = j.start + ti;
                const p = j.x.s.pending[i];
                const bp = j.x.lbp[p.li];
                const o = j.x.slotOff(p.li, p.e, bp);
                if (j.x.pieces(o, &bp.gu[p.e], &bp.dn[p.e]) != null) return;
                stageAt(o, &bp.gu[p.e], &bp.dn[p.e], j.x.rowbuf[i * j.x.slot_bytes ..][0..o[4]]);
            }
        };
        var job: Job = .{ .x = x, .start = start };
        pool.?.run(count, &job, Job.work);
    } else {
        for (s.pending[start..s.n_pending], start..) |p, i| {
            const bp = x.lbp[p.li];
            const o = x.slotOff(p.li, p.e, bp);
            if (x.pieces(o, &bp.gu[p.e], &bp.dn[p.e]) != null) continue;
            stageAt(o, &bp.gu[p.e], &bp.dn[p.e], x.buf(i)[0..o[4]]);
        }
    }
    x.n_staged = s.n_pending;
}

pub fn buf(x: *XCache, i: usize) []u8 {
    return x.rowbuf[i * x.slot_bytes ..][0..x.slot_bytes];
}

/// After the step (outside any graph segment): upload the queued experts on the fill
/// stream and only then let lookups find them. The uploads run ahead of the next token
/// (D3); the first kernel that reads the pool waits on fdone in hitKernels. A fill is
/// only ever queued by flushFills, so fdone names exactly the slots lookups can hit.
/// Every pool reader waits on it first: hitKernels (pool_ == pool), runEntries (ent
/// may name pool slots), and setQuotas' copies below. Resident reads never do.
pub fn flushFills(x: *XCache) !void {
    defer if (x.after_step) |h| h.f(h.ctx); // last: after the fills' uploads are queued
    defer x.rebalance();
    defer if (@import("../../loading/small_ram/xtier.zig").current) |t| @import("../xhome.zig").tell(&x.s, t);
    defer x.n_staged = 0;
    x.landDone();
    if (x.s.n_flying > 0) return;
    try x.prepFills();
    if (x.s.n_pending == 0) return;
    // The copy stream waits on the main stream's tail first: a slot being overwritten
    // may still be read by the step's last kernels (and rowbuf reused, below, is
    // covered by prepFills' syncEvent on sent). The tail event is recorded here, so
    // this wait drains nothing already queued behind it: uploads only.
    if (x.fstream == null) { // (all three or none: a half-made set would fail every later flush)
        const st = hal.Backend.createStream() orelse return error.NoGpu;
        const done = hal.Backend.createEvent();
        const main = hal.Backend.createEvent();
        if (done == null or main == null) {
            if (done) |e| hal.Backend.destroyEvent(e);
            if (main) |e| hal.Backend.destroyEvent(e);
            hal.Backend.destroyStream(st);
            return error.NoGpu;
        }
        x.fstream = st;
        x.fdone = done;
        x.fmain = main;
    }
    try x.gpu.segEnd(); // fmain must name the step's last launches, not sit inside a live segment
    try hal.Backend.recordEvent(x.fmain, x.gpu.stream);
    try hal.Backend.waitEvent(x.fstream, x.fmain);
    if (x.sent == null) x.sent = hal.Backend.createEvent();
    if (x.sent == null) return error.NoGpu; // (no sent: prepFills could not wait for the uploads reading rowbuf)
    // sent now names the copy stream: prepFills syncs it before rowbuf is rewritten.
    errdefer hal.Backend.recordEvent(x.sent, x.fstream) catch {};
    errdefer hal.Backend.recordEvent(x.fdone, x.fstream) catch {};
    for (x.s.pending[0..x.s.n_pending], 0..) |p, i| {
        const dst = x.slotAddr(p.slot);
        const bp = x.lbp[p.li];
        const o = x.slotOff(p.li, p.e, bp);
        if (x.pieces(o, &bp.gu[p.e], &bp.dn[p.e])) |ps| {
            for (ps) |pc| try hal.Backend.upload(dst + pc.off, pc.src, x.fstream);
        } else try hal.Backend.upload(dst, x.buf(i)[0..o[4]], x.fstream);
    }
    // (recorded before land: slots must not become hits with no event naming their uploads)
    try hal.Backend.recordEvent(x.sent, x.fstream);
    try hal.Backend.recordEvent(x.fdone, x.fstream);
    if (x.background) x.s.launch() else x.s.land();
    x.fills_waited = false;
}

/// The main stream waits for the queued fills before a kernel reads the pool. The open
/// segment ends first (put() does the same): a recorded graph has no node for the wait,
/// so the wait goes on the stream between segments and later launches start a new one.
/// The segment ends once a token whether or not anything was filled (beginToken): a cut
/// only after fills moved every later segment's number, and the step's graphs were
/// re-recorded each time a token with fills followed one without.
pub fn fillsReady(x: *XCache) !void {
    if (x.fills_waited or x.background) return; // (background: a slot lookups find is written)
    try x.gpu.segEnd();
    if (x.fdone != null) try hal.Backend.waitEvent(x.gpu.stream, x.fdone);
    x.fills_waited = true;
}

/// Copy one expert into b and upload it to dst.
pub fn fillAt(x: *XCache, dst: Ptr, gu: *const bpx.XMat, dn: *const bpx.XMat, b: []u8) !void {
    x.stage(gu, dn, b);
    try hal.Backend.upload(dst, b, x.gpu.stream);
}

/// One expert's slot bytes into b: its tiles and scales as stored, copied (the rest of
/// a block, for a format narrower than the slot's, zero).
pub fn stage(x: *const XCache, gu: *const bpx.XMat, dn: *const bpx.XMat, b: []u8) void {
    std.debug.assert(b.len == x.slot_bytes and gu.kind.bits() <= x.bits[0] and dn.kind.bits() <= x.bits[1]);
    stageAt(.{ x.off[0], x.off[1], x.off[2], x.off[3], x.slot_bytes }, gu, dn, b);
}

pub fn stageAt(o: [5]usize, gu: *const bpx.XMat, dn: *const bpx.XMat, b: []u8) void {
    put(gu, b[o[0]..o[1]], b[o[1]..o[2]]);
    put(dn, b[o[2]..o[3]], b[o[3]..o[4]]);
}

/// Upload (li, e) into pool slot sl now, through rowbuf (xfreq's seeding, before any step).
pub fn fillSlot(x: *XCache, li: usize, e: usize, sl: usize, bp: bpx.Layer) !void {
    const o = x.slotOff(li, e, bp);
    stageAt(o, &bp.gu[e], &bp.dn[e], x.rowbuf[0..o[4]]);
    try hal.Backend.upload(x.slotAddr(sl), x.rowbuf[0..o[4]], x.gpu.stream);
    try hal.Backend.syncStream(x.gpu.stream); // before rowbuf is written again
}

pub fn put(m: *const bpx.XMat, tiles: []u8, scales: []u8) void {
    const tb = m.n_row_tiles * m.n_groups * m.kind.tileBytes();
    const sb = m.rows * m.n_groups * 2;
    @memcpy(tiles[0..tb], m.data[0..tb]);
    @memset(tiles[tb..], 0);
    @memcpy(scales[0..sb], std.mem.sliceAsBytes(m.scales[0 .. sb / 2]));
    @memset(scales[sb..], 0);
}
