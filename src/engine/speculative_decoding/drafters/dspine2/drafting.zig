//! A draft: from the last word to the next few.
pub const AttnDev = @import("../../../attention/sparse/attn_dev.zig").AttnDev;
const sampler = @import("../../../text_generation/choosing_words/sampler.zig");
const dspine2 = @import("../dspine2.zig");
const ple = @import("../../../engram/ple.zig");
const Ptr = dspine2.Ptr;
const H = dspine2.H;
const B = dspine2.B;
const S = dspine2.S;
const layers = dspine2.layers;
const hops = dspine2.hops;
const spine_from = dspine2.spine_from;
const cand = dspine2.cand;
const max_ctx = dspine2.max_ctx;
const list = dspine2.list;
const theta = dspine2.theta;
const mix_min = dspine2.mix_min;
const early = dspine2.early;
const dice_bank = dspine2.dice_bank;
const dice_head = dspine2.dice_head;
const dice_rows = dspine2.dice_rows;
const at_dice = dspine2.at_dice;
const common = dspine2.common;
const special = dspine2.special;
const Input = dspine2.Input;
const DSpine2 = dspine2.DSpine2;
pub const flat = DSpine2.flat;
pub const at = DSpine2.at;

/// Tokens for positions pos + 1 .. (seven, or `early` when they are unlikely to hold) and each
/// one's probability among its candidates; how many. wide: every token is a candidate, else
/// the first `common` and the special ones.
pub fn draft(d: *DSpine2, in: Input, wide: bool, out: *[B]u32, conf: *[B]f32) !usize {
    const gpu = d.gpu;
    gpu.segEnd() catch {};
    const ask = d.dice.ask;
    d.dice.made = 0;
    gpu.stepBeginAt(d.bank + @intFromBool(wide) + if (ask != null) @as(usize, dice_bank) else 0); // one graph: what changes a call is in at and out
    errdefer gpu.segAbort();
    const b = &d.b;
    const e = &d.e;
    // entry: the anchor's embedding, the auxiliary states fused into the final one
    const x = try d.gpa.alloc(f32, H);
    defer d.gpa.free(x);
    const row: [*]const u16 = @ptrCast(@alignCast(d.table.host_ptr.?));
    for (x, 0..) |*v, i| v.* = @bitCast(@as(u32, row[@as(usize, in.anchor) * H + i]) << 16);
    try gpu.put(b.ea, x);
    try gpu.put(b.ep, x);
    const pos: u32 = @intCast(in.pos);
    var nums: [at_dice]f32 = undefined;
    nums[0..4].* = .{ @bitCast(pos -| max_ctx), @bitCast(pos), @bitCast(in.row orelse 0), @bitCast(@as(u32, @intFromBool(in.row != null))) };
    var q_most: usize = 0; // candidates a row's q has at most
    if (ask) |a| { // the draws' random numbers go up with the pass's own
        q_most = if (a.params.top_k == 0) cand else @min(a.params.top_k, cand);
        nums[4..7].* = .{ sampler.ownInvT(a.params), @bitCast(a.params.top_k), a.params.top_p };
        for (0..B) |i| {
            const r = a.rnd.int(u64);
            nums[7 + 2 * i ..][0..2].* = .{ @bitCast(@as(u32, @truncate(r))), @bitCast(@as(u32, @intCast(r >> 32))) };
        }
    }
    try gpu.put(b.at, nums[0..if (ask != null) at_dice else 4]);
    try gpu.put(b.out, &.{@bitCast(in.anchor)});
    try d.go(d.kn.pick, .{ layers, 1, 1 }, 512, .{ in.picks, b.at, @as(u32, max_ctx / 4), @as(u32, AttnDev.keep_rows), b.lst, b.n_lst });
    const hp = at(in.taps, 5 * H);
    try d.norm(in.taps, e.aux_norm, b.tmp, 5, H, 5);
    try gpu.mmDev(e.aux_down, 1, b.tmp, b.lat);
    try d.silu(b.lat, 512);
    try gpu.mmDev(e.aux_up, 1, b.lat, b.md);
    try d.axpy(hp, b.md, b.o, 1, H);
    try d.norm(b.ea, e.m_e, b.cat, 1, H, 1);
    try d.norm(b.o, e.m_h, at(b.cat, H), 1, H, 1);
    try gpu.mmDev(e.eh, 1, b.cat, b.md);
    try d.norm(b.ea, e.s_e, b.cat, 1, H, 1);
    try d.norm(b.o, e.s_h, at(b.cat, H), 1, H, 1);
    try gpu.mmDev(e.s_down, 1, b.cat, b.lat);
    try d.silu(b.lat, 6 * 512);
    // the context each layer adds
    try gpu.mmDev(e.ctx, 1, in.taps, b.o);
    try d.go(d.kn.ctx, flat(5 * H), 256, .{ in.taps, b.o, e.probs, b.c5 });
    try d.norm(b.c5, e.ctx_norm, b.c5, 5, H, 1);
    try d.contexts();
    try d.go(d.kn.slots, .{ H / 256, B, 1 }, 256, .{ b.ea, b.md, b.lat, e.s_up, e.slot, b.cx, b.h });
    // the GDN readers' projections of the target's last inputs
    for (d.l[2..], b.gb, [_]usize{ 0, 0, 1 }) |*l, p, w| try gpu.mmDevMany(l.g.?.bnd, 3, in.bnd[w], p);
    for (0..layers) |i| {
        try d.layer(in, i);
        if (i == hops) break;
        const next = at(b.cx, (i + 1) * H);
        if (d.design == .clusters) try d.bridge(i, next) else try d.writeback(b.o, next, 0);
    }
    // the head's best tokens a row, then the corrector one token at a time
    try d.normQ(b.h, e.norm, b.hn, B);
    if (d.t.x == null) try d.norm(b.hn, d.t.h_norm, b.hq, B, H, 1); // the state half of what tail reads, every row
    var head = d.lm_head;
    if (!wide) {
        head.rows = common;
        head.data = head.data[0 .. common * head.rowBytes()];
    }
    const V: u32 = @intCast(head.rows);
    try gpu.mmDev(head, B, b.hn, b.lg);
    try d.go(d.kn.topk, .{ B, 1, 1 }, 1024, .{ b.lg, V, @as(u32, cand), @as(f32, 32), b.ci, @as(i32, if (wide) 0 else special) });
    // one download, as ever: a drawing pass's is longer by q's candidates
    const got = d.got[0..if (ask != null) dice_rows + 2 * B * q_most else dice_head];
    for (0..early) |s| try d.tail(s);
    try gpu.get(got, b.out);
    var p: f32 = 1;
    for (got[1 + B ..][0..early]) |c| p *= c;
    const n: usize = if (p < d.min_p) early else B;
    if (n > early) {
        d.readAhead(in.anchor, got[1..][0..early]);
        for (early..B) |s| try d.tail(s);
        try gpu.get(got, b.out);
    }
    d.readAhead(in.anchor, got[1..][0..n]);
    for (out, conf, 0..) |*o, *c, i| {
        o.* = @bitCast(got[1 + i]);
        c.* = got[1 + B + i];
    }
    if (ask != null) {
        for (0..n) |i| {
            const k = @min(@as(u32, @bitCast(got[dice_head + i])), q_most);
            for (d.q_ids[i][0..k], d.q_w[i][0..k], 0..) |*id, *w, j| {
                const c = got[dice_rows + 2 * B * j + 2 * i ..];
                id.* = @bitCast(c[0]);
                w.* = c[1];
            }
            d.dice.drawn[i] = if (k == 0) null else .{ .x = out[i], .ids = d.q_ids[i][0..k], .w = d.q_w[i][0..k] };
        }
        d.dice.made = n;
    }
    return n;
}

/// The n-gram rows of the round these guesses go into: read from the drive while the pass and the
/// round's first layers run.
pub fn readAhead(d: *DSpine2, anchor: u32, guesses: []const f32) void {
    const m = d.model orelse return;
    var next: [1 + B]u32 = undefined;
    next[0] = anchor;
    for (next[1..][0..guesses.len], guesses) |*t, g| t.* = @bitCast(g);
    ple.prefetchNext(m, d.st.?, next[0 .. 1 + guesses.len], &.{1 + guesses.len});
}

/// Each layer's context matrix on its own row, five matvecs in one launch.
pub fn contexts(d: *DSpine2) !void {
    // (ds2_mv5 reads int8 rows)
    if (d.q4) {
        for (&d.l, 0..) |*l, i| try d.gpu.mmDev(l.ctx, 1, at(d.b.c5, i * H), at(d.b.cx, i * H));
        return;
    }
    var w: [layers]Ptr = undefined;
    for (&d.l, &w) |*l, *p| p.* = d.gpu.find(l.ctx) orelse return error.NotResident;
    try d.go(d.kn.mv5, .{ H / 8, layers, 1 }, 256, .{ w[0], w[1], w[2], w[3], w[4], d.b.c5, d.b.cx, @as(u32, H), @as(u32, H) });
}

pub fn layer(d: *DSpine2, in: Input, i: usize) !void {
    const gpu = d.gpu;
    const b = &d.b;
    const l = &d.l[i];
    try d.normQ(b.h, l.in_norm, b.hn, B);
    try gpu.mmDev(l.conv_a, B, b.hn, b.dyn);
    try d.conv(b.hn, l.base_a, 0, b.hc, false);
    // the first design's bridge steers the queries whole and the block's own keys and values by half
    const steer = d.design == .clusters and i > 0;
    const qx = if (steer) b.hq else b.hc;
    if (steer) {
        try d.axpy(b.hc, b.steer, b.hq, 1, B * H);
        try d.axpy(b.hc, b.steer, b.o, 0.5, B * H);
        try gpu.mmDev(l.q, B, b.hq, b.qi);
        try gpu.mmDevEach(&.{ l.k, l.v }, B, b.o, &.{ b.ki, b.v });
    } else try gpu.mmDevEach(&.{ l.q, l.k, l.v }, B, b.hc, &.{ b.qi, b.ki, b.v });
    try d.go(d.kn.qk, .{ 18, B, 1 }, 256, .{ b.qi, b.ki, l.q_norm, l.q_scale, l.k_norm, b.q, b.k, b.at, @as(f32, @log(theta)) });
    const cut = in.codec != .bf16;
    const lst = at(b.lst, i * list);
    const n = at(b.n_lst, i);
    if (cut) try d.go(d.kn.kv, .{ list, 2, 1 }, 256, .{ in.k[i], in.v[i], b.wk, b.wv, lst, n, @as(u32, @intFromBool(in.codec == .int8)) });
    try d.go(d.kn.attn_part, .{ 33, 2, B }, 256, .{ b.q, b.k, b.v, if (cut) b.wk else in.k[i], if (cut) b.wv else in.v[i], b.pa, b.pst, if (cut) @as(Ptr, 0) else lst, n });
    try d.go(d.kn.attn_fin, .{ 16, B, 1 }, 256, .{ b.pa, b.pst, l.sink, b.qi, b.ao, b.st });
    try gpu.mmDev(l.o, B, b.ao, b.o);
    try gpu.mmDev(l.ad_down, B, b.o, b.lat);
    try d.silu(b.lat, B * 256);
    try gpu.mmDev(l.ad_up, B, b.lat, b.r);
    try d.axpy(b.o, b.r, b.o, 1, B * H);
    if (l.g) |*g| {
        // where q reads what the other projections read, all are one multiply, q first in b.gk
        const one = qx == b.hc;
        var ks: u32 = if (g.wy) 10304 else 4096; // a row of the others
        if (one) {
            try gpu.mmDevMany(g.all, B, b.hc, b.gk);
            ks += H;
        } else {
            try gpu.mmDev(g.q, B, qx, b.gq);
            try gpu.mmDevMany(g.kvzab, B, b.hc, b.gk);
        }
        const w: usize = if (i == 4) 1 else 0;
        const q = if (one) b.gk else b.gq;
        const qs: u32 = if (one) ks else H;
        const kv = if (one) at(b.gk, H) else b.gk;
        const z = if (g.wy) at(kv, 6144) else kv;
        const bs: u32 = if (g.wy) 8192 else 2048;
        try d.go(d.kn.gdn, .{ 32, 1, 1 }, 128, .{ in.state[w], q, kv, z, ks, b.gb[i - 2], bs, @as(u32, @intCast(in.nb)), g.conv, g.dt, g.alog, g.norm, b.go, @as(u32, @intFromBool(g.wy)), qs, ks });
        try gpu.mmDev(g.out, B, b.go, b.r);
        if (g.gate) |*x| {
            try gpu.mmDev(x.h_down, B, b.hc, b.lat);
            try d.go(d.kn.lat, .{ B, 1, 1 }, 128, .{ b.lat, b.st, x.s_down, x.s_bias });
            try gpu.mmDev(x.up, B, b.lat, b.hq);
            try d.go(d.kn.gate, flat(B * H), 256, .{ b.o, b.r, b.hq, x.base });
        } else try d.axpy(b.o, b.r, b.o, 1, B * H);
    }
    try d.conv(b.o, l.base_a, 1, b.h, true);
    if (d.design == .spine and i >= spine_from) try d.bridge(i - spine_from, b.zero);
    try d.normQ(b.h, l.post_norm, b.hn, B);
    try gpu.mmDev(l.conv_f, B, b.hn, b.dyn);
    try d.conv(b.hn, l.base_f, 0, b.hc, false);
    try gpu.mmDevEach(&.{ l.gate, l.up }, B, b.hc, &.{ b.g, b.u });
    try d.mulRows(b.g, b.u, 6144, B);
    try gpu.mmDev(l.down, B, b.g, b.o);
    try d.conv(b.o, l.base_f, 1, b.h, true);
}

/// Bridge i: each row's likely token as a soft embedding, passed on to the rows after it. ctx: what every row gets too.
pub fn bridge(d: *DSpine2, i: usize, ctx: Ptr) !void {
    const gpu = d.gpu;
    const b = &d.b;
    const h = &d.hop[i];
    try d.normQ(b.h, h.read_norm, b.hn, S);
    try gpu.mmDevEach(&.{ h.gate, h.down }, S, b.hn, &.{ b.g, b.u });
    try d.mulRows(b.g, b.u, 384, S);
    try gpu.mmDev(h.up, S, b.g, b.r);
    try d.axpy(b.hn, b.r, b.hn, 1, S * H);
    if (h.x) |*x| {
        try gpu.mmDevEach(&.{ d.e.core, x.router }, S, b.hn, &.{ b.lc, b.cl });
        try d.go(d.kn.top2, .{ S, 1, 1 }, 256, .{ b.cl, d.e.toks, d.e.novel, b.ids });
        try d.go(d.kn.gather, .{ 512 / 8, S, 1 }, 256, .{ b.hn, @as(Ptr, 0), b.ids, d.lm, d.lm_rb, b.ld, @as(u32, 512) });
        try d.go(d.kn.softmax, .{ S, 1, 1 }, 512, .{ b.lc, b.ld, b.ids, h.beta, mix_min, b.ix, b.pr, b.cnt });
    } else {
        try gpu.mmDev(d.e.core, S, b.hn, b.lc);
        try d.go(d.kn.top16, .{ S, 1, 1 }, 256, .{ b.lc, h.beta, b.ix, b.pr, b.cnt });
    }
    try d.go(d.kn.embmix, .{ S, 1, 1 }, 1024, .{ b.ix, b.pr, b.cnt, d.core_emb, d.table.dev_ptr, at(b.ep, H) });
    try d.normQ(b.ep, h.emb_norm, b.hn, B);
    try gpu.mmDev(h.en, B, b.hn, b.en);
    try d.normQ(b.h, h.state_norm, b.hn, B);
    try gpu.mmDev(h.hn, B, b.hn, b.hs);
    if (h.x) |*x|
        try d.go(d.kn.spine, .{ B, 1, 1 }, 512, .{ b.hs, b.en, b.sp, x.gate_bias, x.rec_bias, b.um, b.si, @as(u32, @intFromBool(i > 0)) })
    else
        try d.go(d.kn.hear, .{ B, 1, 1 }, 512, .{ b.hs, b.en, b.um });
    try gpu.mmDev(h.write, B, b.um, b.o);
    try d.writeback(b.o, ctx, h.write_scale);
    if (h.x) |*x| try gpu.mmDev(x.steer, B, b.si, b.steer);
}

/// Every row of h += its RMS * scale * p + ctx.
pub fn writeback(d: *DSpine2, p: Ptr, ctx: Ptr, scale: f32) !void {
    try d.go(d.kn.writeback, .{ B, 1, 1 }, 512, .{ d.b.h, p, ctx, scale });
}

/// Token s: row s's state corrected by the token before it, its candidates scored again.
pub fn tail(d: *DSpine2, s: usize) !void {
    const gpu = d.gpu;
    const b = &d.b;
    const t = &d.t;
    const tok = at(b.out, s);
    const row = at(b.hn, s * H);
    const ff = t.gu.rows / 2;
    if (t.x) |*x| {
        try d.go(d.kn.tail_in, .{ 1, 1, 1 }, 512, .{ tok, at(b.ep, s * H), at(b.sp, s * 512), d.table.dev_ptr, d.lm, d.lm_rb, t.e_norm, x.l_norm, x.i_norm, x.s_norm, b.cat, b.tin });
        try gpu.mmDev(x.i_down, 1, b.tin, b.lat);
        try d.silu(b.lat, 384);
        try gpu.mmDev(x.i_up, 1, b.lat, b.o);
        try d.axpy(row, b.o, b.o, 1, H);
        try d.norm(b.o, t.h_norm, b.cat, 1, H, 1);
    } else try d.go(d.kn.tail_e, .{ 1, 1, 1 }, 512, .{ tok, at(b.hq, s * H), d.table.dev_ptr, t.e_norm, b.cat });
    try gpu.mmDev(t.gu, 1, b.cat, b.g);
    try d.mul(b.g, at(b.g, ff), ff);
    try gpu.mmDev(t.down, 1, b.g, b.r);
    if (t.x) |*x| {
        try d.axpy(b.o, b.r, b.o, 1, H);
        try d.norm(b.o, x.p_norm, b.r, 1, H, 1);
        try gpu.mmDev(x.qkv, 1, b.r, b.g);
        try d.go(d.kn.tail_attn, .{ 16, 1, 1 }, 128, .{ b.g, b.ks, b.vs, b.u, @as(u32, @intCast(s)) });
        try gpu.mmDev(x.o, 1, b.u, b.r);
    }
    const ids = at(b.ci, s * cand);
    try d.go(d.kn.gather, .{ cand / 8, 1, 1 }, 256, .{ if (t.x != null) b.o else row, b.r, ids, d.lm, d.lm_rb, b.sc, @as(u32, cand) });
    // a request that samples: the token is drawn on the card, where row s + 1 reads it
    if (d.dice.ask != null)
        try d.go(d.kn.dice, .{ 1, 1, 1 }, cand, .{ b.sc, ids, at(b.at, 4), b.out, @as(u32, @intCast(s)) })
    else
        try d.go(d.kn.argmax, .{ 1, 1, 1 }, 256, .{ b.sc, ids, @as(u32, cand), at(b.out, s + 1), at(b.out, 1 + B + s) });
}
