//! Attention for several rows at once: rounds and chunks.
const std = @import("std");
pub const State = @import("../../../models/qwen4/state.zig").State;
const attn_dev = @import("../attn_dev.zig");
const B = attn_dev.B;
const Ptr = attn_dev.Ptr;
const AttnDev = attn_dev.AttnDev;
const part_rows = AttnDev.part_rows;

pub fn loadRows(a: *AttnDev) !void {
    if (a.rows_on) return;
    a.rf.prep = try a.gpu.func("k_attn_prep_rows");
    a.rf.score = try a.gpu.func("k_attn_score_rows");
    a.rf.score8 = try a.gpu.func("k_attn_score8_rows");
    a.rf.topk = try a.gpu.func("k_attn_topk_rows");
    a.rf.attend = try a.gpu.func("k_attn_attend_rows");
    a.rf.attend4 = try a.gpu.func("k_attn_attend4_rows");
    a.rf.combine = try a.gpu.func("k_attn_combine_rows");
    a.rows_on = true;
}

/// Room for n batched rows' q, selection, scores and partials (scores a row needs
/// cap/gsz floats). Called from beginRound, before any launch of the round. False (out
/// of VRAM, or the kernels are missing): the per-row loop, as with the switch off.
pub fn ensureRows(a: *AttnDev, n: usize) !bool {
    const need = @max(1, a.cap / a.m.gsz);
    if (n <= a.bcap and need <= a.rscores_n) return true;
    a.loadRows() catch return false;
    try a.gpu.segEnd(); // allocating syncs: not inside a capture
    const cap = @max(n, a.bcap); // never shrink: a smaller round after a bigger one keeps its room
    const sn = @max(need, a.rscores_n);
    a.freeRows();
    const m = a.m;
    a.rq = a.gpu.allocF32(cap * m.nh * m.hd) catch return false;
    a.rsel = a.gpu.allocF32(cap * m.kb) catch return false;
    a.rpart = a.gpu.allocF32(cap * m.nh * a.splits * (m.hd + 2)) catch return false;
    a.rscores = a.gpu.allocF32(cap * sn) catch return false;
    a.bcap = cap;
    a.rscores_n = sn;
    return true;
}

/// The round buffers (metas, stages, and the batched kernels' scratch) for n tokens, made once at their largest size.
pub fn roundBufs(a: *AttnDev, n: usize) !void {
    const mw = a.metaWords();
    const sw = a.layers.len * a.m.stageWords();
    const ng = @max(1, a.cap / a.m.gsz);
    if (n > a.rcap) {
        try a.gpu.segEnd(); // allocating syncs: not inside a capture
        a.freeRound();
        a.metas = try a.gpu.allocFor(.mirror, n * mw);
        a.stages = try a.gpu.allocFor(.mirror, n * sw);
        if (a.batch_k[0] != null) {
            a.r_q = a.gpu.allocFor(.scratch, n * a.m.nh * a.m.hd) catch 0;
            a.r_sel = a.gpu.allocFor(.scratch, n * a.m.kb) catch 0;
            a.r_part = a.gpu.allocFor(.scratch, @min(n, part_rows) * a.m.nh * a.splits * (a.m.hd + 2)) catch 0;
            a.r_scores = a.gpu.allocFor(.scratch, n * ng) catch 0;
            if (a.r_scores != 0) a.r_scores_cap = n * ng;
        }
        a.host_metas = try a.gpa.alloc(f32, n * mw);
        if (B.allocHostRing(n * sw * 4)) |r| {
            a.rring = r;
            a.host_stages = @as([*]u32, @ptrCast(@alignCast(r.host_ptr.?)))[0 .. n * sw];
        } else |_| a.host_stages = try a.gpa.alloc(u32, n * sw);
        for (a.layers) |*l| if (l.*) |*x| {
            if (x.tail0 == 0) x.tail0 = try a.gpu.allocFor(.mirror, a.m.D);
        };
        a.rcap = n; // (after the tails: a failed one must regrow next round, not leave tail0 = 0)
    } else if (a.batch_k[0] != null and a.r_q != 0 and n * ng > a.r_scores_cap) {
        try a.gpu.segEnd();
        if (a.r_scores != 0) B.free(a.r_scores);
        a.r_scores = a.gpu.allocFor(.scratch, a.rcap * ng) catch 0;
        a.r_scores_cap = if (a.r_scores != 0) a.rcap * ng else 0;
    }
}

/// VRAM roundBufs(n) takes, about.
pub fn roundBytes(a: *const AttnDev, n: usize) u64 {
    const m = a.m;
    return 4 * (n * (a.metaWords() + a.layers.len * m.stageWords() + m.nh * m.hd + m.kb + a.cap / m.gsz) + @min(n, part_rows) * m.nh * a.splits * (m.hd + 2));
}

/// A round of n tokens from st.pos: their positions and rope tables go up (one copy).
/// segs: the round's paths, each from st.pos (a tree's branches; one for a chain).
pub fn beginRound(a: *AttnDev, st: *State, segs: []const usize) !void {
    var n: usize = 0;
    for (segs) |l| n += l;
    if (n > 48) try @import("near.zig").forget(a); // (its groups could be kept and then written again)
    const mw = a.metaWords();
    try a.roundBufs(n);
    const r2 = a.m.rot / 2;
    const one = a.host_meta;
    defer a.host_meta = one;
    var t: usize = 0;
    for (segs) |len| for (0..len) |j| {
        defer t += 1;
        const pos = st.pos + j;
        a.host_meta = a.host_metas[t * mw ..][0..mw];
        a.setMeta(pos + 1);
        st.ropeAt(st.pos3(pos), a.host_meta[4..][0..r2], a.host_meta[4 + r2 ..][0..r2]);
        st.ropeAt(st.pos3(pos - pos % a.m.gsz), a.host_meta[4 + 2 * r2 ..][0..r2], a.host_meta[4 + 3 * r2 ..][0..r2]);
    };
    try a.gpu.put(a.metas, a.host_metas[0 .. n * mw]);
    // each branch starts from the open group as it is now
    if (segs.len > 1) for (a.layers) |l| if (l) |x| try a.gpu.copy(x.tail0, x.tail, a.m.D);
}

/// Layer li's open group back to the round's start (the next branch).
pub fn restartTail(a: *AttnDev, li: usize) !void {
    const x = a.layers[li].?;
    try a.gpu.copy(x.tail, x.tail0, a.m.D);
}

/// The round's node t into the host state at pos, as attn.core leaves it.
pub fn landNode(a: *AttnDev, st: *State, t: usize, pos: usize) !void {
    const one = a.host_stage;
    defer a.host_stage = one;
    const sw = a.layers.len * a.m.stageWords();
    a.host_stage = a.host_stages[t * sw ..][0..sw];
    try a.land(st, pos);
}

/// Layer li's core for the round's token t.
pub fn layerAt(a: *AttnDev, li: usize, t: usize, proj: Ptr, out: Ptr) !void {
    const meta = a.meta;
    const stage = a.stage;
    defer {
        a.meta = meta;
        a.stage = stage;
        a.row = 0;
    }
    a.row = t;
    a.meta = a.metas + t * a.metaWords() * 4;
    a.stage = a.stages + t * a.layers.len * a.m.stageWords() * 4;
    try a.layer(li, proj, out);
}

/// Layer li's cores for the round's n chain rows in one set of launches: prep writes
/// every row's K/V and closed group first (its tail block takes the rows in turn, the
/// head blocks in parallel), then select, attend and combine run per row under the
/// grid's row dimension with each row's own meta, q, selection and partials. Every
/// block does its row's per-row work in the same order, so each row's out, staged
/// rows, KV, groups and tail are bit-identical to n layerAt calls. proj is the rows'
/// [n][2q | k | v | idx] (the indexer queries are normed in place, as layerAt's).
pub fn layerRows(a: *AttnDev, li: usize, n: usize, proj: Ptr, out: Ptr) !void {
    if (n == 0) return;
    if (a.metas == 0 or a.stages == 0 or n > a.rcap) return error.RoundNotBegun; // beginRound(n)
    const m = a.m;
    const qd = m.nh * m.hd;
    const kvd = m.kvd();
    const pw = 2 * qd + 2 * kvd + (m.ih + 1) * m.D;
    if (a.i8 or a.far or a.twoLevel() or n > a.bcap or !a.rows_on or a.cap / m.gsz > a.rscores_n) { // no room: the per-row loop
        return a.layerRange(li, 0, n, proj, out);
    }
    try a.loadRows();
    const x = a.layers[li].?;
    var proj_stride: u32 = @intCast(pw);
    var q_stride: u32 = @intCast(qd);
    var meta_stride: u32 = @intCast(a.metaWords());
    var stage_stride: u32 = @intCast(a.layers.len * m.stageWords());
    var nn: u32 = @intCast(n);
    // prep: every row's KV and groups land before anything reads them
    {
        var p = proj;
        var q = a.rq;
        var k = x.k;
        var v = x.v;
        var g = x.g;
        var t = x.tail;
        var sg = a.stages + li * m.stageWords() * 4;
        var me = a.metas;
        var nr = x.norms;
        var u = [_]u32{ @intCast(m.nh), @intCast(m.nkv), @intCast(m.hd), @intCast(m.rot), @intCast(m.ih), @intCast(m.D), @intCast(m.gsz) };
        var eps = m.eps;
        var rb: u32 = @intCast(m.rb());
        var flags: u32 = @as(u32, @intFromBool(a.nv4)) | @as(u32, @intFromBool(a.f8)) << 1;
        var ps = [_]?*anyopaque{ &p, &q, &k, &v, &g, &t, &sg, &me, &nr, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &u[6], &eps, &rb, &flags, &proj_stride, &q_stride, &meta_stride, &stage_stride, &nn };
        try a.gpu.launch(a.rf.prep, .{ @intCast(m.nh + m.nkv + m.ih + 1), @intCast(n), 1 }, .{ 256, 1, 1 }, 0, &ps);
    }
    // select: each row scores and picks over its own closed groups (meta caps them)
    var scores_stride: u32 = @intCast(a.rscores_n);
    var sel_stride: u32 = @intCast(m.kb);
    {
        var g = x.g;
        var iq = proj + 4 * (2 * qd + 2 * kvd);
        var me = a.metas;
        var sc = a.rscores;
        var ih: u32 = @intCast(m.ih);
        var D: u32 = @intCast(m.D);
        var gs: u32 = @intCast(m.gsz);
        var kb: u32 = @intCast(m.kb);
        var inv: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.D)));
        var p1 = [_]?*anyopaque{ &g, &iq, &me, &sc, &ih, &D, &gs, &kb, &inv, &proj_stride, &meta_stride, &scores_stride };
        const ng = a.cap / m.gsz;
        try a.gpu.launch(if (a.f8) a.rf.score8 else a.rf.score, .{ @intCast(@max(1, (ng + 63) / 64)), @intCast(n), 1 }, .{ @intCast(64 * m.ih), 1, 1 }, @intCast(m.scoreSmem()), &p1);
        var se = a.rsel;
        var p2 = [_]?*anyopaque{ &sc, &me, &se, &gs, &kb, &scores_stride, &meta_stride, &sel_stride };
        try a.gpu.launch(a.rf.topk, .{ @intCast(n), 1, 1 }, .{ 1024, 1, 1 }, 0, &p2);
    }
    // attend: each row over its selection and open tail, capped by its meta
    var part_stride: u32 = @intCast(m.nh * a.splits * (m.hd + 2));
    {
        var q = a.rq;
        var kk = x.k;
        var vv = x.v;
        var se = a.rsel;
        var me = a.metas;
        var pa = a.rpart;
        var u = [_]u32{ @intCast(m.nh), @intCast(m.nkv), @intCast(m.hd), @intCast(m.gsz), @intCast(m.kb), @intCast(a.chunk) };
        var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.hd)));
        var rb: u32 = @intCast(m.rb());
        var p1 = [_]?*anyopaque{ &q, &kk, &vv, &se, &me, &pa, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &scale, &rb, &q_stride, &meta_stride, &sel_stride, &part_stride };
        const grid = [3]u32{ @intCast(m.nh), @intCast(a.splits), @intCast(n) };
        if (a.nv4) {
            try a.gpu.launch(a.rf.attend4, grid, .{ 128, 1, 1 }, 0, &p1);
        } else {
            // the BF16 kernel takes no rb: its params are p1 without &rb (index 13)
            var p0 = [_]?*anyopaque{ &q, &kk, &vv, &se, &me, &pa, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &scale, &q_stride, &meta_stride, &sel_stride, &part_stride };
            try a.gpu.launch(a.rf.attend, grid, .{ 128, 1, 1 }, 0, &p0);
        }
    }
    // combine: each row merged and gated into its out row
    {
        var pa = a.rpart;
        var pr = proj;
        var o = out;
        var sp: u32 = @intCast(a.splits);
        var hd: u32 = @intCast(m.hd);
        var p2 = [_]?*anyopaque{ &pa, &pr, &o, &sp, &hd, &part_stride, &proj_stride, &q_stride };
        try a.gpu.launch(a.rf.combine, .{ @intCast(m.nh), 1, @intCast(n) }, .{ @intCast(m.hd), 1, 1 }, 0, &p2);
    }
}

/// Layer li's core for n consecutive chain tokens starting at t0 (5 batched launches vs 5n).
pub fn layerRange(a: *AttnDev, li: usize, t0: usize, n: usize, proj0: Ptr, out0: Ptr) !void {
    const m = a.m;
    const pw = 2 * m.nh * m.hd + 2 * m.kvd() + (m.ih + 1) * m.D;
    const q_dim = m.nh * m.hd;
    const rep = if (m.nkv != 0 and m.nh % m.nkv == 0) m.nh / m.nkv else 0;
    const qh: usize = if (a.nv4 or a.i8) 4 else 2;
    const ng = @max(1, a.cap / m.gsz);
    const can_batch = n >= 2 and !a.far and !a.twoLevel() and a.batch_k[0] != null and a.r_q != 0 and a.r_sel != 0 and a.r_part != 0 and a.r_scores != 0 and n * ng <= a.r_scores_cap and rep >= qh and rep % qh == 0 and m.hd <= 256 and m.hd % 32 == 0;
    if (!can_batch) {
        for (0..n) |i| try a.layerAt(li, t0 + i, proj0 + i * pw * 4, out0 + i * q_dim * 4);
        return;
    }
    const x = a.layers[li].?;
    const mw = a.metaWords();
    const sw = a.layers.len * m.stageWords();
    var pr = proj0;
    var q = a.r_q;
    var k = x.k;
    var v = x.v;
    var g = x.g;
    var tl = x.tail;
    var sg = a.stages + (t0 * sw + li * m.stageWords()) * 4;
    var me = a.metas + t0 * mw * 4;
    var nr = x.norms;
    var u = [_]u32{ @intCast(m.nh), @intCast(m.nkv), @intCast(m.hd), @intCast(m.rot), @intCast(m.ih), @intCast(m.D), @intCast(m.gsz) };
    var eps = m.eps;
    var rb: u32 = @intCast(if (a.i8) m.rbI8() else m.rb());
    var flags: u32 = @as(u32, @intFromBool(a.nv4)) | @as(u32, @intFromBool(a.f8)) << 1 | @as(u32, @intFromBool(a.i8)) << 2;
    var nu: u32 = @intCast(n);
    var pwu: u32 = @intCast(pw);
    var mwu: u32 = @intCast(mw);
    var swu: u32 = @intCast(sw);
    var p_prep = [_]?*anyopaque{ &pr, &q, &k, &v, &g, &tl, &sg, &me, &nr, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &u[6], &eps, &rb, &flags, &nu, &pwu, &mwu, &swu };
    try a.gpu.launch(a.batch_k[0], .{ @intCast(m.nh + m.nkv + m.ih + 1), nu, 1 }, .{ 256, 1, 1 }, 0, &p_prep);

    var sc = a.r_scores;
    var kb: u32 = @intCast(m.kb);
    var inv: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.D)));
    var iq_off: u32 = @intCast(2 * m.nh * m.hd + 2 * m.kvd());
    var sc_stride: u32 = @intCast(ng);
    var f8u: u32 = @intFromBool(a.f8);
    var p_score = [_]?*anyopaque{ &g, &pr, &me, &sc, &u[4], &u[5], &u[6], &kb, &inv, &pwu, &iq_off, &mwu, &sc_stride, &f8u };
    try a.gpu.launch(a.batch_k[1], .{ @intCast(@max(1, (ng + 63) / 64)), nu, 1 }, .{ m.scoreBlock().threads, 1, 1 }, m.scoreBlock().smem, &p_score);

    var se = a.r_sel;
    var p_topk = [_]?*anyopaque{ &sc, &me, &se, &u[6], &kb, &mwu, &sc_stride };
    try a.gpu.launch(a.batch_k[2], .{ nu, 1, 1 }, .{ 1024, 1, 1 }, 0, &p_topk);
    try a.keepSel(li, se, t0, n);

    var pa = a.r_part;
    var ch: u32 = @intCast(a.chunk);
    var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.hd)));
    var o = out0;
    var sp: u32 = @intCast(a.splits);
    var r0: usize = 0;
    while (r0 < n) : (r0 += part_rows) { // (one pass but in a long round)
        const rows: u32 = @intCast(@min(part_rows, n - r0));
        const grid = [3]u32{ @intCast(m.nh / qh), @intCast(a.splits), rows };
        if (a.nv4 or a.i8) {
            var p_att = [_]?*anyopaque{ &q, &k, &v, &se, &me, &pa, &u[0], &u[1], &u[2], &u[6], &kb, &ch, &scale, &rb, &mwu };
            try a.gpu.launch(a.batch_k[if (a.i8) 5 else 4], grid, .{ 128, 1, 1 }, 0, &p_att);
        } else {
            var p_att = [_]?*anyopaque{ &q, &k, &v, &se, &me, &pa, &u[0], &u[1], &u[2], &u[6], &kb, &ch, &scale, &mwu };
            try a.gpu.launch(a.batch_k[3], grid, .{ 128, 1, 1 }, 0, &p_att);
        }
        var p_comb = [_]?*anyopaque{ &pa, &pr, &o, &sp, &u[0], &u[2], &pwu };
        try a.gpu.launch(a.batch_k[6], .{ @intCast(m.nh), rows, 1 }, .{ @intCast(m.hd), 1, 1 }, 0, &p_comb);
        q += part_rows * q_dim * 4;
        se += part_rows * m.kb * 4;
        me += part_rows * mw * 4;
        pr += part_rows * pw * 4;
        o += part_rows * q_dim * 4;
    }
}

/// Queue the round's n staged row sets down (land with the next download).
pub fn sendRound(a: *AttnDev, n: usize) !void {
    try a.gpu.segEnd();
    const sw = a.layers.len * a.m.stageWords();
    try B.download(std.mem.sliceAsBytes(a.host_stages[0 .. n * sw]), a.stages, a.gpu.stream);
}
