//! Experts on their way to the card.
const std = @import("std");
const pp = @import("../../pf_prof.zig");
const xpf = @import("../xpf.zig");
const B = xpf.B;
const Ptr = xpf.Ptr;
const CacheSrc = xpf.CacheSrc;
const XPf = xpf.XPf;

/// The ring's queued uploads done (the stager's jobs queued, the copy stream idle).
pub fn drainCopies(x: *XPf) !void {
    if (x.stager) |st| {
        const n = st.pushed.load(.acquire);
        if (n > 0) try st.wait(n - 1);
    }
    if (x.copy != null) try B.syncStream(x.copy);
}

/// Make piece (layer ix, 0) the next to compute, and keep the ring's copies going.
pub fn seek(x: *XPf, ix: usize) !void {
    const cycle = x.spans.len * x.ppl;
    if (x.cur % cycle != ix * x.ppl) {
        // skipped layers (a short chunk, an error): their copies in flight go unused.
        // Held experts copy on the main stream, unordered with those uploads into the
        // same slots: let them land first
        if (x.cache != null) try x.drainCopies();
        var g = x.issued - x.issued % cycle + ix * x.ppl;
        if (g < x.issued) g += cycle;
        x.cur = g;
        x.issued = g;
    }
    try x.fill();
}

pub fn fill(x: *XPf) !void {
    return x.fillTo(std.math.maxInt(u64));
}

/// Copies queued up to piece `end` at most.
pub fn fillTo(x: *XPf, end: u64) !void {
    while (x.issued < @min(end, x.cur + x.R) and !x.waits(x.issued)) : (x.issued += 1) {
        if (!x.skip_copy) try x.issue(x.issued);
    }
}

/// Piece g is late (skip) and its layer's routing is not known yet.
pub fn waits(x: *const XPf, g: u64) bool {
    if (!x.skip or g < x.known[1]) return false;
    return g % x.ppl >= x.je[(g / x.ppl) % x.spans.len];
}

pub fn slot(x: *const XPf, s: usize) Ptr {
    return x.ring + s * x.slot_bytes;
}

pub fn off(x: *const XPf, i: usize) usize {
    var o: usize = 0;
    for (x.per[0..i]) |p| o += x.pe * p;
    return o;
}

/// Span i's offset in the cache's slot: the same cumsums as `off` at one expert
/// (the ring packs pe experts span-major; a cache slot packs one expert's spans).
/// Equal when the cache's slot bits match the file's (prefill_dev checks).
pub fn cache_off(x: *const XPf, i: usize) usize {
    var o: usize = 0;
    for (x.per[0..i]) |p| o += p;
    return o;
}

/// Is (model layer, expert) in the attached cache? One provider call, for issue's
/// run splitting (a host run stops at a held expert, which copies on its own).
pub fn heldAt(cs: CacheSrc, li: usize, e: usize) bool {
    return cs.held(cs.ctx, li, e) != null;
}

/// mix: whether half h of expert e is tcq4 (else tcq3r: three quarters of its tiles).
pub fn is4(x: *const XPf, ix: usize, h: usize, e: usize) bool {
    return x.srcOf(ix, 2 * h, e)[1] == x.tcq4_bytes[h];
}

/// Expert e's bytes in span i of streamed layer ix, and where they start there.
pub fn srcOf(x: *const XPf, ix: usize, i: usize, e: usize) [2]usize {
    if (!x.mix or i & 1 != 0) return .{ e * x.per[i], x.per[i] };
    const o = x.toff[(ix * 2 + i / 2) * (x.E + 1) ..];
    return .{ @as(usize, o[e]) * 128, @as(usize, o[e + 1] - o[e]) * 128 };
}

/// mix: where the tiles of the piece's np places from e0 on lie in it (ppos); both issue and launch lay them out so.
pub fn places(x: *XPf, ix: usize, e0: usize, np: usize) void {
    if (!x.mix) return;
    for (0..2) |h| {
        const pos = x.ppos[h * (x.pe + 1) ..][0 .. x.pe + 1];
        pos[0] = 0;
        for (x.ids[ix * x.E + e0 ..][0..np], 0..) |e, j| pos[j + 1] = pos[j] + @as(u32, @intCast(x.srcOf(ix, 2 * h, e)[1] / 128));
    }
}

/// Where place j of a piece starts in its span i (after `places`).
pub fn dstOf(x: *const XPf, i: usize, j: usize) usize {
    return if (x.mix and i & 1 == 0) @as(usize, x.ppos[i / 2 * (x.pe + 1) + j]) * 128 else j * x.per[i];
}

/// Queue piece g's copy into its slot (the bench calls it alone, to time copies).
pub fn issue(x: *XPf, g: u64) !void {
    const ix = (g / x.ppl) % x.spans.len;
    const e0 = (g % x.ppl) * x.pe;
    const np = @min(x.pe, x.eg - e0);
    const s = g % x.R;
    const ids = x.ids[ix * x.E ..][0..x.E];
    // routing known (skip): only the experts some token routes to; the others' places
    // keep stale bytes no work item reads
    const sel = x.skip and g >= x.known[0] and g < x.known[1];
    const li = x.li_of(ix);
    const cache = if (x.near) x.cache else null;
    x.places(ix, e0, np);
    var ns: usize = 0;
    var p = e0;
    var ready = false;
    while (p < e0 + np) { // a run of adjacent experts: one copy a span
        if (sel and !x.used[ids[p]]) {
            p += 1;
            continue;
        }
        const held = if (cache) |cs| cs.held(cs.ctx, li, ids[p]) else null;
        if (held) |hp| { // VRAM cache holds it: device-to-device, no PCIe bytes (B3)
            // on the main stream, now: after the fills land (ready), before any later
            // fill, resize or free, and after this ring slot's last reader (queued on
            // main before the slot came round: ev_free, then cur, then fill)
            if (!ready) {
                try x.gpu.segEnd();
                try cache.?.ready(cache.?.ctx);
                ready = true;
            }
            const tight = cache.?.tight(cache.?.ctx, li);
            var at: usize = 0;
            for (0..4) |i| {
                const n = x.srcOf(ix, i, ids[p])[1];
                try B.copy(x.slot(s) + x.off(i) + x.dstOf(i, p - e0), hp + if (tight) at else x.cache_off(i), n, x.gpu.stream);
                at += n;
            }
            x.reused += 1;
            p += 1;
            continue;
        }
        var q = p + 1;
        while (q < e0 + np and ids[q] == ids[q - 1] + 1 and (!sel or x.used[ids[q]]) and (cache == null or !heldAt(cache.?, li, ids[q]))) q += 1;
        for (0..4) |i| {
            const last = x.srcOf(ix, i, ids[q - 1]);
            x.segs[ns] = .{ .src = x.spans[ix][i][x.srcOf(ix, i, ids[p])[0]..][0 .. last[0] + last[1] - x.srcOf(ix, i, ids[p])[0]], .dst = x.slot(s) + x.off(i) + x.dstOf(i, p - e0) };
            x.copied += x.segs[ns].src.len;
            ns += 1;
        }
        p = q;
    }
    if (x.stager) |st| {
        x.job[s] = st.push(.{ .segs = x.segs[0..ns], .free = x.ev_free[s], .done = x.ev_copied[s] });
        return;
    }
    try B.waitEvent(x.copy, x.ev_free[s]);
    pp.copyMark(x.copy);
    for (x.segs[0..ns]) |sg| try B.upload(sg.dst, sg.src, x.copy);
    pp.copyMark(x.copy);
    try B.recordEvent(x.ev_copied[s], x.copy);
}
