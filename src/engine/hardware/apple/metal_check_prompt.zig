//! `zn metal-check`'s prompt attention lines: k_pf_qprep, k_pf_score, k_pf_topk and k_pf_attend
//! for a chunk of tokens, against the CPU engine's functions as in metal_check_attn.zig.
const std = @import("std");
const mc = @import("metal_check.zig");
const at = @import("metal_check_attn.zig");
const B = @import("../hal.zig").Backend;
const Dims = @import("../../attention/sparse/attn_dev.zig").Dims;
const indexer = @import("../../attention/sparse/indexer.zig");
const math = @import("../cpu/math.zig");
const U = at.U;

/// n tokens from p0; toff: the open tail's rows sit that far past their positions (gathered K/V).
fn chunk(c: *mc.Ctx, m: Dims, p0: usize, n: usize, toff: usize) !void {
    const a = c.a;
    const qd = m.nh * m.hd;
    const kvd = m.nkv * m.hd;
    const r2 = m.rot / 2;
    const id = (m.ih + 1) * m.D;
    const what = try std.fmt.allocPrint(a, "{d} heads of {d}, {d}+{d} tokens{s}", .{ m.nh, m.hd, p0, n, if (toff > 0) ", gathered" else "" });
    const name = struct {
        fn f(al: std.mem.Allocator, k: []const u8, w: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "{s} ({s})", .{ k, w });
        }
    }.f;

    // queries and gates from the projection
    const qg = try c.randf(n * 2 * qd);
    const norm = try c.randf(m.hd);
    for (norm) |*x| x.* = 1 + 0.1 * x.*;
    const tab = try a.alloc(f32, n * m.rot);
    const q = try a.alloc(f32, n * qd);
    const gate = try a.alloc(f32, n * qd);
    for (0..n) |t| {
        const cs = tab[t * m.rot ..][0..m.rot];
        at.angles(p0 + t, cs[0..r2], cs[r2..]);
        for (0..m.nh) |h| {
            const src = qg[(t * m.nh + h) * 2 * m.hd ..][0 .. 2 * m.hd];
            const qh = q[(t * m.nh + h) * m.hd ..][0..m.hd];
            @memcpy(qh, src[0..m.hd]);
            @memcpy(gate[(t * m.nh + h) * m.hd ..][0..m.hd], src[m.hd..]);
            at.normRope(m, qh, norm, cs[0..r2], cs[r2..]);
        }
    }
    const dQ = try B.alloc(q.len * 4);
    const dZ = try B.alloc(q.len * 4);
    try c.poison(dQ, q.len * 4);
    try c.poison(dZ, q.len * 4);
    try c.run("k_pf_qprep", .{ U(n), U(m.nh), 1 }, .{ U(@min(256, m.hd)), 1, 1 }, 0, .{ try mc.up(f32, qg), try mc.up(f32, tab), try mc.up(f32, norm), dQ, dZ, U(m.nh), U(m.hd), U(m.rot), m.eps });
    try c.report(try name(a, "k_pf_qprep q", what), q, try c.down(f32, dQ, q.len), 0);
    try c.report(try name(a, "k_pf_qprep gate", what), gate, try c.down(f32, dZ, q.len), 0);

    // scores of every closed group (some keys equal: ties), then each token's top groups
    const top = (p0 + n) / m.gsz;
    const ld = std.mem.alignForward(usize, top + 1, 64);
    const keys = try c.randf((top + 1) * m.D);
    for (@min(5, top)..@min(9, top)) |g| @memcpy(keys[g * m.D ..][0..m.D], keys[3 * m.D ..][0..m.D]);
    const iq = try c.randf(n * id);
    const scores = try a.alloc(f32, n * ld);
    const sel = try a.alloc(u32, n * m.kb);
    @memset(scores, 0);
    @memset(sel, 0);
    const kp: [*]const f32 = keys.ptr;
    for (0..n) |t| {
        const g = (p0 + t + 1) / m.gsz;
        const s = sel[t * m.kb ..][0..@min(g, m.kb)];
        if (g <= m.kb) {
            for (s, 0..) |*e, i| e.* = U(i);
            continue;
        }
        indexer.scoreGroups(null, iq[t * id ..][0 .. m.ih * m.D], .flat(&kp, m.D, g), m.ih, m.D, scores[t * ld ..][0..g]);
        math.selectTopK(scores[t * ld ..][0..g], s);
    }
    const dC = try mc.up(f32, scores);
    if (top > m.kb) {
        try c.poison(dC, scores.len * 4);
        const inv: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.D)));
        try c.run("k_pf_score", .{ U((top + 63) / 64), U((n + 63) / 64), 1 }, .{ 256, 1, 1 }, 0, .{ try mc.up(f32, iq), U(id), try mc.up(f32, keys), dC, U(ld), U(p0), U(n), U(m.gsz), U(m.kb), U(m.ih), U(m.D), inv });
        // a tile scores up to its last token's groups: only each token's own count is the reference's
        const got = try c.down(f32, dC, scores.len);
        for (0..n) |t| {
            const g = (p0 + t + 1) / m.gsz;
            @memset(got[t * ld ..][if (g > m.kb) g else 0..ld], 0);
        }
        try c.report(try name(a, "k_pf_score", what), scores, got, 0);
        try B.upload(dC, std.mem.sliceAsBytes(scores), null);
    }
    const dE = try mc.up(u32, sel);
    {
        const z = try a.alloc(u32, sel.len);
        @memset(z, 0);
        try B.upload(dE, std.mem.sliceAsBytes(z), null);
    }
    try c.run("k_pf_topk", .{ U(n), 1, 1 }, .{ 1024, 1, 1 }, 0, .{ dC, U(ld), dE, U(p0), U(m.gsz), U(m.kb) });
    try at.bytes(c, try name(a, "k_pf_topk", what), std.mem.sliceAsBytes(sel), try c.down(u8, dE, sel.len * 4));

    // the attention, on the reference's queries and groups
    const rb = at.Fmt.bf16.rowBytes(m.hd);
    const cap = p0 + n + toff;
    const kv = [2][]u8{ try a.alloc(u8, cap * m.nkv * rb), try a.alloc(u8, cap * m.nkv * rb) };
    for (kv) |t| {
        const x = try c.randf(cap * kvd);
        at.Fmt.bf16.encode(x, t);
    }
    const out = try a.alloc(f32, n * qd);
    for (0..n) |t| {
        const n_tok = p0 + t + 1;
        const s = sel[t * m.kb ..][0..@min(n_tok / m.gsz, m.kb)];
        const rows = try at.visible(a, m, s, n_tok);
        for (rows[s.len * m.gsz ..]) |*r| r.* += toff;
        try at.attention(a, m, .bf16, kv[0], kv[1], rows, q[t * qd ..][0..qd], gate[t * qd ..][0..qd], out[t * qd ..][0..qd]);
    }
    const dO = try B.alloc(out.len * 4);
    try c.poison(dO, out.len * 4);
    const scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.hd)));
    try c.run("k_pf_attend", .{ U(n), U(m.nkv), 1 }, .{ U(32 * (m.nh / m.nkv)), 1, 1 }, 0, .{ try mc.up(f32, q), try mc.up(f32, gate), try mc.up(u8, kv[0]), try mc.up(u8, kv[1]), try mc.up(u32, sel), dO, U(p0), U(m.nh), U(m.nkv), U(m.hd), U(m.gsz), U(m.kb), scale, U(toff) });
    try c.report(try name(a, "k_pf_attend", what), out, try c.down(f32, dO, out.len), 2e-5);
}

pub fn prompt(c: *mc.Ctx) !void {
    try chunk(c, at.small, 0, 70, 0); // from nothing, over the 8 groups on the way, two tiles of 64 tokens
    try chunk(c, at.small, 250, 70, 0); // 62 to 80 groups: over a tile of 64 groups
    try chunk(c, at.small, 251, 9, 5);
    try chunk(c, at.odd, 330, 11, 0);
    try chunk(c, at.real, 2040, 16, 0); // 510 to 514 groups: the budget is reached inside the chunk
}
