//! Attention for one written token.
const std = @import("std");
pub const State = @import("../../../models/qwen4/state.zig").State;
const attn_dev = @import("../attn_dev.zig");
const B = attn_dev.B;
const Ptr = attn_dev.Ptr;
const Layer = attn_dev.Layer;
const AttnDev = attn_dev.AttnDev;
pub const topBlocks = AttnDev.topBlocks;

/// This token's position and rope tables (st.cos/sin hold its rotation).
pub fn begin(a: *AttnDev, st: *const State) !void {
    const r2 = a.m.rot / 2;
    const pos = st.pos;
    a.setMeta(pos + 1);
    @memcpy(a.host_meta[4..][0..r2], st.cos[0..r2]);
    @memcpy(a.host_meta[4 + r2 ..][0..r2], st.sin[0..r2]);
    st.ropeAt(st.pos3(pos - pos % a.m.gsz), a.host_meta[4 + 2 * r2 ..][0..r2], a.host_meta[4 + 3 * r2 ..][0..r2]);
    try a.gpu.put(a.meta, a.host_meta);
}

pub fn keysOff() bool {
    const v = std.c.getenv("ZINC_IDX_KEYS") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "0");
}

pub fn setMeta(a: *AttnDev, n_tok: usize) void {
    a.host_meta[0] = @bitCast(@as(u32, @intCast(n_tok)));
}

/// Layer li's core: proj [qg | k | v | iq] from the projections, out the gated heads.
pub fn layer(a: *AttnDev, li: usize, proj: Ptr, out: Ptr) !void {
    try a.layerWithQuant(li, proj, out, false);
}

pub fn layerWithQuant(a: *AttnDev, li: usize, proj: Ptr, out: Ptr, quant: bool) !void {
    const x = a.layers[li].?;
    try a.prep(x, li, proj);
    const iq = proj + 4 * (2 * a.m.nh * a.m.hd + 2 * a.m.kvd());
    try a.select(x.g, iq);
    try a.keepSel(li, a.sel, a.row, 1);
    if (x.nk != 0 and a.pos >= a.m.kb * a.m.gsz) return @import("near.zig").attend(a, x, proj, out, quant);
    try a.attendWithQuant(x.k, x.v, proj, out, quant);
}

pub fn prep(a: *AttnDev, x: Layer, li: usize, proj: Ptr) !void {
    const m = a.m;
    var p = proj;
    var q = a.q;
    var k = x.k;
    var v = x.v;
    var g = x.g;
    var t = x.tail;
    var sg = a.stage + li * m.stageWords() * 4;
    var me = a.meta;
    var nr = x.norms;
    var u = [_]u32{ @intCast(m.nh), @intCast(m.nkv), @intCast(m.hd), @intCast(m.rot), @intCast(m.ih), @intCast(m.D), @intCast(m.gsz) };
    var eps = m.eps;
    var rb: u32 = @intCast(if (a.i8) m.rbI8() else m.rb());
    var flags: u32 = @as(u32, @intFromBool(a.nv4)) | @as(u32, @intFromBool(a.f8)) << 1 | @as(u32, @intFromBool(a.i8)) << 2;
    var ps = [_]?*anyopaque{ &p, &q, &k, &v, &g, &t, &sg, &me, &nr, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &u[6], &eps, &rb, &flags };
    const grid = [3]u32{ @intCast(m.nh + m.nkv + m.ih + 1), 1, 1 };
    try a.gpu.launch(a.f[if (flags == 0) 0 else 5], grid, .{ 256, 1, 1 }, 0, if (flags == 0) ps[0..17] else &ps);
}

/// The top groups of keys g (at most cap/gsz) for index queries iq into sel.
pub fn select(a: *AttnDev, groups: Ptr, iq: Ptr) !void {
    const m = a.m;
    var g = groups;
    var q = iq;
    var me = a.meta;
    var sc = a.scores;
    var se = a.sel;
    var ih: u32 = @intCast(m.ih);
    var D: u32 = @intCast(m.D);
    var gs: u32 = @intCast(m.gsz);
    var kb: u32 = @intCast(m.kb);
    var inv: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.D)));
    var p1 = [_]?*anyopaque{ &g, &q, &me, &sc, &ih, &D, &gs, &kb, &inv };
    const ng = a.cap / m.gsz;
    const s2 = if (m.ih <= 4 and m.D <= 512 and m.D % 4 == 0 and ng >= AttnDev.score2_from) a.g2[@intFromBool(a.f8)] else null;
    if (s2) |f| {
        try a.gpu.launch(f, .{ @intCast(@max(1, (ng + 255) / 256)), 1, 1 }, .{ 128, 1, 1 }, 0, &p1);
    } else try a.gpu.launch(a.f[if (a.f8) 6 else 1], .{ @intCast(@max(1, (ng + 63) / 64)), 1, 1 }, .{ m.scoreBlock().threads, 1, 1 }, m.scoreBlock().smem, &p1);
    if (a.twoLevel()) {
        var cs = a.cs;
        var ci = a.cs + topBlocks(ng) * m.kb * 4;
        var pl = [_]?*anyopaque{ &sc, &me, &cs, &ci, &gs, &kb };
        try a.gpu.launch(a.g2[2], .{ @intCast(topBlocks(ng)), 1, 1 }, .{ 1024, 1, 1 }, 0, &pl);
        var pf = [_]?*anyopaque{ &cs, &ci, &me, &se, &gs, &kb };
        return a.gpu.launch(a.g2[3], .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &pf);
    }
    var p2 = [_]?*anyopaque{ &sc, &me, &se, &gs, &kb };
    try a.gpu.launch(a.f[2], .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &p2);
}

/// Attention of q over sel's groups and the open tail of K, V; gated by proj into out.
pub fn attend(a: *AttnDev, k: Ptr, v: Ptr, proj: Ptr, out: Ptr) !void {
    try a.attendWithQuant(k, v, proj, out, false);
}

pub fn attendWithQuant(a: *AttnDev, k: Ptr, v: Ptr, proj: Ptr, out: Ptr, quant: bool) !void {
    const m = a.m;
    var q = a.q;
    var kk = k;
    var vv = v;
    var se = a.sel;
    var me = a.meta;
    var pa = a.part;
    var u = [_]u32{ @intCast(m.nh), @intCast(m.nkv), @intCast(m.hd), @intCast(m.gsz), @intCast(m.kb), @intCast(a.chunk) };
    var scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.hd)));
    var rb: u32 = @intCast(if (a.i8) m.rbI8() else m.rb());
    var p1 = [_]?*anyopaque{ &q, &kk, &vv, &se, &me, &pa, &u[0], &u[1], &u[2], &u[3], &u[4], &u[5], &scale, &rb };
    const rep = if (m.nkv != 0 and m.nh % m.nkv == 0) m.nh / m.nkv else 0;
    const qh: usize = if (a.nv4 or a.i8) 4 else 2;
    const gqa_f = if (rep >= qh and rep % qh == 0 and m.hd <= 256 and m.hd % 32 == 0) a.gqa[if (a.i8) 2 else if (a.nv4) 1 else 0] else null;
    if (gqa_f) |gf| {
        try a.gpu.launch(gf, .{ @intCast(m.nh / qh), @intCast(a.splits), 1 }, .{ 128, 1, 1 }, 0, if (a.nv4 or a.i8) &p1 else p1[0..13]);
    } else {
        const grid = [3]u32{ @intCast(m.nh), @intCast(a.splits), 1 };
        try a.gpu.launch(a.f[if (a.i8) 9 else if (a.nv4) 7 else 3], grid, .{ 128, 1, 1 }, 0, if (a.nv4 or a.i8) &p1 else p1[0..13]);
    }
    var pr = proj;
    var o = out;
    var sp: u32 = @intCast(a.splits);
    if (quant and m.hd % 64 == 0 and m.hd <= 256) { // k_attn_combine_q's merged[256]
        if (try a.gpu.slotFor(out, m.nh * m.hd)) |sl| {
            var xq = sl.xq;
            var xs = sl.xs;
            var p2 = [_]?*anyopaque{ &pa, &pr, &o, &sp, &u[2], &xq, &xs };
            return a.gpu.launch(a.combine_q, .{ @intCast(m.nh), 1, 1 }, .{ @intCast(m.hd), 1, 1 }, 0, &p2);
        }
    }
    var p2 = [_]?*anyopaque{ &pa, &pr, &o, &sp, &u[2] };
    try a.gpu.launch(a.f[4], .{ @intCast(m.nh), 1, 1 }, .{ @intCast(m.hd), 1, 1 }, 0, &p2);
    if (quant) try a.gpu.quantX(out, m.nh * m.hd);
}

/// Queue the step's new rows down (lands with the step's next download).
pub fn send(a: *AttnDev) !void {
    try a.gpu.segEnd();
    try B.download(std.mem.sliceAsBytes(a.host_stage), a.stage, a.gpu.stream);
}

/// After that download: token pos's rows into the host state, as attn.core leaves them.
pub fn land(a: *AttnDev, st: *State, pos: usize) !void {
    errdefer a.stale = true;
    const m = a.m;
    const kvd = m.kvd();
    const rw = (if (a.i8) m.shapeI8(false) else m.shape(a.nv4, false)).kvRow();
    for (st.layers, a.layers, 0..) |*ls, l, li| if (l != null and l.?.on) {
        const as = &ls.attn.?;
        const w = a.host_stage[li * m.stageWords() ..][0..m.stageWords()];
        const kv = std.mem.sliceAsBytes(w[0..kvd]);
        const r = a.kvRows(as);
        @memcpy(try r[0].put(st.allocator, pos), kv[0..rw]);
        @memcpy(try r[1].put(st.allocator, pos), kv[rw..][0..rw]);
        if (as.tail_n == 0) as.tail_pos3 = st.pos3(pos);
        as.tail_n += 1;
        if (as.tail_n == m.gsz) {
            @memcpy(try as.groups.put(st.allocator, (pos + 1) / m.gsz - 1), std.mem.sliceAsBytes(w[kvd..][0..m.D]));
            as.tail_n = 0;
        }
        @memcpy(as.tail, @as([]const f32, @ptrCast(w[kvd + m.D ..][0..m.D])));
    };
    a.pos = pos + 1;
}

pub fn metaWords(a: *const AttnDev) usize {
    return 4 + 2 * a.m.rot;
}

pub fn freeRows(a: *AttnDev) void {
    for ([_]*Ptr{ &a.rq, &a.rsel, &a.rpart, &a.rscores }) |p| {
        if (p.* != 0) B.free(p.*);
        p.* = 0;
    }
    a.bcap = 0;
    a.rscores_n = 0;
}

pub fn freeRound(a: *AttnDev) void {
    a.freeRows();
    for ([_]Ptr{ a.metas, a.stages, a.r_q, a.r_sel, a.r_part, a.r_scores }) |p| if (p != 0) B.free(p);
    a.gpa.free(a.host_metas);
    if (a.rring.host_ptr != null) B.freeHostRing(&a.rring) else a.gpa.free(a.host_stages);
    a.metas = 0;
    a.stages = 0;
    a.r_q = 0;
    a.r_sel = 0;
    a.r_part = 0;
    a.r_scores = 0;
    a.r_scores_cap = 0;
    a.host_metas = &.{};
    a.host_stages = &.{};
    a.rring = .{};
    a.rcap = 0;
}
